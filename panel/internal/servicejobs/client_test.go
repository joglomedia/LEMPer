package servicejobs

import (
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestClientOnlyReturnsValidatedReplies(t *testing.T) {
	req := Submission{Subject: "provider", Generation: 8, Revision: strings.Repeat("a", 64), RequestID: strings.Repeat("b", 64)}
	const review = `{"service":"nginx","generation":8,"revision":"","validation":"unchecked","health":"failed","sites":[]}`
	result := `{"service":"nginx","request_id":"` + req.RequestID + `","state":"unconfirmed","health":"failed"}`
	for _, tc := range []struct {
		path, body string
		status     int
		want       error
	}{
		{ReviewPath, review, 200, nil},
		{ReviewPath, strings.Replace(review, `"sites":[]`, `"sites":["/private/path"]`, 1), 200, ErrUnavailable},
		{ReviewPath, review + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{ReloadPath, result, 200, nil},
		{ReloadPath, strings.Replace(result, req.RequestID, req.Revision, 1), 200, ErrUnavailable},
		{ReloadPath, strings.Replace(result, `"state":`, `"diagnostics":"private","state":`, 1), 200, ErrUnavailable},
		{ReloadPath, "private", 403, ErrDenied}, {ReloadPath, "private", 409, ErrConflict},
		{ReloadPath, "private", 429, ErrBusy}, {ReloadPath, "private", 500, ErrUnavailable},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			if r.Method != http.MethodPost || r.URL.String() != "http://gateway"+tc.path || r.Header.Get("Content-Type") != "application/json" {
				t.Error("unexpected gateway request")
			}
			body, err := io.ReadAll(r.Body)
			if err != nil || !strings.Contains(string(body), `"subject":"provider"`) ||
				(tc.path == ReloadPath && !strings.Contains(string(body), req.RequestID)) {
				t.Error("lost subject or reload request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		if tc.path == ReviewPath {
			got, err := c.Review(t.Context(), req.Subject)
			if err != tc.want || (err == nil && (got.Validation != "unchecked" || got.Sites == nil)) || (err != nil && got.Service != "") {
				t.Fatalf("unexpected review or error for %s, status %d", tc.path, tc.status)
			}
		} else {
			got, err := c.Reload(t.Context(), req)
			if err != tc.want || (err == nil && !got.ValidFor(req)) || (err != nil && got != (Result{})) {
				t.Fatalf("unexpected reload or error for %s, status %d", tc.path, tc.status)
			}
		}
	}
	// No transport is necessary to reject an invalid request.
	if _, err := (&client{}).Review(t.Context(), ""); err != ErrDenied {
		t.Fatal("invalid review request accepted")
	}
	if _, err := (&client{}).Reload(t.Context(), Submission{}); err != ErrConflict {
		t.Fatal("invalid reload request accepted")
	}
}
