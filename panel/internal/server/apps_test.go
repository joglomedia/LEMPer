package server

import (
	"context"
	"fmt"
	"html"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/auth"
)

const appSwitchRoute = "/apps/runtime"

type testApps struct {
	catalog   func(string) (appjobs.Catalog, error)
	switchApp func(appjobs.Submission) (appjobs.Result, error)
	deploy    func(appjobs.DeployRequest) (appjobs.DeployResult, error)
}

func (b testApps) Catalog(_ context.Context, subject string) (appjobs.Catalog, error) {
	return b.catalog(subject)
}

func (b testApps) Switch(_ context.Context, input appjobs.Submission) (appjobs.Result, error) {
	return b.switchApp(input)
}

func (b testApps) Deploy(_ context.Context, input appjobs.DeployRequest) (appjobs.DeployResult, error) {
	return b.deploy(input)
}

func appsCatalog() appjobs.Catalog {
	return appjobs.Catalog{Resources: []appjobs.Resource{
		{ID: "site-parent", Kind: "site", Name: "shared.test", AppType: "Website", DocumentRoot: "/srv/site/public", Mount: "/", Runtime: "static", Generation: 1, Choices: []string{}},
		{ID: "app-desk", Kind: "app", Name: "shared.test", AppType: "laravel", DocumentRoot: "/srv/desk/public", Mount: "/desk", Runtime: "php@8.3", Generation: 3, Revision: strings.Repeat("a", 64), Choices: []string{"php@8.4"}},
	}}
}

func appTenantSession(t *testing.T, store *auth.Store) *http.Cookie {
	t.Helper()
	invite, _, err := store.Issue(customerID, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Redeem(customerID, invite, firstPassword, ""); err != nil {
		t.Fatal(err)
	}
	session, err := store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}
	return &http.Cookie{Name: "__Host-lemper-tenant-session", Value: session}
}

func TestAppsCatalogAndTenantRoutes(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	read := true
	var catalogErr error
	reads := 0
	backend := testApps{catalog: func(subject string) (appjobs.Catalog, error) {
		if subject != customerID {
			t.Fatal("catalog did not use session subject")
		}
		reads++
		return appsCatalog(), catalogErr
	}}
	hosting := &testHosting{sites: func(string) ([]Site, *Quota, error) { return nil, nil, nil }}
	h, err := NewHostingAppsHandler(store, func(string) bool { return read }, hosting, backend)
	if err != nil {
		t.Fatal(err)
	}
	adminStore := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	admin := accessFor(t, Admin, adminStore, func(string) bool { return true })
	adminSession := stackSession(t, adminStore, Admin)
	requireResponse(t, getAccess(admin, "/apps", adminSession), http.StatusNotFound)
	requireResponse(t, sendAccess(admin, formRequest(appSwitchRoute, ""), adminSession), http.StatusNotFound)
	requireRedirect(t, getAccess(h, "/apps"), "/login")
	requireRedirect(t, getAccess(h, "/apps", adminSession), "/login")
	wrongRoleCookie := *adminSession
	wrongRoleCookie.Name = session.Name
	requireRedirect(t, getAccess(h, "/apps", &wrongRoleCookie), "/login")
	requireResponse(t, getAccess(h, appSwitchRoute, session), http.StatusMethodNotAllowed)
	requireResponse(t, getAccess(h, "/apps?subject=other", session), http.StatusBadRequest)
	requireResponse(t, getAccess(h, "/", session), http.StatusOK, `href="/apps">Manage web apps`)
	requireResponse(t, getAccess(h, "/sites", session), http.StatusOK, `href="/apps">Web apps`)
	page := getAccess(h, "/apps", session)
	requireResponse(t, page, http.StatusOK, "Laravel", "shared.test", "/srv/desk/public", "/srv/site/public", "php@8.3", "static",
		`data-app-id="app-desk"`, `name="runtime"`, `value="php@8.4"`)
	if strings.Count(page.Body.String(), `<form`) != 1 || strings.Contains(page.Body.String(), `data-app-id="site-parent"`) {
		t.Fatal("site metadata included an app switch form")
	}
	if page.Header().Get("Cache-Control") != "no-store" || page.Header().Get("Referrer-Policy") != "no-referrer" {
		t.Fatal("catalog did not set privacy headers")
	}
	catalogErr = fmt.Errorf("fixture /srv/other and /run/other.sock: %w", appjobs.ErrDenied)
	denied := getAccess(h, "/apps", session)
	requireResponse(t, denied, http.StatusForbidden)
	if strings.Contains(denied.Body.String(), "other") {
		t.Fatal("backend details reached the browser")
	}
	read = false
	requireResponse(t, getAccess(h, "/apps", session), http.StatusForbidden)
	if reads != 2 {
		t.Fatalf("catalog called %d times, want 2", reads)
	}
}

