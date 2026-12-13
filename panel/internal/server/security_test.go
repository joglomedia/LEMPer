package server

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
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

type firewallBackend struct {
	*nginxBackend
	review         servicejobs.FirewallReview
	err            error
	after          func()
	requests       []servicejobs.FirewallReviewRequest
	policy         servicejobs.FirewallPolicyReview
	policyErr      error
	policyAfter    func()
	policyRequests []servicejobs.FirewallPolicyReviewRequest
}

func (b *firewallBackend) FirewallReview(_ context.Context, input servicejobs.FirewallReviewRequest) (servicejobs.FirewallReview, error) {
	b.requests = append(b.requests, input)
	if b.after != nil {
		b.after()
	}
	return b.review, b.err
}

func (b *firewallBackend) FirewallPolicyReview(_ context.Context, input servicejobs.FirewallPolicyReviewRequest) (servicejobs.FirewallPolicyReview, error) {
	b.policyRequests = append(b.policyRequests, input)
	if b.policyAfter != nil {
		b.policyAfter()
	}
	return b.policy, b.policyErr
}

func firewallReview(ports []uint16) servicejobs.FirewallReview {
	proposed := slices.Clone(ports)
	slices.Sort(proposed)
	return servicejobs.FirewallReview{
		Service: "firewall", Action: "ssh-review", Generation: 4, Revision: strings.Repeat("a", 64),
		Validation: "valid", ProposedPorts: proposed,
		CurrentPorts: []uint16{22}, CurrentPortsState: "available",
		ListenerState: "complete", Listeners: []servicejobs.FirewallListener{{Address: "0.0.0.0", Port: 22}},
		Warnings:   []string{"This review covers TCP management ports only. Source restrictions remain unrestricted."},
		ObservedAt: "2026-12-13T00:00:00Z",
	}
}

func firewallPolicyReview() servicejobs.FirewallPolicyReview {
	ruleset := "add table inet lemper\n" +
		"delete table inet lemper\n" +
		"table inet lemper {\n" +
		" chain input { type filter hook input priority 0; policy drop;\n" +
		"  iifname \"lo\" accept\n" +
		"  ct state established,related accept\n" +
		"  ct state invalid drop\n" +
		"  meta l4proto { icmp, ipv6-icmp } accept\n" +
		"  ip saddr { 203.0.113.0/24 } tcp dport 22 accept\n" +
		"  ip6 saddr { ::/0 } tcp dport 22 accept\n" +
		" }\n}\n"
	return servicejobs.FirewallPolicyReview{
		Service: "firewall", Action: "policy-review", Generation: 4, Revision: strings.Repeat("a", 64),
		CandidateRevision: strings.Repeat("b", 64),
		Validation:        "valid", RulesetState: "valid", Ruleset: ruleset,
		Rules: []servicejobs.FirewallPolicyRuleReview{{
			Protocol: "tcp", Port: 22, Sources: []string{"203.0.113.0/24", "::/0"},
			Reachability: servicejobs.FirewallReachability{IPv4: "restricted", IPv6: "any"},
			Listeners:    []servicejobs.FirewallPolicyListener{{Address: "0.0.0.0", Port: 22, Service: "sshd"}},
		}},
		CurrentPorts: []uint16{22}, CurrentPortsState: "available", ListenerState: "complete",
		ManagementCovered: true,
		Warnings:          []string{"The preview keeps loopback, established/related connections and ICMP accepted."},
		ObservedAt:        "2026-12-13T00:00:00Z",
	}
}

