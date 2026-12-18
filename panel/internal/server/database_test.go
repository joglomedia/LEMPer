package server

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
)

const databaseRoute = "/database"

type testDatabase struct {
	catalog     func(string) (databasejobs.Catalog, error)
	create      func(databasejobs.CreateRequest) (databasejobs.Result, error)
	rotate      func(databasejobs.RotateRequest) (databasejobs.RotateResult, error)
	delete      func(databasejobs.DeleteRequest) (databasejobs.DeleteResult, error)
	loginDelete func(databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error)
	export      func(databasejobs.ExportRequest) (databasejobs.ExportResult, error)
	download    func(databasejobs.DownloadRequest) (io.ReadCloser, int64, error)
	restore     func(databasejobs.RestoreRequest) (databasejobs.RestoreResult, error)
}

func (b testDatabase) DatabaseCatalog(_ context.Context, subject string) (databasejobs.Catalog, error) {
	return b.catalog(subject)
}

func (b testDatabase) DatabaseCreate(_ context.Context, input databasejobs.CreateRequest) (databasejobs.Result, error) {
	return b.create(input)
}

func (b testDatabase) DatabaseRotate(_ context.Context, input databasejobs.RotateRequest) (databasejobs.RotateResult, error) {
	return b.rotate(input)
}

func (b testDatabase) DatabaseDelete(_ context.Context, input databasejobs.DeleteRequest) (databasejobs.DeleteResult, error) {
	return b.delete(input)
}

func (b testDatabase) DatabaseLoginDelete(_ context.Context, input databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error) {
	return b.loginDelete(input)
}

func (b testDatabase) DatabaseExport(_ context.Context, input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
	return b.export(input)
}

func (b testDatabase) DownloadDatabaseExport(_ context.Context, input databasejobs.DownloadRequest) (io.ReadCloser, int64, error) {
	return b.download(input)
}

func (b testDatabase) DatabaseRestore(_ context.Context, input databasejobs.RestoreRequest) (databasejobs.RestoreResult, error) {
	return b.restore(input)
}

func databaseCatalog() databasejobs.Catalog {
	size := int64(4096)
	return databasejobs.Catalog{
		Sites:            []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		RotateSites:      []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		DeleteSites:      []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		LoginDeleteSites: []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		ExportSites:      []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		RestoreSites:     []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		RecoveryPoints:   []databasejobs.RecoveryPoint{},
		Resources: []databasejobs.Resource{
			{Kind: "database", Name: "app_db", State: "active", Managed: true, Bytes: &size},
			{Kind: "login", Name: "app.user", State: "active", Managed: true},
			{Kind: "login", Name: "pending.user", State: "pending", Managed: true},
			{Kind: "login", Name: "rotator", State: "active"},
		},
	}
}

func TestDatabaseCatalogShowsLiveDatabaseBytes(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	backend := testDatabase{catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil }}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "Database sizes come from the live local MariaDB catalog",
		"app_db", "4096 bytes")
}

