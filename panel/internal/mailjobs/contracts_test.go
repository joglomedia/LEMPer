package mailjobs

import (
	"encoding/json/v2"
	"strings"
	"testing"
)

func submission() Submission {
	return Submission{Subject: "tenant-one", Mailbox: "box-one", Generation: 1,
		Revision: strings.Repeat("a", 64), RequestID: strings.Repeat("b", 32), Password: "  💌 &+<>  "}
}

func TestPasswordBytes(t *testing.T) {
	input := submission()
	for _, tc := range []struct {
		password string
		valid    bool
	}{
		{input.Password, true}, {strings.Repeat("世", 4), true}, {strings.Repeat("a", 11), false},
		{strings.Repeat("💌", 127) + "abc", true}, {strings.Repeat("💌", 128), false},
		{strings.Repeat("\t", 511), true}, {"long enough\x00password", false},
		{"long enough\rpassword", false}, {"long enough\npassword", false}, {"long enough\xffpassword", false},
	} {
		input.Password = tc.password
		if input.Valid() != tc.valid {
			t.Errorf("unexpected validation for %d-byte input", len(tc.password))
		}
	}
}

func TestStrictCatalog(t *testing.T) {
	const row = `{"id":"box","address":"a+b@alpha.test","generation":1,"aliases":["sales@foreign.test"],"can_rotate":false,"revision":""}`
	for _, tc := range []struct {
		name string
		row  string
		ok   bool
	}{
		{"read only", row, true}, {"no mailboxes", "", true},
		{"uppercase address", strings.Replace(row, "alpha", "Alpha", 1), false},
		{"invalid alias", strings.Replace(row, "sales", "s..s", 1), false},
		{"duplicate address", strings.Replace(row, "sales@foreign.test", "a+b@alpha.test", 1), false},
		{"alias routes to two mailboxes", row + "," + strings.NewReplacer(`"box"`, `"box-two"`, "a+b@", "two@").Replace(row), false},
		{"missing aliases", strings.Replace(row, `"aliases":["sales@foreign.test"],`, "", 1), false},
		{"null aliases", strings.Replace(row, `["sales@foreign.test"]`, "null", 1), false},
		{"omitted permission", strings.Replace(row, `,"can_rotate":false`, "", 1), false},
		{"null permission", strings.Replace(row, "false", "null", 1), false},
		{"missing revision", strings.Replace(row, `,"revision":""`, "", 1), false},
		{"null revision", strings.Replace(row, `""`, "null", 1), false},
		{"rotation without revision", strings.Replace(row, "false", "true", 1), false},
		{"revision for read-only", strings.Replace(row, `"revision":""`, `"revision":"`+strings.Repeat("a", 64)+`"`, 1), false},
		{"verifier", strings.Replace(row, `"id":`, `"verifier":"private","id":`, 1), false},
		{"duplicate field", strings.Replace(row, `"id":`, `"id":"other","id":`, 1), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var c Catalog
			err := json.Unmarshal([]byte(`{"mailboxes":[`+tc.row+`]}`), &c, json.RejectUnknownMembers(true))
			if valid := err == nil && c.Valid(); valid != tc.ok {
				t.Errorf("catalog valid = %t, want %t", valid, tc.ok)
			}
		})
	}
}