func firewallFixture(t *testing.T, store *auth.Store) (http.Handler, *inventory.AdminDashboard, *firewallBackend) {
	t.Helper()
	dashboard := securityDashboard()
	dashboard.FirewallReview = true
	backend := &firewallBackend{nginxBackend: &nginxBackend{}, review: firewallReview([]uint16{22, 2222})}
	backend.policy = firewallPolicyReview()
	handler, err := NewAdminServicesHandler(store, func(subject string) bool { return subject == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	return handler, dashboard, backend
}

func securityCSRF(t *testing.T, handler http.Handler, session *http.Cookie) *http.Cookie {
	t.Helper()
	page := getAccess(handler, "/security", session)
	requireResponse(t, page, http.StatusOK)
	return responseCookie(t, page, Admin, "csrf")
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

func TestSecurityFirewallReviewAuthorizationAndRequestChecks(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	handler, dashboard, backend := firewallFixture(t, store)

	dashboard.FirewallReview = false
	view := getAccess(handler, "/security", session)
	requireResponse(t, view, http.StatusOK, "Security")
	if strings.Contains(view.Body.String(), "Management path review") || strings.Contains(view.Body.String(), `action="/security/firewall"`) {
		t.Fatal("the review form appeared without the firewall review grant")
	}
	view = getAccess(handler, "/security/firewall", session)
	requireResponse(t, view, http.StatusOK, "Security")
	if strings.Contains(view.Body.String(), `action="/security/firewall"`) {
		t.Fatal("the firewall route rendered a review form without its grant")
	}
	csrf := responseCookie(t, view, Admin, "csrf")
	denied := postAccess(handler, "/security/firewall", url.Values{"ports": {"22"}}, csrf, session)
	requireResponse(t, denied, http.StatusForbidden)
	if len(backend.requests) != 0 {
		t.Fatal("an unauthorized review reached the service gateway")
	}

	dashboard.FirewallReview = true
	view = getAccess(handler, "/security/firewall", session)
	csrf = responseCookie(t, view, Admin, "csrf")
	requireResponse(t, view, http.StatusOK, "Management path review", `action="/security/firewall"`,
		`name="ports"`, `name="csrf"`, `value="`+csrf.Value+`"`, "Review management path", "read-only evidence")
	requireMatchingHead(t, handler, "/security/firewall", view, session)
	for _, control := range []string{`name="confirm"`, `value="apply"`, "/security/firewall/apply", "Rollback firewall", "Apply firewall"} {
		if strings.Contains(view.Body.String(), control) {
			t.Fatalf("the management-path review rendered a mutation control %q", control)
		}
	}
	missing := sendAccess(handler, formRequest("/security/firewall",
		url.Values{"csrf": {csrf.Value}, "ports": {"22"}}.Encode()))
	requireRedirect(t, missing, "/login")

	badOrigin := formRequest("/security/firewall", url.Values{"csrf": {csrf.Value}, "ports": {"22"}}.Encode())
	badOrigin.Header.Set("Origin", "https://other.test")
	requireResponse(t, sendAccess(handler, badOrigin, session, csrf), http.StatusForbidden)

	wrongCSRF := formRequest("/security/firewall", url.Values{"csrf": {"wrong"}, "ports": {"22"}}.Encode())
	requireResponse(t, sendAccess(handler, wrongCSRF, session, csrf), http.StatusForbidden)

	requireResponse(t, getAccess(handler, "/security/firewall?subject=other", session), http.StatusBadRequest)
	for _, method := range []string{http.MethodPut, http.MethodDelete} {
		response := sendAccess(handler, httptest.NewRequest(method, panelOrigin+"/security/firewall", nil), session)
		requireResponse(t, response, http.StatusMethodNotAllowed)
		if allow := response.Header().Get("Allow"); allow != "GET, HEAD, POST" {
			t.Errorf("Allow = %q", allow)
		}
	}
	jsonRequest := formRequest("/security/firewall", url.Values{"csrf": {csrf.Value}, "ports": {"22"}}.Encode())
	jsonRequest.Header.Set("Content-Type", "application/json")
	requireResponse(t, sendAccess(handler, jsonRequest, session, csrf), http.StatusUnsupportedMediaType)

	extra := url.Values{"csrf": {csrf.Value}, "ports": {"22"}, "extra": {"value"}}
	requireResponse(t, sendAccess(handler, formRequest("/security/firewall", extra.Encode()), session, csrf), http.StatusBadRequest)
	requireResponse(t, sendAccess(handler, formRequest("/security/firewall", "csrf="+csrf.Value+"&ports"), session, csrf), http.StatusBadRequest)
	if len(backend.requests) != 0 {
		t.Fatal("a malformed review reached the service gateway")
	}

	if err := store.Logout(session.Value); err != nil {
		t.Fatal(err)
	}
	requireRedirect(t, postAccess(handler, "/security/firewall", url.Values{"ports": {"22"}}, csrf, session), "/login")
}

func TestSecurityFirewallReviewEvidenceAndFailures(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	handler, dashboard, backend := firewallFixture(t, store)
	csrf := securityCSRF(t, handler, session)

	view := postAccess(handler, "/security/firewall", url.Values{"ports": {"2222, 22"}}, csrf, session)
	requireResponse(t, view, http.StatusOK, "Management path review", "Validated",
		"Proposed ports", "Current sshd ports", "Observed non-loopback TCP listeners", "Warnings",
		"0.0.0.0", "2222", "22", `<time datetime="2026-12-13T00:00:00Z">`,
		"This review does not change nftables", "does not change nftables, UFW")
	if len(backend.requests) != 1 || backend.requests[0].Subject != operatorID ||
		!slices.Equal(backend.requests[0].Ports, []uint16{22, 2222}) {
		t.Fatalf("unexpected review request: %+v", backend.requests)
	}
	if view.Header().Get("Cache-Control") != "no-store" ||
		!strings.Contains(view.Header().Get("Content-Security-Policy"), "form-action 'self'") {
		t.Fatal("the review response lacked private form headers")
	}

	backend.review = firewallReview([]uint16{22, 2222})
	backend.review.Validation = "unchecked"
	backend.review.CurrentPorts = []uint16{}
	backend.review.CurrentPortsState = "unavailable"
	backend.review.ListenerState = "unavailable"
	backend.review.Listeners = []servicejobs.FirewallListener{}
	backend.review.Warnings = []string{
		"Current sshd ports could not be verified; this review is incomplete.",
		"Listening sockets could not be verified; the reachability review is incomplete.",
	}
	view = postAccess(handler, "/security/firewall", url.Values{"ports": {"22,2222"}}, csrf, session)
	requireResponse(t, view, http.StatusOK, "Unchecked", "Unavailable. The current sshd configuration could not be verified.",
		"Listening sockets could not be verified", "incomplete")

	for _, ports := range []string{
		"", "22,22", "0", "65536", "abc", "022", "-1", "+22", "22,2222,extra",
		"1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21",
	} {
		before := len(backend.requests)
		response := postAccess(handler, "/security/firewall", url.Values{"ports": {ports}}, csrf, session)
		requireResponse(t, response, http.StatusBadRequest)
		if len(backend.requests) != before {
			t.Fatalf("invalid ports %q reached the service gateway", ports)
		}
	}
	backend.review = firewallReview([]uint16{22, 2222})
	requireResponse(t, postAccess(handler, "/security/firewall", url.Values{"ports": {"2222,22"}}, csrf, session),
		http.StatusOK, "Validated")

	backend.review = firewallReview([]uint16{22})
	requireResponse(t, postAccess(handler, "/security/firewall", url.Values{"ports": {"22,2222"}}, csrf, session),
		http.StatusServiceUnavailable, "The firewall review is unavailable.")
	backend.review = firewallReview([]uint16{22, 2222})

	for _, tc := range []struct {
		err     error
		status  int
		message string
	}{
		{servicejobs.ErrDenied, http.StatusForbidden, "Firewall review access is unavailable for this account."},
		{servicejobs.ErrConflict, http.StatusConflict, "The published stack inventory changed during the review. Reload and try again."},
		{servicejobs.ErrBusy, http.StatusTooManyRequests, "Another host operation is running. Try the review again shortly."},
		{servicejobs.ErrUnavailable, http.StatusServiceUnavailable, "The firewall review is unavailable."},
		{errors.New("private adapter diagnostics"), http.StatusServiceUnavailable, "The firewall review is unavailable."},
	} {
		backend.err = tc.err
		response := postAccess(handler, "/security/firewall", url.Values{"ports": {"22,2222"}}, csrf, session)
		requireResponse(t, response, tc.status, tc.message, "Management path review", `role="alert"`)
		if strings.Contains(response.Body.String(), "private adapter diagnostics") {
			t.Fatal("a firewall review failure exposed adapter diagnostics")
		}
	}
	backend.err = nil

	backend.review = firewallReview([]uint16{22, 2222})
	backend.review.Generation = 5
	requireResponse(t, postAccess(handler, "/security/firewall", url.Values{"ports": {"22,2222"}}, csrf, session),
		http.StatusConflict, "The published stack inventory changed during the review. Reload and try again.")
	backend.review = firewallReview([]uint16{22, 2222})

	backend.after = func() { dashboard.Generation++ }
	requireResponse(t, postAccess(handler, "/security/firewall", url.Values{"ports": {"22,2222"}}, csrf, session),
		http.StatusConflict, "The published stack inventory changed during the review. Reload and try again.")
	backend.after = nil
	dashboard.Generation = 4

	backend.after = func() { dashboard.FirewallReview = false }
	requireResponse(t, postAccess(handler, "/security/firewall", url.Values{"ports": {"22,2222"}}, csrf, session),
		http.StatusConflict, "The published stack inventory changed during the review. Reload and try again.")
	dashboard.FirewallReview = true
	backend.after = nil

	dashboard.Subject = "other-operator"
	requireResponse(t, getAccess(handler, "/security", session), http.StatusServiceUnavailable,
		"The published security inventory is unavailable.")
	dashboard.Subject = operatorID
	dashboard.Generation = 0
	requireResponse(t, getAccess(handler, "/security", session), http.StatusServiceUnavailable)
	dashboard.Generation = 4

	noBackend, err := NewAdminServicesHandler(store, func(subject string) bool { return subject == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, &nginxBackend{})
	if err != nil {
		t.Fatal(err)
	}
	requireResponse(t, postAccess(noBackend, "/security/firewall", url.Values{"ports": {"22"}}, csrf, session),
		http.StatusServiceUnavailable, "The firewall review is unavailable.")
}

func TestSecurityFirewallPolicyParsing(t *testing.T) {
	rules, ok := parseFirewallPolicy("tcp 22 203.0.113.5/24,::/0\nudp 443 0.0.0.0/0")
	if !ok || len(rules) != 2 {
		t.Fatal("valid typed policy was rejected")
	}
	if rules[0].Protocol != "tcp" || rules[0].Port != 22 ||
		!slices.Equal(rules[0].Sources, []string{"203.0.113.0/24", "::/0"}) ||
		rules[1].Protocol != "udp" || rules[1].Port != 443 ||
		!slices.Equal(rules[1].Sources, []string{"0.0.0.0/0"}) {
		t.Fatalf("unexpected normalized policy: %+v", rules)
	}
	eight := make([]string, servicejobs.MaxPolicySources)
	for i := range eight {
		eight[i] = fmt.Sprintf("192.0.2.%d/32", i)
	}
	tooManySources := "tcp 22 " + strings.Join(eight, ",") + ",198.51.100.0/24"
	var tooManyRules strings.Builder
	for i := 1; i <= servicejobs.MaxPolicyRules+1; i++ {
		fmt.Fprintf(&tooManyRules, "tcp %d 0.0.0.0/0\n", i)
	}
	for _, policy := range []string{
		"", "tcp", "tcp 22", "tcp 22 0.0.0.0/0 extra",
		"sctp 22 0.0.0.0/0", "tcp 0 0.0.0.0/0", "tcp 022 0.0.0.0/0", "tcp 65536 0.0.0.0/0",
		"tcp 22 private", "tcp 22 0.0.0.0/33", "tcp 22 ::/129", "tcp 22 fe80::1%eth0/64",
		"tcp 22 0.0.0.0/0;rm", "tcp 22 203.0.113.5/24,203.0.113.0/24",
		"tcp 22 0.0.0.0/0\nTCP 22 ::/0", tooManySources, tooManyRules.String(),
	} {
		if _, ok := parseFirewallPolicy(policy); ok {
			t.Errorf("accepted malformed typed policy %q", policy)
		}
	}
}

func TestSecurityFirewallPolicyReviewAuthorizationAndEvidence(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	handler, dashboard, backend := firewallFixture(t, store)
	policy := "tcp 22 203.0.113.5/24,::/0"

	dashboard.FirewallReview = false
	view := getAccess(handler, "/security", session)
	requireResponse(t, view, http.StatusOK, "Security")
	if strings.Contains(view.Body.String(), "Typed policy review") || strings.Contains(view.Body.String(), `action="/security/firewall/policy"`) {
		t.Fatal("the typed policy form appeared without the firewall review grant")
	}
	csrf := responseCookie(t, view, Admin, "csrf")
	requireResponse(t, postAccess(handler, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session),
		http.StatusForbidden)
	if len(backend.policyRequests) != 0 {
		t.Fatal("an unauthorized policy review reached the service gateway")
	}

	dashboard.FirewallReview = true
	view = getAccess(handler, "/security", session)
	csrf = responseCookie(t, view, Admin, "csrf")
	requireResponse(t, view, http.StatusOK, "Typed policy review", `action="/security/firewall/policy"`,
		`name="policy"`, `name="csrf"`, "Review typed policy", "does not change policy")
	requireMatchingHead(t, handler, "/security", view, session)
	for _, control := range []string{`name="confirm"`, `value="apply"`, "/security/firewall/policy/apply",
		"Rollback firewall", "Apply firewall"} {
		if strings.Contains(view.Body.String(), control) {
			t.Fatalf("the typed policy review rendered a mutation control %q", control)
		}
	}

	missing := sendAccess(handler, formRequest("/security/firewall/policy",
		url.Values{"csrf": {csrf.Value}, "policy": {policy}}.Encode()))
	requireRedirect(t, missing, "/login")
	badOrigin := formRequest("/security/firewall/policy", url.Values{"csrf": {csrf.Value}, "policy": {policy}}.Encode())
	badOrigin.Header.Set("Origin", "https://other.test")
	requireResponse(t, sendAccess(handler, badOrigin, session, csrf), http.StatusForbidden)
	wrongCSRF := formRequest("/security/firewall/policy", url.Values{"csrf": {"wrong"}, "policy": {policy}}.Encode())
	requireResponse(t, sendAccess(handler, wrongCSRF, session, csrf), http.StatusForbidden)
	jsonRequest := formRequest("/security/firewall/policy", url.Values{"csrf": {csrf.Value}, "policy": {policy}}.Encode())
	jsonRequest.Header.Set("Content-Type", "application/json")
	requireResponse(t, sendAccess(handler, jsonRequest, session, csrf), http.StatusUnsupportedMediaType)
	extra := url.Values{"csrf": {csrf.Value}, "policy": {policy}, "extra": {"value"}}
	requireResponse(t, sendAccess(handler, formRequest("/security/firewall/policy", extra.Encode()), session, csrf),
		http.StatusBadRequest)
	for _, value := range []string{"", "tcp 22", "tcp 22 private", "tcp 22 0.0.0.0/0\nsctp 53 ::/0"} {
		requireResponse(t, postAccess(handler, "/security/firewall/policy", url.Values{"policy": {value}}, csrf, session),
			http.StatusBadRequest)
	}
	if len(backend.policyRequests) != 0 {
		t.Fatal("a malformed policy review reached the service gateway")
	}

	view = postAccess(handler, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session)
	requireResponse(t, view, http.StatusOK, "Typed policy review", "Validated", "restricted", "any",
		"sshd", "Candidate inet lemper ruleset", "table inet lemper", "203.0.113.0/24",
		"Established and related connections", "Apply the reviewed policy from the host CLI")
	if len(backend.policyRequests) != 1 || backend.policyRequests[0].Subject != operatorID ||
		len(backend.policyRequests[0].Rules) != 1 ||
		backend.policyRequests[0].Rules[0].Port != 22 ||
		!slices.Equal(backend.policyRequests[0].Rules[0].Sources, []string{"203.0.113.0/24", "::/0"}) {
		t.Fatalf("unexpected policy review request: %+v", backend.policyRequests)
	}
	if view.Header().Get("Cache-Control") != "no-store" ||
		!strings.Contains(view.Header().Get("Content-Security-Policy"), "form-action 'self'") {
		t.Fatal("the policy review response lacked private form headers")
	}

	backend.policy = firewallPolicyReview()
	backend.policy.Rules[0].Port = 2222
	requireResponse(t, postAccess(handler, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session),
		http.StatusServiceUnavailable, "The firewall review is unavailable.")
	backend.policy = firewallPolicyReview()
	for _, tc := range []struct {
		err     error
		status  int
		message string
	}{
		{servicejobs.ErrDenied, http.StatusForbidden, "Firewall review access is unavailable for this account."},
		{servicejobs.ErrConflict, http.StatusConflict, "The published stack inventory changed during the review. Reload and try again."},
		{servicejobs.ErrBusy, http.StatusTooManyRequests, "Another host operation is running. Try the review again shortly."},
		{servicejobs.ErrUnavailable, http.StatusServiceUnavailable, "The firewall review is unavailable."},
		{errors.New("private adapter diagnostics"), http.StatusServiceUnavailable, "The firewall review is unavailable."},
	} {
		backend.policyErr = tc.err
		response := postAccess(handler, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session)
		requireResponse(t, response, tc.status, tc.message, "Typed policy review", `role="alert"`)
		if strings.Contains(response.Body.String(), "private adapter diagnostics") {
			t.Fatal("a policy review failure exposed adapter diagnostics")
		}
	}
	backend.policyErr = nil
	backend.policy = firewallPolicyReview()
	backend.policy.Generation = 5
	requireResponse(t, postAccess(handler, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session),
		http.StatusConflict, "The published stack inventory changed during the review. Reload and try again.")
	backend.policy = firewallPolicyReview()

	backend.policyAfter = func() { dashboard.Generation++ }
	requireResponse(t, postAccess(handler, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session),
		http.StatusConflict, "The published stack inventory changed during the review. Reload and try again.")
	backend.policyAfter = nil
	dashboard.Generation = 4
	backend.policyAfter = func() { dashboard.FirewallReview = false }
	requireResponse(t, postAccess(handler, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session),
		http.StatusConflict, "The published stack inventory changed during the review. Reload and try again.")
	dashboard.FirewallReview = true
	backend.policyAfter = nil

	noBackend, err := NewAdminServicesHandler(store, func(subject string) bool { return subject == operatorID },
		func(string) (*inventory.AdminDashboard, error) { return dashboard, nil }, nil, nil, &nginxBackend{})
	if err != nil {
		t.Fatal(err)
	}
	requireResponse(t, postAccess(noBackend, "/security/firewall/policy", url.Values{"policy": {policy}}, csrf, session),
		http.StatusServiceUnavailable, "The firewall review is unavailable.")
}
