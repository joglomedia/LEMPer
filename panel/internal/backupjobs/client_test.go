package backupjobs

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

func TestBackupClientValidatesReceiptAndMapsStatus(t *testing.T) {
	request := restoreRequest()
	receipt := RestoreResult{Site: request.Site, Domain: "shared.test", RequestID: request.RequestID,
		State: "applied", Snapshot: request.Snapshot, BackedUpAt: 1700000000, VerifiedAt: 1700000010,
		Files: 4, Bytes: 8192, Staging: strings.Repeat("c", 64) + "/" + request.RequestID}
	encoded, err := json.Marshal(receipt)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		body   string
		status int
		want   error
	}{
		{string(encoded), 200, nil},
		{strings.Replace(string(encoded), `"applied"`, `"pending"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"site-one"`, `"site-two"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"bytes":`, `"details":"/private","bytes":`, 1), 200, ErrUnavailable},
		{string(encoded) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity}, {"", 429, ErrBusy},
		{"", 503, ErrUnavailable},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
				"request_id": request.RequestID, "snapshot": request.Snapshot}
			if r.URL.String() != "http://gateway/v1/backup/restore" || r.Method != http.MethodPost ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected restore request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.BackupRestore(t.Context(), request)
		if err != tc.want || err == nil && !result.ValidFor(request) || err != nil && result != (RestoreResult{}) {
			t.Fatalf("status %d: unexpected result %+v, error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).BackupRestore(t.Context(), RestoreRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}
