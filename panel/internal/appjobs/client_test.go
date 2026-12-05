package appjobs

import (
	"encoding/json/v2"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestDeployClientValidatesGatewayReceipt(t *testing.T) {
	req := DeployRequest{Subject: "tenant", Site: "mail", Generation: 2, Application: "snappymail", Revision: strings.Repeat("f", 64), RequestID: strings.Repeat("a", 32)}
	const receipt = `{"site":"mail","application":"snappymail","version":"2.38.2","state":"deployed"}`
	for _, tc := range []struct {
		body   string
		status int
		want   error
	}{
		{receipt, 200, nil},
		{strings.Replace(receipt, "deployed", "recovery_required", 1), 200, nil},
		{strings.Replace(receipt, "deployed", "applied", 1), 200, ErrUnavailable},
		{strings.Replace(receipt, `"mail"`, `"other"`, 1), 200, ErrUnavailable},
		{strings.Replace(receipt, "snappymail", "other", 1), 200, ErrUnavailable},
		{strings.Replace(receipt, `"version":"2.38.2",`, "", 1), 200, ErrUnavailable},
		{strings.Replace(receipt, `"version":`, `"Version":`, 1), 200, ErrUnavailable},
		{strings.Replace(receipt, `"version":`, `"version":"1.0.0","version":`, 1), 200, ErrUnavailable},
		{strings.Replace(receipt, `"site":`, `"details":"/private","site":`, 1), 200, ErrUnavailable},
		{receipt + strings.Repeat(" ", MaxDeployResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 429, ErrBusy}, {"", 503, ErrUnavailable},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "tenant", "site": "mail", "generation": float64(2),
				"application": "snappymail", "revision": req.Revision, "request_id": req.RequestID}
			if r.URL.String() != "http://gateway/v1/deploy" || r.Method != http.MethodPost || r.Header.Get("Content-Type") != "application/json" ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected deploy request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.Deploy(t.Context(), req)
		if err != tc.want || err == nil && !result.ValidFor(req) || err != nil && result != (DeployResult{}) {
			t.Fatalf("status %d: unexpected result %+v, error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).Deploy(t.Context(), DeployRequest{}); err != ErrConflict {
		t.Fatal("malformed request reached transport")
	}
}
