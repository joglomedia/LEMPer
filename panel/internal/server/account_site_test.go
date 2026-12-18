package server

import (
	"context"
	"net/http"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

type siteBackendFixture struct {
	testAccountBackend
	site func(accountjobs.SiteRequest) (accountjobs.SiteStatus, error)
}

func (f siteBackendFixture) Site(_ context.Context, input accountjobs.SiteRequest) (accountjobs.SiteStatus, error) {
	return f.site(input)
}

func TestManagedSiteReviewAndRetryBindAccountAndAction(t *testing.T) {
	const path = "/accounts/site/" + customerID
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	var called []accountjobs.SiteRequest
	backend := siteBackendFixture{
		testAccountBackend: testAccountBackend{catalog: func(string) (accountjobs.Catalog, error) { return accountCatalog(), nil }},
		site: func(input accountjobs.SiteRequest) (accountjobs.SiteStatus, error) {
			called = append(called, input)
			result := accountjobs.SiteStatus{Subject: customerID, Domain: "customer.test", State: "live", Revision: strings.Repeat("a", 64)}
			if input.Operation == "pause" {
				result.State, result.Retry = "pending", &input
				if len(called) == 3 {
					result.State, result.Retry, result.Revision = "paused", nil, strings.Repeat("b", 64)
				}
			}
			return result, nil
		},
	}
	h, err := NewAdminAccountsHandler(store, func(actor string) bool { return actor == operatorID }, func(string) (*inventory.AdminDashboard, error) {
		return nil, nil
	}, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	tenant := accessFor(t, Tenant, openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant), func(string) bool { return true })
	requireResponse(t, getAccess(tenant, path), http.StatusNotFound)
	requireRedirect(t, getAccess(h, path), "/login")
	requireResponse(t, getAccess(h, "/accounts", session), http.StatusOK, `href="`+path+`"`)
	page := getAccess(h, path, session)
	requireResponse(t, page, http.StatusOK, "customer.test", "Confirm pause", "HTTP 503")
	nonce := responseCookie(t, page, Admin, "csrf")
	form := url.Values{}
	for _, key := range []string{"csrf", "operation", "revision", "request_id"} {
		match := regexp.MustCompile(`name="` + key + `" value="([^"]+)"`).FindStringSubmatch(page.Body.String())
		if len(match) != 2 {
			t.Fatalf("managed site review omitted %s", key)
		}
		form.Set(key, match[1])
	}
	raw := form.Encode()
	form.Set("operation", "resume")
	requireResponse(t, sendAccess(h, formRequest(path, form.Encode()), session, nonce), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest("/accounts/site/other", raw), session, nonce), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(path, raw), session, nonce), http.StatusAccepted,
		`data-site-state="pending"`, "Retry site change", `name="request_id" value="`+form.Get("request_id")+`"`)
	requireResponse(t, sendAccess(h, formRequest(path, raw), session, nonce), http.StatusOK,
		`data-site-state="paused"`, "Nginx loaded the change.", "Confirm resume")
	if len(called) != 3 || called[1] != called[2] || called[1].Actor != operatorID {
		t.Fatalf("unexpected managed site requests: %+v", called)
	}
}
