package inventory

import (
	"strings"
	"testing"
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
