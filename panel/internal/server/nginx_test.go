package server

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

const (
	nginxPath   = "/services/nginx"
	nginxReload = "/services/nginx/reload"
)

type nginxBackend struct {
	units     map[string]servicejobs.UnitState
	review    servicejobs.Review
	reviewErr error
	reloadErr error
	state     string
	health    string
	readBy    []string
	reloads   []servicejobs.Submission
}

type phpServiceBackend struct {
	*nginxBackend
	phpReview servicejobs.Review
	starts    []servicejobs.Submission
}

type postgresServiceBackend struct {
	*nginxBackend
	reviewed []servicejobs.ComponentOperation
}

type modsecServiceBackend struct {
	*nginxBackend
}

func (*modsecServiceBackend) ComponentReview(_ context.Context, o servicejobs.ComponentOperation, _ string) (servicejobs.Review, error) {
	return servicejobs.Review{Service: "modsec", Action: o.Action, Generation: 4, Sites: []string{},
		Health: "active", Validation: "valid", Revision: strings.Repeat("a", 64), ObservedAt: observedAt,
		WAFMode: "DetectionOnly", Ownership: "verified", Version: "1.0.3-1build3", Source: "libnginx-mod-http-modsecurity"}, nil
}

func (*modsecServiceBackend) ComponentSubmit(context.Context, servicejobs.ComponentOperation, servicejobs.Submission) (servicejobs.Result, error) {
	return servicejobs.Result{}, servicejobs.ErrUnavailable
}

type modsecSiteBackend struct {
	*nginxBackend
	review   servicejobs.Review
	reviewed []servicejobs.ComponentOperation
	sites    []string
	submits  []servicejobs.Submission
}

func (*modsecSiteBackend) ComponentReview(context.Context, servicejobs.ComponentOperation, string) (servicejobs.Review, error) {
	return servicejobs.Review{}, servicejobs.ErrDenied
}

func (*modsecSiteBackend) ComponentSubmit(context.Context, servicejobs.ComponentOperation, servicejobs.Submission) (servicejobs.Result, error) {
	return servicejobs.Result{}, servicejobs.ErrDenied
}

func (b *modsecSiteBackend) ComponentSiteReview(_ context.Context, o servicejobs.ComponentOperation, site, _ string) (servicejobs.Review, error) {
	b.reviewed = append(b.reviewed, o)
	b.sites = append(b.sites, site)
	review := b.review
	review.Service, review.Action, review.Sites = o.Component, o.Action, []string{site}
	return review, nil
}

func (b *modsecSiteBackend) ComponentSiteSubmit(_ context.Context, o servicejobs.ComponentOperation, site string, input servicejobs.Submission) (servicejobs.Result, error) {
	b.submits = append(b.submits, input)
	return servicejobs.Result{Service: o.Component, Action: o.Action, RequestID: input.RequestID,
		State: "reloaded", Health: "active", Site: site}, nil
}

func TestModSecurityReviewUsesTheModeGrant(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	_, dashboard, nginx := nginxFixture(t, store)
	dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: "modsec", Installation: "installed", Ownership: "managed"}}
	dashboard.ServiceActions = []string{"service.modsec.enforce"}
	h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, &modsecServiceBackend{nginx})
	if err != nil {
		t.Fatal(err)
	}
	const enforce = "/services/modsec/enforce"
	requireResponse(t, getAccess(h, "/services/modsec/", session), 200, "Enforce rules", enforce)
	requireResponse(t, getAccess(h, enforce, session), 200, "Configured mode", "Detection only", "Proposed mode",
		"Enforcement", "Enforce rules")
	requireResponse(t, getAccess(h, "/services/modsec/detect", session), 403)
	requireResponse(t, getAccess(h, "/services/modsec/off", session), 404)
}

