package mailjobs

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json/v2"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

func TestRotationRejectsUnverifiedResponses(t *testing.T) {
	input := submission()
	result := Result{Mailbox: input.Mailbox, Generation: input.Generation, RequestID: input.RequestID, State: "applied"}
	wire, err := json.Marshal(result)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		body   string
		status int
		want   error
	}{
		{string(wire), 200, nil},
		{strings.Replace(string(wire), input.Mailbox, "other", 1), 200, ErrUnavailable},
		{strings.Replace(string(wire), `"generation":1`, `"generation":2`, 1), 200, ErrUnavailable},
		{strings.Replace(string(wire), input.RequestID, strings.Repeat("0", 32), 1), 200, ErrUnavailable},
		{strings.Replace(string(wire), "applied", "queued", 1), 200, ErrUnavailable},
		{strings.Replace(string(wire), `"state":`, `"password":"private","state":`, 1), 200, ErrUnavailable},
		{string(wire) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{input.Password, 403, ErrDenied}, {input.Password, 409, ErrConflict},
		{input.Password, 429, ErrBusy}, {input.Password, 500, ErrUnavailable},
	} {
		httpClient := &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			body, err := io.ReadAll(r.Body)
			expected, _ := json.Marshal(input)
			if err != nil || !bytes.Equal(body, expected) || r.Method != "POST" || r.URL.String() != "http://gateway/v1/rotate" ||
				r.Header.Get("Content-Type") != "application/json" {
				t.Error("unexpected rotation request")
			}
			rec := httptest.NewRecorder()
			rec.Header().Set("Content-Type", "application/json")
			rec.WriteHeader(tc.status)
			io.WriteString(rec, tc.body)
			return rec.Result(), nil
		})}
		got, err := (&client{httpClient}).Rotate(t.Context(), input)
		if err != tc.want || (err == nil && got != result) || (err != nil && got != (Result{})) {
			t.Fatal("client returned unverified result or diagnostics")
		}
	}
}

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// A non-root listener must receive zero request bytes, even if it has the
// expected socket address. Drop privileges only in a separate test process.
func TestRotationRejectsNonRootPeerBeforeSendingPassword(t *testing.T) {
	const env = "LEMPER_TEST_MAIL_PEER_SOCKET"
	if socket := os.Getenv(env); socket != "" {
		if os.Geteuid() == 0 {
			if err := syscall.Setgid(65534); err != nil {
				t.Fatal(err)
			}
			if err := syscall.Setuid(65534); err != nil {
				t.Fatal(err)
			}
		}
		listener, err := net.Listen("unix", socket)
		if err != nil {
			t.Fatal(err)
		}
		defer listener.Close()
		fmt.Println("ready")
		conn, err := listener.Accept()
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		var first [1]byte
		if n, err := conn.Read(first[:]); n != 0 || err != io.EOF {
			t.Fatal("untrusted Unix peer received request data")
		}
		return
	}
	var id [16]byte
	rand.Read(id[:])
	socket := "@lemper-mail-test-" + hex.EncodeToString(id[:])
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestRotationRejectsNonRootPeerBeforeSendingPassword$")
	cmd.Env = append(os.Environ(), env+"="+socket)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer cmd.Process.Kill()
	scanner := bufio.NewScanner(stdout)
	if !scanner.Scan() || scanner.Text() != "ready" {
		t.Fatal("could not start unprivileged Unix peer")
	}
	c := client{gateway.RootClient(socket, 3*time.Second, ErrUnavailable)}
	if _, err := c.Rotate(t.Context(), submission()); err != ErrUnavailable {
		t.Fatal("client did not reject untrusted Unix peer")
	}
	if err := cmd.Wait(); err != nil {
		t.Fatal("untrusted peer received data")
	}
}
