package tlsgateway

import (
	"context"
	"encoding/json/v2"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	transport "github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

func unixListener(t *testing.T) *net.UnixListener {
	t.Helper()
	dir, err := os.MkdirTemp("", "tls-gateway-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: filepath.Join(dir, "test.sock"), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	return listener
}

func TestUnixProtocolChecksKernelPeer(t *testing.T) {
	a := fixture()
	g := newGateway(privateJournal(t, t.TempDir()), a)
	for _, uid := range []uint32{uint32(os.Geteuid()), uint32(os.Geteuid()) + 1} {
		listener := unixListener(t)
		ctx, cancel := context.WithCancel(t.Context())
		ended := make(chan error, 1)
		go func() { ended <- g.serve(ctx, endpoint{listener, uid, false}) }()
		c := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", listener.Addr().String())
			},
		}}
		res, err := c.Post("http://gateway/v1/list", "application/json", strings.NewReader(`{"actor":"alice"}`))
		if uid == uint32(os.Geteuid()) {
			if err != nil || res.StatusCode != http.StatusOK {
				t.Errorf("expected kernel peer rejected: %v, %v", res, err)
			}
			if res != nil {
				body, err := io.ReadAll(res.Body)
				if err != nil || !strings.Contains(string(body), a.target.Fingerprint) {
					t.Errorf("target response missing: %s, %v", body, err)
				}
			}
		} else if err == nil {
			t.Errorf("different UID received HTTP status %d", res.StatusCode)
		}
		if res != nil {
			res.Body.Close()
		}
		cancel()
		select {
		case err := <-ended:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(4 * time.Second):
			t.Fatal("service did not stop on cancellation")
		}
	}
}

func TestProtocolRejectsUnexpectedInput(t *testing.T) {
	for _, test := range []struct {
		endpoint, input string
		code            int
	}{
		{"/v1/list", `{"actor":"alice","actor":"bob"}`, http.StatusBadRequest},
		{"/v1/list", `{"Actor":"alice"}`, http.StatusBadRequest},
		{"/v1/list", `{"actor":"alice","site":"site-one"}`, http.StatusBadRequest},
		{"/v1/list", `{"actor":"alice"}{}`, http.StatusBadRequest},
		{"/v1/list", `{"actor":"` + strings.Repeat("a", 1024) + `"}`, http.StatusBadRequest},
		{"/v1/list", `{"actor":"../../bob"}`, http.StatusForbidden},
		{"/v1/list?actor=bob", `{"actor":"alice"}`, http.StatusBadRequest},
		{"/v1/%6cist", `{"actor":"alice"}`, http.StatusNotFound},
		{"/v1/submit", `{"actor":"alice","site":"site-one","generation":2147483648}`, http.StatusBadRequest},
		{"/v1/submit", `{"actor":"alice","site":"site-one","generation":-1}`, http.StatusForbidden},
		{"/v1/status", `{"actor":"alice","id":"wrong"}`, http.StatusForbidden},
	} {
		got := requestCode(newGateway(nil, nil), test.endpoint, test.input)
		if got != test.code {
			t.Errorf("malformed request to %s returned %d, want %d", test.endpoint, got, test.code)
		}
	}
}

func TestSocketRoleFollowsQueuedJobAcrossRestart(t *testing.T) {
	a := fixture()
	dir := t.TempDir()
	j := privateJournal(t, dir)
	g := newGateway(j, a)
	in := submission(a.target, 12)
	data, err := json.Marshal(in)
	if err != nil {
		t.Fatal(err)
	}
	result := roleRequest(g, "/v1/submit", string(data), true)
	var job tlsjobs.Job
	if result.Code != http.StatusOK || json.Unmarshal(result.Body.Bytes(), &job) != nil || job.ID == "" {
		t.Fatalf("tenant submission: %d %s", result.Code, result.Body.String())
	}
	status := fmt.Sprintf(`{"actor":"alice","id":"%s"}`, job.ID)
	if roleRequest(g, "/v1/status", status, false).Code != http.StatusForbidden ||
		roleRequest(g, "/v1/submit", string(data), false).Code != http.StatusTooManyRequests {
		t.Fatal("admin socket crossed the tenant job boundary")
	}
	for _, tenant := range []bool{false, true} {
		if roleRequest(g, "/v1/list", `{"actor":"tenant:alice"}`, tenant).Code != http.StatusForbidden {
			t.Fatal("wire request selected an internal actor namespace")
		}
	}
	j.close()
	j = privateJournal(t, dir)
	g = newGateway(j, a)
	a.renewFn = func(ctx context.Context, queued tlsjobs.Submission) (tlsjobs.Target, error) {
		if queued.Actor != "tenant:alice" {
			return tlsjobs.Target{}, tlsjobs.ErrDenied
		}
		return a.inspect(ctx, queued.Actor, queued.Site, queued.Generation)
	}
	stop := startWork(t, g)
	waitForState(t, j, job.ID, "not_due")
	stop()
	if roleRequest(g, "/v1/status", status, true).Code != http.StatusOK ||
		roleRequest(g, "/v1/status", status, false).Code != http.StatusForbidden ||
		a.calls.Load() != 1 {
		t.Fatal("recovered tenant job lost its actor or executed twice")
	}
}

func requestCode(g *gateway, endpoint, input string) int {
	return roleRequest(g, endpoint, input, false).Code
}

func roleRequest(g *gateway, endpoint, input string, tenant bool) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodPost, endpoint, strings.NewReader(input))
	r.Host = "gateway"
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	g.handle(w, r, tenant)
	return w
}

func TestAdapterTransportClassifiesFailuresAndTimeout(t *testing.T) {
	for _, test := range []struct {
		script   string
		expected error
	}{
		{`exit 3`, tlsjobs.ErrDenied},
		{`exit 4`, tlsjobs.ErrConflict},
		{`exit 5`, tlsjobs.ErrBusy},
		{`exit 2`, tlsjobs.ErrUnavailable},
		{`printf '{"extra":true}'`, tlsjobs.ErrUnavailable},
		{`head -c 2097153 /dev/zero`, tlsjobs.ErrUnavailable},
		{`sleep 30 & wait`, tlsjobs.ErrUnavailable},
	} {
		var output tlsjobs.Target
		timeout := 2 * time.Second
		if strings.HasPrefix(test.script, "sleep") {
			timeout = 50 * time.Millisecond
		}
		if err := runCommand(t.Context(), timeout, "/bin/bash", &output, "-c", test.script); err != test.expected {
			t.Errorf("%s returned %v, want %v", test.script, err, test.expected)
		}
	}
}

func TestInstallationMarkerMustBeRootOwnedRegularFile(t *testing.T) {
	if os.Geteuid() != 0 || os.Getegid() != 0 {
		t.Skip("installation marker test requires root in disposable Linux")
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "installation")
	id := strings.Repeat("a", 64)
	if err := os.WriteFile(path, []byte(id+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(path, 0o644); err != nil {
		t.Fatal(err)
	}
	if got := transport.ReadInstallation(path); got != id {
		t.Fatalf("valid marker rejected: %q", got)
	}
	link := filepath.Join(dir, "alias")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	if transport.ReadInstallation(link) != "" {
		t.Fatal("symbolic link accepted as installation marker")
	}
	if err := os.Chmod(path, 0o664); err != nil {
		t.Fatal(err)
	}
	if transport.ReadInstallation(path) != "" {
		t.Fatal("group-writable marker accepted")
	}
}
