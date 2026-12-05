package dnsgateway

import (
	"context"
	"encoding/json/v2"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
)

type testBackend struct {
	dnsjobs.Backend
	check func(dnsjobs.CheckRequest) dnsjobs.Result
}

type editTestBackend struct {
	dnsjobs.EditBackend
	apply func(context.Context, dnsjobs.ApplyRequest) (dnsjobs.Applied, error)
}

func (b editTestBackend) Apply(ctx context.Context, q dnsjobs.ApplyRequest) (dnsjobs.Applied, error) {
	return b.apply(ctx, q)
}

func TestDNSGatewayEditAdmission(t *testing.T) {
	base := strings.Repeat("a", 64)
	candidate := strings.Repeat("b", 64)
	body := `{"subject":"owner","zone":"shop","generation":1,"incarnation":"` + strings.Repeat("c", 32) + `","base":"` + base + `","owner":"www","type":"TXT","ttl":0,"values":[],"candidate":"` + candidate + `"}`
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var failure error
	calls := 0
	h := handler{lifetime: context.Background(), active: make(chan struct{}, 1), editor: editTestBackend{apply: func(lifetime context.Context, q dnsjobs.ApplyRequest) (dnsjobs.Applied, error) {
		calls++
		cancel()
		if lifetime.Err() != nil {
			t.Fatal("admitted apply canceled by client disconnect")
		}
		serial := uint32(0)
		return dnsjobs.Applied{ZoneBase: q.ZoneBase, Candidate: candidate, Serial: &serial, Primary: "pending", Secondaries: "unconfirmed"}, failure
	}}}
	post := func(client context.Context, path, body string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body)).WithContext(client)
		r.Host = "gateway"
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	for _, tc := range []struct {
		path, body string
		status     int
	}{
		{"/v1/catalog", body, 404}, {"/v1/check", body, 404}, {"/v1/apply?", body, 400},
		{"/v1/apply", body + strings.Repeat(" ", dnsjobs.MaxEditRequest), 400},
		{"/v1/apply", strings.Replace(body, `"values":[]`, `"values":[],"values":[]`, 1), 400},
		{"/v1/apply", strings.Replace(body, `"ttl":0,`, "", 1), 422},
		{"/v1/apply", strings.Replace(body, `"candidate"`, `"command"`, 1), 400},
	} {
		if w := post(ctx, tc.path, tc.body); w.Code != tc.status {
			t.Errorf("%s: got %d, want %d", tc.path, w.Code, tc.status)
		}
	}
	h.active <- struct{}{}
	if w := post(ctx, "/v1/apply", body); w.Code != 429 {
		t.Fatal("second writer admitted")
	}
	<-h.active
	w := post(ctx, "/v1/apply", body)
	var result dnsjobs.Applied
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Candidate != candidate || calls != 1 {
		t.Fatal("missing fenced apply reply")
	}
	_ = post(ctx, "/v1/apply", body)
	if calls != 1 {
		t.Fatal("already canceled apply was dispatched")
	}
	for _, tc := range []struct {
		failure error
		status  int
	}{
		{dnsjobs.ErrDenied, 403}, {dnsjobs.ErrConflict, 409}, {dnsjobs.ErrBusy, 429}, {dnsjobs.ErrInvalid, 422}, {dnsjobs.ErrUnavailable, 503},
	} {
		failure = tc.failure
		if w := post(context.Background(), "/v1/apply", body); w.Code != tc.status || w.Body.Len() != 0 {
			t.Errorf("unexpected gateway failure for %v", failure)
		}
	}
	failure = nil
	candidate = strings.Repeat("d", 64)
	if w := post(context.Background(), "/v1/apply", body); w.Code != 503 || w.Body.Len() != 0 {
		t.Fatal("mismatched apply candidate returned")
	}
}

func (b testBackend) Check(_ context.Context, req dnsjobs.CheckRequest) (dnsjobs.Result, error) {
	return b.check(req), nil
}

func TestDNSGatewayAdmission(t *testing.T) {
	calls := 0
	mismatch := false
	h := handler{active: make(chan struct{}, 1), backend: testBackend{check: func(req dnsjobs.CheckRequest) dnsjobs.Result {
		calls++
		if mismatch {
			req.Generation++
		}
		return dnsjobs.Result{Zone: req.Zone, Generation: req.Generation, Incarnation: req.Incarnation, Match: false}
	}}}
	post := func(path, data string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(http.MethodPost, path, strings.NewReader(data))
		r.Host = "gateway"
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	body := `{"subject":"customer","zone":"shop","generation":1,"incarnation":"` + strings.Repeat("a", 32) + `"}`
	for _, tc := range []struct {
		path, body string
		status     int
	}{
		{"/v1/apply", body, 404},
		{"/v1/check?target=other", body, 400},
		{"/v1/check", strings.Replace(body, `"zone":`, `"server":"other","zone":`, 1), 400},
		{"/v1/check", strings.Replace(body, `"generation":1`, `"generation":1,"generation":2`, 1), 400},
		{"/v1/check", body + strings.Repeat(" ", dnsjobs.MaxRequest), 400},
		{"/v1/check", body, 200},
	} {
		w := post(tc.path, tc.body)
		if w.Code != tc.status {
			t.Errorf("%s returned %d, want %d", tc.path, w.Code, tc.status)
		}
	}
	h.active <- struct{}{}
	if w := post("/v1/check", body); w.Code != 429 {
		t.Fatal("second check admitted")
	}
	<-h.active
	mismatch = true
	if w := post("/v1/check", body); w.Code != 503 || w.Body.Len() != 0 {
		t.Fatal("mismatched reply returned")
	}
	if calls != 2 {
		t.Fatalf("unexpected adapter call count %d", calls)
	}
}
