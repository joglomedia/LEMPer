package accountgateway

import (
	"context"
	"encoding/json/v2"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
)

const validApply = `{"actor":"operator-01","request_id":"0123456789abcdef0123456789abcdef","operation":"onboard","subject":"customer-01","login":"customer","domain":"customer.test","plan":"basic","revision":""}`

type stubAdapter struct {
	catalog func(context.Context, string) (accountjobs.Catalog, error)
	apply   func(accountjobs.Submission) (accountjobs.Result, error)
}

func (a stubAdapter) Catalog(ctx context.Context, actor string) (accountjobs.Catalog, error) {
	return a.catalog(ctx, actor)
}

func (a stubAdapter) Apply(_ context.Context, s accountjobs.Submission) (accountjobs.Result, error) {
	return a.apply(s)
}

func executeRequest(h *handler, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	r.Host = "gateway"
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func TestAccountGatewayStrictProtocol(t *testing.T) {
	longDomain := strings.Repeat(strings.Repeat("a", 62)+".", 3) + strings.Repeat("b", 62)
	h := newHandler(stubAdapter{apply: func(s accountjobs.Submission) (accountjobs.Result, error) {
		return accountjobs.Result{State: "pending", Stage: "site", Subject: s.Subject}, nil
	}})
	for _, test := range []struct {
		path, body string
		status     int
	}{
		{"/v1/catalog", `{"actor":"operator-01","Actor":"other"}`, 400},
		{"/v1/catalog", `{"actor":"operator-01","actor":"other"}`, 400},
		{"/v1/catalog", `{"actor":"operator-01"}{}`, 400},
		{"/v1/catalog", `{"actor":"` + strings.Repeat("a", accountjobs.MaxRequest) + `"}`, 400},
		{"/v1/catalog?", `{"actor":"operator-01"}`, 400},
		{"/v1/%63atalog", `{"actor":"operator-01"}`, 404},
		{"/v1/apply", strings.Replace(validApply, `,"revision":""`, "", 1), 400},
		{"/v1/apply", strings.Replace(validApply, `"revision":""`, `"revision":null`, 1), 400},
		{"/v1/apply", strings.Replace(validApply, `"revision":""`, `"revision":0`, 1), 400},
		{"/v1/apply", strings.Replace(validApply, `"revision":""`, `"extra":""`, 1), 400},
		{"/v1/apply", strings.Replace(validApply, `"onboard"`, `"offboard"`, 1), 400},
		{"/v1/apply", strings.Replace(validApply, `"customer.test"`, `"localhost"`, 1), 400},
		{"/v1/apply", strings.Replace(validApply, `"customer.test"`, fmt.Sprintf("%q", longDomain), 1), 400},
		{"/v1/apply", strings.Replace(validApply, `"customer"`, `"root"`, 1), 400},
		{"/v1/apply", validApply, 200},
	} {
		if got := executeRequest(h, test.path, test.body); got.Code != test.status {
			t.Errorf("request to %s has status %d, want %d", test.path, got.Code, test.status)
		}
	}
}

func TestAccountGatewaySerializesAuthorizedCalls(t *testing.T) {
	started, release, done := make(chan struct{}), make(chan struct{}), make(chan struct{})
	h := newHandler(stubAdapter{catalog: func(ctx context.Context, _ string) (accountjobs.Catalog, error) {
		close(started)
		select {
		case <-ctx.Done():
			return accountjobs.Catalog{}, ctx.Err()
		case <-release:
			return accountjobs.Catalog{}, accountjobs.ErrDenied
		}
	}})
	go func() {
		defer close(done)
		if w := executeRequest(h, "/v1/catalog", `{"actor":"operator-01"}`); w.Code != http.StatusForbidden {
			t.Errorf("denied adapter response returned %d", w.Code)
		}
	}()
	<-started
	if w := executeRequest(h, "/v1/apply", validApply); w.Code != http.StatusTooManyRequests {
		t.Errorf("concurrent invocation returned %d", w.Code)
	}
	close(release)
	<-done
}

type contactAdapterFixture struct {
	stubAdapter
	contact func(accountjobs.ContactRequest) (accountjobs.Contact, error)
}

func (a contactAdapterFixture) Contact(_ context.Context, input accountjobs.ContactRequest) (accountjobs.Contact, error) {
	return a.contact(input)
}

func TestContactGatewayRequiresExplicitFieldsAndMatchingResponse(t *testing.T) {
	const request = `{"actor":"operator-01","action":"save","subject":"customer-01","revision":"0123456789abcdef0123456789abcdef","display_name":"","email":""}`
	calls := 0
	h := newHandler(contactAdapterFixture{contact: func(input accountjobs.ContactRequest) (accountjobs.Contact, error) {
		calls++
		if input.Actor != "operator-01" || input.Subject != "customer-01" || input.Action != "save" ||
			input.DisplayName != "" || input.Email != "" {
			t.Fatal("request was not passed through intact")
		}
		return accountjobs.Contact{Subject: input.Subject, Revision: input.Revision, Email: "unexpected@customer.test"}, nil
	}})
	for _, raw := range []string{
		strings.Replace(request, `"email":""`, `"email":null`, 1),
		strings.Replace(request, `,"email":""`, "", 1),
		strings.Replace(request, `"email":""`, `"email":"invalid"`, 1),
		strings.Replace(request, `"email":""`, `"email":"","email":""`, 1),
	} {
		if w := executeRequest(h, accountjobs.ContactPath, raw); w.Code != http.StatusBadRequest {
			t.Errorf("invalid request got status %d", w.Code)
		}
	}
	w := executeRequest(h, accountjobs.ContactPath, request)
	if calls != 1 || w.Code != http.StatusServiceUnavailable || strings.Contains(w.Body.String(), "unexpected@customer.test") {
		t.Fatal("invalid contact result was not suppressed")
	}
}

func TestAccountGatewayChecksKernelPeer(t *testing.T) {
	for _, uid := range []uint32{uint32(os.Geteuid()), uint32(os.Geteuid()) + 1} {
		listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: filepath.Join(t.TempDir(), "test.sock"), Net: "unix"})
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan error, 1)
		h := newHandler(stubAdapter{catalog: func(_ context.Context, actor string) (accountjobs.Catalog, error) {
			if actor != "operator-01" {
				t.Error("unexpected actor")
			}
			return accountjobs.Catalog{Plans: []accountjobs.Plan{}, Accounts: []accountjobs.Account{}}, nil
		}})
		go func() { done <- h.serve(ctx, listener, uid) }()
		c := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", listener.Addr().String())
			},
		}}
		res, err := c.Post("http://gateway/v1/catalog", "application/json", strings.NewReader(`{"actor":"operator-01"}`))
		if uid == uint32(os.Geteuid()) {
			if err != nil || res.StatusCode != http.StatusOK {
				t.Errorf("expected UID rejected: %v, %v", res, err)
			}
		} else if err == nil {
			t.Errorf("unexpected UID received HTTP status %d", res.StatusCode)
		}
		if res != nil {
			res.Body.Close()
		}
		cancel()
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}

