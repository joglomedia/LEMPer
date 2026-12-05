package servicegateway

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

const reviewBody = `{"subject":"provider"}`

var reloadBody = `{"subject":"provider","generation":2,"revision":"` + strings.Repeat("a", 64) + `","request_id":"` + strings.Repeat("b", 64) + `"}`

type stub struct {
	review func(context.Context, string) (servicejobs.Review, error)
	reload func(context.Context, servicejobs.Submission) (servicejobs.Result, error)
}

func (a stub) Review(ctx context.Context, subject string) (servicejobs.Review, error) {
	return a.review(ctx, subject)
}

func (a stub) Reload(ctx context.Context, s servicejobs.Submission) (servicejobs.Result, error) {
	return a.reload(ctx, s)
}

func request(ctx context.Context, path, body string) *http.Request {
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, path, strings.NewReader(body))
	r.Host = "gateway"
	r.Header.Set("Content-Type", "application/json")
	return r
}

func response(h http.Handler, r *http.Request) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func TestServiceGatewayRejectsMalformedRequestsBeforeDispatch(t *testing.T) {
	// An invocation of either backend method fails this test.
	h := &handler{backend: stub{}, lifetime: t.Context(), active: make(chan struct{}, 1)}
	for _, tc := range []struct {
		path, body string
		status     int
	}{
		{servicejobs.ReviewPath + "?", reviewBody, 400}, {"/v1/nginx/%72eview", reviewBody, 404},
		{"/v1/nginx/restart", reviewBody, 404}, {"/v1/php/reload", reloadBody, 404},
		{servicejobs.ReviewPath, `{"subject":"provider","path":"/etc/example"}`, 400},
		{servicejobs.ReviewPath, `{"subject":"provider","subject":"other"}`, 400},
		{servicejobs.ReviewPath, `{"Subject":"provider"}`, 400},
		{servicejobs.ReviewPath, `{"subject":null}`, 400},
		{servicejobs.ReviewPath, reviewBody + "{}", 400},
		{servicejobs.ReviewPath, reviewBody + strings.Repeat(" ", servicejobs.MaxRequest), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, `"generation":2`, `"generation":2147483648`, 1), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, `"generation":2`, `"generation":2e0`, 1), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, `"revision"`, `"extra"`, 1), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, strings.Repeat("b", 64), "short", 1), 400},
	} {
		if got := response(h, request(t.Context(), tc.path, tc.body)); got.Code != tc.status || got.Body.Len() != 0 {
			t.Errorf("unexpected response to %s: status %d", tc.path, got.Code)
		}
	}
	for _, mutate := range []func(*http.Request){
		func(r *http.Request) { r.Host = "admin" },
		func(r *http.Request) { r.TransferEncoding = []string{"chunked"} },
		func(r *http.Request) { r.ContentLength-- },
		func(r *http.Request) { r.Header.Set("Content-Encoding", "gzip") },
		func(r *http.Request) { r.Header.Add("Content-Type", "application/json") },
	} {
		r := request(t.Context(), servicejobs.ReloadPath, reloadBody)
		mutate(r)
		if got := response(h, r); got.Code != 400 {
			t.Errorf("malformed request returned %d", got.Code)
		}
	}
	r := request(t.Context(), servicejobs.ReloadPath, reloadBody)
	r.Method = http.MethodGet
	if got := response(h, r); got.Code != 405 || got.Header().Get("Allow") != "POST" {
		t.Fatal("accepted non-POST reload")
	}
}