func TestAppSwitchRequiresSessionBoundCSRFAndPreservesRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var calls []appjobs.Submission
	var switchErr error
	state := "applied"
	backend := testApps{
		catalog: func(string) (appjobs.Catalog, error) { return appsCatalog(), nil },
		switchApp: func(input appjobs.Submission) (appjobs.Result, error) {
			calls = append(calls, input)
			runtime := input.Runtime
			switch state {
			case "rolled_back":
				runtime = "php@8.3"
			case "recovery_required":
				runtime = "unknown"
			}
			return appjobs.Result{App: input.App, Runtime: runtime, State: state}, switchErr
		},
	}
	h, err := NewHostingAppsHandler(store, func(string) bool { return true }, &testHosting{}, backend)
	if err != nil {
		t.Fatal(err)
	}
	page := getAccess(h, "/apps", session)
	requireResponse(t, page, http.StatusOK)
	nonce := responseCookie(t, page, Tenant, "csrf")
	form := url.Values{"runtime": {"php@8.4"}}
	for _, field := range []string{"csrf", "app", "generation", "revision", "request_id"} {
		match := regexp.MustCompile(`name="` + field + `" value="([^"]+)"`).FindStringSubmatch(page.Body.String())
		if len(match) != 2 {
			t.Fatalf("catalog omitted %s", field)
		}
		form.Set(field, html.UnescapeString(match[1]))
	}
	if form.Get("csrf") == nonce.Value || len(form.Get("request_id")) != 32 {
		t.Fatal("catalog omitted a session-bound CSRF token or request ID")
	}
	requireResponse(t, sendAccess(h, formRequest(appSwitchRoute, form.Encode()), session), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(appSwitchRoute, form.Encode()+"&subject=other"), session, nonce), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, formRequest(appSwitchRoute, form.Encode()+"&runtime=php%408.5"), session, nonce), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, formRequest(appSwitchRoute, form.Encode()+"&"), session, nonce), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, formRequest(appSwitchRoute, strings.Replace(form.Encode(), "generation=3", "generation=03", 1)), session, nonce), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, formRequest(appSwitchRoute+"?", form.Encode()), session, nonce), http.StatusBadRequest)
	foreign := formRequest(appSwitchRoute, form.Encode())
	foreign.Header.Set("Origin", "https://other.test")
	requireResponse(t, sendAccess(h, foreign, session, nonce), http.StatusForbidden)
	extraOrigin := formRequest(appSwitchRoute, form.Encode())
	extraOrigin.Header.Add("Origin", panelOrigin)
	requireResponse(t, sendAccess(h, extraOrigin, session, nonce), http.StatusForbidden)
	rebound := *session
	rebound.Value, err = store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}
	requireResponse(t, sendAccess(h, formRequest(appSwitchRoute, form.Encode()), &rebound, nonce), http.StatusForbidden)
	if len(calls) != 0 {
		t.Fatal("an invalid form reached the switch backend")
	}
	body := form.Encode()
	switchErr = appjobs.ErrBusy
	busy := sendAccess(h, formRequest(appSwitchRoute, body), session, nonce)
	requireResponse(t, busy, http.StatusServiceUnavailable, `id="app-result" class="card" data-state="pending"`,
		`Retry this request`, `Requested <strong>php@8.4</strong> for app <code>app-desk</code>`)
	if len(calls) != 1 {
		t.Fatal("busy request retried without a postback")
	}
	retry := appForm(t, busy, appSwitchRoute)
	if retry.Get("csrf") == form.Get("csrf") {
		t.Fatal("retry reused the initial form token")
	}
	for field, changed := range map[string]string{
		"app": "app-other", "generation": "4", "revision": strings.Repeat("b", 64),
		"request_id": strings.Repeat("c", 32), "runtime": "php@8.5",
	} {
		if retry.Get(field) != form.Get(field) {
			t.Fatalf("retry changed %s", field)
		}
		retry.Set(field, changed)
		requireResponse(t, sendAccess(h, formRequest(appSwitchRoute, retry.Encode()), session, nonce), http.StatusForbidden)
		retry.Set(field, form.Get(field))
	}
	if len(calls) != 1 {
		t.Fatal("a changed retry reached the switch backend")
	}
	switchErr = fmt.Errorf("diagnostic /srv/private: %w", appjobs.ErrConflict)
	stale := sendAccess(h, formRequest(appSwitchRoute, retry.Encode()), session, nonce)
	requireResponse(t, stale, http.StatusConflict, "Review its runtime")
	if strings.Contains(stale.Body.String(), "Retry this request") || strings.Contains(stale.Body.String(), "/srv/private") {
		t.Fatal("conflict echoed a retry or backend diagnostics")
	}
	switchErr = nil
	for _, result := range []string{"applied", "unchanged", "rolled_back", "recovery_required"} {
		state = result
		w := sendAccess(h, formRequest(appSwitchRoute, body), session, nonce)
		requireResponse(t, w, http.StatusOK, `data-state="`+result+`"`, form.Get("request_id"))
		if strings.Contains(w.Body.String(), "Retry this request") {
			t.Fatal("confirmed result included an automatic retry path")
		}
		if result == "recovery_required" {
			requireResponse(t, w, http.StatusOK, "Give your server operator", `Requested <strong>php@8.4</strong> for app <code>app-desk</code>`)
		}
	}
	want := appjobs.Submission{Subject: customerID, App: "app-desk", Generation: 3, Revision: form.Get("revision"), Runtime: "php@8.4", RequestID: form.Get("request_id")}
	if !slices.Equal(calls, []appjobs.Submission{want, want, want, want, want, want}) {
		t.Fatal("postbacks changed a request's identity or reviewed values")
	}
}

