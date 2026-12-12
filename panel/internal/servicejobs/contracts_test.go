package servicejobs

import (
	"encoding/json/v2"
	"fmt"
	"strings"
	"testing"
)

func TestReviewContract(t *testing.T) {
	// Include the full supported scope with maximum-length DNS names.
	suffix := strings.Repeat("a", 63) + "." + strings.Repeat("b", 63) + "." + strings.Repeat("c", 63) + "." + strings.Repeat("d", 57)
	review := Review{Service: "nginx", Generation: 1, Validation: "valid", Revision: strings.Repeat("a", 64), Health: "active"}
	for i := range MaxSites {
		review.Sites = append(review.Sites, fmt.Sprintf("%03d.%s", i, suffix))
	}
	wire, err := json.Marshal(review)
	if err != nil || !review.Valid() || len(review.Sites[0]) != 253 || len(wire) > MaxResponse {
		t.Fatal("maximum review does not fit the wire contract")
	}
	for _, sites := range [][]string{
		nil, append(review.Sites, "z.example"), {"a.test", "a.test"}, {"b.test", "a.test"},
		{"A.test"}, {"a.test."}, {"test"}, {"bad-."}, {"/etc/nginx"}, {"*.example"}, {"a." + review.Sites[0]},
		{strings.Repeat("a", 64) + ".test"},
	} {
		bad := review
		bad.Sites = sites
		if bad.Valid() {
			t.Fatal("accepted invalid site scope")
		}
	}
	review.Sites = []string{}
	review.Validation = "invalid"
	if review.Valid() {
		t.Fatal("invalid configuration carried an actionable revision")
	}
	review.Revision = ""
	if !review.Valid() {
		t.Fatal("empty scope or explicitly invalid configuration rejected")
	}
	wire, err = json.Marshal(review)
	if err != nil {
		t.Fatal(err)
	}
	for _, change := range [][2]string{
		{`"revision":"",`, ""}, {`"revision":""`, `"revision":null`},
		{`"sites":[]`, `"sites":null`}, {`,"sites":[]`, ""},
		{"invalid", "valid"}, {"invalid", "unknown"}, {"active", "healthy"}, {"nginx", "other"},
		{`"generation":1`, `"generation":0`}, {`"service":`, `"log":"private","service":`},
	} {
		var got Review
		if err := json.Unmarshal([]byte(strings.Replace(string(wire), change[0], change[1], 1)), &got); err == nil && got.Valid() {
			t.Errorf("accepted malformed review with replacement %q", change[1])
		}
	}
}

func TestSubmissionAndResult(t *testing.T) {
	request := Submission{Subject: "admin-one", Generation: 2, Revision: strings.Repeat("a", 64), RequestID: strings.Repeat("b", 64)}
	result := Result{Service: "nginx", State: "reloaded", RequestID: request.RequestID, Health: "active"}
	if !request.Valid() || !result.ValidFor(request) {
		t.Fatal("valid reload rejected")
	}
	for _, mutate := range []func(*Submission){
		func(s *Submission) { s.Subject = "" }, func(s *Submission) { s.Subject = "bad/user" },
		func(s *Submission) { s.Generation = 0 }, func(s *Submission) { s.Revision = strings.Repeat("A", 64) },
		func(s *Submission) { s.RequestID = strings.Repeat("b", 32) },
	} {
		bad := request
		mutate(&bad)
		if bad.Valid() {
			t.Fatal("accepted malformed submission")
		}
	}
	for _, health := range []string{"active", "stopped", "failed", "unknown"} {
		out := result
		out.Health = health
		if out.Valid() != (health == "active") {
			t.Errorf("unexpected confirmed reload for health %q", health)
		}
		out.State = "unconfirmed"
		if !out.ValidFor(request) {
			t.Errorf("lost unconfirmed health %q", health)
		}
	}
	for _, mutate := range []func(*Result){
		func(r *Result) { r.Service = "php" }, func(r *Result) { r.Health = "ready" }, func(r *Result) { r.State = "queued" },
		func(r *Result) { r.RequestID = strings.Repeat("c", 64) }, func(r *Result) { r.RequestID = "bad" },
	} {
		bad := result
		mutate(&bad)
		if bad.ValidFor(request) {
			t.Fatal("accepted unverified reload result")
		}
	}
}

