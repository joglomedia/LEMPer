package mailgateway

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
	"sync/atomic"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
)

const validCatalog = `{"subject":"tenant-one"}`

var validRotate = `{"subject":"tenant-one","mailbox":"desk","generation":2,"password":"  fixture 🔑  ","revision":"` + strings.Repeat("a", 64) + `","request_id":"` + strings.Repeat("b", 32) + `"}`

type stubAdapter struct {
	catalog func(context.Context, string) (mailjobs.Catalog, error)
	rotate  func(context.Context, mailjobs.Submission) (mailjobs.Result, error)
}

func (a stubAdapter) Catalog(ctx context.Context, subject string) (mailjobs.Catalog, error) {
	return a.catalog(ctx, subject)
}

func (a stubAdapter) Rotate(ctx context.Context, input mailjobs.Submission) (mailjobs.Result, error) {
	return a.rotate(ctx, input)
}

func gatewayRequest(h http.Handler, ctx context.Context, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, path, strings.NewReader(body))
	r.Host = "gateway"
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func TestMailGatewayStrictProtocol(t *testing.T) {
	calls := 0
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stubAdapter{
		catalog: func(_ context.Context, subject string) (mailjobs.Catalog, error) {
			calls++
			if subject != "tenant-one" {
				t.Error("catalog used wrong subject")
			}
			return mailjobs.Catalog{Mailboxes: []mailjobs.Mailbox{}}, nil
		},
		rotate: func(_ context.Context, s mailjobs.Submission) (mailjobs.Result, error) {
			calls++
			if s.Password != "  fixture 🔑  " {
				t.Error("password bytes changed")
			}
			return mailjobs.Result{Mailbox: s.Mailbox, Generation: s.Generation, RequestID: s.RequestID, State: "applied"}, nil
		},
	}}
	for _, test := range []struct {
		path, body string
		status     int
	}{
		{mailjobs.CatalogPath + "?", validCatalog, 400},
		{"/v1/%63atalog", validCatalog, 404},
		{"/v1/apply", validRotate, 404},
		{mailjobs.CatalogPath, `{"subject":"tenant-one","actor":"operator"}`, 400},
		{mailjobs.CatalogPath, `{"subject":"tenant-one","subject":"other"}`, 400},
		{mailjobs.CatalogPath, `{"Subject":"tenant-one"}`, 400},
		{mailjobs.CatalogPath, `{"subject":null}`, 400},
		{mailjobs.CatalogPath, validCatalog + `{}`, 400},
		{mailjobs.CatalogPath, validCatalog + strings.Repeat(" ", mailjobs.MaxRequest), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"generation":2`, `"generation":"2"`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"generation":2`, `"generation":2.0`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"generation":2`, `"generation":2e0`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"generation":2`, `"generation":0`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"generation":2`, `"generation":2147483648`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"generation":2,`, `"socket":"/run/private.sock",`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, "  fixture 🔑  ", "short", 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"mailbox":"desk"`, `"mailbox":"staff@shared.test"`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"subject":`, `"address":"private@example.test","subject":`, 1), 400},
		{mailjobs.RotatePath, strings.Replace(validRotate, `"password":`, `"password":"duplicate","password":`, 1), 400},
		{mailjobs.CatalogPath, validCatalog, 200},
		{mailjobs.RotatePath, validRotate, 200},
	} {
		got := gatewayRequest(h, t.Context(), test.path, test.body)
		if strings.Contains(got.Body.String(), "fixture") {
			t.Fatal("gateway response disclosed password")
		}
		if got.Code != test.status {
			t.Errorf("request to %s has status %d, want %d", test.path, got.Code, test.status)
		}
	}
	if calls != 2 {
		t.Fatalf("adapter called %d times, want 2", calls)
	}
}

func TestMailGatewayDoesNotInterruptAdmittedRotationOnDisconnect(t *testing.T) {
	start, release := make(chan struct{}), make(chan struct{})
	request, disconnect := context.WithCancel(t.Context())
	defer disconnect()
	done := make(chan *httptest.ResponseRecorder, 1)
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stubAdapter{
		rotate: func(ctx context.Context, s mailjobs.Submission) (mailjobs.Result, error) {
			close(start)
			<-release
			if ctx.Err() != nil {
				t.Error("disconnect interrupted the rotation")
			}
			return mailjobs.Result{Mailbox: s.Mailbox, Generation: s.Generation, RequestID: s.RequestID, State: "applied"}, nil
		},
	}}
	go func() { done <- gatewayRequest(h, request, mailjobs.RotatePath, validRotate) }()
	<-start
	disconnect()
	busy := gatewayRequest(h, t.Context(), mailjobs.CatalogPath, validCatalog)
	close(release)
	if busy.Code != http.StatusTooManyRequests {
		t.Errorf("concurrent request status %d", busy.Code)
	}
	out := <-done
	if out.Code != http.StatusOK || !strings.Contains(out.Body.String(), `"state":"applied"`) {
		t.Fatal("verification result was lost after disconnect")
	}
}