func TestAccountAdapterPrivateBoundedIO(t *testing.T) {
	t.Setenv("ACCOUNT_TEST_INHERITED", "private")
	dir := t.TempDir()
	path := filepath.Join(dir, "adapter")
	a := commandAdapter{installation: strings.Repeat("b", 64)}
	for _, tc := range []struct {
		name, script string
		timeout      time.Duration
		want         error
	}{
		{"controlled input", `[[ $# == 1 && "$1" == catalog && -z "$ACCOUNT_TEST_INHERITED" ]] || exit 2
[[ "$PWD" == / && "${#LEMPER_PANEL_ACCOUNTS_INSTALLATION}" == 64 ]] || exit 2
[[ "$(cat)" == '{"actor":"operator-01"}' ]] || exit 2
printf 'suppressed diagnostic' >&2
printf '{"plans":[],"accounts":[]}'`, time.Second, nil},
		{"denied", `exit 3`, time.Second, accountjobs.ErrDenied},
		{"conflict", `exit 4`, time.Second, accountjobs.ErrConflict},
		{"busy", `exit 5`, time.Second, accountjobs.ErrBusy},
		{"other failure", `exit 1`, time.Second, accountjobs.ErrUnavailable},
		{"unexpected output", `printf '{"unexpected":"synthetic secret"}'`, time.Second, accountjobs.ErrUnavailable},
		{"streamed overflow", fmt.Sprintf(`printf '{"plans":[],"accounts":[]}'; head -c %d /dev/zero | tr '\000' ' '`, accountjobs.MaxResponse), 2 * time.Second, accountjobs.ErrUnavailable},
		{"timeout", `sleep 30 & wait`, 25 * time.Millisecond, accountjobs.ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.WriteFile(path, []byte("#!/bin/bash\n"+tc.script+"\n"), 0o700); err != nil {
				t.Fatal(err)
			}
			var output accountjobs.Catalog
			start := time.Now()
			err := a.runCommand(t.Context(), tc.timeout, path, "catalog", accountjobs.CatalogRequest{Actor: "operator-01"}, &output)
			if err != tc.want || time.Since(start) > 3*time.Second {
				t.Fatalf("adapter got %v in %s, want %v", err, time.Since(start), tc.want)
			}
			if err == nil && !output.ValidFor("operator-01") {
				t.Fatal("adapter result not decoded")
			}
		})
	}
}

func TestAccountGatewayFiltersInvalidAdapterResult(t *testing.T) {
	var input accountjobs.Submission
	if err := json.Unmarshal([]byte(validApply), &input); err != nil {
		t.Fatal(err)
	}
	for _, state := range []string{"pending", "complete"} {
		token := strings.Repeat("A", 43)
		h := newHandler(stubAdapter{apply: func(s accountjobs.Submission) (accountjobs.Result, error) {
			if s != input {
				t.Fatal("operation changed in transport")
			}
			return accountjobs.Result{State: state, Stage: "publish", Subject: input.Subject, Invitation: token}, nil
		}})
		w := executeRequest(h, "/v1/apply", validApply)
		if state == "pending" && (w.Code != http.StatusServiceUnavailable || strings.Contains(w.Body.String(), token)) {
			t.Fatal("invalid pending invitation escaped the gateway")
		}
		if state == "complete" && (w.Code != http.StatusOK || w.Header().Get("Cache-Control") != "no-store" || !strings.Contains(w.Body.String(), token)) {
			t.Fatal("complete invitation not delivered on the private response")
		}
	}
}
