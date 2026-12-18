package inventory

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// Exercise the actual producer and consumer on both sides of a CLI-side change.
func TestRevocationAcrossSnapshots(t *testing.T) {
	dir := "testdata"
	enrollments := filepath.Join(dir, "enrollments.json")
	observed := filepath.Join(dir, "observed.json")
	updated := filepath.Join(t.TempDir(), "enrollments.json")
	update := exec.Command("jq", `(.resources[] | select(.id == "res-02")) |= (.generation += 1 | .actions = ["site.read"])`, enrollments)
	data, err := update.Output()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(updated, data, 0600); err != nil {
		t.Fatal(err)
	}

	for _, step := range []struct {
		enrollment string
		generation int32
		download   bool
	}{
		{enrollments, 2, true},
		{updated, 3, false},
	} {
		cmd := exec.Command("bash", "-ec", `source "$1"; lemper_panel_inventory "$2" "$3" person-02`, "bash",
			"../../../lib/services/panel/inventory.sh", step.enrollment, observed)
		wire, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("project: %s (%v)", wire, err)
		}
		s, err := Parse(wire)
		if err != nil {
			t.Fatal(err)
		}
		if _, ok := s.Resolve("person-02", "hosting", "res-02", "files.download", 2); ok != step.download {
			t.Fatal("stale download authorization")
		}
		if _, ok := s.Resolve("person-02", "hosting", "res-02", "files.download", step.generation); ok != step.download {
			t.Fatal("incorrect current action set")
		}
		if _, ok := s.Resolve("person-02", "hosting", "res-02", "site.read", step.generation); !ok {
			t.Fatal("lost surviving grant")
		}
	}
}

func golden(t *testing.T) map[string]json.RawMessage {
	t.Helper()
	data, err := os.ReadFile("testdata/expected.json")
	if err != nil {
		t.Fatal(err)
	}
	var subjects map[string]json.RawMessage
	if err := json.Unmarshal(data, &subjects); err != nil {
		t.Fatal(err)
	}
	return subjects
}

func TestCurrentGrant(t *testing.T) {
	fixtures := golden(t)
	for _, test := range []struct {
		subject, role, id, action string
		generation                int32
		allow                     bool
	}{
		{"person-01", "operator", "res-01", "health.read", 1, true},
		{"person-01", "hosting", "res-01", "health.read", 1, false},
		{"person-02", "hosting", "res-01", "health.read", 1, false},
		{"person-02", "hosting", "res-02", "files.download", 2, true},
		{"person-02", "hosting", "res-02", "files.download", 1, false},
		{"person-02", "hosting", "res-03", "files.download", 1, false},
		{"person-02", "hosting", "res-04", "app.read", 3, false},
		{"person-02", "hosting", "res-09", "site.read", 5, false},
		{"person-03", "hosting", "res-04", "app.read", 3, true},
		{"person-03", "hosting", "res-06", "mailbox.read", 1, true},
		{"person-03", "hosting", "res-06", "mailbox.route", 1, false},
		{"person-03", "hosting", "res-08", "zone.read", 4, true},
		{"person-02", "hosting", "res-08", "zone.read", 4, false},
	} {
		s, err := Parse(fixtures[test.subject])
		if err != nil {
			t.Fatal(err)
		}
		_, ok := s.Resolve(test.subject, test.role, test.id, test.action, test.generation)
		if ok != test.allow {
			t.Errorf("%+v: got %v", test, ok)
		}
	}
	s, err := Parse(fixtures["person-03"])
	if err != nil {
		t.Fatal(err)
	}
	quota, grants, ok := s.List("person-03", "hosting")
	if !ok || quota != "unavailable" || len(grants) != 3 || grants[0].ID != "res-04" {
		t.Fatal("incorrect resource list for hosting user")
	}
	if _, _, ok := s.List("person-02", "hosting"); ok {
		t.Fatal("listed another subject's resources")
	}
	if _, ok := s.Resolve("person-02", "hosting", "res-06", "mailbox.read", 1); ok {
		t.Fatal("accepted a snapshot for another session")
	}
	g, ok := s.Resolve("person-03", "hosting", "res-06", "mailbox.read", 1)
	if !ok || !slices.Equal(g.Aliases, []string{"team@alice.example"}) {
		t.Fatal("missing assigned alias")
	}
	g.Actions[0] = "health.read"
	if _, ok := s.Resolve("person-03", "hosting", "res-06", "health.read", 1); ok {
		t.Fatal("returned grant mutated permissions")
	}
}

