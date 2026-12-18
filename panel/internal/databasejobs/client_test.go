package databasejobs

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

func TestDatabaseClientValidatesCatalogAndMapsStatus(t *testing.T) {
	const catalog = `{"sites":[{"id":"site-one","name":"shared.test","generation":2}],"rotate_sites":[{"id":"site-one","name":"shared.test","generation":2}],"delete_sites":[{"id":"site-one","name":"shared.test","generation":2}],"login_delete_sites":[{"id":"site-one","name":"shared.test","generation":2}],"export_sites":[{"id":"site-one","name":"shared.test","generation":2}],"restore_sites":[{"id":"site-one","name":"shared.test","generation":2}],"recovery_points":[],"resources":[{"kind":"database","name":"app_db","state":"active","managed":true,"bytes":4096}]}`
	for _, tc := range []struct {
		body   string
		status int
		want   error
	}{
		{catalog, 200, nil},
		{strings.Replace(catalog, `"active"`, `"released"`, 1), 200, ErrUnavailable},
		{`{"sites":null,"rotate_sites":[],"delete_sites":[],"login_delete_sites":[],"export_sites":[],"restore_sites":[],"recovery_points":[],"resources":[]}`, 200, ErrUnavailable},
		{catalog + `{}`, 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity},
		{"", 429, ErrBusy}, {"", 503, ErrUnavailable},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			if r.URL.String() != "http://gateway/v1/database/catalog" || r.Method != http.MethodPost ||
				r.Header.Get("Content-Type") != "application/json" || err != nil ||
				string(data) != `{"subject":"customer-01"}` {
				t.Fatal("unexpected catalog request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.DatabaseCatalog(t.Context(), "customer-01")
		if err != tc.want {
			t.Fatalf("status %d: error %v, want %v (result %+v)", tc.status, err, tc.want, result)
		}
		if err == nil && !result.Valid() {
			t.Fatalf("status %d: invalid result %+v", tc.status, result)
		}
		if err != nil && (len(result.Sites) != 0 || len(result.Resources) != 0) {
			t.Fatalf("status %d: result %+v accompanied error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).DatabaseCatalog(t.Context(), "../tenant"); err != ErrDenied {
		t.Fatal("malformed subject reached transport")
	}
}

func TestDatabaseClientValidatesDeleteReceipt(t *testing.T) {
	request := DeleteRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Database: "app_db"}
	receipt := DeleteResult{Database: request.Database, RequestID: request.RequestID, State: "applied"}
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
		{strings.Replace(string(encoded), `"app_db"`, `"other"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"state":`, `"details":"/private","state":`, 1), 200, ErrUnavailable},
		{string(encoded) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity}, {"", 429, ErrBusy},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
				"request_id": request.RequestID, "database": "app_db"}
			if r.URL.String() != "http://gateway/v1/database/delete" || r.Method != http.MethodPost ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected delete request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.DatabaseDelete(t.Context(), request)
		if err != tc.want || err == nil && !result.ValidFor(request) || err != nil && result != (DeleteResult{}) {
			t.Fatalf("status %d: unexpected result %+v, error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).DatabaseDelete(t.Context(), DeleteRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}

func TestDatabaseClientValidatesLoginDeleteReceipt(t *testing.T) {
	request := LoginDeleteRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Login: "app.user"}
	receipt := LoginDeleteResult{Login: request.Login, RequestID: request.RequestID, State: "applied"}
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
		{strings.Replace(string(encoded), `"app.user"`, `"other"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"state":`, `"details":"/private","state":`, 1), 200, ErrUnavailable},
		{string(encoded) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity}, {"", 429, ErrBusy},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
				"request_id": request.RequestID, "login": "app.user"}
			if r.URL.String() != "http://gateway/v1/database/login-delete" || r.Method != http.MethodPost ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected login delete request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.DatabaseLoginDelete(t.Context(), request)
		if err != tc.want || err == nil && !result.ValidFor(request) || err != nil && result != (LoginDeleteResult{}) {
			t.Fatalf("status %d: unexpected result %+v, error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).DatabaseLoginDelete(t.Context(), LoginDeleteRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}

func TestDatabaseClientValidatesExportReceipt(t *testing.T) {
	request := exportRequest()
	receipt := ExportResult{Database: request.Database, RequestID: request.RequestID, State: "applied",
		Staging: strings.Repeat("a", 64) + "/" + request.RequestID + "/database.sql.gz",
		SHA256:  strings.Repeat("b", 64), Bytes: 2048}
	encoded, err := json.Marshal(receipt)
	if err != nil {
		t.Fatal(err)
	}
	for index, tc := range []struct {
		body   string
		status int
		want   error
	}{
		{string(encoded), 200, nil},
		{strings.Replace(string(encoded), `"applied"`, `"pending"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"app_db"`, `"other"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `database.sql.gz`, `../../database.sql.gz`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"sha256":`, `"details":"/private","sha256":`, 1), 200, ErrUnavailable},
		{string(encoded) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity}, {"", 429, ErrBusy},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
				"request_id": request.RequestID, "database": "app_db"}
			if r.URL.String() != "http://gateway/v1/database/export" || r.Method != http.MethodPost ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected export request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.DatabaseExport(t.Context(), request)
		if err != tc.want || err == nil && !result.ValidFor(request) || err != nil && result != (ExportResult{}) {
			t.Fatalf("case %d status %d want %v: unexpected result %+v, error %v, request valid %t, result valid %t",
				index, tc.status, tc.want, result, err, request.Valid(), result.ValidFor(request))
		}
	}
	if _, err := (&client{}).DatabaseExport(t.Context(), ExportRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}

func TestDatabaseClientValidatesRestoreReceipt(t *testing.T) {
	request := RestoreRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), SourceRequestID: strings.Repeat("b", 32), Database: "app_db"}
	receipt := RestoreResult{Database: request.Database, RequestID: request.RequestID,
		SourceRequestID: request.SourceRequestID, Target: "lemper_restore_" + request.RequestID,
		State: "applied", Tables: 2, Bytes: 2048}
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
		{strings.Replace(string(encoded), `"app_db"`, `"other"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `lemper_restore_`, ``, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"target":`, `"details":"/private","target":`, 1), 200, ErrUnavailable},
		{string(encoded) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity}, {"", 429, ErrBusy},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
				"request_id": request.RequestID, "source_request_id": request.SourceRequestID, "database": "app_db"}
			if r.URL.String() != "http://gateway/v1/database/restore" || r.Method != http.MethodPost ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected restore request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.DatabaseRestore(t.Context(), request)
		if err != tc.want || err == nil && !result.ValidFor(request) || err != nil && result != (RestoreResult{}) {
			t.Fatalf("status %d: unexpected result %+v, error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).DatabaseRestore(t.Context(), RestoreRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}

func TestDatabaseClientStreamsVerifiedDownload(t *testing.T) {
	request := DownloadRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Database: "app_db"}
	payload := []byte("gzip-fixture")
	for _, tc := range []struct {
		name    string
		status  int
		headers map[string]string
		want    error
	}{
		{"ok", 200, map[string]string{"Content-Type": "application/gzip", "Content-Length": "12"}, nil},
		{"denied", 403, nil, ErrDenied},
		{"busy", 429, nil, ErrBusy},
		{"wrong type", 200, map[string]string{"Content-Type": "application/json", "Content-Length": "12"}, ErrUnavailable},
		{"encoded", 200, map[string]string{"Content-Type": "application/gzip", "Content-Length": "12", "Content-Encoding": "gzip"}, ErrUnavailable},
		{"missing length", 200, map[string]string{"Content-Type": "application/gzip"}, ErrUnavailable},
		{"zero length", 200, map[string]string{"Content-Type": "application/gzip", "Content-Length": "0"}, ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := &client{stream: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
				data, err := io.ReadAll(r.Body)
				var wire map[string]any
				expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
					"request_id": request.RequestID, "database": "app_db"}
				if r.URL.String() != "http://gateway/v1/database/download" || r.Method != http.MethodPost ||
					r.Header.Get("Content-Type") != "application/json" || err != nil ||
					json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
					t.Fatal("unexpected download request")
				}
				w := httptest.NewRecorder()
				for key, value := range tc.headers {
					w.Header().Set(key, value)
				}
				w.WriteHeader(tc.status)
				if tc.want == nil {
					w.Write(payload)
				}
				return w.Result(), nil
			})}}
			body, size, err := c.DownloadDatabaseExport(t.Context(), request)
			if body != nil {
				defer body.Close()
			}
			if err != tc.want {
				t.Fatalf("error %v, want %v", err, tc.want)
			}
			if err != nil {
				return
			}
			got, readErr := io.ReadAll(body)
			if readErr != nil || size != int64(len(payload)) || string(got) != string(payload) {
				t.Fatalf("size %d body %q, want %d %q", size, got, len(payload), payload)
			}
		})
	}
	if _, _, err := (&client{}).DownloadDatabaseExport(t.Context(), DownloadRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}