func TestMailGatewayUsesKernelPeerUID(t *testing.T) {
	for _, uid := range []uint32{uint32(os.Geteuid()), uint32(os.Geteuid()) + 1} {
		addr := &net.UnixAddr{Name: filepath.Join(t.TempDir(), "tenant.sock"), Net: "unix"}
		listener, err := net.ListenUnix("unix", addr)
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan error, 1)
		var calls atomic.Int32
		go func() {
			done <- serve(ctx, listener, uid, stubAdapter{catalog: func(_ context.Context, _ string) (mailjobs.Catalog, error) {
				calls.Add(1)
				return mailjobs.Catalog{Mailboxes: []mailjobs.Mailbox{}}, nil
			}})
		}()
		c := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", addr.Name)
			},
		}}
		res, err := c.Post("http://gateway"+mailjobs.CatalogPath, "application/json", strings.NewReader(validCatalog))
		if uid == uint32(os.Geteuid()) {
			if err != nil || res.StatusCode != http.StatusOK || calls.Load() != 1 {
				t.Errorf("expected UID did not reach the adapter: %v", err)
			}
		} else if err == nil || calls.Load() != 0 {
			t.Error("unexpected peer UID reached the gateway handler")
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

func TestRotationAdapterKeepsCredentialsOnStdin(t *testing.T) {
	t.Setenv("MAIL_TEST_INHERITED", "private")
	a := commandAdapter{installation: strings.Repeat("a", 64)}
	path := filepath.Join(t.TempDir(), adapterName)
	var input mailjobs.Submission
	if err := json.Unmarshal([]byte(validRotate), &input); err != nil {
		t.Fatal(err)
	}
	result := mailjobs.Result{Mailbox: input.Mailbox, Generation: input.Generation, RequestID: input.RequestID, State: "applied"}
	wire, _ := json.Marshal(result)
	for _, tc := range []struct {
		name, script string
		want         error
	}{
		{"only fixed action in argv", `[[ $# == 1 && $1 == rotate && -z $MAIL_TEST_INHERITED ]] || exit 2
[[ $PWD == / && ${#LEMPER_PANEL_MAIL_INSTALLATION} == 64 ]] || exit 2
payload=$(cat)
[[ $payload == *'"password":"  fixture 🔑  "'* ]] || exit 2
printf '%s' "$payload" >&2
printf '%s' '` + string(wire) + `'`, nil},
		{"denied", "cat >&2; exit 3", mailjobs.ErrDenied},
		{"conflict", "cat >&2; exit 4", mailjobs.ErrConflict},
		{"busy", "cat >&2; exit 5", mailjobs.ErrBusy},
		{"unavailable", "cat >&2; exit 1", mailjobs.ErrUnavailable},
		{"reflected input", "cat", mailjobs.ErrUnavailable},
		{"unknown field", `printf '%s' '` + strings.Replace(string(wire), `"state":`, `"verifier":"private","state":`, 1) + `'`, mailjobs.ErrUnavailable},
		{"excess output", fmt.Sprintf("head -c %d /dev/zero", mailjobs.MaxResponse+1), mailjobs.ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.WriteFile(path, []byte("#!/bin/bash\n"+tc.script+"\n"), 0700); err != nil {
				t.Fatal(err)
			}
			var got mailjobs.Result
			err := a.runCommand(t.Context(), 3*time.Second, path, "rotate", input, &got)
			if err != tc.want || (err == nil && got != result) {
				t.Fatalf("unexpected adapter result or error for %s", tc.name)
			}
		})
	}
}

func TestGatewayRejectsWrongInstallationSocketAndState(t *testing.T) {
	for _, installation := range []string{"", "invalid-installation"} {
		a := commandAdapter{installation: installation}
		if _, err := a.Catalog(t.Context(), "tenant-one"); err != mailjobs.ErrDenied {
			t.Fatal("adapter accepted a missing or mismatched installation")
		}
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "wrong.sock")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	if err := Serve(listener); err == nil {
		t.Fatal("gateway served an untrusted listener")
	}
	for _, mode := range []os.FileMode{0755, 0770, 0777} {
		if err := os.Chmod(dir, mode); err != nil {
			t.Fatal(err)
		}
		if safeStateDir(dir) {
			t.Fatal("state directory accepted an unsafe mode")
		}
	}
}