func TestStartRestartComponentReviewAndResult(t *testing.T) {
	for _, component := range []string{"pureftpd", "vsftpd", "postfix", "dovecot", "opendkim", "lemper-mail-author", "crowdsec", "monit", "postgres-16-analytics"} {
		t.Run(component, func(t *testing.T) {
			for action, health := range map[Action]string{"start": "stopped", "restart": "active"} {
				operation := ComponentOperation{component, action}
				path := "/v1/components/" + component + "/" + string(action) + "/review"
				if ComponentGatewayOperation(path, true) != operation {
					t.Fatalf("%s review was not routed", action)
				}
				review := Review{Service: component, Action: action, Health: health, Boot: "unknown",
					Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64), Sites: []string{},
					Version: "1.0-1", Source: "fixture-source", Ownership: "verified", ObservedAt: "2026-12-08T00:00:00Z"}
				if !review.Valid() {
					t.Fatalf("valid %s review rejected", action)
				}
				review.Sites = []string{"unrelated.example"}
				if review.Valid() {
					t.Fatalf("%s review accepted an unrelated site", action)
				}
				result := Result{Service: component, Action: action, State: string(action) + "ed",
					Health: "active", RequestID: strings.Repeat("b", 64)}
				if !result.Valid() {
					t.Fatalf("valid %s result rejected", action)
				}
			}
			if !strings.HasPrefix(component, "postgres-") && (ComponentOperation{component, "stop"}).Valid() {
				t.Fatal("stop must require the host CLI")
			}
		})
	}
}

func TestNamedPostgresRouteAndGrant(t *testing.T) {
	operation := ComponentOperation{"postgres-16-analytics", "restart"}
	if operation.PostgresCluster() != "16/analytics" ||
		ComponentGrantOperation(operation.Grant()) != operation ||
		ComponentServiceOperation("/services/postgres-16-analytics/restart") != operation ||
		ComponentGatewayOperation(operation.GatewayPath(false), false) != operation {
		t.Fatal("the named cluster must use the same target throughout the service workflow")
	}
	for _, path := range []string{
		"/services/postgres-016-analytics/restart",
		"/services/postgres-16-analytics/enable",
		"/services/postgres-16-analytics/restart/extra",
		"/services/postgres-16-analytics/restart%2f",
	} {
		if ComponentServiceOperation(path).Valid() {
			t.Fatalf("unsupported route accepted: %s", path)
		}
	}
}

func TestModSecurityReviewAndResultAreBoundToMode(t *testing.T) {
	o := ComponentOperation{"modsec", "enforce"}
	if ComponentGrantOperation(o.Grant()) != o || ComponentGatewayOperation(o.GatewayPath(true), true) != o ||
		(ComponentOperation{"modsec", "off"}).Valid() || o.TargetWAFMode() != "On" {
		t.Fatal("unexpected ModSecurity operation routing")
	}
	review := Review{Service: "modsec", Action: "enforce", Health: "active", WAFMode: "DetectionOnly",
		Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64), Sites: []string{},
		Version: "1.0.3-1build3", Source: "libnginx-mod-http-modsecurity", Ownership: "verified",
		ObservedAt: "2026-12-11T00:00:00Z"}
	if !review.Valid() {
		t.Fatal("reviewed enforcement should be available from detection mode")
	}
	for _, mode := range []string{"", "On", "custom"} {
		bad := review
		bad.WAFMode = mode
		if bad.Valid() {
			t.Fatalf("accepted a confirmation with current mode %q", mode)
		}
	}
	result := Result{Service: "modsec", Action: "enforce", RequestID: strings.Repeat("b", 64), Health: "active"}
	for _, state := range []string{"reloaded", "reverted", "unconfirmed"} {
		result.State = state
		if !result.Valid() {
			t.Fatalf("ModSecurity result %q was rejected", state)
		}
	}
	result.State, result.Action = "reloaded", "off"
	if result.Valid() {
		t.Fatal("accepted a result for an unsupported mode")
	}
}