func TestModSecuritySiteEnrollmentUsesOneRegisteredVhost(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const chooser, sitePath = "/services/modsec/enrollment", "/services/modsec/enroll/site.example"
		store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
		_, dashboard, nginx := nginxFixture(t, store)
		dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: "modsec", Installation: "installed", Ownership: "managed"}}
		dashboard.Sites = []inventory.AdminSite{
			{Domain: "site.example", Owner: "alice", State: "active"},
			{Domain: "other.test", Owner: "bob", State: "active"},
		}
		backend := &modsecSiteBackend{nginxBackend: nginx, review: servicejobs.Review{
			Service: "modsec", Action: "enroll", Generation: 4, Revision: strings.Repeat("a", 64),
			Validation: "valid", Health: "active", Version: "1.0.3-1build3",
			Source: "libnginx-mod-http-modsecurity", Ownership: "verified", Enrollment: "absent", ObservedAt: observedAt,
		}}
		h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
			func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, backend)
		if err != nil {
			t.Fatal(err)
		}
		invite, secret, err := store.Issue(operatorID, false)
		if err != nil {
			t.Fatal(err)
		}
		code := func() string { return authenticatorCode(t, secret, time.Now().Unix()/30) }
		if err := store.Redeem(operatorID, invite, firstPassword, code()); err != nil {
			t.Fatal(err)
		}
		time.Sleep(time.Minute)
		token, err := store.Login(operatorID, firstPassword, code())
		if err != nil {
			t.Fatal(err)
		}
		session := &http.Cookie{Name: "__Host-lemper-admin-session", Value: token}
		requireResponse(t, getAccess(h, chooser, session), 403)
		if strings.Contains(getAccess(h, "/services/modsec/", session).Body.String(), chooser) {
			t.Fatal("the stack offered enrollment without an enrollment grant")
		}
		dashboard.ServiceActions = []string{"service.modsec.enroll"}
		requireResponse(t, getAccess(h, "/services/modsec/", session), 200, `href="`+chooser+`"`)
		requireResponse(t, getAccess(h, chooser, session), 200, "Enroll a virtual host", "site.example", "other.test",
			"/services/modsec/enroll/site.example", "Review enrollment")
		if strings.Contains(getAccess(h, chooser, session).Body.String(), "/services/modsec/unenroll/site.example") {
			t.Fatal("the chooser offered unenrollment without its grant")
		}
		page := getAccess(h, sitePath, session)
		requireResponse(t, page, 200, "Site enrollment review", "Not enrolled", "site.example",
			`action="/services/modsec/enroll/site.example"`, `name="request_id"`, "Enroll site")
		requireResponse(t, getAccess(h, "/services/modsec/enroll/missing.example", session), 403)
		requireResponse(t, getAccess(h, "/services/modsec/enroll", session), 403)
		form := dnsFields(t, page, sitePath)
		csrf := responseCookie(t, page, Admin, "csrf")
		time.Sleep(time.Minute)
		form.Set("totp", code())
		requireResponse(t, sendAccess(h, formRequest(sitePath, form.Encode()), session, csrf), 200,
			`data-state="reloaded"`, "Site ModSecurity enrollment updated")
		if len(backend.reviewed) != 1 || backend.reviewed[0] != (servicejobs.ComponentOperation{Component: "modsec", Action: "enroll"}) ||
			len(backend.sites) != 1 || backend.sites[0] != "site.example" {
			t.Fatal("the gateway reviewed a different operation or site")
		}
		want := servicejobs.Submission{Subject: operatorID, Generation: 4, Revision: strings.Repeat("a", 64),
			RequestID: form.Get("request_id"), Site: "site.example"}
		if len(backend.submits) != 1 || backend.submits[0] != want {
			t.Fatal("the gateway did not receive the reviewed site-bound submission")
		}
	})
}

type packageServiceBackend struct {
	*nginxBackend
	statusRequests []servicejobs.PackageStatusRequest
	state          string
	health         string
}

func (*packageServiceBackend) ComponentReview(_ context.Context, o servicejobs.ComponentOperation, _ string) (servicejobs.Review, error) {
	plan := &servicejobs.PackagePlan{Distro: "ubuntu", Release: "24.04", Arch: "arm64", Candidate: "0.16.4", Reason: "ready"}
	if o.Component == "imagemagick" {
		plan.Candidate, plan.PHPImagick = "8:6.9.12-1", "present"
		plan.Changes = []servicejobs.PackageChange{
			{Name: "imagemagick-6-common", Action: "install", Candidate: plan.Candidate, Arch: "all"},
			{Name: "imagemagick", Action: "install", Candidate: plan.Candidate, Arch: "arm64"},
		}
	}
	if o.Component == "bun" {
		plan.Candidate, plan.Archive, plan.Checksum = "1.4.5", "bun-linux-aarch64.zip", strings.Repeat("b", 64)
	}
	if o.Component == "modsec" {
		plan.Candidate = "1.0.3-1build3"
		plan.Changes = []servicejobs.PackageChange{
			{Name: "libnginx-mod-http-modsecurity", Action: "install", Candidate: plan.Candidate, Arch: "arm64"},
			{Name: "modsecurity-crs", Action: "install", Candidate: "3.3.5-2", Arch: "all"},
		}
		if o.Action == "update" {
			plan.Installed = "1.0.3-1build2"
			plan.Changes = []servicejobs.PackageChange{
				{Name: "libnginx-mod-http-modsecurity", Action: "update", Installed: plan.Installed, Candidate: plan.Candidate, Arch: "arm64"},
			}
		}
		if o.Action == "update-crs" {
			plan.Installed, plan.Candidate = "3.3.4-1", "3.3.5-2"
			plan.Changes = []servicejobs.PackageChange{
				{Name: "modsecurity-crs", Action: "update", Installed: plan.Installed, Candidate: plan.Candidate, Arch: "all"},
			}
		}
		if o.Action == "remove" {
			plan.Installed, plan.Candidate = plan.Candidate, ""
			plan.Changes = []servicejobs.PackageChange{
				{Name: "libnginx-mod-http-modsecurity", Action: "remove", Installed: plan.Installed, Arch: "arm64"},
			}
		}
	}
	return servicejobs.Review{Service: o.Component, Action: o.Action, Generation: 4, Sites: []string{},
		Health: "unknown", Validation: "valid", Revision: strings.Repeat("a", 64), ObservedAt: observedAt,
		Package: plan}, nil
}

