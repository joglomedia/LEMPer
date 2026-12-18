package server

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

const (
	operatorID = "operator-01"
	observedAt = "2026-11-29T05:06:07Z"
)

func adminAccessFor(t *testing.T, store *auth.Store, enrolled func(string) bool, overview func(string) (*inventory.AdminDashboard, error)) http.Handler {
	t.Helper()
	h, err := NewAdminHandler(store, enrolled, overview)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func stackSession(t *testing.T, store *auth.Store, role Role) *http.Cookie {
	t.Helper()
	invite, secret, err := store.Issue(operatorID, false)
	if err != nil {
		t.Fatal(err)
	}
	var redeemOTP, loginOTP string
	if role == Admin {
		step := time.Now().Unix() / 30
		redeemOTP = authenticatorCode(t, secret, step)
		loginOTP = authenticatorCode(t, secret, step+1)
	}
	if err := store.Redeem(operatorID, invite, firstPassword, redeemOTP); err != nil {
		t.Fatal(err)
	}
	token, err := store.Login(operatorID, firstPassword, loginOTP)
	if err != nil {
		t.Fatal(err)
	}
	return &http.Cookie{Name: "__Host-lemper-" + string(role) + "-session", Value: token}
}

func TestStackSessionAndAuthorization(t *testing.T) {
	dir := t.TempDir()
	adminStore := openStore(t, filepath.Join(dir, "admin.db"), Admin)
	tenantStore := openStore(t, filepath.Join(dir, "tenant.db"), Tenant)
	adminSession := stackSession(t, adminStore, Admin)
	tenantSession := stackSession(t, tenantStore, Tenant)
	var enrollReads, overviewReads int
	enrolled, granted := true, false
	admin := adminAccessFor(t, adminStore, func(subject string) bool {
		enrollReads++
		return enrolled && subject == operatorID
	}, func(subject string) (*inventory.AdminDashboard, error) {
		overviewReads++
		if subject != operatorID {
			t.Fatalf("overview subject = %q", subject)
		}
		if !granted {
			return nil, errors.New("private binding diagnostic")
		}
		return &inventory.AdminDashboard{Subject: subject, Stack: "stack-local", Generation: 1, ObservedAt: observedAt}, nil
	})
	tenant, err := NewHostingHandler(tenantStore, func(subject string) bool { return subject == operatorID }, &testHosting{})
	if err != nil {
		t.Fatal(err)
	}
	for _, cookies := range [][]*http.Cookie{
		nil, {tenantSession}, {{Name: adminSession.Name, Value: tenantSession.Value}}, {adminSession, adminSession},
	} {
		requireRedirect(t, getAccess(admin, "/stack", cookies...), "/login")
	}
	if enrollReads != 0 || overviewReads != 0 {
		t.Fatal("an unauthenticated request reached inventory")
	}
	for _, route := range []string{"/stack", "/lcp/"} {
		requireResponse(t, getAccess(tenant, route, tenantSession), http.StatusNotFound)
	}
	requireResponse(t, getAccess(admin, "/lcp/", adminSession), http.StatusNotFound)
	account := getAccess(tenant, "/", tenantSession)
	requireResponse(t, account, http.StatusOK, `href="/sites">Open hosting dashboard`)
	if strings.Contains(account.Body.String(), `href="/stack"`) {
		t.Fatal("tenant account links to the administrator overview")
	}
	requireResponse(t, getAccess(admin, "/", adminSession), http.StatusOK, `href="/stack">Open stack overview`)
	denied := getAccess(admin, "/stack", adminSession)
	requireResponse(t, denied, http.StatusForbidden, "Stack overview access is unavailable", `href="/">Account`)
	if strings.Contains(denied.Body.String(), "private binding diagnostic") {
		t.Fatal("grant denial exposed backend details")
	}
	granted = true
	requireResponse(t, getAccess(admin, "/stack", adminSession), http.StatusOK, "Inventory at page load")
	granted = false
	requireResponse(t, getAccess(admin, "/stack", adminSession), http.StatusForbidden)
	enrolled = false
	granted = true
	requireResponse(t, getAccess(admin, "/stack", adminSession), http.StatusForbidden)
	if overviewReads != 3 || enrollReads != 5 {
		t.Fatalf("got %d enrollment checks and %d grant checks", enrollReads, overviewReads)
	}
	if err := adminStore.Disable(operatorID); err != nil {
		t.Fatal(err)
	}
	requireRedirect(t, getAccess(admin, "/stack", adminSession), "/login")
	if overviewReads != 3 || enrollReads != 5 {
		t.Fatal("a revoked session reached inventory")
	}
}

func TestStackDashboard(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	dashboard := &inventory.AdminDashboard{
		Subject: operatorID, Stack: "stack-local", Generation: 1, ObservedAt: observedAt,
		Components: []inventory.AdminComponent{
			{Name: "nginx", State: "active"}, {Name: "knot", State: "stopped"}, {Name: "postfix", State: "failed"},
			{Name: "dovecot", State: "absent"}, {Name: "php8.4-fpm", State: "unknown"}, {Name: "wp-cli", State: "installed"},
		},
		Accounts: []inventory.AdminAccount{
			{Login: "verified-user", State: "verified"}, {Login: "managed-user", State: "unenrolled"},
			{Login: "unverified-user", State: "unverified"},
		},
		Sites: []inventory.AdminSite{
			{Domain: "verified.test", Owner: "verified-user", State: "verified"},
			{Domain: "managed.test", Owner: "managed-user", State: "unenrolled"},
			{Domain: "unverified.test", Owner: "private-owner", State: "unverified"},
		},
	}
	var overviewErr error
	handler := adminAccessFor(t, store, func(string) bool { return true }, func(string) (*inventory.AdminDashboard, error) {
		return dashboard, overviewErr
	})
	view := getAccess(handler, "/stack", session)
	requireResponse(t, view, http.StatusOK,
		`href="/assets/panel.css"`, `src="/assets/lemper-logo.svg"`, `href="/stack" aria-current="page"`,
		`<time datetime="`+observedAt+`">2026-11-29 05:06:07 UTC</time>`,
		`<bdi>nginx</bdi></th><td><span class="status-badge" data-state="active">Active</span>`,
		`<bdi>knot</bdi></th><td><span class="status-badge" data-state="stopped">Stopped</span>`,
		`<bdi>postfix</bdi></th><td><span class="status-badge" data-state="failed">Failed</span>`,
		`<bdi>dovecot</bdi></th><td><span class="status-badge" data-state="absent">Absent</span>`,
		`<bdi>php8.4-fpm</bdi></th><td><span class="status-badge" data-state="unknown">Unknown</span>`,
		`<bdi>wp-cli</bdi></th><td><span class="status-badge" data-state="installed">Installed</span>`,
		`<bdi>verified-user</bdi></th><td><span class="status-badge" data-state="verified">Verified</span>`,
		`<bdi>managed-user</bdi></th><td><span class="status-badge" data-state="unenrolled">No panel enrollment</span>`,
		`<bdi>unverified-user</bdi></th><td><span class="status-badge" data-state="unverified">Unverified</span>`,
		`<th scope="col">Verified owner</th>`,
		`<bdi>verified.test</bdi>`, `<td><bdi>verified-user</bdi></td>`,
		`<bdi>managed.test</bdi>`, `<td><bdi>managed-user</bdi></td>`, `<bdi>unverified.test</bdi>`, `<td>Unavailable</td>`)
	if strings.Contains(view.Body.String(), "private-owner") {
		t.Fatal("the overview disclosed unverified ownership")
	}
	requireMatchingHead(t, handler, "/stack", view, session)
	if got := view.Header().Get("Content-Length"); got != strconv.Itoa(view.Body.Len()) {
		t.Errorf("Content-Length = %q, want %d", got, view.Body.Len())
	}
	assertStackHeaders(t, view)

	overviewErr = fmt.Errorf("private loader diagnostic: %w", ErrAdminUnavailable)
	view = getAccess(handler, "/stack", session)
	requireResponse(t, view, http.StatusServiceUnavailable, `role="alert">The published stack overview is unavailable.`)
	assertStackHeaders(t, view)
	if strings.Contains(view.Body.String(), "private loader diagnostic") || strings.Contains(view.Body.String(), "verified.test") {
		t.Fatal("an unavailable overview disclosed backend details")
	}
	requireMatchingHead(t, handler, "/stack", view, session)

	overviewErr = nil
	dashboard = &inventory.AdminDashboard{Subject: operatorID, Stack: "stack-local", Generation: 1, ObservedAt: observedAt}
	requireResponse(t, getAccess(handler, "/stack", session), http.StatusOK,
		"No components were reported.", "No managed accounts were reported.", "No managed sites were reported.")
	dashboard.ObservedAt = "invalid"
	requireResponse(t, getAccess(handler, "/stack", session), http.StatusServiceUnavailable)
	dashboard = nil
	requireResponse(t, getAccess(handler, "/stack", session), http.StatusServiceUnavailable)
}

func assertStackHeaders(t *testing.T, view *httptest.ResponseRecorder) {
	t.Helper()
	h := view.Header()
	csp := h.Get("Content-Security-Policy")
	if h.Get("Cache-Control") != "no-store" || h.Get("X-Content-Type-Options") != "nosniff" ||
		h.Get("Referrer-Policy") != "same-origin" || h.Get("Content-Type") != "text/html; charset=utf-8" ||
		!strings.Contains(csp, "default-src 'none'") || !strings.Contains(csp, "form-action 'none'") ||
		!strings.Contains(csp, "frame-ancestors 'none'") || h.Get("Set-Cookie") != "" {
		t.Errorf("stack response headers = %v", h)
	}
}

func TestStackRequestValidation(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	handler := adminAccessFor(t, store, func(string) bool {
		t.Fatal("invalid request checked enrollment")
		return false
	}, func(string) (*inventory.AdminDashboard, error) {
		t.Fatal("invalid request checked the stack grant")
		return nil, nil
	})
	for _, method := range []string{http.MethodPost, http.MethodOptions} {
		view := sendAccess(handler, httptest.NewRequest(method, panelOrigin+"/stack", nil), session)
		requireResponse(t, view, http.StatusMethodNotAllowed)
		if allow := view.Header().Get("Allow"); allow != "GET, HEAD" {
			t.Errorf("Allow = %q", allow)
		}
	}
	for _, path := range []string{"/stack?subject=operator-02", "/stack?"} {
		view := getAccess(handler, path, session)
		requireResponse(t, view, http.StatusBadRequest)
		requireMatchingHead(t, handler, path, view, session)
	}
	for _, path := range []string{"/%73tack", "/stack/", "/lcp/"} {
		requireResponse(t, getAccess(handler, path, session), http.StatusNotFound)
	}
}

type liveBackend struct {
	nginxBackend
	states map[string]string
}

func (b *liveBackend) UnitStates(_ context.Context, names []string) map[string]servicejobs.UnitState {
	if len(names) != 1 || names[0] != "knot" {
		panic("unexpected service selection")
	}
	if b.states == nil {
		return nil
	}
	return map[string]servicejobs.UnitState{"knot": {Health: b.states["knot"]}}
}

func TestStackLiveState(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	d := &inventory.AdminDashboard{Subject: operatorID, Stack: "stack-local", Generation: 1, ObservedAt: observedAt,
		Components: []inventory.AdminComponent{{Name: "knot", State: "stopped"}, {Name: "restic", State: "installed"}},
		Catalog:    []inventory.AdminCatalogEntry{{Name: "dns", Units: []string{"knot"}}, {Name: "restic", Units: []string{"restic"}}}}
	backend := &liveBackend{states: map[string]string{"knot": "active"}}
	h, err := NewAdminServicesHandler(store, func(string) bool { return true }, func(string) (*inventory.AdminDashboard, error) { return d, nil }, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	for _, state := range []string{"active", "stopped", "unknown"} {
		if state == "unknown" {
			backend.states = nil
		} else {
			backend.states["knot"] = state
		}
		view := getAccess(h, "/stack", session)
		requireResponse(t, view, 200, `src="/assets/islands/runtime.js"`, `<bdi>knot</bdi> <span class="status-badge" data-state="`+state+`"`, `<bdi>restic</bdi> <span class="status-badge" data-state="installed"`)
		requireResponse(t, getAccess(h, "/api/v1/stack", session), 200, `"name":"knot","state":"`+state+`"`)
		if d.Components[0].State != "stopped" {
			t.Fatal("changed publication")
		}
	}
	requireRedirect(t, getAccess(h, "/api/v1/stack"), "/login")
	requireResponse(t, getAccess(h, "/api/v1/stack?unit=foreign", session), 400)
	d.Accounts = []inventory.AdminAccount{{Login: "private-account"}}
	d.Sites = []inventory.AdminSite{{Domain: "private.example"}}
	api := getAccess(h, "/api/v1/stack", session)
	if api.Header().Get("Content-Type") != "application/json" || api.Header().Get("Cache-Control") != "no-store" ||
		strings.Contains(api.Body.String(), "private") || strings.Contains(api.Body.String(), operatorID) {
		t.Fatal("catalog response must contain only the authorized component projection")
	}
}

func TestConsoleActionOrder(t *testing.T) {
	for _, component := range []string{"crowdsec", "dns"} {
		c := serviceConsole{Installation: "installed", Ownership: "managed",
			Units: []consoleUnit{{Health: "active", Boot: "enabled", CanStop: true}}}
		var links []panelLink
		for _, action := range []string{"stop", "disable", "restart", "start", "reload"} {
			links = append(links, panelLink{action, action, "/services/" + component + "/" + action})
		}
		c.actions(component, links, false, true)
		var got []string
		for _, group := range c.Groups {
			for _, link := range group.Links {
				got = append(got, link.ID)
			}
		}
		if strings.Join(got, " ") != "reload restart stop disable" {
			t.Errorf("%s actions: %v", component, got)
		}
	}
}

func TestComponentConsole(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	_, d, b := nginxFixture(t, store)
	d.CanReloadNginx = false
	d.Catalog = []inventory.AdminCatalogEntry{
		{Name: "crowdsec", Installation: "absent", Ownership: "unmarked"},
		{Name: "dns", Installation: "installed", Ownership: "managed", Units: []string{"knot"}},
		{Name: "restic", Installation: "installed", Ownership: "managed"},
	}
	d.Components = []inventory.AdminComponent{{Name: "knot", State: "active"}}
	d.ServiceActions = []string{"service.crowdsec.start", "service.crowdsec.restart", "service.dns.start", "service.dns.restart", "service.dns.enable", "service.dns.disable", "service.restic.install", "service.restic.update", "service.restic.remove"}
	h, err := NewAdminServicesHandler(store, func(string) bool { return true }, func(string) (*inventory.AdminDashboard, error) { return d, nil }, nil, nil, &packageServiceBackend{nginxBackend: b})
	if err != nil {
		t.Fatal(err)
	}
	requireRedirect(t, getAccess(h, "/services/dns/"), "/login")
	requireResponse(t, getAccess(h, "/services/dns/?unit=knot", session), 400)
	requireResponse(t, getAccess(h, "/services/unknown/", session), 404)
	requireResponse(t, getAccess(h, "/services/php-fpm/8.3/", session), 404)
	for _, path := range []string{"/stack", "/api/v1/stack"} {
		res := getAccess(h, path, session)
		requireResponse(t, res, 200, "Manage", "/services/crowdsec/", "/services/dns/", "/services/restic/")
		if strings.Contains(res.Body.String(), "/start") || strings.Contains(res.Body.String(), "/install") {
			t.Fatal("overview exposed operations")
		}
	}
	check := func(path string, want, avoid []string) {
		t.Helper()
		res := getAccess(h, path, session)
		requireResponse(t, res, 200, want...)
		for _, v := range avoid {
			if strings.Contains(res.Body.String(), v) {
				t.Fatalf("%s offered %q", path, v)
			}
		}
	}
	check("/services/crowdsec/", []string{"Install is unavailable"}, []string{"/start", "/restart", "/install"})
	d.ServiceActions = append(d.ServiceActions, "service.crowdsec.install", "service.crowdsec.update", "service.crowdsec.remove", "service.crowdsec.reload", "service.crowdsec.enable", "service.crowdsec.disable")
	check("/services/crowdsec/", []string{"crowdsec/install"}, []string{"crowdsec/start", "crowdsec/update", "crowdsec/remove"})
	d.Catalog[0].Installation = "unknown"
	check("/services/crowdsec/", []string{"dpkg --audit"}, []string{"crowdsec/start", "crowdsec/install", "crowdsec/enable"})
	d.Catalog[0] = inventory.AdminCatalogEntry{Name: "crowdsec", Installation: "installed", Ownership: "managed", Units: []string{"crowdsec"}}
	d.Components = append(d.Components, inventory.AdminComponent{Name: "crowdsec", State: "active"})
	b.units = map[string]servicejobs.UnitState{"crowdsec": {Health: "active", Boot: "disabled"}}
	check("/services/crowdsec/", []string{"crowdsec/update", "crowdsec/restart", "crowdsec/reload", "crowdsec/enable"}, []string{"crowdsec/install", "crowdsec/remove"})
	d.ServiceActions = append(d.ServiceActions, "service.crowdsec.stop")
	check("/services/crowdsec/", []string{"crowdsec/restart"}, []string{"crowdsec/stop"})
	b.units["crowdsec"] = servicejobs.UnitState{Health: "active", Boot: "enabled", CanStop: true}
	check("/services/crowdsec/", []string{"crowdsec/stop", "Stop"}, []string{"crowdsec/start"})
	b.units["crowdsec"] = servicejobs.UnitState{Health: "stopped", Boot: "disabled", CanStop: true}
	check("/services/crowdsec/", []string{"crowdsec/remove", "crowdsec/start", "crowdsec/enable"}, []string{"crowdsec/stop", "crowdsec/reload", "crowdsec/update", "crowdsec/install"})
	b.units = nil
	check("/services/restic/", []string{"/restic/update", "/restic/remove"}, []string{"/restic/install"})
	d.Catalog[2].Installation = "absent"
	check("/services/restic/", []string{"/restic/install"}, []string{"/restic/update", "/restic/remove"})
	const dns = "/services/dns/"
	check(dns, []string{"Live service states unavailable"}, []string{"dns/start", "dns/restart", "dns/enable", "dns/disable"})
	b.units = map[string]servicejobs.UnitState{"knot": {Health: "stopped", Boot: "enabled"}}
	check(dns, []string{"dns/start", "dns/disable"}, []string{"dns/restart", "dns/enable"})
	b.units["knot"] = servicejobs.UnitState{Health: "active", Boot: "disabled"}
	check(dns, []string{"dns/restart", "dns/enable"}, []string{"dns/start", "dns/disable", "dns/stop", "dns/reload"})
	d.Catalog[1].Ownership = "unmarked"
	check(dns, []string{"No LEMPer ownership"}, []string{"dns/restart", "dns/enable"})
	d.Catalog[1].Ownership = "managed"
	d.ServiceActions = nil
	check(dns, []string{"No actions"}, []string{"dns/restart", "dns/enable"})
}
