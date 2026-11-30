package dnsjobs

import (
	"bytes"
	"encoding/json/v2"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
)

func editFixture() PreviewRequest {
	ttl := uint32(300)
	return PreviewRequest{RecordsRequest: RecordsRequest{Subject: "customer", ZoneBase: ZoneBase{
		Zone: "shop", Generation: 1, Incarnation: strings.Repeat("a", 32), Base: strings.Repeat("b", 64)}},
		Record: Record{Owner: "www", Type: "AAAA", RecordData: RecordData{TTL: &ttl, Values: Values{"2001:db8:0::1"}}}}
}

type dnsRoundTrip func(*http.Request) (*http.Response, error)

func (f dnsRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestEditClientChecksWireAndFailureStatuses(t *testing.T) {
	q := ApplyRequest{PreviewRequest: editFixture(), Candidate: strings.Repeat("c", 64)}
	request, err := json.Marshal(q)
	if err != nil {
		t.Fatal(err)
	}
	serial := uint32(0)
	result, err := json.Marshal(Applied{ZoneBase: q.ZoneBase, Candidate: q.Candidate, Serial: &serial, Primary: "verified", Secondaries: "unconfirmed"})
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		status int
		body   string
		want   error
	}{
		{200, string(result), nil}, {200, strings.Replace(string(result), q.Candidate, q.Base, 1), ErrUnavailable},
		{200, string(result) + strings.Repeat(" ", MaxResponse), ErrUnavailable}, {200, "null", ErrUnavailable},
		{403, "", ErrDenied}, {409, "", ErrConflict}, {429, "", ErrBusy}, {422, "", ErrInvalid}, {503, "", ErrUnavailable},
	} {
		c := &editClient{&http.Client{Transport: dnsRoundTrip(func(r *http.Request) (*http.Response, error) {
			wire, err := io.ReadAll(r.Body)
			if err != nil || r.Method != "POST" || r.URL.String() != "http://gateway/v1/apply" || !bytes.Equal(request, wire) {
				t.Error("unexpected edit transport request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		out, err := c.Apply(t.Context(), q)
		if err != tc.want || (err == nil && !out.ValidFor(q)) || (err != nil && out.Serial != nil) {
			t.Fatalf("unexpected client result for status %d", tc.status)
		}
	}
}

func TestEditValues(t *testing.T) {
	for _, test := range []struct {
		owner, typ string
		ttl        uint32
		values     Values
		valid      bool
	}{
		{"@", "MX", 3600, Values{"10 mx.example.org."}, true},
		{"_sip._tcp", "TXT", 0, Values{strings.Repeat("~", 255), "  punctuation; \"\\ "}, true},
		{"www.sub", "CNAME", 0, Values{"shop.example."}, true},
		{"www", "A", 300, Values{"198.51.100.1"}, true},
		{"www", "AAAA", 0, Values{}, true},
		{"www", "A", 300, Values{}, false},
		{"www", "A", 300, nil, false},
		{"www.", "TXT", 300, Values{"hi"}, false},
		{"bad..owner", "TXT", 300, Values{"hi"}, false},
		{"www", "TXT", 300, Values{strings.Repeat("a", 256)}, false},
		{"www", "TXT", 300, Values{"a\n"}, false},
		{"www", "A", 300, Values{"::1"}, false},
		{"www", "AAAA", 300, Values{"fe80::1%lo"}, false},
		{"www", "AAAA", 300, Values{"::1", "0:0:0:0:0:0:0:1"}, false},
		{"www", "MX", 300, Values{"65536 mx.example.org."}, false},
		{"www", "CNAME", 300, Values{"relative"}, false},
		{"www", "CNAME", 300, Values{"a.example.", "b.example."}, false},
		{"www", "NS", 0, Values{}, false},
		{"www", "TXT", 300, make(Values, 17), false},
	} {
		q := editFixture()
		q.Owner, q.Type, q.TTL, q.Values = test.owner, test.typ, &test.ttl, test.values
		if q.Valid() != test.valid {
			t.Errorf("unexpected validity for %s %s", q.Owner, q.Type)
		}
	}
}

func TestEditWireFences(t *testing.T) {
	q := editFixture()
	data, err := json.Marshal(q.ZoneBase)
	if err != nil {
		t.Fatal(err)
	}
	prefix := strings.TrimSuffix(string(data), "}")
	candidate := strings.Repeat("c", 64)
	const after = `{"ttl":300,"values":["2001:db8::1"]}`
	preview := prefix + `,"candidate":"` + candidate + `","serial":0,"before":{"ttl":0,"values":[]},"after":` + after + `}`
	check := func(body string, valid bool) {
		t.Helper()
		var r Preview
		err := json.Unmarshal([]byte(body), &r, json.RejectUnknownMembers(true))
		if (err == nil && r.ValidFor(q)) != valid {
			t.Fatalf("unexpected preview validity: %s", body)
		}
	}
	check(preview, true)
	for _, change := range [][2]string{
		{`"serial":0,`, ""}, {`"serial":0`, `"serial":null`}, {`"serial":0`, `"serial":4294967296`},
		{`"ttl":0,`, ""}, {`"ttl":0`, `"ttl":null`}, {`"values":[]`, `"values":null`}, {`"values":[]`, `"values":[null]`},
		{`"before":{"ttl":0,"values":[]}`, `"before":null`}, {`"ttl":300`, `"ttl":600`}, {"2001:db8::1", "2001:db8::2"},
		{q.Base, candidate}, {q.Incarnation, strings.Repeat("f", 32)}, {`"zone":"shop"`, `"zone":"other"`},
		{`"generation":1`, `"generation":2`}, {candidate, q.Base}, {`"serial":0`, `"serial":0,"command":"extra"`},
	} {
		check(strings.Replace(preview, change[0], change[1], 1), false)
	}
	records := prefix + `,"records":[],"secondaries":"none"}`
	for i, body := range []string{records, strings.Replace(records, `"records":[]`, `"records":null`, 1),
		strings.Replace(records, `"records":[],`, "", 1), strings.Replace(records, `"none"`, "null", 1),
		strings.Replace(records, q.Base, candidate, 1)} {
		var r Records
		err := json.Unmarshal([]byte(body), &r, json.RejectUnknownMembers(true))
		if (err == nil && r.ValidFor(q.RecordsRequest)) != (i == 0) {
			t.Fatalf("unexpected records validity: %s", body)
		}
	}
	apply := ApplyRequest{PreviewRequest: q, Candidate: candidate}
	applied := prefix + `,"candidate":"` + candidate + `","serial":0,"primary":"pending","secondaries":"unconfirmed"}`
	for i, body := range []string{applied, strings.Replace(applied, `"serial":0,`, "", 1),
		strings.Replace(applied, `"pending"`, `"ok"`, 1), strings.Replace(applied, `"unconfirmed"`, "null", 1),
		strings.Replace(applied, candidate, q.Base, 1)} {
		var r Applied
		err := json.Unmarshal([]byte(body), &r, json.RejectUnknownMembers(true))
		if (err == nil && r.ValidFor(apply)) != (i == 0) {
			t.Fatalf("unexpected publication validity: %s", body)
		}
	}
}

func TestLargeExistingSetOnWire(t *testing.T) {
	q := editFixture()
	q.Type, q.Values = "TXT", Values{"replacement"}
	existing := q.Record
	existing.Values = Values{}
	for i := range 20 {
		existing.Values = append(existing.Values, strconv.Itoa(i))
	}
	list := Records{ZoneBase: q.ZoneBase, Records: []Record{existing}, Secondaries: "none"}
	wire, err := json.Marshal(list)
	if err != nil {
		t.Fatal(err)
	}
	var decoded Records
	if err := json.Unmarshal(wire, &decoded); err != nil || !decoded.ValidFor(q.RecordsRequest) || len(decoded.Records[0].Values) != 20 {
		t.Fatal("incomplete existing record listing")
	}
	serial := uint32(0)
	preview := Preview{ZoneBase: q.ZoneBase, Candidate: strings.Repeat("c", 64), Serial: &serial, Before: existing.RecordData, After: q.RecordData}
	for _, deleteSet := range []bool{false, true} {
		if deleteSet {
			q.RecordData = RecordData{TTL: &serial, Values: Values{}}
			preview.After = q.RecordData
		}
		wire, err := json.Marshal(preview)
		if err != nil {
			t.Fatal(err)
		}
		var decoded Preview
		if err := json.Unmarshal(wire, &decoded); err != nil || !decoded.ValidFor(q) || len(decoded.Before.Values) != 20 {
			t.Fatal("incomplete existing set in preview")
		}
	}
	q.RecordData = existing.RecordData
	preview.After = existing.RecordData
	if q.Valid() || preview.ValidFor(q) {
		t.Fatal("accepted oversized replacement")
	}
}