func (*packageServiceBackend) ComponentSubmit(context.Context, servicejobs.ComponentOperation, servicejobs.Submission) (servicejobs.Result, error) {
	return servicejobs.Result{}, servicejobs.ErrUnavailable
}

func (b *packageServiceBackend) PackageStatus(_ context.Context, o servicejobs.ComponentOperation, input servicejobs.PackageStatusRequest) (servicejobs.Result, error) {
	b.statusRequests = append(b.statusRequests, input)
	return servicejobs.Result{Service: o.Component, Action: o.Action, RequestID: strings.Repeat("b", 64),
		State: b.state, Health: b.health}, nil
}

func TestPackageReviewAndReceiptAreActionScoped(t *testing.T) {
	for _, fixture := range []struct{ name, title, other, data string }{
		{"restic", "Restic", "quota", "Backup repositories"},
		{"quota", "Quota tools", "restic", "Hosting plans, account data"},
		{"imagemagick", "ImageMagick", "quota", "ImageMagick policy"},
		{"bun", "Bun", "quota", "Bun configuration, caches"},
		{"modsec", "ModSecurity", "quota", "Nginx site configuration"},
		{"fail2ban", "Fail2ban", "quota", "SSH protection configuration"},
		{"monit", "Monit", "quota", "Monit configuration"},
		{"crowdsec", "CrowdSec", "quota", "CrowdSec configuration"},
	} {
		t.Run(fixture.name, func(t *testing.T) {
			service := "/services/" + fixture.name
			install := service + "/install"
			store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
			session := stackSession(t, store, Admin)
			_, dashboard, nginx := nginxFixture(t, store)
			dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: fixture.name, Installation: "absent"}, {Name: fixture.other}}
			dashboard.ServiceActions = []string{"service." + fixture.name + ".install"}
			backend := &packageServiceBackend{nginxBackend: nginx, state: "running", health: "unknown"}
			h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
				func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, backend)
			if err != nil {
				t.Fatal(err)
			}
			requireResponse(t, getAccess(h, service+"/", session), 200, `href="`+install+`"`)
			requireResponse(t, getAccess(h, install, session), 200, fixture.title, fixture.data, "Package review", "Latest job")
			if fixture.name == "imagemagick" {
				requireResponse(t, getAccess(h, install, session), 200,
					"APT package changes", "imagemagick-6-common", "8:6.9.12-1", "PHP Imagick", "Detected on this host")
			}
			if fixture.name == "bun" {
				requireResponse(t, getAccess(h, install, session), 200,
					"Official Bun releases", "1.4.5", "bun-linux-aarch64.zip", "Published SHA-256")
			}
			if fixture.name == "modsec" {
				requireResponse(t, getAccess(h, install, session), 200,
					"APT package changes", "libnginx-mod-http-modsecurity", "modsecurity-crs", "detection-only policy")
			}
			if fixture.name == "monit" {
				requireResponse(t, getAccess(h, install, session), 200,
					"loopback-only authenticated monitoring", "Monit configuration")
			}
			if fixture.name != "fail2ban" && fixture.name != "monit" {
				requireResponse(t, getAccess(h, service+"/remove/jobs", session), 403)
			}
			requireRedirect(t, getAccess(h, install+"/jobs"), "/login")
			requireResponse(t, getAccess(h, "/services/"+fixture.other+"/install/jobs", session), 403)
			requireResponse(t, getAccess(h, install+"/jobs/invalid", session), 404)
			requireResponse(t, getAccess(h, install+"/jobs", session), 200, "Package job running", "Refresh job status")
			want := servicejobs.PackageStatusRequest{Subject: operatorID}
			if len(backend.statusRequests) != 1 || backend.statusRequests[0] != want {
				t.Fatalf("unexpected receipt lookups: %#v", backend.statusRequests)
			}
			backend.state, backend.health = "succeeded", "active"
			requireResponse(t, getAccess(h, install+"/jobs", session), 200, fixture.title+" package operation completed")
			api := "/api/v1" + install + "/jobs/"
			requireResponse(t, getAccess(h, api+strings.Repeat("b", 64), session), 200, `"state":"succeeded"`)
			requireResponse(t, getAccess(h, api+strings.Repeat("c", 64), session), 503)
			requireResponse(t, getAccess(h, api+"invalid", session), 404)
		})
	}
}

func TestModSecurityPackageUpdateReviewsNginxRestart(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	_, dashboard, nginx := nginxFixture(t, store)
	dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: "modsec", Installation: "installed", Ownership: "managed"}}
	dashboard.ServiceActions = []string{"service.modsec.update"}
	backend := &packageServiceBackend{nginxBackend: nginx, state: "running", health: "unknown"}
	h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	const update = "/services/modsec/update"
	requireResponse(t, getAccess(h, "/services/modsec/", session), 200, "Update", update)
	requireResponse(t, getAccess(h, update, session), 200, "ModSecurity", "APT package changes", "1.0.3-1build2", "1.0.3-1build3",
		"restarts Nginx", "briefly unavailable")
	requireResponse(t, getAccess(h, update+"/jobs", session), 200, "Package job running")
	requireResponse(t, getAccess(h, "/services/modsec/install", session), 403)
}