func TestResticPackageReceiptRequiresTheReviewedActionAndRequest(t *testing.T) {
	o := ComponentOperation{"restic", "remove"}
	id := strings.Repeat("a", 64)
	request := PackageStatusRequest{Subject: "oncall", RequestID: id}
	received, foundID := PackageReceiptOperation("/services/restic/remove/jobs/" + id)
	if received != o || foundID != id || PackageStatusOperation(o.PackageStatusPath()) != o {
		t.Fatal("package receipt routes did not preserve the operation")
	}
	result := Result{Service: "restic", Action: "remove", RequestID: id, State: "succeeded", Health: "absent"}
	if !request.Matches(result, o) {
		t.Fatal("the verified removal result was rejected")
	}
	result.Health = "active"
	if request.Matches(result, o) {
		t.Fatal("a removal receipt cannot confirm a present package")
	}
	result.Health, result.RequestID = "absent", strings.Repeat("b", 64)
	if request.Matches(result, o) {
		t.Fatal("the receipt was accepted for a different request")
	}
}

func TestModSecurityPackageUpdateImpact(t *testing.T) {
	o := ComponentOperation{"modsec", "update"}
	if !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o || PackageStatusOperation(o.PackageStatusPath()) != o {
		t.Fatal("missing ModSecurity package update route")
	}
	p := PackagePlan{Distro: "ubuntu", Release: "24.04", Arch: "arm64", Reason: "ready",
		Installed: "1.0.3-1build3", Candidate: "1.0.3-1build3",
		Changes: []PackageChange{{Name: "modsecurity-crs", Action: "update", Installed: "3.3.5-1", Candidate: "3.3.5-2", Arch: "all"}}}
	if !p.validModSecurityUpdate() || p.ModSecurityRestartsNginx() {
		t.Fatal("a CRS-only update should require a reload")
	}
	p.Changes = append(p.Changes, PackageChange{Name: "libmodsecurity3t64", Action: "update",
		Installed: "3.0.12-1", Candidate: "3.0.12-2", Arch: "arm64"})
	if !p.validModSecurityUpdate() || !p.ModSecurityRestartsNginx() {
		t.Fatal("an engine update should require a restart")
	}
	p.Changes[1].Name = "nginx"
	if p.validModSecurityUpdate() {
		t.Fatal("accepted an unrelated update")
	}
}