func appForm(t *testing.T, page *httptest.ResponseRecorder, route string) url.Values {
	t.Helper()
	match := regexp.MustCompile(`(?s)<form action="` + regexp.QuoteMeta(route) + `"[^>]*>(.*?)</form>`).FindStringSubmatch(page.Body.String())
	if match == nil {
		t.Fatalf("missing form for %s", route)
	}
	fields := url.Values{}
	for _, field := range regexp.MustCompile(`name="([^"]+)" value="([^"]*)"`).FindAllStringSubmatch(match[1], -1) {
		fields.Add(field[1], html.UnescapeString(field[2]))
	}
	return fields
}

func TestTenantDeploymentReviewRetryAndReceipt(t *testing.T) {
	const route = "/apps/deploy"
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	catalog := appsCatalog()
	site := &catalog.Resources[0]
	site.AppType, site.Name, site.Runtime = "snappymail", "webmail.test", "php@8.3"
	site.DocumentRoot = "/var/www/lemper-panel-projects/" + site.ID + "/public"
	site.Deployment = &appjobs.Deployment{Application: "snappymail", Version: "2.38.2", Revision: strings.Repeat("e", 64)}
	result := appjobs.DeployResult{Site: site.ID, Application: "snappymail", Version: "2.38.2", State: "deployed"}
	var calls []appjobs.DeployRequest
	var failure error
	read, revoke := true, false
	backend := testApps{
		catalog: func(subject string) (appjobs.Catalog, error) {
			if subject != customerID {
				t.Fatal("catalog used a different subject")
			}
			return catalog, nil
		},
		deploy: func(input appjobs.DeployRequest) (appjobs.DeployResult, error) {
			calls = append(calls, input)
			if revoke {
				store.Logout(session.Value)
			}
			return result, failure
		},
	}
	h, err := NewHostingAppsHandler(store, func(string) bool { return read }, &testHosting{}, backend)
	if err != nil {
		t.Fatal(err)
	}
	admin := accessFor(t, Admin, openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin), func(string) bool { return true })
	requireResponse(t, sendAccess(admin, formRequest(route, "")), http.StatusNotFound)
	requireResponse(t, sendAccess(h, formRequest(route, "")), http.StatusUnauthorized)
	requireResponse(t, getAccess(h, route, session), http.StatusMethodNotAllowed)
	page := getAccess(h, "/apps", session)
	requireResponse(t, page, http.StatusOK, "Deploy the staged SnappyMail <strong>2.38.2</strong> release to the empty site <bdi>webmail.test</bdi>")
	nonce := responseCookie(t, page, Tenant, "csrf")
	form := appForm(t, page, route)
	want := appjobs.DeployRequest{Subject: customerID, Site: site.ID, Generation: 1, Application: "snappymail", Revision: site.Deployment.Revision, RequestID: form.Get("request_id")}
	if len(form) != 6 || !want.Valid() {
		t.Fatal("deployment review lacks the exact fields or a request receipt")
	}
	switchToken := appForm(t, page, appSwitchRoute).Get("csrf")
	body := form.Encode()
	post := func(data string) *httptest.ResponseRecorder {
		return sendAccess(h, formRequest(route, data), session, nonce)
	}
	for _, tc := range []struct {
		field, value string
		status       int
	}{
		{"csrf", switchToken, 403}, {"csrf", nonce.Value, 403}, {"site", "other-site", 403}, {"request_id", strings.Repeat("1", 32), 403},
		{"revision", strings.Repeat("9", 64), 409}, {"generation", "2", 403}, {"generation", "01", 400}, {"application", "wordpress", 400},
	} {
		data, err := url.ParseQuery(body)
		if err != nil {
			t.Fatal(err)
		}
		data.Set(tc.field, tc.value)
		requireResponse(t, post(data.Encode()), tc.status)
	}
	for _, extra := range []string{"subject=other", "url=other", "path=other", "application=snappymail"} {
		requireResponse(t, post(body+"&"+extra), http.StatusBadRequest)
	}
	requireResponse(t, post(body+strings.Repeat("x", appjobs.MaxRequest)), http.StatusRequestEntityTooLarge)
	foreign := formRequest(route, body)
	foreign.Header.Set("Origin", "https://other.test")
	requireResponse(t, sendAccess(h, foreign, session, nonce), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(route+"?", body), session, nonce), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, formRequest(route, body), session), http.StatusForbidden)
	rebound := *session
	rebound.Value, err = store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}
	requireResponse(t, sendAccess(h, formRequest(route, body), &rebound, nonce), http.StatusForbidden)
	read = false
	requireResponse(t, post(body), http.StatusForbidden)
	read = true
	if len(calls) != 0 {
		t.Fatal("invalid request reached deployment backend")
	}

	failure = appjobs.ErrBusy
	busy := post(body)
	requireResponse(t, busy, http.StatusServiceUnavailable, `data-state="pending"`, "Retry this request", want.RequestID)
	retry := appForm(t, busy, route).Encode()
	if retry != body {
		t.Fatal("retry changed the reviewed request")
	}
	site.Deployment = nil // Completed jobs may have already consumed the staged release.
	failure = nil
	result.Version = "2.39.0"
	mismatch := post(retry)
	requireResponse(t, mismatch, http.StatusServiceUnavailable, `data-state="pending"`)
	if strings.Contains(mismatch.Body.String(), result.Version) {
		t.Fatal("unreviewed version appeared in receipt")
	}
	result.Version = "2.38.2"
	for _, state := range []string{"deployed", "recovery_required"} {
		result.State = state
		page := post(retry)
		requireResponse(t, page, http.StatusOK, `data-state="`+state+`"`, site.ID, result.Version, want.RequestID)
		if strings.Contains(page.Body.String(), "<form") || (state == "recovery_required" && !strings.Contains(page.Body.String(), "Operator recovery required")) {
			t.Fatal("incorrect terminal receipt or retry action")
		}
	}
	failure = fmt.Errorf("private details: %w", appjobs.ErrConflict)
	stale := post(body)
	requireResponse(t, stale, http.StatusConflict, "review the current deployment")
	if strings.Contains(stale.Body.String(), "<form") || strings.Contains(stale.Body.String(), "private details") {
		t.Fatal("stale request rendered a retry or exposed backend details")
	}
	failure, revoke = nil, true
	gone := post(body)
	requireResponse(t, gone, http.StatusUnauthorized)
	if strings.Contains(gone.Body.String(), want.RequestID) || len(calls) != 6 {
		t.Fatal("revoked session exposed the receipt or triggered another deployment")
	}
	for _, got := range calls {
		if got != want {
			t.Fatal("postback lost the session subject or reviewed request")
		}
	}
}
