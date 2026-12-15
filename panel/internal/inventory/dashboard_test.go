package inventory

import (
	"strings"
	"testing"
	"time"
)

func TestDashboardBindsRoutingAndRequiresCompleteEvidence(t *testing.T) {
	const doc = `{"version":1,"subject":"person-a","login":"customer","uid":1001,"quota":null,"sites":[{"id":"site-a","generation":2,"runtime":"php@8.4"}]}`
	if d, err := ParseDashboard([]byte(doc), "person-a"); err != nil || d.Quota != nil || d.Sites["site-a"].Generation != 2 {
		t.Fatal("valid dashboard rejected")
	}
	metrics := strings.Replace(doc, "null", `{"disk_used_kib":0,"disk_limit_kib":100,"inodes_used":2,"inodes_limit":50}`, 1)
	if d, err := ParseDashboard([]byte(metrics), "person-a"); err != nil || d.Quota.InodesLimit != 50 {
		t.Fatal("valid quota rejected")
	}
	for _, invalid := range []string{
		strings.Replace(doc, "person-a", "person-b", 1),
		strings.Replace(doc, "customer", "../customer", 1),
		strings.Replace(doc, `"uid":1001`, `"uid":0`, 1),
		strings.Replace(doc, `"login":`, `"login":"other","login":`, 1),
		strings.Replace(doc, `"generation":2,`, "", 1),
		strings.Replace(doc, `"generation":2`, `"generation":-1`, 1),
		strings.Replace(metrics, `"disk_used_kib":0,`, "", 1),
		strings.Replace(doc, `"sites":[`, `"sites":[{"id":"site-a","generation":3,"runtime":""},`, 1),
	} {
		if _, err := ParseDashboard([]byte(invalid), "person-a"); err == nil {
			t.Errorf("accepted invalid evidence %s", invalid)
		}
	}
}

func TestDashboardOptionalSiteMetadata(t *testing.T) {
	const prefix = `{"version":1,"subject":"person-a","login":"customer","uid":1001,"quota":null,"sites":[{"id":"site-a","generation":2,"runtime":""`
	const suffix = `}]}`
	const backup = `"backup":{"backed_up_at":123,"verified_at":456}`
	for _, tc := range []struct {
		fields, database string
		verifiedAt       int64
		restorable       bool
	}{
		{"", "", 0, false},
		{`,"database":null`, "", 0, false},
		{`,"backup":null,"database":null`, "", 0, false},
		{`,"database":"app_a19"`, "app_a19", 0, false},
		{"," + backup, "", 456, false},
		{`,"database":"app_a19",` + backup, "app_a19", 456, false},
		{`,"backup":{"backed_up_at":123,"verified_at":123}`, "", 123, false},
		{`,"backup":{"backed_up_at":123,"verified_at":456,"restorable":true}`, "", 456, true},
	} {
		d, err := ParseDashboard([]byte(prefix+tc.fields+suffix), "person-a")
		if err != nil {
			t.Fatalf("fields %q: %v", tc.fields, err)
		}
		site := d.Sites["site-a"]
		if site.Database != tc.database || (site.Backup != nil) != (tc.verifiedAt != 0) {
			t.Fatalf("fields %q: unexpected metadata %+v", tc.fields, site)
		}
		if b := site.Backup; b != nil && (b.BackedUpAt.Unix() != 123 || b.VerifiedAt.Unix() != tc.verifiedAt ||
			b.BackedUpAt.Location() != time.UTC || b.VerifiedAt.Location() != time.UTC || b.Restorable != tc.restorable) {
			t.Fatalf("wrong UTC backup evidence %+v", b)
		}
	}
	for _, invalid := range []string{
		`"database":""`, `"database":"../app_a"`, `"database":"information_schema"`, `"database":"app_A"`,
		`"database":"app_` + strings.Repeat("a", 61) + `"`, `"database":{}`, `"Database":null`,
		`"database":null,"database":"app_a"`, `"backup":null,"backup":null`, `"repository":"private"`,
		`"backup":[]`, `"backup":{}`, `"backup":{"verified_at":5}`, `"backup":{"backed_up_at":5}`,
		`"backup":{"backed_up_at":null,"verified_at":5}`, `"backup":{"backed_up_at":1,"verified_at":"5"}`,
		`"backup":{"backed_up_at":1.5,"verified_at":5}`, `"backup":{"backed_up_at":0,"verified_at":5}`,
		`"backup":{"backed_up_at":-1,"verified_at":5}`, `"backup":{"backed_up_at":5,"verified_at":4}`,
		`"backup":{"backed_up_at":1,"verified_at":5,"verified_at":6}`,
		`"backup":{"backed_up_at":1,"verified_at":5,"path":"/private"}`,
		`"backup":{"backed_up_at":1,"verified_at":5,"restorable":"yes"}`,
	} {
		if _, err := ParseDashboard([]byte(prefix+","+invalid+suffix), "person-a"); err == nil {
			t.Errorf("accepted invalid site metadata %s", invalid)
		}
	}
}

func TestDashboardRecoveryPointsAreBoundedVerifiedAndNewestFirst(t *testing.T) {
	const prefix = `{"version":1,"subject":"person-a","login":"customer","uid":1001,"quota":null,"sites":[{"id":"site-a","generation":2,"runtime":"","backup":`
	const suffix = `}]}`
	newest, older := strings.Repeat("a", 64), strings.Repeat("b", 64)
	valid := `{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[` +
		`{"snapshot":"` + newest + `","backed_up_at":900,"verified_at":950},` +
		`{"snapshot":"` + older + `","backed_up_at":800,"verified_at":850}]}`
	d, err := ParseDashboard([]byte(prefix+valid+suffix), "person-a")
	if err != nil {
		t.Fatal(err)
	}
	points := d.Sites["site-a"].Backup.RecoveryPoints
	if len(points) != 2 || points[0].Snapshot != newest || points[1].Snapshot != older ||
		points[0].BackedUpAt.Unix() != 900 || points[1].VerifiedAt.Unix() != 850 ||
		points[0].BackedUpAt.Location() != time.UTC {
		t.Fatalf("unexpected recovery points %+v", points)
	}
	for _, invalid := range []string{
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[]}`,
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":null}`,
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[` +
			`{"snapshot":"short","backed_up_at":900,"verified_at":950}]}`,
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[` +
			`{"snapshot":"` + newest + `","backed_up_at":900,"verified_at":950,"path":"/private"}]}`,
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[` +
			`{"snapshot":"` + newest + `","backed_up_at":900,"verified_at":850}]}`,
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[` +
			`{"snapshot":"` + newest + `","backed_up_at":900,"verified_at":950},` +
			`{"snapshot":"` + newest + `","backed_up_at":800,"verified_at":850}]}`,
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[` +
			`{"snapshot":"` + older + `","backed_up_at":800,"verified_at":850},` +
			`{"snapshot":"` + newest + `","backed_up_at":900,"verified_at":950}]}`,
		`{"backed_up_at":900,"verified_at":950,"recovery_points":[` +
			`{"snapshot":"` + newest + `","backed_up_at":900,"verified_at":950}]}`,
		`{"backed_up_at":900,"verified_at":950,"restorable":true,"recovery_points":[` +
			`{"snapshot":"` + newest + `","backed_up_at":800,"verified_at":850}]}`,
	} {
		if _, err := ParseDashboard([]byte(prefix+invalid+suffix), "person-a"); err == nil {
			t.Errorf("accepted invalid recovery points %s", invalid)
		}
	}
}
