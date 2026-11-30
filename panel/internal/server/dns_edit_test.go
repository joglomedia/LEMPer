package server

import (
	"context"
	"fmt"
	"html"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
)

type dnsEditFixture struct {
	dnsjobs.Backend
	zone                 dnsjobs.Zone
	candidate            string
	before               dnsjobs.RecordData
	primary, secondaries string
	failure              error
	applies              int
}

func (b *dnsEditFixture) Catalog(ctx context.Context, subject string) (dnsjobs.Catalog, error) {
	c, err := (dnsBackend{}).Catalog(ctx, subject)
	if err == nil {
		c.Zones = append(c.Zones, b.zone)
	}
	return c, err
}

func (b *dnsEditFixture) Records(_ context.Context, q dnsjobs.RecordsRequest) (dnsjobs.Records, error) {
	if q.Subject != customerID {
		return dnsjobs.Records{}, dnsjobs.ErrDenied
	}
	return dnsjobs.Records{ZoneBase: q.ZoneBase, Records: []dnsjobs.Record{{Owner: "www", Type: "TXT", RecordData: b.before}}, Secondaries: b.secondaries}, nil
}

func (b *dnsEditFixture) Preview(_ context.Context, q dnsjobs.PreviewRequest) (dnsjobs.Preview, error) {
	serial := uint32(0)
	return dnsjobs.Preview{ZoneBase: q.ZoneBase, Candidate: b.candidate, Serial: &serial, Before: b.before, After: q.RecordData}, b.failure
}

func (b *dnsEditFixture) Apply(_ context.Context, q dnsjobs.ApplyRequest) (dnsjobs.Applied, error) {
	b.applies++
	serial := uint32(0)
	if b.failure == nil {
		if b.primary == "verified" {
			b.zone.Committed = q.Candidate
		} else {
			b.zone.Pending = q.Candidate
		}
	}
	return dnsjobs.Applied{ZoneBase: q.ZoneBase, Candidate: q.Candidate, Serial: &serial, Primary: b.primary, Secondaries: b.secondaries}, b.failure
}

// Read the fields from the rendered form, including escaped TXT literals and
// the clicked submit button. This exercises the normal browser handshake.
func dnsFields(t *testing.T, page *httptest.ResponseRecorder, path string) url.Values {
	t.Helper()
	match := regexp.MustCompile(`(?s)<form method="post" action="` + regexp.QuoteMeta(path) + `">(.*?)</form>`).FindStringSubmatch(page.Body.String())
	if len(match) != 2 {
		t.Fatalf("missing form for %s", path)
	}
	fields := url.Values{}
	for _, m := range regexp.MustCompile(`name="([^"]+)" value="([^"]*)"`).FindAllStringSubmatch(match[1], -1) {
		fields.Add(m[1], html.UnescapeString(m[2]))
	}
	return fields
}