func TestModSecurityCRSUpdateHasItsOwnGrantAndReceipt(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	_, dashboard, nginx := nginxFixture(t, store)
	dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: "modsec", Installation: "installed", Ownership: "managed"}}
	dashboard.ServiceActions = []string{"service.modsec.update-crs"}
	backend := &packageServiceBackend{nginxBackend: nginx, state: "succeeded", health: "active"}
	h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	const rules = "/services/modsec/update-crs"
	requireResponse(t, getAccess(h, "/services/modsec/", session), 200, "Update OWASP CRS", rules)
	requireResponse(t, getAccess(h, rules, session), 200, "Installed CRS version", "3.3.4-1", "3.3.5-2", "modsecurity-crs",
		"graceful Nginx reload", "ModSecurity policy, CRS setup")
	requireResponse(t, getAccess(h, rules+"/jobs", session), 200, "ModSecurity package operation completed")
	requireResponse(t, getAccess(h, "/services/modsec/update", session), 403)
}

func TestModSecurityRemoveConnectorHasItsOwnGrantAndReceipt(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	_, dashboard, nginx := nginxFixture(t, store)
	dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: "modsec", Installation: "installed", Ownership: "managed"}}
	dashboard.ServiceActions = []string{"service.modsec.remove"}
	backend := &packageServiceBackend{nginxBackend: nginx, state: "succeeded", health: "absent"}
	h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	const remove = "/services/modsec/remove"
	requireResponse(t, getAccess(h, "/services/modsec/", session), 200, "Remove connector", remove)
	requireResponse(t, getAccess(h, remove, session), 200, "libnginx-mod-http-modsecurity", "graceful Nginx reload",
		"ModSecurity engine, CRS, policy files, and audit logs")
	requireResponse(t, getAccess(h, remove+"/jobs", session), 200, "ModSecurity package operation completed")
	requireResponse(t, getAccess(h, "/services/modsec/update", session), 403)
}

func (b *postgresServiceBackend) ComponentReview(_ context.Context, operation servicejobs.ComponentOperation, _ string) (servicejobs.Review, error) {
	b.reviewed = append(b.reviewed, operation)
	review := servicejobs.Review{
		Service: operation.Component, Action: operation.Action, Generation: 4,
		Revision: strings.Repeat("d", 64), Validation: "valid", Health: "stopped", Sites: []string{},
		Version: "16.15-1", Source: "postgresql-16", Boot: "enabled-runtime", Ownership: "verified", ObservedAt: observedAt,
	}
	if operation.Action == "disable" {
		review.Boot, review.Health, review.Validation, review.Revision = "enabled", "active", "unchecked", ""
		review.Impact = &servicejobs.PostgresImpact{
			Inventory: "complete", Bindings: []string{"site:analytics.example"}, Links: "unchecked", Clients: "unchecked",
		}
	}
	return review, nil
}

func (*postgresServiceBackend) ComponentSubmit(context.Context, servicejobs.ComponentOperation, servicejobs.Submission) (servicejobs.Result, error) {
	return servicejobs.Result{}, servicejobs.ErrUnavailable
}

func TestNamedPostgresControlsRequireTheClusterGrant(t *testing.T) {
	const (
		start   = "/services/postgres-16-analytics/start"
		sibling = "/services/postgres-16-main/start"
	)
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	_, dashboard, nginx := nginxFixture(t, store)
	dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: "postgres", Installation: "installed", Ownership: "managed", Units: []string{"postgresql@16-analytics"}}}
	dashboard.Components = []inventory.AdminComponent{{Name: "postgresql@16-analytics", State: "active"}}
	nginx.units = map[string]servicejobs.UnitState{"postgresql@16-analytics": {Health: "stopped"}}
	dashboard.ServiceActions = []string{"service.postgres-16-analytics.start"}
	backend := &postgresServiceBackend{nginxBackend: nginx}
	h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	stack := getAccess(h, "/services/postgres/", session)
	requireResponse(t, stack, 200, `href="/services/postgres-16-analytics/start"`, "Start 16/analytics")
	if strings.Contains(stack.Body.String(), sibling) {
		t.Fatal("the stack offered an action on the sibling cluster")
	}
	requireResponse(t, getAccess(h, sibling, session), 403)
	requireResponse(t, getAccess(h, start, session), 200, "PostgreSQL 16/analytics", `action="/services/postgres-16-analytics/start"`)
	if len(backend.reviewed) != 1 || backend.reviewed[0].PostgresCluster() != "16/analytics" {
		t.Fatal("the service gateway received a review for the wrong cluster")
	}
	const disable = "/services/postgres-16-analytics/disable"
	requireResponse(t, getAccess(h, disable, session), 403)
	dashboard.ServiceActions = append(dashboard.ServiceActions, "service.postgres-16-analytics.disable")
	page := getAccess(h, disable, session)
	requireResponse(t, page, 200, "site:analytics.example", "Move or retire the listed workloads")
	if strings.Contains(page.Body.String(), `action="/services/postgres-16-analytics/disable"`) {
		t.Fatal("the cluster had a workload but the page offered boot deactivation")
	}
}

