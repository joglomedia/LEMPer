package server

import (
	"context"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
)

type dnsBackend struct {
	check func(dnsjobs.CheckRequest) (dnsjobs.Result, error)
}

func (b dnsBackend) Catalog(_ context.Context, subject string) (dnsjobs.Catalog, error) {
	if subject != customerID {
		return dnsjobs.Catalog{}, dnsjobs.ErrDenied
	}
	return dnsjobs.Catalog{Zones: []dnsjobs.Zone{
		{ID: "customer-zone", Domain: "shop.example", Provider: "external", Generation: 3,
			Incarnation: strings.Repeat("a", 32), IPv4: "192.0.2.10", MailHost: "mail.shop.example"},
		{ID: "local-zone", Domain: "tenant.example", Provider: "knot", Generation: 1,
			Incarnation: strings.Repeat("b", 32), Pending: strings.Repeat("c", 64)},
	}}, nil
}

func (b dnsBackend) Check(_ context.Context, req dnsjobs.CheckRequest) (dnsjobs.Result, error) {
	return b.check(req)
}

func TestDNSReviewAndSessionScope(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	match, revoke := false, false
	var failure error
	calls := 0
	want := dnsjobs.CheckRequest{Subject: customerID, Zone: "customer-zone", Generation: 3, Incarnation: strings.Repeat("a", 32)}
	b := dnsBackend{check: func(req dnsjobs.CheckRequest) (dnsjobs.Result, error) {
		calls++
		if req != want {
			t.Fatalf("unexpected check target %+v", req)
		}
		if revoke {
			if err := store.Logout(session.Value); err != nil {
				t.Fatal(err)
			}
		}
		return dnsjobs.Result{Zone: req.Zone, Generation: req.Generation, Incarnation: req.Incarnation, Match: match}, failure
	}}
	h, err := NewHostingDNSHandler(store, func(string) bool { return true }, &testHosting{}, nil, nil, nil, b)
	if err != nil {
		t.Fatal(err)
	}
	admin := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	requireResponse(t, getAccess(accessFor(t, Admin, admin, func(string) bool { return true }), "/dns"), 404)
	requireRedirect(t, getAccess(h, "/dns"), "/login")
	page := getAccess(h, "/dns", session)
	requireResponse(t, page, 200, "shop.example. A 192.0.2.10", "shop.example. MX 10 mail.shop.example.", "Not published", strings.Repeat("c", 64))
	if strings.Count(page.Body.String(), "<form") != 1 {
		t.Fatal("expected one external check form")
	}
	form := url.Values{}
	for _, key := range []string{"csrf", "zone", "generation", "incarnation"} {
		field := regexp.MustCompile(`name="` + key + `" value="([^"]+)"`).FindStringSubmatch(page.Body.String())
		if len(field) != 2 {
			t.Fatalf("missing reviewed field %s", key)
		}
		form.Set(key, field[1])
	}
	nonce := responseCookie(t, page, Tenant, "csrf")
	body := form.Encode()
	const path = "/dns/check"
	for _, field := range []string{"subject", "domain", "server", "port", "ipv4"} {
		requireResponse(t, sendAccess(h, formRequest(path, body+"&"+field+"=other"), session, nonce), 400)
	}
	for key, value := range map[string]string{"zone": "another", "generation": "4", "incarnation": strings.Repeat("b", 32)} {
		form.Set(key, value)
		requireResponse(t, sendAccess(h, formRequest(path, form.Encode()), session, nonce), 403)
		form, _ = url.ParseQuery(body)
	}
	req := formRequest(path, body)
	req.Header.Set("Origin", "https://elsewhere.test")
	requireResponse(t, sendAccess(h, req, session, nonce), 403)
	if calls != 0 {
		t.Fatal("unreviewed check reached backend")
	}
	requireResponse(t, sendAccess(h, formRequest(path, body), session, nonce), 200, "Not verified.", "Check authoritative DNS")
	match = true
	requireResponse(t, sendAccess(h, formRequest(path, body), session, nonce), 200, "Verified.")
	failure = dnsjobs.ErrConflict
	requireResponse(t, sendAccess(h, formRequest(path, body), session, nonce), 409)
	failure = nil
	revoke = true
	resp := sendAccess(h, formRequest(path, body), session, nonce)
	requireResponse(t, resp, 401)
	if strings.Contains(resp.Body.String(), "Verified.") || calls != 4 {
		t.Fatal("revoked session received the result or invalid request reached the adapter")
	}
}
