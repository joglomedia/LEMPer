package server

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
)

const (
	testBoundary = "lemper-panel-boundary"
	uploadEnd    = "\r\n--" + testBoundary + "--\r\n"
)

func uploadStart(csrf, filename string) string {
	return fmt.Sprintf("--%s\r\nContent-Disposition: form-data; name=\"csrf\"\r\n\r\n%s\r\n--%s\r\n"+
		"Content-Disposition: form-data; name=\"file\"; filename=\"%s\"\r\nContent-Type: application/octet-stream\r\n\r\n", testBoundary, csrf, testBoundary, filename)
}

func uploadRequest(body io.Reader) *http.Request {
	r := httptest.NewRequest(http.MethodPost, panelOrigin+pilotURL("upload", "docs"), body)
	r.Header.Set("Origin", panelOrigin)
	r.Header.Set("Content-Type", "multipart/form-data; boundary="+testBoundary)
	return r
}

func TestStreamingUploadForm(t *testing.T) {
	backend, _ := writableBackend()
	h, session := signedInHosting(t, backend, func(string) bool { return true })
	csrf := responseCookie(t, getAccess(h, pilotURL("files", ""), session), Tenant, "csrf")
	const payload = "\x00file bytes\r\n--lemper-panel-boundaryX\n"
	start := uploadStart(csrf.Value, "résumé & notes.txt")
	var committed bool
	backend.mutate = func(_ context.Context, change fileops.Change, body io.Reader) error {
		if change != (fileops.Change{Operation: "upload", Path: "docs/résumé & notes.txt"}) {
			t.Fatalf("unexpected upload: %+v", change)
		}
		data, err := io.ReadAll(body)
		if err == nil {
			if string(data) != payload {
				t.Fatalf("unexpected committed bytes %q", data)
			}
			committed = true
		}
		// Simulate transport hiding the request-body error.
		if err != nil {
			return ErrHostingUnavailable
		}
		return nil
	}
	for _, tail := range []string{uploadEnd, strings.TrimSuffix(uploadEnd, "\r\n")} {
		committed = false
		req := uploadRequest(strings.NewReader(start + payload + tail))
		requireRedirect(t, sendAccess(h, req, session, csrf), pilotURL("files", "docs")+"#upload-complete")
		if !committed {
			t.Fatal("valid body did not deliver EOF")
		}
	}
	for _, tail := range []string{"", "\r\n--" + testBoundary, uploadEnd + "epilogue", uploadEnd + "\r\n" + uploadEnd,
		"\r\n--" + testBoundary + "\r\nContent-Disposition: form-data; name=\"revision\"\r\n\r\n" + testRevision + uploadEnd} {
		committed = false
		req := uploadRequest(strings.NewReader(start + payload + tail))
		requireResponse(t, sendAccess(h, req, session, csrf), http.StatusBadRequest)
		if committed {
			t.Fatal("malformed framing delivered EOF")
		}
	}
	for _, start := range []string{
		uploadStart(csrf.Value, "../wrong"), uploadStart(csrf.Value, "dir/wrong"),
		strings.Replace(start, "name=\"csrf\"", "name=\"file\"", 1),
		strings.Replace(start, "Content-Type: application/octet-stream", "Content-Transfer-Encoding: base64", 1),
		"preamble\r\n" + start,
	} {
		backend.mutate = nil
		requireResponse(t, sendAccess(h, uploadRequest(strings.NewReader(start+payload+uploadEnd)), session, csrf), http.StatusBadRequest)
	}
	requireResponse(t, sendAccess(h, uploadRequest(strings.NewReader(uploadStart("wrong", "file.txt")+payload+uploadEnd)), session, csrf), http.StatusForbidden)
	backend.mutate = func(context.Context, fileops.Change, io.Reader) error { return nil }
	requireResponse(t, sendAccess(h, uploadRequest(strings.NewReader(start+payload+uploadEnd)), session, csrf), http.StatusServiceUnavailable)
	backend.mutate = func(context.Context, fileops.Change, io.Reader) error { return fileops.ErrQuota }
	requireResponse(t, sendAccess(h, uploadRequest(strings.NewReader(start+payload+uploadEnd)), session, csrf), http.StatusInsufficientStorage)
}