func (b *phpServiceBackend) PHPReview(_ context.Context, _ servicejobs.PHPService, _ servicejobs.PHPAction, _ string) (servicejobs.Review, error) {
	return b.phpReview, nil
}

func (b *phpServiceBackend) PHPSubmit(_ context.Context, service servicejobs.PHPService, action servicejobs.PHPAction, input servicejobs.Submission) (servicejobs.Result, error) {
	b.starts = append(b.starts, input)
	result := servicejobs.Result{Service: string(service), Action: action.WireAction(), Health: "active", RequestID: input.RequestID}
	switch action {
	case servicejobs.PHPStart:
		result.State = "started"
	case servicejobs.PHPStop:
		result.State, result.Health = "stopped", "stopped"
	case servicejobs.PHPRestart:
		result.State = "restarted"
	case servicejobs.PHPEnable:
		result.State, result.Boot = "enabled", "enabled"
	case servicejobs.PHPDisable:
		result.State, result.Boot = "disabled", "disabled"
	}
	return result, nil
}

func TestPHPStartUsesItsOwnGrantAndReview(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const reviewPath, startPath = "/services/php-fpm", "/services/php-fpm/start"
		store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
		_, dashboard, nginx := nginxFixture(t, store)
		b := &phpServiceBackend{nginxBackend: nginx, phpReview: servicejobs.Review{
			Service: "php83", Generation: 4, Revision: strings.Repeat("d", 64), Validation: "valid", Health: "stopped",
			Sites: []string{"first.test"}, Version: "8.3.6-0ubuntu1", Source: "php8.3", Boot: "enabled",
			Ownership: "verified", ObservedAt: observedAt,
		}}
		h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
			func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, b)
		if err != nil {
			t.Fatal(err)
		}
		invite, secret, err := store.Issue(operatorID, false)
		if err != nil {
			t.Fatal(err)
		}
		code := func() string { return authenticatorCode(t, secret, time.Now().Unix()/30) }
		if err := store.Redeem(operatorID, invite, firstPassword, code()); err != nil {
			t.Fatal(err)
		}
		time.Sleep(time.Minute)
		token, err := store.Login(operatorID, firstPassword, code())
		if err != nil {
			t.Fatal(err)
		}
		session := &http.Cookie{Name: "__Host-lemper-admin-session", Value: token}
		requireResponse(t, getAccess(h, reviewPath, session), 403)
		dashboard.ServiceActions = []string{"service.php83.start", "service.php84.start"}
		dashboard.Catalog = []inventory.AdminCatalogEntry{{Name: "php", Installation: "installed", Ownership: "managed", Units: []string{"php8.3-fpm"}}}
		dashboard.Components = []inventory.AdminComponent{{Name: "php8.3-fpm", State: "active"}}
		nginx.units = map[string]servicejobs.UnitState{"php8.3-fpm": {Health: "stopped"}}
		requireResponse(t, getAccess(h, "/services/php/", session), 200, `href="/services/php-fpm/8.3/"`)
		requireResponse(t, getAccess(h, "/services/php-fpm/8.3/", session), 200, `href="/services/php-fpm"`)
		page := getAccess(h, reviewPath, session)
		requireResponse(t, page, 200, "8.3.6-0ubuntu1", "first.test", "Boot activation", `action="/services/php-fpm/start"`)
		form := dnsFields(t, page, startPath)
		csrf := responseCookie(t, page, Admin, "csrf")
		time.Sleep(time.Minute)
		form.Set("totp", code())
		requireResponse(t, sendAccess(h, formRequest(nginxReload, form.Encode()), session, csrf), 403)
		requireResponse(t, getAccess(h, "/services/php-fpm/8.4/start", session, csrf), 503)
		requireResponse(t, sendAccess(h, formRequest("/services/php-fpm/8.4/start", form.Encode()), session, csrf), 403)
		requireResponse(t, getAccess(h, "/services/php-fpm/8.1/start", session, csrf), 404)
		requireResponse(t, sendAccess(h, formRequest(startPath, form.Encode()), session, csrf), 200, "PHP 8.3 FPM started")
		if len(b.starts) != 1 || len(b.reloads) != 0 || b.starts[0].Subject != operatorID {
			t.Fatal("the browser request reached the wrong service or actor")
		}
		b.phpReview.Service = "php84"
		const start84 = "/services/php-fpm/8.4/start"
		page = getAccess(h, start84, session, csrf)
		requireResponse(t, page, 200, "PHP 8.4 FPM", `action="/services/php-fpm/8.4/start"`)
		form = dnsFields(t, page, start84)
		time.Sleep(time.Minute)
		form.Set("totp", code())
		requireResponse(t, sendAccess(h, formRequest(start84, form.Encode()), session, csrf), 200, "PHP 8.4 FPM started")
		b.phpReview.Service = "php83"
		const restartPath, enablePath, disablePath = "/services/php-fpm/restart", "/services/php-fpm/enable", "/services/php-fpm/disable"
		requireResponse(t, getAccess(h, restartPath, session), 403)
		dashboard.ServiceActions = []string{"service.php83.restart", "service.php83.enable", "service.php83.disable"}
		nginx.units["php8.3-fpm"] = servicejobs.UnitState{Health: "active", Boot: "enabled"}
		requireResponse(t, getAccess(h, "/services/php-fpm/8.3/", session), 200, `href="/services/php-fpm/restart"`)
		b.phpReview.Action, b.phpReview.Health = servicejobs.PHPRestart, "active"
		page = getAccess(h, restartPath, session, csrf)
		requireResponse(t, page, 200, "PHP requests across its pools may be interrupted", `action="/services/php-fpm/restart"`)
		form = dnsFields(t, page, restartPath)
		time.Sleep(time.Minute)
		form.Set("totp", code())
		requireResponse(t, sendAccess(h, formRequest(disablePath, form.Encode()), session, csrf), 403)
		requireResponse(t, sendAccess(h, formRequest(restartPath, form.Encode()), session, csrf), 200, "PHP 8.3 FPM restarted")
		b.phpReview.Action, b.phpReview.Validation = servicejobs.PHPDisable, "unchecked"
		revision := b.phpReview.Revision
		b.phpReview.Revision = ""
		page = getAccess(h, disablePath, session, csrf)
		requireResponse(t, page, 200, "first.test", "The listed sites use this PHP branch")
		if strings.Contains(page.Body.String(), `action="/services/php-fpm/disable"`) {
			t.Fatal("the review offered disable while an enabled site uses PHP-FPM")
		}
		b.phpReview.Sites, b.phpReview.Revision = []string{}, revision
		page = getAccess(h, disablePath, session, csrf)
		requireResponse(t, page, 200, "current running state stays the same", `action="/services/php-fpm/disable"`)
		form = dnsFields(t, page, disablePath)
		time.Sleep(time.Minute)
		form.Set("totp", code())
		requireResponse(t, sendAccess(h, formRequest(enablePath, form.Encode()), session, csrf), 403)
		requireResponse(t, sendAccess(h, formRequest(disablePath, form.Encode()), session, csrf), 200, "PHP 8.3 FPM disabled at boot")
		const stopPath = "/services/php-fpm/stop"
		requireResponse(t, getAccess(h, stopPath, session), 403)
		dashboard.ServiceActions = append(dashboard.ServiceActions, "service.php83.stop")
		b.phpReview.Action, b.phpReview.Validation = servicejobs.PHPStop, "valid"
		page = getAccess(h, stopPath, session, csrf)
		requireResponse(t, page, 200, "Stop PHP 8.3 FPM", "Stopping PHP-FPM", `action="/services/php-fpm/stop"`)
		form = dnsFields(t, page, stopPath)
		time.Sleep(time.Minute)
		form.Set("totp", code())
		requireResponse(t, sendAccess(h, formRequest(stopPath, form.Encode()), session, csrf), 200, "PHP 8.3 FPM stopped")
	})
}