func TestModSecurityCRSReviewOffersOnlyTheRulesPackage(t *testing.T) {
	o := ComponentOperation{"modsec", "update-crs"}
	if !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o || PackageStatusOperation(o.PackageStatusPath()) != o ||
		o.AdapterVerb(true) != "modsec-review-update-crs" || (ComponentOperation{"restic", o.Action}).Valid() {
		t.Fatal("unexpected rules update routing")
	}
	rules := PackageChange{Name: "modsecurity-crs", Action: "update", Installed: "3.3.4-1", Candidate: "3.3.5-2", Arch: "all"}
	p := PackagePlan{Distro: "debian", Release: "12", Arch: "arm64", Installed: rules.Installed, Candidate: rules.Candidate,
		Reason: "ready", Changes: []PackageChange{rules}}
	review := Review{Service: o.Component, Action: o.Action, Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-11T00:00:00Z", Package: &p}
	if !review.Valid() || p.ModSecurityRestartsNginx() {
		t.Fatal("the rules-only update should offer a graceful reload")
	}
	for _, changes := range [][]PackageChange{
		nil,
		{rules, {Name: "libmodsecurity3", Action: "update", Installed: "3.0.12-1", Candidate: "3.0.12-2", Arch: "arm64"}},
		{{Name: rules.Name, Action: "update", Installed: rules.Installed, Candidate: "3.3.5-3", Arch: "all"}},
		{{Name: rules.Name, Action: "update", Installed: rules.Installed, Candidate: rules.Candidate, Arch: "arm64"}},
	} {
		p.Changes = changes
		if review.Valid() {
			t.Fatalf("accepted a different rules update: %#v", changes)
		}
	}
	p.Changes, p.Reason, p.Candidate = nil, "current", p.Installed
	review.Revision, review.Validation = "", "unchecked"
	if !review.Valid() {
		t.Fatal("the current rules package should have a read-only review")
	}
}

func TestModSecurityRemovalReviewOffersOnlyTheConnector(t *testing.T) {
	o := ComponentOperation{"modsec", "remove"}
	if !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o || PackageStatusOperation(o.PackageStatusPath()) != o {
		t.Fatal("missing ModSecurity connector removal route")
	}
	connector := PackageChange{Name: "libnginx-mod-http-modsecurity", Action: "remove", Installed: "1.0.3-1build3", Arch: "arm64"}
	p := PackagePlan{Distro: "ubuntu", Release: "24.04", Arch: connector.Arch, Installed: connector.Installed,
		Reason: "ready", Changes: []PackageChange{connector}}
	review := Review{Service: o.Component, Action: o.Action, Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-11T00:00:00Z", Package: &p}
	if !review.Valid() || p.ModSecurityRestartsNginx() {
		t.Fatal("connector-only removal should offer a graceful reload")
	}
	for _, operation := range [][]PackageChange{
		nil,
		{{Name: "modsecurity-crs", Action: "remove", Installed: "3.3.5-2", Arch: "all"}},
		{connector, {Name: "libmodsecurity3t64", Action: "remove", Installed: "3.0.12-1", Arch: connector.Arch}},
		{{Name: connector.Name, Action: "remove", Installed: "1.0.3-1build2", Arch: connector.Arch}},
	} {
		p.Changes = operation
		if review.Valid() {
			t.Fatalf("accepted a different removal plan: %#v", operation)
		}
	}
	p.Changes, p.Reason = nil, "in-use"
	review.Revision, review.Validation = "", "unchecked"
	if !review.Valid() {
		t.Fatal("a dependency should block a confirmation")
	}
}

func TestModSecuritySiteEnrollmentReviewIsBoundToOneVhost(t *testing.T) {
	o := ComponentOperation{"modsec", "enroll"}
	if !o.Valid() || !o.IsSiteBound() || ComponentGrantOperation(o.Grant()) != o ||
		o.AdapterVerb(true) != "modsec-review-enroll" || (ComponentOperation{"restic", o.Action}).Valid() {
		t.Fatal("unexpected site enrollment routing")
	}
	if parsed, site := ComponentSiteServiceOperation("/services/modsec/enroll/site.example"); parsed != o || site != "site.example" {
		t.Fatal("panel route did not preserve the operation and site")
	}
	for _, path := range []string{
		"/services/modsec/enroll", "/services/modsec/enroll/Site.example", "/services/modsec/enroll/site",
		"/services/restic/enroll/site.example", "/services/modsec/remove/site.example",
	} {
		if parsed, _ := ComponentSiteServiceOperation(path); parsed.Valid() {
			t.Fatalf("accepted site route %q", path)
		}
	}
	request := ReviewRequest{Subject: "oncall", Site: "site.example"}
	if !request.ValidFor(o) || (ReviewRequest{Subject: "oncall"}).ValidFor(o) ||
		request.ValidFor(ComponentOperation{"modsec", "detect"}) {
		t.Fatal("site review request was not bound to its operation")
	}
	review := Review{Service: "modsec", Action: "enroll", Generation: 1, Sites: []string{"site.example"},
		Health: "active", Validation: "valid", Revision: strings.Repeat("a", 64), ObservedAt: "2026-12-13T00:00:00Z",
		Enrollment: "absent", Ownership: "verified", Version: "1.0.3-1", Source: "libnginx-mod-http-modsecurity"}
	if !review.Valid() {
		t.Fatal("valid site enrollment review rejected")
	}
	for _, mutate := range []func(*Review){
		func(r *Review) { r.Sites = nil }, func(r *Review) { r.Sites = []string{"site.example", "other.example"} },
		func(r *Review) { r.Enrollment = "enrolled" }, func(r *Review) { r.Enrollment = "unknown" },
		func(r *Review) { r.Ownership = "external" }, func(r *Review) { r.Health = "stopped" },
		func(r *Review) { r.Revision = "" }, func(r *Review) { r.Validation = "invalid" },
		func(r *Review) { r.WAFMode = "On" }, func(r *Review) { r.Boot = "enabled" },
	} {
		bad := review
		mutate(&bad)
		if bad.Valid() {
			t.Fatal("accepted an ineligible site enrollment review")
		}
	}
	review.Pending = true
	review.Revision, review.Validation = "", "unchecked"
	if !review.Valid() {
		t.Fatal("a pending operation should have a read-only review")
	}

	submission := Submission{Subject: "oncall", Generation: 1, Revision: strings.Repeat("a", 64),
		RequestID: strings.Repeat("b", 64), Site: "site.example"}
	if !submission.ValidFor(o) {
		t.Fatal("valid site submission rejected")
	}
	for _, bad := range []Submission{
		{Subject: "oncall", Generation: 1, Revision: submission.Revision, RequestID: submission.RequestID},
		{Subject: "oncall", Generation: 1, Revision: submission.Revision, RequestID: submission.RequestID, Site: "Site.example"},
	} {
		if bad.ValidFor(o) {
			t.Fatal("accepted a site submission without a valid domain binding")
		}
	}
	result := Result{Service: "modsec", Action: "enroll", RequestID: submission.RequestID,
		State: "reloaded", Health: "active", Site: "site.example"}
	if !result.ValidFor(submission) {
		t.Fatal("valid site enrollment result rejected")
	}
	for _, state := range []string{"unconfirmed", "reverted"} {
		out := result
		out.State = state
		if !out.ValidFor(submission) {
			t.Fatalf("site result state %q rejected", state)
		}
	}
	for _, mutate := range []func(*Result){
		func(r *Result) { r.Site = "" }, func(r *Result) { r.Site = "other.example" },
		func(r *Result) { r.Health = "stopped" }, func(r *Result) { r.State = "started" },
	} {
		bad := result
		mutate(&bad)
		if bad.ValidFor(submission) {
			t.Fatal("accepted a result for a different site or state")
		}
	}
}

func TestImageMagickReviewValidatesTheWholePackageTransaction(t *testing.T) {
	pkg := PackageChange{Name: "imagemagick-6-common", Action: "update", Installed: "8:6.9.12-1",
		Candidate: "8:6.9.12-2", Arch: "all"}
	plan := &PackagePlan{Distro: "debian", Release: "12", Arch: "amd64", Installed: pkg.Installed, Candidate: pkg.Candidate,
		Reason: "ready", PHPImagick: "present", Changes: []PackageChange{pkg}}
	review := Review{Service: "imagemagick", Action: "update", Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-10T00:00:00Z", Package: plan}
	if !review.Valid() {
		t.Fatal("verified same-architecture update rejected")
	}
	for _, changes := range [][]PackageChange{
		nil,
		{pkg, pkg},
		{{Name: "libmagickwand-6.q16-6", Action: "update", Installed: "1", Candidate: "2", Arch: "arm64"}},
		{{Name: "php-imagick", Action: "remove", Installed: "1", Arch: "amd64"}},
	} {
		plan.Changes = changes
		if review.Valid() {
			t.Fatalf("accepted inconsistent ImageMagick changes: %+v", changes)
		}
	}
	plan.Changes = []PackageChange{pkg}
	review.Service = "quota"
	if review.Valid() {
		t.Fatal("accepted ImageMagick package changes for a different component")
	}
}

func TestBunReviewPinsTheNativeReleaseArchive(t *testing.T) {
	plan := PackagePlan{Distro: "debian", Release: "12", Arch: "arm64", Installed: "1.4.4", Candidate: "1.4.5",
		Reason: "ready", Archive: "bun-linux-aarch64.zip", Checksum: strings.Repeat("a", 64)}
	review := Review{Service: "bun", Action: "update", Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-10T00:00:00Z", Package: &plan}
	if !review.Valid() {
		t.Fatal("verified Bun archive was rejected")
	}
	for _, fixture := range []struct{ candidate, archive, checksum string }{
		{"1.4.5", "bun-linux-x64.zip", plan.Checksum},
		{"1.4.5", plan.Archive, ""},
		{"1.4.5-canary", plan.Archive, plan.Checksum},
		{plan.Installed, plan.Archive, plan.Checksum},
	} {
		invalid := plan
		invalid.Candidate, invalid.Archive, invalid.Checksum = fixture.candidate, fixture.archive, fixture.checksum
		review.Package = &invalid
		if review.Valid() {
			t.Fatalf("accepted inconsistent Bun archive: %+v", invalid)
		}
	}
	review.Package, review.Service = &plan, "quota"
	if review.Valid() {
		t.Fatal("accepted Bun release metadata for a different component")
	}
}

func TestNamedPostgresStopAndDisableRequireVerifiedImpact(t *testing.T) {
	for _, action := range []Action{"stop", "disable"} {
		cluster := ComponentOperation{"postgres-16-analytics", action}
		if ComponentGrantOperation(cluster.Grant()) != cluster ||
			ComponentGatewayOperation(cluster.GatewayPath(true), true) != cluster ||
			(ComponentOperation{"postgres", action}).Valid() {
			t.Fatalf("%s grant must identify the registered cluster", action)
		}
		safe := PostgresImpact{Inventory: "complete", Bindings: []string{}, Links: "clear", Clients: "idle"}
		review := Review{Service: cluster.Component, Action: action, Health: "active", Boot: "enabled",
			Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64), Sites: []string{},
			Version: "16.0-1", Source: "postgresql-16", Ownership: "verified", ObservedAt: "2026-12-10T00:00:00Z", Impact: &safe}
		if !review.Valid() {
			t.Fatalf("valid %s review rejected", action)
		}
		for _, blocked := range []*PostgresImpact{
			nil,
			{Inventory: "complete", Bindings: []string{"site:example.com"}, Links: "unchecked", Clients: "unchecked"},
			{Inventory: "complete", Bindings: []string{}, Links: "blocked", Clients: "unchecked"},
			{Inventory: "complete", Bindings: []string{}, Links: "clear", Clients: "busy"},
		} {
			review.Impact = blocked
			if review.Valid() {
				t.Fatalf("%s review accepted a revision with unverified impact", action)
			}
			if blocked != nil {
				unavailable := review
				unavailable.Revision, unavailable.Validation = "", "unchecked"
				if !unavailable.Valid() {
					t.Fatalf("rejected the %s review intended to show blockers", action)
				}
			}
		}
	}
}

func TestKnotBootReviewAndResult(t *testing.T) {
	review := Review{
		Service: "dns", Action: "disable", Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64),
		Health: "active", Boot: "enabled", Sites: []string{}, Version: "3.2.6-1", Source: "knot",
		Ownership: "verified", ObservedAt: "2026-11-29T00:00:00Z",
	}
	if !review.Valid() {
		t.Fatal("valid boot review rejected")
	}
	for _, change := range []func(*Review){
		func(r *Review) { r.Boot = "" },
		func(r *Review) { r.Boot = "enabled-runtime" },
		func(r *Review) { r.Sites = []string{"example.test"} },
		func(r *Review) { r.Pending = true },
	} {
		got := review
		change(&got)
		if got.Valid() {
			t.Errorf("accepted an actionable review with an ineligible state: %+v", got)
		}
	}
	review.Action, review.Boot, review.Health, review.Sites = "enable", "disabled", "stopped", []string{"example.test"}
	if !review.Valid() {
		t.Fatal("enabling a stopped Knot service with published zones must be reviewable")
	}
	result := Result{Service: "dns", Action: "enable", State: "enabled", Health: "stopped", Boot: "enabled", RequestID: strings.Repeat("b", 64)}
	if !result.Valid() {
		t.Fatal("confirmed activation preserving the stopped state rejected")
	}
	result.Boot = "disabled"
	if result.Valid() {
		t.Fatal("accepted a confirmed activation with the wrong boot state")
	}
}
