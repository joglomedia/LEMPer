package server

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

func securityDashboard() *inventory.AdminDashboard {
	return &inventory.AdminDashboard{
		Subject: operatorID, Stack: "stack-local", Generation: 4, ObservedAt: observedAt,
		SecurityRead: true,
		Security: &inventory.AdminSecurity{
			FirewallBackend: "nftables", FirewallManaged: "active", FirewallPending: "armed",
			FirewallDeadline: "2026-11-29T05:08:07Z", ListenerState: "complete",
			Listeners: []inventory.AdminListener{
				{Protocol: "tcp", Address: "0.0.0.0", Port: 22},
				{Protocol: "tcp", Address: "::", Port: 443},
			},
		},
		Catalog: []inventory.AdminCatalogEntry{
			{Name: "nftables", Installation: "installed", Ownership: "managed", Units: []string{"nftables"}},
			{Name: "fail2ban", Installation: "installed", Ownership: "unmarked", Units: []string{"fail2ban"}},
			{Name: "crowdsec", Installation: "absent", Ownership: "unmarked"},
			{Name: "modsec", Installation: "installed", Ownership: "managed", Units: []string{"modsec"}},
			{Name: "nginx", Installation: "installed", Ownership: "managed", Units: []string{"nginx"}},
		},
		Components: []inventory.AdminComponent{
			{Name: "nftables", State: "active"}, {Name: "fail2ban", State: "active"},
			{Name: "modsec", State: "installed"}, {Name: "nginx", State: "active"},
		},
	}
}

func TestSecurityViewAuthorizationAndNavigation(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	dashboard := securityDashboard()
	dashboard.SecurityRead = false
	handler := adminAccessFor(t, store, func(string) bool { return true }, func(string) (*inventory.AdminDashboard, error) {
		return dashboard, nil
	})

	stack := getAccess(handler, "/stack", session)
	requireResponse(t, stack, http.StatusOK, `href="/stack" aria-current="page">Stack overview`)
	if strings.Contains(stack.Body.String(), `href="/security">Security`) {
		t.Fatal("security navigation appeared without the security grant")
	}
	denied := getAccess(handler, "/security", session)
	requireResponse(t, denied, http.StatusForbidden, "Security access is unavailable for this account.")
	if strings.Contains(denied.Body.String(), `href="/security"`) ||
		strings.Contains(denied.Body.String(), "0.0.0.0") {
		t.Fatal("a denied security request disclosed observations or navigation")
	}

	dashboard.SecurityRead = true
	dashboard.Security = nil
	requireResponse(t, getAccess(handler, "/security", session), http.StatusServiceUnavailable,
		"The published security inventory is unavailable.")
	dashboard.Security = securityDashboard().Security
	view := getAccess(handler, "/security", session)
	requireResponse(t, view, http.StatusOK,
		`href="/security" aria-current="page"`, "Local host · Last observed",
		`<time datetime="`+observedAt+`">2026-11-29 05:06:07 UTC</time>`,
		"A firewall change is pending confirmation until 2026-11-29 05:08:07 UTC",
		"Native nftables", "LEMPer marker present",
		`<bdi>0.0.0.0</bdi>`, `<bdi>::</bdi>`, `<td>22</td>`, `<td>443</td>`,
		"fail2ban", "crowdsec", "modsec", "This read-only view reflects the last inventory publication.",
		"Rule editing, firewall apply, confirmation and rollback are not available")
	if strings.Contains(view.Body.String(), "<form") || strings.Contains(view.Body.String(), "Confirm firewall") {
		t.Fatal("the read-only security view rendered a mutation control")
	}
	requireMatchingHead(t, handler, "/security", view, session)

	dashboard.Security.FirewallPending = "none"
	dashboard.Security.FirewallDeadline = ""
	view = getAccess(handler, "/security", session)
	requireResponse(t, view, http.StatusOK, "None")
	if strings.Contains(view.Body.String(), "pending confirmation") {
		t.Fatal("an unarmed firewall reported a pending confirmation")
	}

	dashboard.Security.ListenerState = "unavailable"
	dashboard.Security.Listeners = nil
	requireResponse(t, getAccess(handler, "/security", session), http.StatusOK,
		"Listener inventory is unavailable on this host.")

	dashboard.Security = securityDashboard().Security
	stack = getAccess(handler, "/stack", session)
	requireResponse(t, stack, http.StatusOK, `href="/security">Security`)
}

func TestSecurityViewFailuresAndValidation(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	dashboard := securityDashboard()
	var overviewErr error
	handler := adminAccessFor(t, store, func(string) bool { return true }, func(string) (*inventory.AdminDashboard, error) {
		return dashboard, overviewErr
	})

	for _, method := range []string{http.MethodPost, http.MethodOptions} {
		view := sendAccess(handler, httptest.NewRequest(method, panelOrigin+"/security", nil), session)
		requireResponse(t, view, http.StatusMethodNotAllowed)
		if allow := view.Header().Get("Allow"); allow != "GET, HEAD" {
			t.Errorf("Allow = %q", allow)
		}
	}
	for _, path := range []string{"/security?subject=operator-02", "/security?"} {
		view := getAccess(handler, path, session)
		requireResponse(t, view, http.StatusBadRequest)
		requireMatchingHead(t, handler, path, view, session)
	}
	for _, path := range []string{"/security/", "/%73ecurity"} {
		requireResponse(t, getAccess(handler, path, session), http.StatusNotFound)
	}

	overviewErr = errors.New("private loader diagnostic")
	view := getAccess(handler, "/security", session)
	requireResponse(t, view, http.StatusForbidden, "Security access is unavailable for this account.")
	if strings.Contains(view.Body.String(), "private loader diagnostic") {
		t.Fatal("a grant denial disclosed backend details")
	}
	overviewErr = ErrAdminUnavailable
	requireResponse(t, getAccess(handler, "/security", session), http.StatusServiceUnavailable)
	overviewErr = nil
	dashboard.ObservedAt = "invalid"
	requireResponse(t, getAccess(handler, "/security", session), http.StatusServiceUnavailable)
	dashboard.ObservedAt = observedAt
	dashboard = nil
	requireResponse(t, getAccess(handler, "/security", session), http.StatusServiceUnavailable)
}