func (b *nginxBackend) Review(_ context.Context, subject string) (servicejobs.Review, error) {
	b.readBy = append(b.readBy, subject)
	return b.review, b.reviewErr
}

func (b *nginxBackend) Reload(_ context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
	b.reloads = append(b.reloads, input)
	return servicejobs.Result{Service: "nginx", State: b.state, Health: b.health, RequestID: input.RequestID}, b.reloadErr
}

func nginxFixture(t *testing.T, store *auth.Store) (http.Handler, *inventory.AdminDashboard, *nginxBackend) {
	t.Helper()
	d := &inventory.AdminDashboard{Stack: "enrolled-instance", Subject: operatorID, Generation: 4, CanReloadNginx: true, ObservedAt: observedAt}
	b := &nginxBackend{
		review: servicejobs.Review{Service: "nginx", Generation: 4, Revision: strings.Repeat("d", 64),
			Validation: "valid", Health: "active", Sites: []string{"first.test", "second.test"}},
		state: "reloaded", health: "active",
	}
	h, err := NewAdminServicesHandler(store, func(s string) bool { return s == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return d, nil }, nil, nil, b)
	if err != nil {
		t.Fatal(err)
	}
	return h, d, b
}

func TestNginxReviewAccess(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	h, d, b := nginxFixture(t, store)
	tenant := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	tenantCookie := stackSession(t, tenant, Tenant)
	tenantWeb := accessFor(t, Tenant, tenant, func(string) bool { return true })
	requireResponse(t, getAccess(tenantWeb, nginxPath, tenantCookie), 404)
	requireResponse(t, sendAccess(tenantWeb, formRequest(nginxReload, ""), tenantCookie), 404)
	requireRedirect(t, getAccess(h, nginxPath), "/login")
	requireRedirect(t, getAccess(h, nginxPath, tenantCookie), "/login")
	requireRedirect(t, getAccess(h, nginxPath, &http.Cookie{Name: session.Name, Value: tenantCookie.Value}), "/login")
	requireResponse(t, sendAccess(h, formRequest(nginxReload, "")), 401)
	requireResponse(t, getAccess(h, nginxReload, session), 405)
	requireResponse(t, sendAccess(h, formRequest(nginxPath, ""), session), 405)
	requireResponse(t, getAccess(h, nginxPath+"?subject=someone", session), 400)
	requireResponse(t, sendAccess(h, httptest.NewRequest("GET", panelOrigin+nginxPath, strings.NewReader("unit=other")), session), 400)

	d.CanReloadNginx = false
	stack := getAccess(h, "/stack", session)
	requireResponse(t, stack, 200, "Stack overview")
	if strings.Contains(stack.Body.String(), nginxPath) {
		t.Fatal("health-only overview offered a service control")
	}
	denied := getAccess(h, nginxPath, session)
	requireResponse(t, denied, 403)
	if strings.Contains(denied.Body.String(), nginxPath) {
		t.Fatal("a denied operator was offered the Nginx control")
	}
	if len(b.readBy) != 0 {
		t.Fatal("unsigned or unauthorized request reached the service gateway")
	}
	d.CanReloadNginx = true
	b.reviewErr = fmt.Errorf("private diagnostic: %w", servicejobs.ErrUnavailable)
	d.Catalog = []inventory.AdminCatalogEntry{{Name: "nginx", Installation: "installed", Ownership: "managed", Units: []string{"nginx"}}}
	d.Components = []inventory.AdminComponent{{Name: "nginx", State: "active"}}
	b.units = map[string]servicejobs.UnitState{"nginx": {Health: "active"}}
	requireResponse(t, getAccess(h, "/stack", session), 200, `href="/services/nginx/"`, "Manage")
	requireResponse(t, getAccess(h, "/services/nginx/", session), 200, `href="/services/nginx"`)
	if len(b.readBy) != 0 {
		t.Fatal("stack overview contacted the service gateway")
	}
	failed := getAccess(h, nginxPath, session)
	requireResponse(t, failed, 503, "temporarily unavailable")
	if strings.Contains(failed.Body.String(), "private diagnostic") {
		t.Fatal("unavailable review exposed a diagnostic")
	}
	b.reviewErr = nil
	page := getAccess(h, nginxPath, session)
	requireResponse(t, page, 200, `src="/assets/lemper-logo.svg"`, `href="/stack"`, "Configuration validation", "Current health",
		"first.test", "second.test", "other listeners and virtual hosts", `action="/services/nginx/reload"`, `name="totp"`)
	requireMatchingHead(t, h, nginxPath, page, session)
	if page.Header().Get("Cache-Control") != "no-store" || page.Header().Get("Referrer-Policy") != "same-origin" ||
		!strings.Contains(page.Header().Get("Content-Security-Policy"), "form-action 'self'") {
		t.Fatal("review lacked private form headers")
	}
	for _, actor := range b.readBy {
		if actor != operatorID {
			t.Fatal("review used a different actor than the signed-in administrator")
		}
	}
}

