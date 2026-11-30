package dnsgateway

import (
	"context"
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
