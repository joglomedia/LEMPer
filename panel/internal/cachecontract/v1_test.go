package cachecontract

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func fixture[T any](t *testing.T, name string) T {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "uat", "fastcgi_cache_v1", name+".json"))
	if err != nil {
		t.Fatal(err)
	}
	var value T
	if err := json.Unmarshal(data, &value); err != nil {
		t.Fatal(err)
	}
	return value
}

// A round trip catches different field names, missing fields, types and nullability.
func roundTrip(t *testing.T, raw json.RawMessage, value any) {
	t.Helper()
	encoded, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	var before, after any
	if json.Unmarshal(raw, &before) != nil || json.Unmarshal(encoded, &after) != nil || !reflect.DeepEqual(before, after) {
		t.Fatalf("wire mismatch: %s -> %s", raw, encoded)
	}
}

func TestBindingAndKey(t *testing.T) {
	for _, key := range fixture[[]struct {
		SiteID            string `json:"site_id"`
		Format, Path, Key string
	}](t, "keys") {
		raw := fixture[json.RawMessage](t, key.SiteID)
		var site Manifest
		if err := json.Unmarshal(raw, &site); err != nil {
			t.Fatal(err)
		}
		roundTrip(t, raw, site)
		if site.Version != 1 || site.Generation <= 0 || site.SubmitUID == 0 || site.SiteID != key.SiteID || site.KeyFormat != key.Format {
			t.Fatal("invalid site binding", site.SiteID)
		}
		for _, path := range site.WarmPaths {
			if !validPath(path) {
				t.Fatal("invalid warm path", path)
			}
		}
		prefix := site.Scheme
		switch site.KeyFormat {
		case "scheme-get-host-path":
			prefix += "GET"
		case "scheme-host-path":
		default:
			t.Fatal("unknown cache key", site.KeyFormat)
		}
		if prefix+site.CanonicalHost+key.Path != key.Key {
			t.Fatal("key mismatch", site.SiteID)
		}
	}
}

func TestSubmission(t *testing.T) {
	cases := fixture[[]struct {
		Name  string
		Valid bool
		Body  json.RawMessage
	}](t, "requests")
	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			req, err := ParseSubmission(tc.Body)
			if (err == nil) != tc.Valid {
				t.Fatalf("valid=%v, error=%v", tc.Valid, err)
			}
			if tc.Valid {
				roundTrip(t, tc.Body, req)
			}
		})
	}
	const site = `{"request_id":"3d76d02b-4c41-4cf3-8599-39d58b5ce7c7","operation":"purge_site"}`
	for _, body := range []string{
		site + " {}", site[:len(site)-1], strings.Replace(site, "operation", "Operation", 1),
		strings.Replace(site, "{", `{"operation":"purge_site",`, 1), site + strings.Repeat(" ", 4096),
	} {
		if _, err := ParseSubmission([]byte(body)); err == nil {
			t.Fatal("accepted invalid envelope")
		}
	}
	if !validPath("/"+strings.Repeat("a", 2047)) || validPath("/"+strings.Repeat("a", 2048)) {
		t.Fatal("path length boundary")
	}
}

func TestExchanges(t *testing.T) {
	manifest := fixture[Manifest](t, "site-a")
	rows := fixture[[]struct {
		Name, Method, Target string
		Status               int
		Body, Response       json.RawMessage
	}](t, "api")
	accepted := map[string]Accepted{}
	content := map[string]Submission{}
	for _, row := range rows {
		t.Run(row.Name, func(t *testing.T) {
			var req Submission
			if row.Method == "POST" {
				var err error
				req, err = ParseSubmission(row.Body)
				if row.Target != "/v1/jobs" || (err != nil) != (row.Status == 400) {
					t.Fatalf("submit %q: %v", row.Target, err)
				}
			} else if id, ok := strings.CutPrefix(row.Target, "/v1/jobs/"); row.Method != "GET" || row.Body != nil || !ok || !idPattern.MatchString(id) {
				t.Fatal("invalid status request")
			}
			switch row.Status {
			case 202:
				var ack Accepted
				if err := json.Unmarshal(row.Response, &ack); err != nil || !idPattern.MatchString(ack.JobID) {
					t.Fatal("invalid acknowledgement")
				}
				roundTrip(t, row.Response, ack)
				if old, ok := accepted[req.RequestID]; ok && (old != ack || content[req.RequestID] != req) {
					t.Fatal("inconsistent replay")
				}
				accepted[req.RequestID], content[req.RequestID] = ack, req
			case 200:
				var status Status
				if err := json.Unmarshal(row.Response, &status); err != nil {
					t.Fatal(err)
				}
				roundTrip(t, row.Response, status)
				if row.Target != "/v1/jobs/"+status.JobID || status.JobID != accepted[status.RequestID].JobID ||
					status.SiteID != manifest.SiteID || status.Generation != manifest.Generation {
					t.Fatal("status belongs to a different binding or request")
				}
			case 409:
				if _, ok := accepted[req.RequestID]; !ok || req == content[req.RequestID] {
					t.Fatal("conflict needs an existing request ID and changed content")
				}
			}
		})
	}
	// Under the fixture runner these bytes came directly from the PHP producer.
	if path := os.Getenv("LEMPER_CACHE_V1_PHP_REQUESTS"); path != "" {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		var requests []json.RawMessage
		if err := json.Unmarshal(data, &requests); err != nil || len(requests) != len(content) {
			t.Fatal("incomplete PHP submission set")
		}
		for _, raw := range requests {
			req, err := ParseSubmission(raw)
			if want, ok := content[req.RequestID]; err != nil || !ok || req != want {
				t.Fatal("PHP and Go disagree on", string(raw))
			}
			delete(content, req.RequestID)
		}
	}
}