func TestDatabaseClientValidatesRotateReceipt(t *testing.T) {
	request := rotateRequest()
	receipt := RotateResult{Login: request.Login, RequestID: request.RequestID,
		State: "applied", Password: strings.Repeat("x", 32)}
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
		{strings.Replace(string(encoded), `"app.user"`, `"other"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"password":`, `"details":"/private","password":`, 1), 200, ErrUnavailable},
		{string(encoded) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity}, {"", 429, ErrBusy},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
				"request_id": request.RequestID, "login": "app.user"}
			if r.URL.String() != "http://gateway/v1/database/rotate" || r.Method != http.MethodPost ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected rotate request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.DatabaseRotate(t.Context(), request)
		if err != tc.want || err == nil && !result.ValidFor(request) || err != nil && result != (RotateResult{}) {
			t.Fatalf("status %d: unexpected result %+v, error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).DatabaseRotate(t.Context(), RotateRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}

func TestDatabaseClientValidatesCreateReceipt(t *testing.T) {
	request := createRequest()
	receipt := Result{Database: request.Database, Login: request.Login, RequestID: request.RequestID,
		State: "applied", Password: strings.Repeat("x", 32)}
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
		{strings.Replace(string(encoded), `"app_db"`, `"other"`, 1), 200, ErrUnavailable},
		{strings.Replace(string(encoded), `"password":`, `"details":"/private","password":`, 1), 200, ErrUnavailable},
		{string(encoded) + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{"", 403, ErrDenied}, {"", 409, ErrConflict}, {"", 422, ErrCapacity}, {"", 429, ErrBusy},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			data, err := io.ReadAll(r.Body)
			var wire map[string]any
			expected := map[string]any{"subject": "customer-01", "site": "site-one", "generation": float64(3),
				"request_id": request.RequestID, "database": "app_db", "login": "app.user"}
			if r.URL.String() != "http://gateway/v1/database/create" || r.Method != http.MethodPost ||
				err != nil || json.Unmarshal(data, &wire) != nil || !maps.Equal(wire, expected) {
				t.Fatal("unexpected create request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		result, err := c.DatabaseCreate(t.Context(), request)
		if err != tc.want || err == nil && !result.ValidFor(request) || err != nil && result != (Result{}) {
			t.Fatalf("status %d: unexpected result %+v, error %v", tc.status, result, err)
		}
	}
	if _, err := (&client{}).DatabaseCreate(t.Context(), CreateRequest{}); err != ErrDenied {
		t.Fatal("malformed request reached transport")
	}
}
