package main

import (
	"slices"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

func appSnapshot(t *testing.T, grants string) *inventory.Snapshot {
	t.Helper()
	s, err := inventory.Parse([]byte(`{"version":1,"subject":"tenant-one","role":"hosting","quota":"unavailable","grants":[` + grants + `]}`))
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestAppCatalogUsesIndependentCurrentGrants(t *testing.T) {
	const siteGrant = `{"id":"parent","kind":"site","name":"shared.test","generation":1,"actions":["site.read"]}`
	const appGrant = `{"id":"desk","kind":"app","name":"shared.test/desk","generation":2,"actions":["app.read"]}`
	data := appjobs.Catalog{Resources: []appjobs.Resource{
		{ID: "parent", Kind: "site", Name: "shared.test", Mount: "/", Generation: 1, DocumentRoot: "/srv/parent/public", Choices: []string{}},
		{ID: "desk", Kind: "app", Name: "shared.test", Mount: "/desk", Generation: 2, DocumentRoot: "/srv/desk/public", Revision: strings.Repeat("a", 64), Choices: []string{"php@8.4"}},
		{ID: "sibling", Kind: "app", Name: "shared.test", Mount: "/sibling", Generation: 2, DocumentRoot: "/srv/sibling/public", Choices: []string{}},
	}}
	parent := visibleApps(appSnapshot(t, siteGrant), "tenant-one", data)
	if len(parent.Resources) != 1 || parent.Resources[0].ID != "parent" {
		t.Fatal("parent site authorization exposed a separately owned mount")
	}
	app := visibleApps(appSnapshot(t, appGrant), "tenant-one", data)
	if len(app.Resources) != 1 || app.Resources[0].ID != "desk" || app.Resources[0].DocumentRoot != "/srv/desk/public" || app.Resources[0].Revision != "" || len(app.Resources[0].Choices) != 0 {
		t.Fatal("app read grant did not limit the catalog to its own read-only resource")
	}
	writable := strings.Replace(appGrant, `"app.read"`, `"app.read","app.runtime.switch"`, 1)
	snapshot := appSnapshot(t, writable)
	app = visibleApps(snapshot, "tenant-one", data)
	if len(app.Resources) != 1 || app.Resources[0].Revision == "" || !slices.Equal(app.Resources[0].Choices, []string{"php@8.4"}) {
		t.Fatal("current writable grant lost the verified choices")
	}
	if len(visibleApps(snapshot, "another-tenant", data).Resources) != 0 ||
		len(visibleApps(appSnapshot(t, strings.Replace(writable, `"generation":2`, `"generation":3`, 1)), "tenant-one", data).Resources) != 0 ||
		len(visibleApps(appSnapshot(t, strings.Replace(writable, "/desk", "/moved", 1)), "tenant-one", data).Resources) != 0 {
		t.Fatal("stale or other-subject catalog data reached the visible set")
	}
}

func TestAppSwitchRequiresPublishedReadAndSwitchAtReviewedGeneration(t *testing.T) {
	const grant = `{"id":"desk","kind":"app","name":"shared.test/desk","generation":2,"actions":["app.read","app.runtime.switch"]}`
	input := appjobs.Submission{Subject: "tenant-one", App: "desk", Generation: 2}
	if err := checkAppSwitch(appSnapshot(t, grant), input); err != nil {
		t.Fatal(err)
	}
	if err := checkAppSwitch(appSnapshot(t, strings.Replace(grant, `"generation":2`, `"generation":3`, 1)), input); err != appjobs.ErrConflict {
		t.Fatalf("stale generation returned %v", err)
	}
	for _, denied := range []string{"", strings.Replace(grant, `,"app.runtime.switch"`, "", 1),
		strings.Replace(grant, `"kind":"app","name":"shared.test/desk"`, `"kind":"site","name":"shared.test"`, 1)} {
		if strings.Contains(denied, `"kind":"site"`) {
			denied = strings.Replace(denied, `"app.read","app.runtime.switch"`, `"site.read"`, 1)
		}
		if err := checkAppSwitch(appSnapshot(t, denied), input); err != appjobs.ErrDenied {
			t.Fatalf("missing app authorization returned %v", err)
		}
	}
}