func TestServiceGatewayRedactsUnexpectedRepliesAndErrors(t *testing.T) {
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1)}
	for _, tc := range []struct {
		id, health string
		err        error
		status     int
	}{
		{strings.Repeat("b", 64), "active", nil, 200},
		{strings.Repeat("a", 64), "active", nil, 503}, {strings.Repeat("b", 64), "private", nil, 503},
		{"", "", servicejobs.ErrDenied, 403}, {"", "", servicejobs.ErrConflict, 409},
		{"", "", servicejobs.ErrBusy, 429}, {"", "", errors.New("private adapter diagnostics"), 503},
	} {
		h.backend = stub{reload: func(_ context.Context, q servicejobs.Submission) (servicejobs.Result, error) {
			if q.Subject != "provider" || q.Generation != 2 || q.Revision != strings.Repeat("a", 64) {
				t.Error("incorrect reload submission")
			}
			return servicejobs.Result{Service: "nginx", State: "reloaded", Health: tc.health, RequestID: tc.id}, tc.err
		}}
		got := response(h, request(t.Context(), servicejobs.ReloadPath, reloadBody))
		if got.Code != tc.status || (got.Code != 200 && got.Body.Len() != 0) || got.Header().Get("Cache-Control") != "no-store" {
			t.Errorf("unexpected reload response, status %d", got.Code)
		}
	}
	h.backend = stub{review: func(context.Context, string) (servicejobs.Review, error) {
		return servicejobs.Review{Service: "nginx", Generation: 2, Validation: "invalid", Health: "active", Sites: []string{"/private/config"}}, nil
	}}
	if got := response(h, request(t.Context(), servicejobs.ReviewPath, reviewBody)); got.Code != 503 || got.Body.Len() != 0 {
		t.Fatal("gateway exposed invalid review")
	}
}

func TestReloadSurvivesDisconnectAndStopsWithGateway(t *testing.T) {
	lifetime, shutdown := context.WithCancel(t.Context())
	defer shutdown()
	ctx, disconnect := context.WithCancel(t.Context())
	defer disconnect()
	started := make(chan context.Context, 1)
	h := &handler{lifetime: lifetime, active: make(chan struct{}, 1), backend: stub{
		reload: func(ctx context.Context, _ servicejobs.Submission) (servicejobs.Result, error) {
			started <- ctx
			<-ctx.Done()
			return servicejobs.Result{}, ctx.Err()
		},
	}}
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() { done <- response(h, request(ctx, servicejobs.ReloadPath, reloadBody)) }()
	operation := <-started
	disconnect()
	if operation.Err() != nil {
		t.Error("disconnect interrupted admitted reload")
	}
	if w := response(h, request(t.Context(), servicejobs.ReloadPath, reloadBody)); w.Code != 429 {
		t.Errorf("concurrent reload returned %d", w.Code)
	}
	shutdown()
	if w := <-done; w.Code != 503 {
		t.Errorf("shutdown returned %d", w.Code)
	}
}

func TestReviewFollowsRequestCancellation(t *testing.T) {
	ctx, disconnect := context.WithCancel(t.Context())
	defer disconnect()
	called := false
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stub{
		review: func(ctx context.Context, _ string) (servicejobs.Review, error) {
			called = true
			disconnect()
			if !errors.Is(ctx.Err(), context.Canceled) {
				t.Error("review survived request cancellation")
			}
			return servicejobs.Review{}, ctx.Err()
		},
	}}
	if w := response(h, request(ctx, servicejobs.ReviewPath, reviewBody)); !called || w.Code != 503 {
		t.Fatal("unexpected review cancellation result")
	}
	// Reusing the disconnected request context must not admit a reload.
	response(h, request(ctx, servicejobs.ReloadPath, reloadBody))
}

func TestGatewayAuthenticatesUnixPeer(t *testing.T) {
	for _, uid := range []uint32{uint32(os.Geteuid()), uint32(os.Geteuid()) + 1} {
		path := filepath.Join(t.TempDir(), "admin.sock")
		listener, err := net.Listen("unix", path)
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		var calls atomic.Int32
		done := make(chan error, 1)
		go func() {
			done <- serve(ctx, listener, uid, stub{review: func(_ context.Context, subject string) (servicejobs.Review, error) {
				calls.Add(1)
				if subject != "provider" {
					t.Error("incorrect review subject")
				}
				return servicejobs.Review{Service: "nginx", Generation: 2, Validation: "invalid", Health: "active", Sites: []string{}}, nil
			}})
		}()
		client := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", path)
		}}}
		res, err := client.Post("http://gateway"+servicejobs.ReviewPath, "application/json", strings.NewReader(reviewBody))
		if uid == uint32(os.Geteuid()) {
			if err != nil || res.StatusCode != http.StatusOK || calls.Load() != 1 {
				t.Error("expected peer UID did not reach backend")
			}
		} else if err == nil || calls.Load() != 0 {
			t.Error("unexpected Unix peer reached backend")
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