func TestRejectInvalidSnapshot(t *testing.T) {
	wire := string(golden(t)["person-01"])
	for _, change := range [][2]string{
		{`"version":1`, `"version":2`},
		{`"version":1`, `"version":2,"version":1`},
		{`"version":1`, `"Version":1`},
		{`"operator"`, `"hosting"`},
		{`"generation":1`, `"generation":0`},
		{`"actions":`, `"path":"/etc","actions":`},
		{`["health.read"]`, `["files.list"]`},
		{`["health.read"]`, `null`},
	} {
		broken := strings.Replace(wire, change[0], change[1], 1)
		if broken == wire {
			t.Fatalf("test replacement missing %q", change[0])
		}
		if _, err := Parse([]byte(broken)); err == nil {
			t.Errorf("accepted %v", change)
		}
	}
	if _, err := Parse([]byte(wire + wire)); err == nil {
		t.Fatal("accepted trailing document")
	}
}

func TestLocalNginxReloadGrant(t *testing.T) {
	const health = `["health.read"]`
	const both = `["service.nginx.reload","health.read"]`
	wire := string(golden(t)["person-01"])
	current := strings.NewReplacer(health, both, `"generation":1`, `"generation":2`).Replace(wire)
	for _, tc := range []struct {
		doc        string
		generation int32
		reload     bool
	}{
		{wire, 1, false}, {current, 2, true},
	} {
		s, err := Parse([]byte(tc.doc))
		if err != nil {
			t.Fatal(err)
		}
		if _, ok := s.Resolve("person-01", "operator", "res-01", "health.read", tc.generation); !ok {
			t.Fatal("stack dashboard grant was lost")
		}
		for _, q := range []struct {
			subject, role, id string
			generation        int32
			allowed           bool
		}{
			{"person-01", "operator", "res-01", tc.generation, tc.reload},
			{"person-01", "operator", "res-01", tc.generation - 1, false},
			{"person-01", "operator", "stack-host", tc.generation, false},
			{"person-02", "operator", "res-01", tc.generation, false},
			{"person-01", "hosting", "res-01", tc.generation, false},
		} {
			if _, ok := s.Resolve(q.subject, q.role, q.id, "service.nginx.reload", q.generation); ok != q.allowed {
				t.Errorf("unexpected reload authorization for %+v", q)
			}
		}
	}
	for _, bad := range []string{
		strings.Replace(current, both, `["service.nginx.reload"]`, 1),
		strings.Replace(current, `"localhost"`, `"elsewhere"`, 1),
		strings.Replace(current, `"stack"`, `"site"`, 1),
		strings.NewReplacer(`"operator"`, `"hosting"`, `"inapplicable"`, `"unavailable"`).Replace(current),
	} {
		if _, err := Parse([]byte(bad)); err == nil {
			t.Error("parsed a mis-scoped service grant")
		}
	}
}