func TestReviewedDNSPublication(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	ttl := uint32(600)
	b := &dnsEditFixture{zone: dnsjobs.Zone{ID: "owned", Domain: "knot.example", Provider: "knot", Generation: 1,
		Incarnation: strings.Repeat("f", 32), Committed: strings.Repeat("a", 64), Editable: true},
		candidate: strings.Repeat("b", 64), before: dnsjobs.RecordData{TTL: &ttl, Values: dnsjobs.Values{"original text"}},
		primary: "verified", secondaries: "unconfirmed"}
	// Existing sets may be larger than the editable submission. Show every
	// original value for both replacement and deletion.
	for i := 2; i <= 20; i++ {
		b.before.Values = append(b.before.Values, "existing-"+strconv.Itoa(i))
	}
	h, err := NewHostingDNSEditHandler(store, func(string) bool { return true }, &testHosting{}, nil, nil, nil, b, b)
	if err != nil {
		t.Fatal(err)
	}
	catalog := getAccess(h, "/dns", session)
	requireResponse(t, catalog, 200)
	if strings.Count(catalog.Body.String(), `action="/dns/records"`) != 1 {
		t.Fatal("unexpected records form for read-only or external zone")
	}
	recordsForm := dnsFields(t, catalog, "/dns/records")
	nonce := responseCookie(t, catalog, Tenant, "csrf")
	post := func(path string, f url.Values) *httptest.ResponseRecorder {
		return sendAccess(h, formRequest(path, f.Encode()), session, nonce)
	}
	for _, route := range []string{"/dns/records", "/dns/preview", "/dns/apply"} {
		requireResponse(t, getAccess(h, route, session), 405)
		requireResponse(t, sendAccess(h, formRequest(route, "")), 401)
	}
	records := post("/dns/records", recordsForm)
	requireResponse(t, records, 200, "knot.example", "www TXT", "TTL 600 seconds", "original text", "existing-20", "Unconfirmed")
	edit := dnsFields(t, records, "/dns/preview")
	edit.Set("owner", "www")
	edit.Set("type", "TXT")
	edit.Set("ttl", "120")
	const values = "<literal> & \"quote\"  \r\n  second line\r\n"
	edit.Set("values", values)
	if edit.Get("csrf") == recordsForm.Get("csrf") {
		t.Fatal("shared action token")
	}
	review := post("/dns/preview", edit)
	requireResponse(t, review, 200, "Review replacement", "Before", "existing-20", "After", "TTL 120 seconds", "&lt;literal&gt;", "<strong>0</strong>")
	confirm := dnsFields(t, review, "/dns/apply")
	if confirm.Get("csrf") == edit.Get("csrf") || confirm.Get("candidate") != b.candidate || confirm.Get("serial") != "0" || confirm.Get("confirm") != "apply" {
		t.Fatal("review omitted confirmation or candidate")
	}
	record, _ := dnsRecordInput(confirm)
	if !slices.Equal(record.Values, dnsjobs.Values{`<literal> & "quote"  `, "  second line"}) {
		t.Fatal("TXT edit did not round-trip")
	}
	for key, value := range map[string]string{
		"zone": "another", "generation": "2", "incarnation": strings.Repeat("b", 32), "base": strings.Repeat("e", 64), "csrf": edit.Get("csrf"),
		"owner": "other", "type": "A", "ttl": "300", "values": "changed", "candidate": strings.Repeat("d", 64), "serial": "1", "confirm": "no",
	} {
		original := confirm.Get(key)
		confirm.Set(key, value)
		status := 403
		if key == "type" {
			status = 422
		}
		if key == "confirm" {
			status = 400
		}
		requireResponse(t, post("/dns/apply", confirm), status)
		confirm.Set(key, original)
	}
	for _, extra := range []string{"&subject=other", "&values=x", "&endpoint=internal", "&csrf=two"} {
		requireResponse(t, sendAccess(h, formRequest("/dns/apply", confirm.Encode()+extra), session, nonce), 400)
	}
	requireResponse(t, post("/dns/apply?owner=other", confirm), 400)
	cross := formRequest("/dns/apply", confirm.Encode())
	cross.Header.Set("Origin", "https://another.example")
	requireResponse(t, sendAccess(h, cross, session, nonce), 403)
	secondLogin, err := store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}
	requireResponse(t, sendAccess(h, formRequest("/dns/apply", confirm.Encode()), &http.Cookie{Name: session.Name, Value: secondLogin}, nonce), 403)
	b.zone.Editable = false
	if strings.Contains(getAccess(h, "/dns", session, nonce).Body.String(), `action="/dns/records"`) {
		t.Fatal("revoked grant still offered edit")
	}
	requireResponse(t, post("/dns/apply", confirm), 403)
	b.zone.Editable = true
	b.zone.Generation++
	requireResponse(t, post("/dns/apply", confirm), 409)
	b.zone.Generation--
	if b.applies != 0 {
		t.Fatal("unreviewed edit reached mutation gateway")
	}
	for _, tc := range []struct {
		err     error
		status  int
		message string
	}{
		{dnsjobs.ErrInvalid, 422, "invalid or protected"}, {dnsjobs.ErrDenied, 403, "unavailable"}, {dnsjobs.ErrConflict, 409, "zone changed"},
		{dnsjobs.ErrBusy, 503, "in progress"}, {dnsjobs.ErrUnavailable, 503, "could not confirm publication"},
	} {
		b.failure = fmt.Errorf("private diagnostic: %w", tc.err)
		res := post("/dns/apply", confirm)
		requireResponse(t, res, tc.status, tc.message)
		if strings.Contains(res.Body.String(), "private diagnostic") || strings.Contains(res.Body.String(), "original text") {
			t.Fatal("backend details or values leaked")
		}
	}
	b.failure = nil
	res := post("/dns/apply", confirm)
	requireResponse(t, res, 200, "Primary</dt><dd>Verified", "Unconfirmed", "SOA serial</dt><dd>0")
	count := b.applies
	requireResponse(t, post("/dns/apply", confirm), 409)
	if b.applies != count {
		t.Fatal("replayed publication after a change")
	}

	// Delete the current set. An interrupted publish leaves a pending primary
	// revision and no further edit form until the operator recovers it.
	b.candidate, b.primary, b.secondaries = strings.Repeat("d", 64), "pending", "none"
	records = post("/dns/records", dnsFields(t, getAccess(h, "/dns", session, nonce), "/dns/records"))
	edit = dnsFields(t, records, "/dns/preview")
	edit.Set("owner", "www")
	edit.Set("type", "TXT")
	edit.Set("ttl", "0")
	edit.Set("values", "")
	review = post("/dns/preview", edit)
	requireResponse(t, review, 200, "Review deletion", "existing-20", "No record set")
	confirm = dnsFields(t, review, "/dns/apply")
	res = post("/dns/apply", confirm)
	requireResponse(t, res, 200, "Primary</dt><dd>Pending", "No secondaries configured")
	requireResponse(t, post("/dns/apply", confirm), 409)
	catalog = getAccess(h, "/dns", session, nonce)
	requireResponse(t, catalog, 200, b.zone.Pending)
	if strings.Contains(catalog.Body.String(), `action="/dns/records"`) {
		t.Fatal("pending zone offered edit")
	}
}