func TestNginxBlockedReviews(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	h, _, b := nginxFixture(t, store)
	b.review.Sites = []string{}
	for _, tc := range []struct {
		validation, health, revision string
		status                       int
		message                      string
	}{
		{"invalid", "active", "", 200, "Fix the configuration"},
		{"unchecked", "stopped", "", 200, "Stopped"},
		{"unchecked", "failed", "", 200, "Failed"},
		{"unchecked", "unknown", "", 200, "Unknown"},
		{"valid", "stopped", b.review.Revision, 503, "unavailable"},
		{"invalid", "active", "/private-secret-fixture", 503, "unavailable"},
	} {
		b.review.Validation, b.review.Health, b.review.Revision = tc.validation, tc.health, tc.revision
		page := getAccess(h, nginxPath, session)
		requireResponse(t, page, tc.status, tc.message)
		if tc.status == 200 {
			requireResponse(t, page, 200, "No enabled, registered sites")
		}
		if tc.validation == "unchecked" {
			requireResponse(t, page, 200, "Not checked")
			if strings.Contains(page.Body.String(), "Fix the configuration") {
				t.Fatal("reported an untested configuration as invalid")
			}
		}
		if strings.Contains(page.Body.String(), nginxReload) || strings.Contains(page.Body.String(), "/private-secret-fixture") {
			t.Fatal("blocked review offered a submission or displayed unsafe data")
		}
	}
	b.review.Validation, b.review.Health, b.review.Revision = "valid", "active", strings.Repeat("a", 64)
	b.review.Generation++
	requireResponse(t, getAccess(h, nginxPath, session), 409, "stale")
	b.reviewErr = servicejobs.ErrDenied
	requireResponse(t, getAccess(h, nginxPath, session), 403)
	b.reviewErr = servicejobs.ErrBusy
	requireResponse(t, getAccess(h, nginxPath, session), 503, "Another server operation")
}

func TestNginxReload(t *testing.T) {
	// Exercise real login, code consumption, replay, and expiry without waiting
	// for successive authenticator periods on the workstation clock.
	synctest.Test(t, testNginxReload)
}

