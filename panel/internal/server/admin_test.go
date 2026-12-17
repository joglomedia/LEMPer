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

func (b *liveBackend) UnitStates(_ context.Context, names []string) map[string]string {
	if len(names) != 1 || names[0] != "knot" {
		panic("unexpected service selection")
	}
	return b.states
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
		requireResponse(t, view, 200, `src="/assets/stack-live.js"`, `<bdi>knot</bdi> <span class="status-badge" data-state="`+state+`"`, `<bdi>restic</bdi> <span class="status-badge" data-state="installed"`)
		if d.Components[0].State != "stopped" {
			t.Fatal("changed publication")
		}
	}
}