func TestSecurityReadGrantIsStackScoped(t *testing.T) {
	const health = `["health.read"]`
	const both = `["health.read","security.read"]`
	wire := string(golden(t)["person-01"])
	current := strings.NewReplacer(health, both, `"generation":1`, `"generation":2`).Replace(wire)
	s, err := Parse([]byte(current))
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := s.Resolve("person-01", "operator", "res-01", "security.read", 2); !ok {
		t.Fatal("security read grant was not accepted")
	}
	for _, query := range []struct {
		subject, role, action string
		generation            int32
	}{
		{"person-01", "hosting", "security.read", 2},
		{"person-02", "operator", "security.read", 2},
		{"person-01", "operator", "security.write", 2},
		{"person-01", "operator", "security.read", 1},
	} {
		if _, ok := s.Resolve(query.subject, query.role, "res-01", query.action, query.generation); ok {
			t.Errorf("accepted out-of-scope grant %+v", query)
		}
	}
}

func TestSecurityReadRequiresACompleteLocalhostHealthGrant(t *testing.T) {
	const health = `["health.read"]`
	const security = `["security.read"]`
	const both = `["health.read","security.read"]`
	for _, tc := range []struct {
		name, wire string
		accepted   bool
	}{
		{"both actions", strings.NewReplacer(health, both, `"generation":1`, `"generation":2`).Replace(string(golden(t)["person-01"])), true},
		{"security only", strings.NewReplacer(health, security, `"generation":1`, `"generation":2`).Replace(string(golden(t)["person-01"])), false},
		{"remote stack", strings.NewReplacer(health, both, `"name":"localhost"`, `"name":"remote"`).Replace(string(golden(t)["person-01"])), false},
	} {
		if _, err := Parse([]byte(tc.wire)); (err == nil) != tc.accepted {
			t.Errorf("%s: accepted = %v, want %v", tc.name, err == nil, tc.accepted)
		}
	}
}

func TestFirewallApplyRequiresReviewAndLocalhost(t *testing.T) {
	const health = `["health.read"]`
	const complete = `["health.read","security.read","firewall.review","firewall.apply"]`
	wire := strings.NewReplacer(health, complete, `"generation":1`, `"generation":2`).Replace(string(golden(t)["person-01"]))
	s, err := Parse([]byte(wire))
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := s.Resolve("person-01", "operator", "res-01", "firewall.apply", 2); !ok {
		t.Fatal("complete firewall apply grant unavailable")
	}
	for _, actions := range []string{
		`["health.read","security.read","firewall.apply"]`,
		`["health.read","firewall.review","firewall.apply"]`,
		`["security.read","firewall.review","firewall.apply"]`,
	} {
		if _, err := Parse([]byte(strings.Replace(wire, complete, actions, 1))); err == nil {
			t.Errorf("accepted incomplete firewall apply grant %s", actions)
		}
	}
	if _, err := Parse([]byte(strings.Replace(wire, `"name":"localhost"`, `"name":"remote"`, 1))); err == nil {
		t.Fatal("accepted a remote firewall apply grant")
	}
}

func TestWriteGrantRequiresCompleteSiteAccess(t *testing.T) {
	wire := string(golden(t)["person-02"])
	const read = `["site.read","files.list","files.download"]`
	for _, actions := range []string{
		`["site.read","files.list","files.download","files.write"]`,
		`["files.list","files.download","files.write"]`,
		`["site.read","files.download","files.write"]`,
		`["site.read","files.list","files.write"]`,
	} {
		s, err := Parse([]byte(strings.Replace(wire, read, actions, 1)))
		if actions == `["site.read","files.list","files.download","files.write"]` {
			if err != nil {
				t.Fatal(err)
			}
			if _, ok := s.Resolve("person-02", "hosting", "res-02", "files.write", 2); !ok {
				t.Fatal("complete write grant unavailable")
			}
		} else if err == nil {
			t.Errorf("accepted incomplete write grant %s", actions)
		}
	}
}