func testNginxReload(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	h, d, b := nginxFixture(t, store)
	invite, secret, err := store.Issue(operatorID, false)
	if err != nil {
		t.Fatal(err)
	}
	code := func() string { return authenticatorCode(t, secret, time.Now().Unix()/30) }
	if err := store.Redeem(operatorID, invite, firstPassword, code()); err != nil {
		t.Fatal(err)
	}
	time.Sleep(time.Minute)
	loginCode := code()
	token, err := store.Login(operatorID, firstPassword, loginCode)
	if err != nil {
		t.Fatal(err)
	}
	session := &http.Cookie{Name: "__Host-lemper-admin-session", Value: token}
	page := getAccess(h, nginxPath, session)
	requireResponse(t, page, 200, `name="request_id"`, `name="totp"`)
	form := dnsFields(t, page, nginxReload)
	csrf := responseCookie(t, page, Admin, "csrf")
	form.Set("totp", loginCode)
	post := func() *httptest.ResponseRecorder {
		return sendAccess(h, formRequest(nginxReload, form.Encode()), session, csrf)
	}
	requireResponse(t, post(), 403, "authenticator code could not be verified")
	r := formRequest(nginxReload, form.Encode())
	r.Header.Set("Origin", "https://tenant.test")
	requireResponse(t, sendAccess(h, r, session, csrf), 403)
	requireResponse(t, sendAccess(h, formRequest(nginxReload, form.Encode()), session), 403)
	for _, suffix := range []string{"&subject=other", "&unit=nginx.service", "&path=/etc", "&generation=4"} {
		requireResponse(t, sendAccess(h, formRequest(nginxReload, form.Encode()+suffix), session, csrf), 400)
	}
	form.Del("totp")
	requireResponse(t, post(), 400)
	time.Sleep(time.Minute)
	form.Set("totp", code())
	form.Set("generation", "04")
	requireResponse(t, post(), 400)
	form.Set("generation", "4")
	form.Set("revision", strings.Repeat("e", 64))
	requireResponse(t, post(), 403)
	form.Set("revision", b.review.Revision)
	d.CanReloadNginx = false
	requireResponse(t, post(), 403)
	d.CanReloadNginx = true
	d.Generation++
	requireResponse(t, post(), 409, "stale")
	d.Generation--
	if len(b.reloads) != 0 {
		t.Fatal("invalid request reached reload")
	}
	success := post()
	requireResponse(t, success, 200, `id="nginx-result" data-state="reloaded" data-health="active"`, "Nginx reloaded")
	want := servicejobs.Submission{Subject: operatorID, Generation: 4, Revision: b.review.Revision, RequestID: form.Get("request_id")}
	if len(b.reloads) != 1 || !want.Valid() || b.reloads[0] != want {
		t.Fatal("gateway did not receive the reviewed input and session actor")
	}
	requireResponse(t, post(), 403)
	stream := func() *httptest.ResponseRecorder {
		req := formRequest(nginxReload, form.Encode())
		req.Header.Set("Accept", "application/x-ndjson")
		return sendAccess(h, req, session, csrf)
	}
	requireResponse(t, stream(), 403)
	time.Sleep(time.Minute)
	form.Set("totp", code())
	out := stream()
	requireResponse(t, out, 200, `"phase":"accepted"`, `"state":"reloaded"`)
	if !out.Flushed || out.Header().Get("X-Accel-Buffering") != "no" || out.Header().Get("Content-Type") != "application/x-ndjson" {
		t.Fatal("progress stream buffered")
	}
	for _, tc := range []struct {
		err           error
		state, health string
		status        int
		message       string
	}{
		{servicejobs.ErrConflict, "", "", 409, "stale"},
		{servicejobs.ErrDenied, "", "", 403, "unavailable for this account or service"},
		{servicejobs.ErrBusy, "", "", 503, "Another server operation"},
		{fmt.Errorf("raw-private-fixture: %w", servicejobs.ErrUnavailable), "", "", 503, "could not confirm"},
		{nil, "unconfirmed", "failed", 503, `data-state="unconfirmed" data-health="failed"`},
		{nil, "raw-private-fixture", "active", 503, "could not confirm"},
	} {
		time.Sleep(time.Minute)
		form.Set("totp", code())
		b.reloadErr, b.state, b.health = tc.err, tc.state, tc.health
		response := post()
		requireResponse(t, response, tc.status, tc.message)
		if strings.Contains(response.Body.String(), "raw-private-fixture") || strings.Contains(response.Body.String(), nginxReload) {
			t.Fatal("reload failure exposed a diagnostic or offered a blind resubmission")
		}
	}
	time.Sleep(11 * time.Minute)
	form.Set("totp", code())
	before := len(b.reloads)
	requireResponse(t, post(), 403, "Sign in again")
	old := getAccess(h, nginxPath, session, csrf)
	requireResponse(t, old, 200, `action="/logout"`)
	if strings.Contains(old.Body.String(), nginxReload) || len(b.reloads) != before {
		t.Fatal("stale MFA sign-in permitted a reload")
	}
	if err := store.Disable(operatorID); err != nil {
		t.Fatal(err)
	}
	requireResponse(t, post(), 401)
	requireRedirect(t, getAccess(h, nginxPath, session), "/login")
}

func (b *nginxBackend) UnitStates(context.Context, []string) map[string]servicejobs.UnitState {
	return b.units
}
