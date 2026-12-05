package tlsjobs

import (
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestClientUsesUnixProtocol(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("client accepts only a root Unix peer")
	}
	path := filepath.Join(t.TempDir(), "test.sock")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	id := strings.Repeat("a", 32)
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.Host != "gateway" || r.Header.Get("Content-Type") != "application/json" {
			t.Error("unexpected gateway request")
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		switch r.URL.Path {
		case "/v1/list":
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `[]`)
		case "/v1/submit":
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprintf(w, `{"id":%q,"site":"site-one","generation":3,"domain":"example.test","state":"queued"}`, id)
		case "/v1/status":
			w.WriteHeader(http.StatusTooManyRequests)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})}
	go srv.Serve(listener)
	t.Cleanup(func() { srv.Close() })
	c := newClient(path)
	if got, err := c.List(t.Context(), "alice"); err != nil || got == nil || len(got) != 0 {
		t.Fatalf("list got %v, %v", got, err)
	}
	job, err := c.Submit(t.Context(), Submission{Site: "site-one", Generation: 3})
	if err != nil || job.ID != id || job.State != "queued" {
		t.Fatalf("submit got %+v, %v", job, err)
	}
	if _, err := c.Status(t.Context(), "alice", id); err != ErrBusy {
		t.Fatalf("busy status returned %v", err)
	}
	if _, err := newClient(path+"-absent").List(t.Context(), "alice"); err != ErrUnavailable {
		t.Fatalf("unavailable socket returned %v", err)
	}
}
