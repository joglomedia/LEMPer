package gateway

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"
)

func TestInterimPhasesAndFinalReceipt(t *testing.T) {
	script := filepath.Join(t.TempDir(), "adapter")
	if err := os.WriteFile(script, []byte(`#!/bin/bash
[[ "$LEMPER_PANEL_PROGRESS" == 1 ]] || exit 3
exec 3>&2
{
  printf 'lemper-phase=checking\nprivate diagnostic\nlemper-phase=not-approved\n' >&3
  result=$(printf 'lemper-phase=applying\n' >&3; printf '{"ok":true}')
  printf '%s\n' "$result"
} 2>/dev/null
`), 0700); err != nil {
		t.Fatal(err)
	}
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Lemper-Progress") != "1" {
			w.WriteHeader(400)
			return
		}
		var result struct {
			OK bool `json:"ok"`
		}
		if RunAdapter(ServiceProgress(context.Background(), w), time.Second, script, "start", "TEST=1", struct{}{}, &result, 128, 128) != 0 || !result.OK {
			w.WriteHeader(500)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"ok":true}`))
	}))
	defer s.Close()
	client := s.Client()
	client.Transport = &http.Transport{}
	tr := client.Transport.(*http.Transport)
	tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, s.Listener.Addr().String())
	}
	phases := make(chan string, 8)
	var output map[string]bool
	if status := PostJSON(TraceProgress(t.Context(), phases), client, "/test", struct{}{}, &output, 128, 128); status != 200 || !output["ok"] {
		t.Fatal(status)
	}
	var got []string
	for len(phases) > 0 {
		got = append(got, <-phases)
	}
	if !reflect.DeepEqual(got, []string{"checking", "applying"}) {
		t.Fatal(got)
	}
}
