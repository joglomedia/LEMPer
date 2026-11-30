package appjobs

import (
	"encoding/json/v2"
	"strings"
	"testing"
)

func TestCatalogWireContract(t *testing.T) {
	const site = `{"id":"site-one","kind":"site","name":"shared.test","app_type":"Website","document_root":"/srv/site-one/public","mount":"/","runtime":"static","generation":1,"revision":"","choices":[]}`
	app := `{"id":"app-desk","kind":"app","name":"shared.test","app_type":"laravel","document_root":"/srv/app-owner/desk/public","mount":"/desk","runtime":"php@8.3","generation":4,"revision":"` + strings.Repeat("a", 64) + `","choices":["php@8.4"]}`
	for _, tc := range []struct {
		name, rows string
		valid      bool
	}{
		{"empty", "", true},
		{"independent site and app", site + "," + app, true},
		{"DNS name case", strings.Replace(app, "shared.test", "Shared.Test", 1), true},
		{"prior runtime", strings.Replace(app, "php@8.3", "php@7.4", 1), true},
		{"required empty revision", strings.Replace(site, `"revision":"",`, "", 1), false},
		{"null revision", strings.Replace(site, `"revision":""`, `"revision":null`, 1), false},
		{"case variant", strings.Replace(site, `"revision":""`, `"Revision":""`, 1), false},
		{"duplicate revision", strings.Replace(site, `"revision":""`, `"revision":"","revision":""`, 1), false},
		{"unknown property", strings.Replace(site, `"revision":""`, `"revision":"","socket":"/run/private.sock"`, 1), false},
		{"noncanonical path", strings.Replace(site, "/srv/site-one/public", "/srv/site-one/../public", 1), false},
		{"mixed domain and mount", strings.Replace(app, "shared.test", "shared.test/desk", 1), false},
		{"missing choice list", strings.Replace(site, `,"choices":[]`, "", 1), false},
		{"duplicate resource", site + "," + site, false},
		{"unsupported runtime choice", strings.Replace(app, "php@8.4", "php@8.1", 1), false},
		{"current runtime as choice", strings.Replace(app, "php@8.4", "php@8.3", 1), false},
		{"unsupported app type with controls", strings.Replace(app, "laravel", `\u0000`, 1), false},
		{"only Laravel switchable", strings.Replace(app, "laravel", "custom", 1), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var result Catalog
			err := json.Unmarshal([]byte(`{"resources":[`+tc.rows+`]}`), &result, json.RejectUnknownMembers(true))
			if valid := err == nil && result.Valid(); valid != tc.valid {
				t.Errorf("catalog valid = %t, want %t (decode error %v)", valid, tc.valid, err)
			}
		})
	}
}

func TestResultRequiresConfirmedRuntimeAndMatchingApp(t *testing.T) {
	s := Submission{App: "desk", Runtime: "php@8.4"}
	for _, tc := range []struct {
		result Result
		valid  bool
	}{
		{Result{App: "desk", Runtime: "php@8.4", State: "applied"}, true},
		{Result{App: "desk", Runtime: "php@8.3", State: "applied"}, false},
		{Result{App: "desk", Runtime: "php@8.3", State: "rolled_back"}, true},
		{Result{App: "desk", Runtime: "unknown", State: "rolled_back"}, false},
		{Result{App: "desk", Runtime: "unknown", State: "recovery_required"}, true},
		{Result{App: "other", Runtime: "php@8.4", State: "applied"}, false},
	} {
		if got := tc.result.ValidFor(s); got != tc.valid {
			t.Errorf("result %#v valid = %t, want %t", tc.result, got, tc.valid)
		}
	}
}
