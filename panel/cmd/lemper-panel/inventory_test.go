package main

import (
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

func TestInventoryListRequiresExactSubjectRoleAndBoundedDocument(t *testing.T) {
	const doc = `{"version":1,"subject":"customer","role":"hosting","quota":"available","grants":[]}`
	for _, test := range []struct {
		name, document, subject string
		role                    server.Role
		want                    bool
	}{
		{"enrolled", doc, "customer", server.Tenant, true},
		{"other subject", doc, "other", server.Tenant, false},
		{"other role", doc, "customer", server.Admin, false},
		{"truncated", doc[:len(doc)-1], "customer", server.Tenant, false},
		{"oversized", doc + strings.Repeat(" ", maxInventoryBytes), "customer", server.Tenant, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			if _, got := subjectSnapshot(strings.NewReader(test.document), test.role, test.subject); got != test.want {
				t.Fatalf("subjectSnapshot() = %v; want %v", got, test.want)
			}
		})
	}
}

func TestHostingMetadataRequiresCurrentSubjectGenerationAndAction(t *testing.T) {
	const primary = `{"version":1,"subject":"person-a","role":"hosting","quota":"available","grants":[
		{"id":"a","kind":"site","name":"a.test","generation":4,"actions":["site.read","site.database.read","files.list","files.download","files.write"]},
		{"id":"b","kind":"site","name":"b.test","generation":2,"actions":["site.read","site.backup.read","site.backup.restore"]},
		{"id":"c","kind":"site","name":"c.test","generation":2,"actions":["site.read"]},
		{"id":"d","kind":"site","name":"d.test","generation":2,"actions":["site.read","site.database.read","site.backup.read"]}]}`
	const companion = `{"version":1,"subject":"person-a","login":"shared","uid":1001,"quota":null,"sites":[
		{"id":"a","generation":4,"runtime":"PHP","database":"app_a","backup":{"backed_up_at":10,"verified_at":20}},
		{"id":"b","generation":2,"runtime":"","database":"app_b","backup":{"backed_up_at":10,"verified_at":20,"restorable":true}},
		{"id":"c","generation":2,"runtime":"","database":"app_c","backup":{"backed_up_at":10,"verified_at":20}},
		{"id":"d","generation":2,"runtime":""},
		{"id":"other","generation":2,"runtime":"","database":"app_other","backup":{"backed_up_at":10,"verified_at":20}}]}`
	dashboard, err := inventory.ParseDashboard([]byte(companion), "person-a")
	if err != nil {
		t.Fatal(err)
	}
	want := []server.Site{
		{ID: "a", Name: "a.test", Generation: 4, Runtime: "PHP", List: true, Download: true, Write: true, ReadDatabase: true, Database: "app_a"},
		{ID: "b", Name: "b.test", Generation: 2, ReadBackup: true, RestoreBackup: true, Backup: &inventory.SiteBackup{
			BackedUpAt: time.Unix(10, 0).UTC(), VerifiedAt: time.Unix(20, 0).UTC(), Restorable: true}},
		{ID: "c", Name: "c.test", Generation: 2},
		{ID: "d", Name: "d.test", Generation: 2, ReadDatabase: true, ReadBackup: true},
	}
	for _, tc := range []struct {
		name, document string
		want           []server.Site
	}{
		{"mixed grants and legacy row", primary, want},
		{"stale companion after generation change", strings.Replace(primary, `"generation":4`, `"generation":5`, 1), want[1:]},
		{"reassigned sites and same generations", strings.Replace(primary, "person-a", "person-b", 1), nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			snapshot, err := inventory.Parse([]byte(tc.document))
			if err != nil {
				t.Fatal(err)
			}
			got, _ := visibleSites(snapshot, dashboard)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("visible sites = %+v, want %+v", got, tc.want)
			}
		})
	}
}