func TestRuntimeSwitchGrantRequiresAppRead(t *testing.T) {
	wire := string(golden(t)["person-03"])
	const read = `["app.read","files.list"]`
	const write = `["app.read","app.runtime.switch"]`
	s, err := Parse([]byte(strings.Replace(wire, read, write, 1)))
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := s.Resolve("person-03", "hosting", "res-04", "app.runtime.switch", 3); !ok {
		t.Fatal("complete runtime switch grant unavailable")
	}
	if _, err := Parse([]byte(strings.Replace(wire, read, `["app.runtime.switch"]`, 1))); err == nil {
		t.Fatal("accepted runtime switch without app.read")
	}
}

func TestSiteActionsRequireSiteRead(t *testing.T) {
	for _, action := range []string{"site.database.read", "site.database.create", "site.database.rotate", "site.database.delete", "site.database.login.delete", "site.database.export", "site.database.download", "site.database.restore", "site.backup.read", "site.app.deploy"} {
		for _, tc := range []struct {
			kind, actions string
			valid         bool
		}{
			{"site", `"site.read","` + action + `"`, true},
			{"site", `"` + action + `"`, false},
			{"site", `"files.list","` + action + `"`, false},
			{"app", `"app.read","` + action + `"`, false},
			{"directory", `"files.list","` + action + `"`, false},
		} {
			wire := `{"version":1,"subject":"tenant","role":"hosting","quota":"unavailable","grants":[{"id":"resource","name":"tenant.test","generation":1,"kind":"` +
				tc.kind + `","actions":[` + tc.actions + `]}]}`
			snapshot, err := Parse([]byte(wire))
			if (err == nil) != tc.valid {
				t.Fatalf("%s with %s: %v", tc.kind, tc.actions, err)
			}
			if tc.valid {
				if _, ok := snapshot.Resolve("tenant", "hosting", "resource", action, 1); !ok {
					t.Errorf("lost granted site action %s", action)
				}
			}
		}
	}
}

func TestBackupRestoreRequiresReadAndBackupRead(t *testing.T) {
	for _, tc := range []struct {
		actions string
		valid   bool
	}{
		{`"site.read","site.backup.read","site.backup.restore"`, true},
		{`"site.read","site.backup.restore"`, false},
		{`"site.backup.read","site.backup.restore"`, false},
		{`"site.read","site.backup.read","site.backup.restore","files.list","files.download"`, true},
	} {
		wire := `{"version":1,"subject":"tenant","role":"hosting","quota":"unavailable","grants":[{"id":"resource","name":"tenant.test","generation":1,"kind":"site","actions":[` + tc.actions + `]}]}`
		snapshot, err := Parse([]byte(wire))
		if (err == nil) != tc.valid {
			t.Fatalf("actions %s: %v", tc.actions, err)
		}
		if tc.valid {
			if _, ok := snapshot.Resolve("tenant", "hosting", "resource", "site.backup.restore", 1); !ok {
				t.Fatal("lost granted backup restore")
			}
		}
	}
	wire := `{"version":1,"subject":"tenant","role":"hosting","quota":"unavailable","grants":[{"id":"resource","name":"tenant.test","generation":1,"kind":"app","actions":["app.read","site.backup.read","site.backup.restore"]}]}`
	if _, err := Parse([]byte(wire)); err == nil {
		t.Fatal("accepted backup restore on an app grant")
	}
}

func TestZoneEditGrantRequiresReadAndIncarnation(t *testing.T) {
	wire := string(golden(t)["person-03"])
	const old = `"actions":["zone.read"]`
	pin := `"incarnation":"` + strings.Repeat("a", 32) + `",`
	edit := `"actions":["zone.read","zone.edit"]`
	for i, replacement := range []string{pin + edit, edit, pin + `"actions":["zone.edit"]`, old} {
		s, err := Parse([]byte(strings.Replace(wire, old, replacement, 1)))
		if i == 1 || i == 2 {
			if err == nil {
				t.Fatal("accepted incomplete edit grant")
			}
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		_, ok := s.Resolve("person-03", "hosting", "res-08", "zone.edit", 4)
		if ok != (i == 0) {
			t.Fatal("unexpected edit resolution")
		}
	}
}
