package dnsjobs

import (
	"encoding/json/v2"
	"strings"
	"testing"
)

func TestDNSWireContract(t *testing.T) {
	pin := strings.Repeat("a", 32)
	q := CheckRequest{Subject: "owner", Zone: "web", Generation: 2, Incarnation: pin}
	row := `{"id":"web","domain":"shop.example","generation":2,"incarnation":"` + pin + `","provider":"external","ipv4":"192.0.2.1","mail_host":"","committed":"","pending":""}`
	for _, tc := range []struct {
		rows string
		ok   bool
	}{
		{"", true}, {row, true}, {row + "," + row, false},
		{strings.Replace(row, `"mail_host":"",`, "", 1), false},
		{strings.Replace(row, `"pending":""`, `"pending":null`, 1), false},
		{strings.Replace(row, `"external"`, `"knot"`, 1), false},
		{strings.Replace(row, `"pending":""`, `"pending":"","editable":true`, 1), false},
		{strings.Replace(row, `"pending":""`, `"pending":"","editable":null`, 1), false},
		{strings.Replace(row, `"pending":""`, `"pending":"","editable":false`, 1), true},
		{strings.Replace(row, `"mail_host":"",`, `"servers":["127.0.0.1"],"mail_host":"",`, 1), false},
	} {
		var c Catalog
		err := json.Unmarshal([]byte(`{"zones":[`+tc.rows+`]}`), &c, json.RejectUnknownMembers(true))
		if (err == nil && c.Valid()) != tc.ok {
			t.Fatalf("unexpected catalog validity: %s", tc.rows)
		}
	}
	result := `{"zone":"web","generation":2,"incarnation":"` + pin + `","match":false}`
	knot := strings.NewReplacer(`"external"`, `"knot"`, `"192.0.2.1"`, `""`, `"pending":""`, `"pending":"","editable":true`).Replace(row)
	var editable Zone
	if err := json.Unmarshal([]byte(knot), &editable); err != nil || !editable.valid() || !editable.Editable {
		t.Fatal("missing Knot edit grant on wire")
	}
	for _, tc := range []struct {
		body string
		ok   bool
	}{
		{result, true},
		{strings.Replace(result, `,"match":false`, "", 1), false},
		{strings.Replace(result, "false", "null", 1), false},
		{strings.Replace(result, `"generation":2`, `"generation":3`, 1), false},
		{strings.Replace(result, pin, strings.Repeat("b", 32), 1), false},
	} {
		var r Result
		err := json.Unmarshal([]byte(tc.body), &r, json.RejectUnknownMembers(true))
		if (err == nil && r.ValidFor(q)) != tc.ok {
			t.Fatalf("unexpected check result validity: %s", tc.body)
		}
	}
}