func TestStreamingUploadDrainsAfterWorkerRejection(t *testing.T) {
	worker := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, err := io.CopyN(io.Discard, r.Body, 32<<10); err != nil {
			t.Error(err)
			return
		}
		w.WriteHeader(http.StatusInsufficientStorage)
	}))
	defer worker.Close()
	transport := &http.Transport{DisableKeepAlives: true}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 5 * time.Second}
	backend, _ := writableBackend()
	finished := make(chan error, 1)
	backend.mutate = func(ctx context.Context, _ fileops.Change, body io.Reader) (err error) {
		defer func() { finished <- err }()
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, worker.URL, body)
		if err != nil {
			return err
		}
		res, err := client.Do(req)
		if err != nil {
			return err
		}
		res.Body.Close()
		if res.StatusCode != http.StatusInsufficientStorage {
			return fmt.Errorf("worker status = %d", res.StatusCode)
		}
		return fileops.ErrQuota
	}
	h, session := signedInHosting(t, backend, func(string) bool { return true })
	csrf := responseCookie(t, getAccess(h, pilotURL("files", ""), session), Tenant, "csrf")
	socket := filepath.Join(t.TempDir(), "tenant.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	web := &http.Server{Handler: h, ReadTimeout: 5 * time.Second, WriteTimeout: 5 * time.Second}
	go web.Serve(listener)
	defer web.Close()

	conn, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	const prefixBytes = 128 << 10
	const payloadBytes = 1 << 20
	start := uploadStart(csrf.Value, "over-quota.txt")
	if _, err := fmt.Fprintf(conn, "POST %s HTTP/1.1\r\nHost: panel.test\r\nOrigin: %s\r\nCookie: %s; %s\r\n"+
		"Content-Type: multipart/form-data; boundary=%s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		pilotURL("upload", "docs"), panelOrigin, session, csrf, testBoundary, len(start)+payloadBytes+len(uploadEnd), start); err != nil {
		t.Fatal(err)
	}
	if _, err := io.CopyN(conn, zeroUploadBytes{}, prefixBytes); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-finished:
		if err != fileops.ErrQuota {
			t.Fatalf("early worker response = %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("worker waited for the full upload before rejecting it")
	}
	// An unbuffered HTTP/1.1 proxy can still be writing the request to the
	// tenant socket when the worker has already returned 507.
	if _, err := io.CopyN(conn, zeroUploadBytes{}, payloadBytes-prefixBytes); err != nil {
		t.Fatalf("writing remaining upload bytes: %v", err)
	}
	if _, err := io.WriteString(conn, uploadEnd); err != nil {
		t.Fatalf("writing final multipart boundary: %v", err)
	}
	res, err := http.ReadResponse(bufio.NewReader(conn), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	if err != nil || res.StatusCode != http.StatusInsufficientStorage || !strings.Contains(string(data), "disk space") {
		t.Fatalf("tenant response status = %d, body error = %v", res.StatusCode, err)
	}
}

type zeroUploadBytes struct{}

func (zeroUploadBytes) Read(p []byte) (int, error) {
	clear(p)
	return len(p), nil
}

func TestStreamingUploadLimits(t *testing.T) {
	backend, _ := writableBackend()
	h, session := signedInHosting(t, backend, func(string) bool { return true })
	csrf := responseCookie(t, getAccess(h, pilotURL("files", ""), session), Tenant, "csrf")
	start := uploadStart(csrf.Value, "file.txt")
	var streamed int64
	var committed bool
	backend.mutate = func(_ context.Context, _ fileops.Change, body io.Reader) error {
		var err error
		streamed, err = io.Copy(io.Discard, body)
		committed = err == nil
		return err
	}
	for extra, status := range []int{http.StatusSeeOther, http.StatusRequestEntityTooLarge} {
		stream := io.MultiReader(strings.NewReader(start), io.LimitReader(zeroUploadBytes{}, int64(fileops.MaxUploadBytes+extra)), strings.NewReader(uploadEnd))
		requireResponse(t, sendAccess(h, uploadRequest(stream), session, csrf), status)
		if streamed != fileops.MaxUploadBytes || committed != (extra == 0) {
			t.Fatalf("upload length %d did not gate commit at the byte limit", streamed)
		}
	}
	backend.mutate = nil
	req := uploadRequest(strings.NewReader(start))
	req.ContentLength = maxUploadForm + 1
	requireResponse(t, sendAccess(h, req, session, csrf), http.StatusRequestEntityTooLarge)
	largeHeader := strings.Replace(start, "application/octet-stream", "application/"+strings.Repeat("x", maxFormBytes), 1)
	requireResponse(t, sendAccess(h, uploadRequest(strings.NewReader(largeHeader+uploadEnd)), session, csrf), http.StatusRequestEntityTooLarge)
}

func TestStreamingUploadRechecksAccessAndCancellation(t *testing.T) {
	for _, reason := range []string{"grant", "generation", "enrollment", "session", "context"} {
		t.Run(reason, func(t *testing.T) {
			backend, site := writableBackend()
			enrolled := true
			h, session := signedInHosting(t, backend, func(string) bool { return enrolled })
			csrf := responseCookie(t, getAccess(h, pilotURL("files", ""), session), Tenant, "csrf")
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			backend.mutate = func(_ context.Context, _ fileops.Change, body io.Reader) error {
				if _, err := io.CopyN(io.Discard, body, 1); err != nil {
					t.Fatalf("body was rejected before revocation: %v", err)
				}
				switch reason {
				case "grant":
					site.Write = false
				case "generation":
					site.Generation++
				case "enrollment":
					enrolled = false
				case "session":
					if err := h.(*accessHandler).store.Logout(session.Value); err != nil {
						t.Fatal(err)
					}
				case "context":
					cancel()
				}
				if _, err := io.Copy(io.Discard, body); err == nil {
					t.Fatal("upload received a clean EOF after access changed")
				}
				return ErrHostingUnavailable
			}
			status := http.StatusForbidden
			if reason == "context" {
				status = http.StatusBadRequest
			}
			req := uploadRequest(strings.NewReader(uploadStart(csrf.Value, "file.txt") + "payload" + uploadEnd)).WithContext(ctx)
			requireResponse(t, sendAccess(h, req, session, csrf), status)
		})
	}
}
