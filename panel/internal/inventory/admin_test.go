package inventory

import (
	"strings"
	"testing"
)

func TestAdminDashboardRequiresUnambiguousRedactedObservations(t *testing.T) {
	const doc = `{"version":1,"subject":"provider","stack":"stack-host","generation":3,"observed_at":"2026-11-29T05:06:07Z","components":[{"name":"php8.4-fpm","state":"stopped"}],"accounts":[{"login":"customer","state":"unenrolled"}],"sites":[{"domain":"example.test","owner":"","state":"unverified"}]}`
	d, err := ParseAdminDashboard([]byte(doc), "provider")
	if err != nil || d.Stack != "stack-host" || d.Generation != 3 || d.Components[0].Name != "php8.4-fpm" ||
		d.Accounts[0].State != "unenrolled" || d.Sites[0].Owner != "" {
		t.Fatal("valid administrator dashboard rejected")
	}
	for _, tc := range []struct{ name, original, replacement string }{
		{"wrong version", `"version":1`, `"version":2`},
		{"different subject", `"provider"`, `"other"`},
		{"invalid stack", `"stack-host"`, `"../stack-host"`},
		{"invalid generation", `"generation":3`, `"generation":0`},
		{"non-UTC", "07Z", "07+00:00"},
		{"fractional", "07Z", "07.012Z"},
		{"invalid date", "11-29", "02-29"},
		{"null rows", `[{"name":"php8.4-fpm","state":"stopped"}]`, "null"},
		{"unredacted field", `"generation":3`, `"generation":3,"path":"/private"`},
		{"missing row field", `"owner":"",`, ""},
		{"duplicate field", `"owner":""`, `"owner":"","owner":""`},
		{"unknown component state", `"stopped"`, `"starting"`},
		{"invalid component", `"php8.4-fpm"`, `"a/b"`},
		{"ambiguous component", `"components":[`, `"components":[{"name":"php8.4-fpm","state":"active"},`},
		{"invalid login", `"customer"`, `"user/name"`},
		{"repeated account", `"accounts":[`, `"accounts":[{"login":"customer","state":"verified"},`},
		{"unknown ownership", `"unenrolled"`, `"enabled"`},
		{"invalid domain", `"example.test"`, `"a-.example"`},
		{"ambiguous domain", `"sites":[`, `"sites":[{"domain":"EXAMPLE.test","owner":"alice","state":"verified"},`},
		{"unverified owner disclosed", `"owner":""`, `"owner":"alice"`},
		{"verified owner missing", `"unverified"`, `"verified"`},
		{"multiple documents", `"version":1`, `"version":1} {"version":1`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			data := strings.Replace(doc, tc.original, tc.replacement, 1)
			if _, err := ParseAdminDashboard([]byte(data), "provider"); err == nil {
				t.Fatal("accepted invalid dashboard")
			}
		})
	}
}

func TestStackCatalogRequiresUniqueRegisteredObservations(t *testing.T) {
	const doc = `{"version":1,"subject":"provider","stack":"stack-host","generation":3,"observed_at":"2026-11-29T05:06:07Z","components":[{"name":"php8.4-fpm","state":"active"}],"catalog":[{"name":"php","installation":"installed","ownership":"managed","units":["php8.4-fpm"]},{"name":"dns","installation":"absent","ownership":"unmarked","units":[]}],"accounts":[],"sites":[]}`
	d, err := ParseAdminDashboard([]byte(doc), "provider")
	if err != nil || len(d.Catalog) != 2 || d.Catalog[0].Units[0] != "php8.4-fpm" {
		t.Fatal("valid catalog rejected")
	}
	for _, tc := range []struct{ old, bad string }{
		{`"units":["php8.4-fpm"]`, `"units":["other.service"]`},
		{`"units":["php8.4-fpm"]`, `"units":[]`},
		{`"units":[]`, `"units":["php8.4-fpm"]`},
		{`"name":"dns"`, `"name":"php"`},
		{`"ownership":"unmarked"`, `"ownership":"other"`},
	} {
		if _, err := ParseAdminDashboard([]byte(strings.Replace(doc, tc.old, tc.bad, 1)), "provider"); err == nil {
			t.Errorf("accepted invalid catalog change %s", tc.bad)
		}
	}
}

func TestSecurityInventoryRequiresExactReadOnlyEvidence(t *testing.T) {
	const doc = `{"version":1,"subject":"provider","stack":"stack-host","generation":3,"observed_at":"2026-11-29T05:06:07Z","components":[],"accounts":[],"sites":[],"security":{"firewall_backend":"nftables","firewall_managed":"active","firewall_pending":"armed","firewall_deadline":"2026-11-29T05:08:07Z","listener_state":"complete","listeners":[{"protocol":"tcp","address":"0.0.0.0","port":22},{"protocol":"tcp","address":"::","port":443}]}}`
	d, err := ParseAdminDashboard([]byte(doc), "provider")
	if err != nil || d.Security == nil || d.Security.FirewallBackend != "nftables" ||
		d.Security.FirewallPending != "armed" || len(d.Security.Listeners) != 2 ||
		d.Security.Listeners[1].Address != "::" || d.Security.Listeners[1].Port != 443 {
		t.Fatal("valid security inventory rejected")
	}
	for _, tc := range []struct{ old, bad string }{
		{`"firewall_backend":"nftables"`, `"firewall_backend":"iptables"`},
		{`"firewall_managed":"active"`, `"firewall_managed":"enabled"`},
		{`"firewall_pending":"armed"`, `"firewall_pending":"pending"`},
		{`"firewall_deadline":"2026-11-29T05:08:07Z"`, `"firewall_deadline":"2026-11-29T05:08:07+00:00"`},
		{`"firewall_pending":"armed"`, `"firewall_pending":"none"`},
		{`"listener_state":"complete"`, `"listener_state":"partial"`},
		{`"listener_state":"complete"`, `"listener_state":"unavailable"`},
		{`{"protocol":"tcp","address":"::","port":443}`, `{"protocol":"tcp","address":"::","port":443},{"protocol":"tcp","address":"::","port":443}`},
		{`"port":443`, `"port":0`},
		{`"address":"::"`, `"address":"localhost"`},
		{`"protocol":"tcp","address":"::"`, `"protocol":"sctp","address":"::"`},
		{`"listener_state"`, `"path":"/private","listener_state"`},
		{`"security":{`, `"security":{"unexpected":true,`},
	} {
		if _, err := ParseAdminDashboard([]byte(strings.Replace(doc, tc.old, tc.bad, 1)), "provider"); err == nil {
			t.Errorf("accepted invalid security change %s", tc.bad)
		}
	}
}