func databaseHandler(t *testing.T, store *auth.Store, enrolled func(string) bool, backend databasejobs.Backend) http.Handler {
	t.Helper()
	h, err := NewHostingDatabaseHandler(store, enrolled, &testHosting{sites: func(string) ([]Site, *Quota, error) {
		return nil, nil, nil
	}}, nil, nil, nil, nil, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func reviewedDatabase(t *testing.T, h http.Handler, session *http.Cookie) (url.Values, *http.Cookie) {
	t.Helper()
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "shared.test", "app_db", "app.user", "Create a database")
	form := url.Values{"database": {"app_db"}, "login": {"app.user"}}
	for _, name := range []string{"csrf", "site", "generation", "request_id"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(page.Body.String())
		if len(field) != 2 {
			t.Fatalf("form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form, responseCookie(t, page, Tenant, "csrf")
}

func submitDatabase(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest(databaseRoute, form.Encode()), session, csrf)
}

func reviewedRotation(t *testing.T, h http.Handler, session *http.Cookie) (url.Values, *http.Cookie) {
	t.Helper()
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "Rotate a database login", "rotator", `action="/database/rotate"`)
	body := page.Body.String()
	body = body[strings.Index(body, `action="/database/rotate"`):]
	form := url.Values{"login": {"rotator"}}
	for _, name := range []string{"csrf", "site", "generation", "request_id"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(body)
		if len(field) != 2 {
			t.Fatalf("rotation form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form, responseCookie(t, page, Tenant, "csrf")
}

func submitRotation(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest("/database/rotate", form.Encode()), session, csrf)
}

func reviewedDeletion(t *testing.T, h http.Handler, session *http.Cookie) (url.Values, *http.Cookie) {
	t.Helper()
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "Delete a managed database", "app_db", `action="/database/delete"`,
		"Delete database permanently")
	body := page.Body.String()
	body = body[strings.Index(body, `action="/database/delete"`):]
	form := url.Values{"database": {"app_db"}, "confirm": {"delete"}}
	for _, name := range []string{"csrf", "site", "generation", "request_id"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(body)
		if len(field) != 2 {
			t.Fatalf("deletion form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form, responseCookie(t, page, Tenant, "csrf")
}

func submitDeletion(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest("/database/delete", form.Encode()), session, csrf)
}

func reviewedLoginDeletion(t *testing.T, h http.Handler, session *http.Cookie) (url.Values, *http.Cookie) {
	t.Helper()
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "Delete a managed database login", "app.user",
		`action="/database/login-delete"`, "Delete login permanently")
	body := page.Body.String()
	body = body[strings.Index(body, `action="/database/login-delete"`):]
	form := url.Values{"login": {"app.user"}, "confirm": {"delete"}}
	for _, name := range []string{"csrf", "site", "generation", "request_id"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(body)
		if len(field) != 2 {
			t.Fatalf("login deletion form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form, responseCookie(t, page, Tenant, "csrf")
}

func submitLoginDeletion(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest("/database/login-delete", form.Encode()), session, csrf)
}

func reviewedExport(t *testing.T, h http.Handler, session *http.Cookie) (url.Values, *http.Cookie) {
	t.Helper()
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "Export a managed database", "app_db",
		`action="/database/export"`, "root-private")
	body := page.Body.String()
	body = body[strings.Index(body, `action="/database/export"`):]
	form := url.Values{"database": {"app_db"}}
	for _, name := range []string{"csrf", "site", "generation", "request_id"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(body)
		if len(field) != 2 {
			t.Fatalf("export form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form, responseCookie(t, page, Tenant, "csrf")
}

func submitExport(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest("/database/export", form.Encode()), session, csrf)
}

func reviewedDownload(t *testing.T, page *httptest.ResponseRecorder) url.Values {
	t.Helper()
	body := page.Body.String()
	index := strings.Index(body, `action="/database/export/download"`)
	if index < 0 {
		t.Fatal("export result did not offer a download")
	}
	body = body[index:]
	form := url.Values{"database": {"app_db"}}
	for _, name := range []string{"csrf", "site", "generation", "request_id"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(body)
		if len(field) != 2 {
			t.Fatalf("download form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form
}

func submitDownload(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest("/database/export/download", form.Encode()), session, csrf)
}

func reviewedRestore(t *testing.T, page *httptest.ResponseRecorder) url.Values {
	t.Helper()
	body := page.Body.String()
	index := strings.Index(body, `action="/database/restore"`)
	if index < 0 {
		t.Fatal("export result did not offer an isolated restore")
	}
	body = body[index:]
	form := url.Values{"database": {"app_db"}}
	for _, name := range []string{"csrf", "site", "generation", "request_id", "source_request_id"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(body)
		if len(field) != 2 {
			t.Fatalf("restore form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form
}

func submitRestore(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest("/database/restore", form.Encode()), session, csrf)
}

func TestDatabaseRoutesAuthorizationAndCatalog(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	enrolled := true
	reads := 0
	backend := testDatabase{catalog: func(subject string) (databasejobs.Catalog, error) {
		reads++
		if subject != customerID {
			t.Fatal("catalog did not use the signed-in subject")
		}
		return databaseCatalog(), nil
	}}
	h := databaseHandler(t, store, func(string) bool { return enrolled }, backend)
	adminStore := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	admin := accessFor(t, Admin, adminStore, func(string) bool { return true })
	adminSession := stackSession(t, adminStore, Admin)
	requireResponse(t, getAccess(admin, databaseRoute, adminSession), http.StatusNotFound)
	requireResponse(t, sendAccess(admin, formRequest(databaseRoute, ""), adminSession), http.StatusNotFound)
	requireResponse(t, getAccess(admin, "/database/delete", adminSession), http.StatusNotFound)
	requireResponse(t, getAccess(admin, "/database/login-delete", adminSession), http.StatusNotFound)
	requireResponse(t, getAccess(admin, "/database/export", adminSession), http.StatusNotFound)
	requireResponse(t, getAccess(admin, "/database/export/download", adminSession), http.StatusNotFound)
	if strings.Contains(getAccess(admin, "/", adminSession).Body.String(), `href="/database"`) {
		t.Fatal("admin account linked to tenant databases")
	}
	requireRedirect(t, getAccess(h, databaseRoute), "/login")
	requireResponse(t, sendAccess(h, formRequest(databaseRoute, "")), http.StatusUnauthorized)
	wrongRole := *adminSession
	wrongRole.Name = session.Name
	requireRedirect(t, getAccess(h, databaseRoute, &wrongRole), "/login")
	requireResponse(t, getAccess(h, databaseRoute+"?site=other", session), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, httptest.NewRequest(http.MethodGet, panelOrigin+databaseRoute, strings.NewReader("site=other")), session), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, httptest.NewRequest(http.MethodPut, panelOrigin+databaseRoute, nil), session), http.StatusMethodNotAllowed)
	home := getAccess(h, "/", session)
	requireResponse(t, home, http.StatusOK, `href="/database">Manage databases`)
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "Managed databases and logins", "pending", "name=\"database\"", "name=\"login\"")
	if page.Header().Get("Cache-Control") != "no-store" || page.Header().Get("Referrer-Policy") != "same-origin" {
		t.Fatal("database page is missing privacy headers")
	}
	enrolled = false
	requireResponse(t, getAccess(h, databaseRoute, session), http.StatusForbidden)
	if reads != 1 {
		t.Fatalf("catalog called %d times, want 1", reads)
	}
}

func TestDatabaseCreateShowsPasswordOnce(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var reviewed databasejobs.CreateRequest
	calls := 0
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		create: func(input databasejobs.CreateRequest) (databasejobs.Result, error) {
			calls++
			if input != reviewed {
				t.Fatalf("create changed reviewed fields: %+v", input)
			}
			return databasejobs.Result{Database: input.Database, Login: input.Login, RequestID: input.RequestID,
				State: "applied", Password: strings.Repeat("x", 32)}, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedDatabase(t, h, session)
	reviewed = databasejobs.CreateRequest{Subject: customerID, Site: form.Get("site"), Generation: 2,
		RequestID: form.Get("request_id"), Database: "app_db", Login: "app.user"}
	created := submitDatabase(h, form, nonce, session)
	requireResponse(t, created, http.StatusOK, "Database created", reviewed.Database, reviewed.Login,
		strings.Repeat("x", 32), reviewed.RequestID)
	if strings.Count(created.Body.String(), strings.Repeat("x", 32)) != 1 {
		t.Fatal("password was rendered more than once")
	}
	after := getAccess(h, databaseRoute, session)
	requireResponse(t, after, http.StatusOK, "Managed databases and logins")
	if strings.Contains(after.Body.String(), strings.Repeat("x", 32)) {
		t.Fatal("password persisted into a later catalog page")
	}
	replay := submitDatabase(h, form, nonce, session)
	requireResponse(t, replay, http.StatusOK, "Database created", strings.Repeat("x", 32))
	if calls != 2 {
		t.Fatalf("create called %d times, want 2", calls)
	}
}

func TestDatabaseCreateFailuresAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var failure error
	calls := 0
	var reviewed databasejobs.CreateRequest
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		create: func(input databasejobs.CreateRequest) (databasejobs.Result, error) {
			calls++
			reviewed = input
			return databasejobs.Result{Database: input.Database, Login: input.Login, RequestID: input.RequestID,
				State: "applied", Password: strings.Repeat("y", 32)}, failure
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedDatabase(t, h, session)
	originalCSRF := form.Get("csrf")
	failure = databasejobs.ErrUnavailable
	pending := submitDatabase(h, form, nonce, session)
	requireResponse(t, pending, http.StatusServiceUnavailable, "Retry this request", "app_db", "app.user",
		"Retry database creation")
	if strings.Contains(pending.Body.String(), strings.Repeat("y", 32)) || strings.Contains(pending.Body.String(), "type=\"password\"") {
		t.Fatal("retry page exposed a password or password input")
	}
	if regexp.MustCompile(`name="csrf" value="`+regexp.QuoteMeta(originalCSRF)+`"`).FindString(pending.Body.String()) == "" ||
		regexp.MustCompile(`name="request_id" value="`+regexp.QuoteMeta(reviewed.RequestID)+`"`).FindString(pending.Body.String()) == "" {
		t.Fatal("retry form did not retain the reviewed non-secret fields")
	}
	failure = nil
	retried := submitDatabase(h, form, nonce, session)
	requireResponse(t, retried, http.StatusOK, "Database created", strings.Repeat("y", 32))
	for _, tc := range []struct {
		status  int
		failure error
		message string
	}{
		{http.StatusUnprocessableEntity, databasejobs.ErrCapacity, "capacity left"},
		{http.StatusConflict, databasejobs.ErrConflict, "no longer available"},
		{http.StatusForbidden, databasejobs.ErrDenied, "not available to this site"},
		{http.StatusTooManyRequests, databasejobs.ErrBusy, "in progress"},
	} {
		failure = tc.failure
		w := submitDatabase(h, form, nonce, session)
		requireResponse(t, w, tc.status, tc.message)
		if tc.status == http.StatusUnprocessableEntity || tc.status == http.StatusConflict ||
			tc.status == http.StatusForbidden {
			if strings.Contains(w.Body.String(), "Retry this request") {
				t.Fatalf("%v offered a retry", tc.failure)
			}
		}
	}
	failure = nil
	invalid := cloneValues(form)
	invalid.Set("database", "App_db")
	before := calls
	requireResponse(t, submitDatabase(h, invalid, nonce, session), http.StatusBadRequest)
	if calls != before {
		t.Fatal("invalid names reached the backend")
	}
	tampered := cloneValues(form)
	tampered.Set("site", "site-two")
	requireResponse(t, submitDatabase(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitDatabase(h, tampered, nonce, session), http.StatusForbidden)
}

func TestDatabaseCreateSessionRevocationDiscardsPassword(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		create: func(input databasejobs.CreateRequest) (databasejobs.Result, error) {
			if err := store.Disable(customerID); err != nil {
				t.Fatal(err)
			}
			return databasejobs.Result{Database: input.Database, Login: input.Login, RequestID: input.RequestID,
				State: "applied", Password: strings.Repeat("z", 32)}, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedDatabase(t, h, session)
	w := submitDatabase(h, form, nonce, session)
	if w.Code != http.StatusUnauthorized || strings.Contains(w.Body.String(), strings.Repeat("z", 32)) {
		t.Fatal("revoked session received the generated password")
	}
}

func TestDatabaseRotateShowsPasswordOnce(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var reviewed databasejobs.RotateRequest
	calls := 0
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		rotate: func(input databasejobs.RotateRequest) (databasejobs.RotateResult, error) {
			calls++
			reviewed = input
			return databasejobs.RotateResult{Login: input.Login, RequestID: input.RequestID,
				State: "applied", Password: strings.Repeat("r", 32)}, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedRotation(t, h, session)
	w := submitRotation(h, form, nonce, session)
	requireResponse(t, w, http.StatusOK, "Database login password rotated", "rotator", strings.Repeat("r", 32))
	if reviewed.Subject != customerID || reviewed.Site != "site-one" || reviewed.Generation != 2 || reviewed.Login != "rotator" {
		t.Fatalf("unexpected rotation %+v", reviewed)
	}
	if calls != 1 {
		t.Fatalf("rotate called %d times, want 1", calls)
	}
	again := getAccess(h, databaseRoute, session)
	if strings.Contains(again.Body.String(), strings.Repeat("r", 32)) {
		t.Fatal("catalog repeated the rotated password")
	}
	replay := submitRotation(h, form, nonce, session)
	requireResponse(t, replay, http.StatusOK, strings.Repeat("r", 32))
	if calls != 2 {
		t.Fatalf("replay rotate calls = %d, want 2", calls)
	}
}

func TestDatabaseRotateFailuresAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var failure error
	var reviewed databasejobs.RotateRequest
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		rotate: func(input databasejobs.RotateRequest) (databasejobs.RotateResult, error) {
			reviewed = input
			return databasejobs.RotateResult{Login: input.Login, RequestID: input.RequestID,
				State: "applied", Password: strings.Repeat("s", 32)}, failure
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedRotation(t, h, session)
	failure = databasejobs.ErrUnavailable
	pending := submitRotation(h, form, nonce, session)
	requireResponse(t, pending, http.StatusServiceUnavailable, "Retry this rotation", "rotator",
		"Retry password rotation")
	if strings.Contains(pending.Body.String(), strings.Repeat("s", 32)) {
		t.Fatal("rotation retry exposed a password")
	}
	if regexp.MustCompile(`name="request_id" value="`+regexp.QuoteMeta(reviewed.RequestID)+`"`).FindString(pending.Body.String()) == "" {
		t.Fatal("rotation retry did not retain the request ID")
	}
	failure = nil
	requireResponse(t, submitRotation(h, form, nonce, session), http.StatusOK,
		"Database login password rotated", strings.Repeat("s", 32))
	for _, tc := range []struct {
		status  int
		failure error
		message string
	}{
		{http.StatusConflict, databasejobs.ErrConflict, "no longer available for rotation"},
		{http.StatusForbidden, databasejobs.ErrDenied, "rotation is not available"},
		{http.StatusTooManyRequests, databasejobs.ErrBusy, "in progress"},
	} {
		failure = tc.failure
		requireResponse(t, submitRotation(h, form, nonce, session), tc.status, tc.message)
	}
	failure = nil
	invalid := cloneValues(form)
	invalid.Set("login", "root")
	requireResponse(t, submitRotation(h, invalid, nonce, session), http.StatusBadRequest)
	tampered := cloneValues(form)
	tampered.Set("site", "site-two")
	requireResponse(t, submitRotation(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitRotation(h, tampered, nonce, session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/database/rotate", session), http.StatusMethodNotAllowed)
}

func TestDatabaseDeleteShowsResultAndReplays(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var reviewed databasejobs.DeleteRequest
	calls := 0
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		delete: func(input databasejobs.DeleteRequest) (databasejobs.DeleteResult, error) {
			calls++
			reviewed = input
			return databasejobs.DeleteResult{Database: input.Database, RequestID: input.RequestID, State: "applied"}, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedDeletion(t, h, session)
	w := submitDeletion(h, form, nonce, session)
	requireResponse(t, w, http.StatusOK, "Database deleted", "app_db", "permanently", "unchanged")
	if reviewed.Subject != customerID || reviewed.Site != "site-one" || reviewed.Generation != 2 ||
		reviewed.Database != "app_db" || reviewed.RequestID != form.Get("request_id") {
		t.Fatalf("unexpected deletion %+v", reviewed)
	}
	if calls != 1 {
		t.Fatalf("delete called %d times, want 1", calls)
	}
	replay := submitDeletion(h, form, nonce, session)
	requireResponse(t, replay, http.StatusOK, "Database deleted", reviewed.RequestID)
	if calls != 2 {
		t.Fatalf("replay delete calls = %d, want 2", calls)
	}
}

func TestDatabaseDeleteFailuresAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var failure error
	var reviewed databasejobs.DeleteRequest
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		delete: func(input databasejobs.DeleteRequest) (databasejobs.DeleteResult, error) {
			reviewed = input
			return databasejobs.DeleteResult{Database: input.Database, RequestID: input.RequestID, State: "applied"}, failure
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedDeletion(t, h, session)
	failure = databasejobs.ErrUnavailable
	pending := submitDeletion(h, form, nonce, session)
	requireResponse(t, pending, http.StatusServiceUnavailable, "Retry this deletion", "app_db",
		"Retry database deletion")
	if regexp.MustCompile(`name="request_id" value="`+regexp.QuoteMeta(reviewed.RequestID)+`"`).FindString(pending.Body.String()) == "" {
		t.Fatal("deletion retry did not retain the request ID")
	}
	failure = nil
	requireResponse(t, submitDeletion(h, form, nonce, session), http.StatusOK,
		"Database deleted", "app_db")
	for _, tc := range []struct {
		status  int
		failure error
		message string
	}{
		{http.StatusConflict, databasejobs.ErrConflict, "still referenced by a site"},
		{http.StatusForbidden, databasejobs.ErrDenied, "deletion is not available"},
		{http.StatusTooManyRequests, databasejobs.ErrBusy, "in progress"},
	} {
		failure = tc.failure
		requireResponse(t, submitDeletion(h, form, nonce, session), tc.status, tc.message)
	}
	failure = nil
	invalid := cloneValues(form)
	invalid.Set("confirm", "yes")
	requireResponse(t, submitDeletion(h, invalid, nonce, session), http.StatusBadRequest)
	tampered := cloneValues(form)
	tampered.Set("database", "other_db")
	requireResponse(t, submitDeletion(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitDeletion(h, tampered, nonce, session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/database/delete", session), http.StatusMethodNotAllowed)
}

func TestDatabaseLoginDeleteShowsResultAndReplays(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var reviewed databasejobs.LoginDeleteRequest
	calls := 0
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		loginDelete: func(input databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error) {
			calls++
			reviewed = input
			return databasejobs.LoginDeleteResult{Login: input.Login, RequestID: input.RequestID, State: "applied"}, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedLoginDeletion(t, h, session)
	w := submitLoginDeletion(h, form, nonce, session)
	requireResponse(t, w, http.StatusOK, "Database login deleted", "app.user", "remaining grants", "unchanged")
	if reviewed.Subject != customerID || reviewed.Site != "site-one" || reviewed.Generation != 2 ||
		reviewed.Login != "app.user" || reviewed.RequestID != form.Get("request_id") {
		t.Fatalf("unexpected login deletion %+v", reviewed)
	}
	if calls != 1 {
		t.Fatalf("login delete called %d times, want 1", calls)
	}
	replay := submitLoginDeletion(h, form, nonce, session)
	requireResponse(t, replay, http.StatusOK, "Database login deleted", reviewed.RequestID)
	if calls != 2 {
		t.Fatalf("replay login delete calls = %d, want 2", calls)
	}
}

func TestDatabaseLoginDeleteFailuresAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var failure error
	var reviewed databasejobs.LoginDeleteRequest
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		loginDelete: func(input databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error) {
			reviewed = input
			return databasejobs.LoginDeleteResult{Login: input.Login, RequestID: input.RequestID, State: "applied"}, failure
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedLoginDeletion(t, h, session)
	failure = databasejobs.ErrUnavailable
	pending := submitLoginDeletion(h, form, nonce, session)
	requireResponse(t, pending, http.StatusServiceUnavailable, "Retry this login deletion", "app.user",
		"Retry login deletion")
	if regexp.MustCompile(`name="request_id" value="`+regexp.QuoteMeta(reviewed.RequestID)+`"`).FindString(pending.Body.String()) == "" {
		t.Fatal("login deletion retry did not retain the request ID")
	}
	failure = nil
	requireResponse(t, submitLoginDeletion(h, form, nonce, session), http.StatusOK,
		"Database login deleted", "app.user")
	for _, tc := range []struct {
		status  int
		failure error
		message string
	}{
		{http.StatusConflict, databasejobs.ErrConflict, "still grants access"},
		{http.StatusForbidden, databasejobs.ErrDenied, "login deletion is not available"},
		{http.StatusTooManyRequests, databasejobs.ErrBusy, "in progress"},
	} {
		failure = tc.failure
		requireResponse(t, submitLoginDeletion(h, form, nonce, session), tc.status, tc.message)
	}
	failure = nil
	invalid := cloneValues(form)
	invalid.Set("confirm", "yes")
	requireResponse(t, submitLoginDeletion(h, invalid, nonce, session), http.StatusBadRequest)
	tampered := cloneValues(form)
	tampered.Set("login", "other.user")
	requireResponse(t, submitLoginDeletion(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitLoginDeletion(h, tampered, nonce, session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/database/login-delete", session), http.StatusMethodNotAllowed)
}

func TestDatabaseExportShowsResultAndReplays(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var reviewed databasejobs.ExportRequest
	calls := 0
	staging := strings.Repeat("a", 64) + "/" + strings.Repeat("b", 32) + "/database.sql.gz"
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		export: func(input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
			calls++
			reviewed = input
			return databasejobs.ExportResult{Database: input.Database, RequestID: input.RequestID,
				State: "applied", Staging: staging, SHA256: strings.Repeat("c", 64), Bytes: 2048}, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedExport(t, h, session)
	w := submitExport(h, form, nonce, session)
	requireResponse(t, w, http.StatusOK, "Database export staged", "app_db", staging,
		strings.Repeat("c", 64), "2048 bytes", "root-only", "reviewed operator action")
	if strings.Contains(w.Body.String(), "/var/lib/") {
		t.Fatal("export response exposed an absolute staging path")
	}
	if reviewed.Subject != customerID || reviewed.Site != "site-one" || reviewed.Generation != 2 ||
		reviewed.Database != "app_db" || reviewed.RequestID != form.Get("request_id") {
		t.Fatalf("unexpected export %+v", reviewed)
	}
	if calls != 1 {
		t.Fatalf("export called %d times, want 1", calls)
	}
	replay := submitExport(h, form, nonce, session)
	requireResponse(t, replay, http.StatusOK, "Database export staged", reviewed.RequestID)
	if calls != 2 {
		t.Fatalf("replay export calls = %d, want 2", calls)
	}
}

func TestDatabaseExportFailuresAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var failure error
	var reviewed databasejobs.ExportRequest
	staging := strings.Repeat("a", 64) + "/" + strings.Repeat("b", 32) + "/database.sql.gz"
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		export: func(input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
			reviewed = input
			return databasejobs.ExportResult{Database: input.Database, RequestID: input.RequestID,
				State: "applied", Staging: staging, SHA256: strings.Repeat("c", 64), Bytes: 2048}, failure
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedExport(t, h, session)
	failure = databasejobs.ErrUnavailable
	pending := submitExport(h, form, nonce, session)
	requireResponse(t, pending, http.StatusServiceUnavailable, "Retry this export", "app_db",
		"Retry database export")
	if regexp.MustCompile(`name="request_id" value="`+regexp.QuoteMeta(reviewed.RequestID)+`"`).FindString(pending.Body.String()) == "" {
		t.Fatal("export retry did not retain the request ID")
	}
	failure = nil
	requireResponse(t, submitExport(h, form, nonce, session), http.StatusOK,
		"Database export staged", "app_db")
	for _, tc := range []struct {
		status  int
		failure error
		message string
	}{
		{http.StatusConflict, databasejobs.ErrConflict, "no longer available for export"},
		{http.StatusForbidden, databasejobs.ErrDenied, "export is not available"},
		{http.StatusTooManyRequests, databasejobs.ErrBusy, "in progress"},
	} {
		failure = tc.failure
		requireResponse(t, submitExport(h, form, nonce, session), tc.status, tc.message)
	}
	failure = nil
	tampered := cloneValues(form)
	tampered.Set("database", "other_db")
	requireResponse(t, submitExport(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitExport(h, tampered, nonce, session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/database/export", session), http.StatusMethodNotAllowed)
}

func TestDatabaseExportDownloadStreamsVerifiedArchive(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	payload := []byte("gzip-archive")
	staging := strings.Repeat("a", 64) + "/" + strings.Repeat("b", 32) + "/database.sql.gz"
	downloadAllowed := true
	var downloadFailure error
	var reviewed databasejobs.DownloadRequest
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		export: func(input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
			return databasejobs.ExportResult{Database: input.Database, RequestID: input.RequestID,
				State: "applied", Staging: staging, SHA256: strings.Repeat("c", 64), Bytes: int64(len(payload)),
				Download: downloadAllowed}, nil
		},
		download: func(input databasejobs.DownloadRequest) (io.ReadCloser, int64, error) {
			reviewed = input
			if downloadFailure != nil {
				return nil, 0, downloadFailure
			}
			return io.NopCloser(bytes.NewReader(payload)), int64(len(payload)), nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedExport(t, h, session)
	exported := submitExport(h, form, nonce, session)
	requireResponse(t, exported, http.StatusOK, "Download staged archive", `action="/database/export/download"`)
	downloadForm := reviewedDownload(t, exported)
	downloaded := submitDownload(h, downloadForm, nonce, session)
	if downloaded.Code != http.StatusOK || downloaded.Header().Get("Content-Type") != "application/gzip" ||
		downloaded.Header().Get("Content-Length") != strconv.Itoa(len(payload)) ||
		downloaded.Header().Get("X-Content-Type-Options") != "nosniff" ||
		!strings.Contains(downloaded.Header().Get("Content-Disposition"), `attachment; filename=app_db-`) ||
		!bytes.Equal(downloaded.Body.Bytes(), payload) {
		t.Fatalf("download response %d headers %v", downloaded.Code, downloaded.Header())
	}
	if reviewed.Subject != customerID || reviewed.Site != form.Get("site") ||
		reviewed.Generation != 2 || reviewed.RequestID != form.Get("request_id") || reviewed.Database != "app_db" {
		t.Fatalf("unexpected download request %+v", reviewed)
	}
	downloadFailure = databasejobs.ErrUnavailable
	failed := submitDownload(h, downloadForm, nonce, session)
	requireResponse(t, failed, http.StatusServiceUnavailable, "Retry this download", "Retry archive download")
	tampered := cloneValues(downloadForm)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitDownload(h, tampered, nonce, session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/database/export/download", session), http.StatusMethodNotAllowed)

	downloadAllowed = false
	form, nonce = reviewedExport(t, h, session)
	noDownload := submitExport(h, form, nonce, session)
	requireResponse(t, noDownload, http.StatusOK, "Database export staged")
	if strings.Contains(noDownload.Body.String(), `action="/database/export/download"`) {
		t.Fatal("rendered a download form without the download grant")
	}
}

func TestDatabaseRestoreShowsResultAndReplays(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	staging := strings.Repeat("a", 64) + "/" + strings.Repeat("b", 32) + "/database.sql.gz"
	restoreAllowed := true
	calls := 0
	var reviewed databasejobs.RestoreRequest
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		export: func(input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
			return databasejobs.ExportResult{Database: input.Database, RequestID: input.RequestID,
				State: "applied", Staging: staging, SHA256: strings.Repeat("c", 64), Bytes: 2048,
				Restore: restoreAllowed}, nil
		},
		restore: func(input databasejobs.RestoreRequest) (databasejobs.RestoreResult, error) {
			calls++
			reviewed = input
			return databasejobs.RestoreResult{Database: input.Database, RequestID: input.RequestID,
				SourceRequestID: input.SourceRequestID, Target: "lemper_restore_" + input.RequestID,
				State: "applied", Tables: 3, Bytes: 2048}, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedExport(t, h, session)
	exported := submitExport(h, form, nonce, session)
	requireResponse(t, exported, http.StatusOK, "Restore to isolated schema", `action="/database/restore"`)
	restoreForm := reviewedRestore(t, exported)
	restored := submitRestore(h, restoreForm, nonce, session)
	requireResponse(t, restored, http.StatusOK, "Isolated restore complete", "lemper_restore_",
		"Source database", "app_db", "Tables", "2048 bytes", "no login", "database-delete grant",
		"reviewed operator action")
	if reviewed.Subject != customerID || reviewed.Site != form.Get("site") ||
		reviewed.Generation != 2 || reviewed.RequestID != restoreForm.Get("request_id") ||
		reviewed.SourceRequestID != form.Get("request_id") || reviewed.Database != "app_db" {
		t.Fatalf("unexpected restore request %+v", reviewed)
	}
	if calls != 1 {
		t.Fatalf("restore called %d times, want 1", calls)
	}
	requireResponse(t, submitRestore(h, restoreForm, nonce, session), http.StatusOK,
		"Isolated restore complete", reviewed.RequestID)
	if calls != 2 {
		t.Fatalf("replay restore calls = %d, want 2", calls)
	}

	restoreAllowed = false
	form, nonce = reviewedExport(t, h, session)
	noRestore := submitExport(h, form, nonce, session)
	requireResponse(t, noRestore, http.StatusOK, "Database export staged")
	if strings.Contains(noRestore.Body.String(), `action="/database/restore"`) {
		t.Fatal("rendered a restore form without the restore grant")
	}
}

func TestDatabaseCatalogListsAppliedRecoveryPoints(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	point := databasejobs.RecoveryPoint{Site: "site-one", SiteName: "shared.test", Generation: 2,
		RequestID: strings.Repeat("e", 32), Database: "app_db", SHA256: strings.Repeat("f", 64),
		Bytes: 2048, Download: true, Restore: true}
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) {
			catalog := databaseCatalog()
			catalog.RecoveryPoints = []databasejobs.RecoveryPoint{point}
			return catalog, nil
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	page := getAccess(h, databaseRoute, session)
	requireResponse(t, page, http.StatusOK, "Staged database exports", "app_db", "shared.test",
		point.RequestID, "2048 bytes", `action="/database/export/download"`, `action="/database/restore"`)
	download := reviewedDownload(t, page)
	if download.Get("request_id") != point.RequestID || download.Get("database") != point.Database {
		t.Fatalf("unexpected recovery download form %v", download)
	}
	restore := reviewedRestore(t, page)
	if restore.Get("source_request_id") != point.RequestID || restore.Get("database") != point.Database ||
		restore.Get("request_id") == point.RequestID {
		t.Fatalf("unexpected recovery restore form %v", restore)
	}
}

func TestDatabaseRestoreFailuresAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	staging := strings.Repeat("a", 64) + "/" + strings.Repeat("b", 32) + "/database.sql.gz"
	var failure error
	badTarget := false
	var reviewed databasejobs.RestoreRequest
	backend := testDatabase{
		catalog: func(string) (databasejobs.Catalog, error) { return databaseCatalog(), nil },
		export: func(input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
			return databasejobs.ExportResult{Database: input.Database, RequestID: input.RequestID,
				State: "applied", Staging: staging, SHA256: strings.Repeat("c", 64), Bytes: 2048,
				Restore: true}, nil
		},
		restore: func(input databasejobs.RestoreRequest) (databasejobs.RestoreResult, error) {
			reviewed = input
			target := "lemper_restore_" + input.RequestID
			if badTarget {
				target = "app_db"
			}
			return databasejobs.RestoreResult{Database: input.Database, RequestID: input.RequestID,
				SourceRequestID: input.SourceRequestID, Target: target, State: "applied",
				Tables: 1, Bytes: 2048}, failure
		},
	}
	h := databaseHandler(t, store, func(string) bool { return true }, backend)
	form, nonce := reviewedExport(t, h, session)
	exported := submitExport(h, form, nonce, session)
	restoreForm := reviewedRestore(t, exported)

	failure = databasejobs.ErrUnavailable
	pending := submitRestore(h, restoreForm, nonce, session)
	requireResponse(t, pending, http.StatusServiceUnavailable, "Retry this isolated restore",
		"Retry isolated restore", reviewed.RequestID, reviewed.SourceRequestID)
	badTarget, failure = true, nil
	requireResponse(t, submitRestore(h, restoreForm, nonce, session), http.StatusServiceUnavailable,
		"Retry this isolated restore")
	badTarget = false
	requireResponse(t, submitRestore(h, restoreForm, nonce, session), http.StatusOK,
		"Isolated restore complete", reviewed.RequestID)
	for _, tc := range []struct {
		status  int
		failure error
		message string
	}{
		{http.StatusConflict, databasejobs.ErrConflict, "no longer available for restore"},
		{http.StatusForbidden, databasejobs.ErrDenied, "restore into an isolated schema is not available"},
		{http.StatusTooManyRequests, databasejobs.ErrBusy, "in progress"},
	} {
		failure = tc.failure
		requireResponse(t, submitRestore(h, restoreForm, nonce, session), tc.status, tc.message)
	}
	failure = nil
	tampered := cloneValues(restoreForm)
	tampered.Set("database", "other_db")
	requireResponse(t, submitRestore(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(restoreForm)
	tampered.Set("source_request_id", strings.Repeat("d", 32))
	requireResponse(t, submitRestore(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(restoreForm)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitRestore(h, tampered, nonce, session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/database/restore", session), http.StatusMethodNotAllowed)
}

func TestDatabaseCatalogErrorsFailClosed(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	for _, tc := range []struct {
		failure error
		status  int
	}{
		{nil, http.StatusOK},
		{databasejobs.ErrUnavailable, http.StatusServiceUnavailable},
		{databasejobs.ErrBusy, http.StatusTooManyRequests},
	} {
		backend := testDatabase{catalog: func(string) (databasejobs.Catalog, error) {
			return databaseCatalog(), tc.failure
		}}
		h := databaseHandler(t, store, func(string) bool { return true }, backend)
		w := getAccess(h, databaseRoute, session)
		if tc.failure != nil && w.Code != tc.status {
			t.Fatalf("%v returned %d, want %d", tc.failure, w.Code, tc.status)
		}
	}
}

func cloneValues(values url.Values) url.Values {
	clone := make(url.Values, len(values))
	for key, entries := range values {
		clone[key] = append([]string(nil), entries...)
	}
	return clone
}
