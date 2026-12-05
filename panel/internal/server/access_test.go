package server

import (
	"crypto/hmac"
	"crypto/sha1"
	"database/sql"
	"encoding/base32"
	"encoding/binary"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
)

const (
	panelOrigin   = "https://panel.test"
	customerID    = "customer-01"
	firstPassword = "private initial password"
	nextPassword  = "private replacement password"
)

func openStore(t *testing.T, path string, role Role) *auth.Store {
	t.Helper()
	store, err := auth.Open(path, string(role))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store
}

func accessFor(t *testing.T, role Role, store *auth.Store, enrolled func(string) bool) http.Handler {
	t.Helper()
	h, err := NewAccessHandler(role, store, enrolled)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func sendAccess(h http.Handler, req *http.Request, cookies ...*http.Cookie) *httptest.ResponseRecorder {
	for _, cookie := range cookies {
		req.AddCookie(cookie)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	return w
}

func getAccess(h http.Handler, path string, cookies ...*http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, httptest.NewRequest(http.MethodGet, panelOrigin+path, nil), cookies...)
}

func formRequest(path, body string) *http.Request {
	req := httptest.NewRequest(http.MethodPost, panelOrigin+path, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Origin", panelOrigin)
	return req
}

func postAccess(h http.Handler, path string, form url.Values, csrf *http.Cookie, cookies ...*http.Cookie) *httptest.ResponseRecorder {
	form.Set("csrf", csrf.Value)
	return sendAccess(h, formRequest(path, form.Encode()), append(cookies, csrf)...)
}

func responseCookie(t *testing.T, w *httptest.ResponseRecorder, role Role, name string) *http.Cookie {
	t.Helper()
	resp := w.Result()
	defer resp.Body.Close()
	for _, c := range resp.Cookies() {
		if c.Name == "__Host-lemper-"+string(role)+"-"+name {
			if c.Domain != "" || c.Path != "/" || !c.Secure || !c.HttpOnly || c.SameSite != http.SameSiteStrictMode {
				t.Errorf("%s cookie does not have host-only security attributes", name)
			}
			return c
		}
	}
	t.Fatalf("expected %s cookie on %d response", name, w.Code)
	return nil
}

func requireResponse(t *testing.T, w *httptest.ResponseRecorder, code int, contents ...string) {
	t.Helper()
	if w.Code != code {
		t.Fatalf("status = %d, want %d", w.Code, code)
	}
	for _, value := range contents {
		if !strings.Contains(w.Body.String(), value) {
			t.Errorf("response is missing %q", value)
		}
	}
}

func requireRedirect(t *testing.T, w *httptest.ResponseRecorder, path string) {
	t.Helper()
	requireResponse(t, w, http.StatusSeeOther)
	if location := w.Header().Get("Location"); location != path {
		t.Errorf("redirect = %q, want %q", location, path)
	}
}

func requireMatchingHead(t *testing.T, h http.Handler, path string, get *httptest.ResponseRecorder, cookies ...*http.Cookie) {
	t.Helper()
	head := sendAccess(h, httptest.NewRequest(http.MethodHead, panelOrigin+path, nil), cookies...)
	if head.Code != get.Code || head.Body.Len() != 0 {
		t.Errorf("HEAD %s status = %d (%d bytes), want GET status %d with empty body", path, head.Code, head.Body.Len(), get.Code)
	}
	if ctype := get.Header().Get("Content-Type"); ctype == "text/html; charset=utf-8" && get.Header().Get("Location") == "" {
		if head.Header().Get("Content-Type") != ctype ||
			head.Header().Get("Content-Length") != strconv.Itoa(get.Body.Len()) {
			t.Errorf("HEAD %s document headers = %v", path, head.Header())
		}
	}
	if head.Header().Get("Location") != get.Header().Get("Location") {
		t.Errorf("HEAD %s and GET returned different redirect locations", path)
	}
}

func TestAccountHEAD(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "access.db"), Tenant)
	h := accessFor(t, Tenant, store, func(string) bool { return false })
	for _, route := range []struct {
		path   string
		status int
	}{
		{"/", http.StatusOK},
		{"/login", http.StatusOK},
		{"/redeem", http.StatusOK},
		{"/?token=synthetic", http.StatusBadRequest},
		{"/logout", http.StatusMethodNotAllowed},
		{"/missing", http.StatusNotFound},
	} {
		get := getAccess(h, route.path)
		requireResponse(t, get, route.status)
		requireMatchingHead(t, h, route.path, get)
	}
}

func TestTenantAccountLifecycle(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "access.db"), Tenant)
	enrolled := true
	h := accessFor(t, Tenant, store, func(s string) bool { return enrolled && s == customerID })
	invite, _, err := store.Issue(customerID, false)
	if err != nil {
		t.Fatal(err)
	}
	root := getAccess(h, "/")
	requireResponse(t, root, http.StatusOK, "<h1>Hosting panel</h1>", `action="/login"`, `src="/assets/lemper-logo.svg"`,
		`href="/assets/lemper-icon.svg"`, `href="/assets/panel.css"`, `href="#main"`)
	csrf := responseCookie(t, root, Tenant, "csrf")
	requireResponse(t, root, http.StatusOK, `name="csrf" value="`+csrf.Value+`"`)
	if !strings.Contains(root.Header().Get("Content-Security-Policy"), "form-action 'self'") ||
		root.Header().Get("Cache-Control") != "no-store" ||
		strings.Contains(root.Body.String(), `name="otp"`) {
		t.Fatal("tenant sign-in form or security headers are incorrect")
	}
	requireResponse(t, getAccess(h, "/redeem", csrf), http.StatusOK, `name="token"`, `action="/redeem"`)

	redeemFields := url.Values{"subject": {customerID}, "token": {invite}, "password": {firstPassword}}
	enrolled = false
	denied := postAccess(h, "/redeem", redeemFields, csrf)
	requireResponse(t, denied, http.StatusUnauthorized, `role="alert"`)
	for _, secret := range []string{invite, firstPassword, customerID} {
		if strings.Contains(denied.Body.String(), secret) {
			t.Fatal("a failed request echoed submitted data")
		}
	}
	enrolled = true
	redeemed := postAccess(h, "/redeem", redeemFields, csrf)
	requireRedirect(t, redeemed, "/login")
	csrf = responseCookie(t, redeemed, Tenant, "csrf")
	if session := responseCookie(t, redeemed, Tenant, "session"); session.MaxAge >= 0 {
		t.Fatal("redemption created an authenticated session")
	}
	requireResponse(t, postAccess(h, "/redeem", redeemFields, csrf), http.StatusUnauthorized, `role="alert"`)

	loginFields := url.Values{"subject": {customerID}, "password": {firstPassword}}
	loggedIn := postAccess(h, "/login", loginFields, csrf)
	requireRedirect(t, loggedIn, "/")
	session := responseCookie(t, loggedIn, Tenant, "session")
	authCSRF := responseCookie(t, loggedIn, Tenant, "csrf")
	if authCSRF.Value == csrf.Value {
		t.Fatal("sign-in did not rotate the CSRF token")
	}
	page := getAccess(h, "/", session, authCSRF)
	requireResponse(t, page, http.StatusOK, "Signed in as <strong>"+customerID+"</strong>",
		`action="/password"`, `name="current_password"`, `name="new_password"`, `action="/logout"`)
	requireMatchingHead(t, h, "/", page, session, authCSRF)
	signedInRedirect := getAccess(h, "/redeem", session, authCSRF)
	requireRedirect(t, signedInRedirect, "/")
	requireMatchingHead(t, h, "/redeem", signedInRedirect, session, authCSRF)
	secondSession, err := store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}

	passwordFields := url.Values{"current_password": {firstPassword}, "new_password": {nextPassword}}
	enrolled = false
	viewDenied := getAccess(h, "/", session, authCSRF)
	requireResponse(t, viewDenied, http.StatusForbidden, `action="/logout"`)
	changeDenied := postAccess(h, "/password", passwordFields, authCSRF, session)
	requireResponse(t, changeDenied, http.StatusForbidden)
	for _, denied := range []*httptest.ResponseRecorder{viewDenied, changeDenied} {
		if strings.Contains(denied.Body.String(), customerID) || strings.Contains(denied.Body.String(), `action="/password"`) {
			t.Fatal("account details were visible without enrollment")
		}
	}
	loggedOut := postAccess(h, "/logout", url.Values{}, authCSRF, session)
	requireRedirect(t, loggedOut, "/login")
	if cleared := responseCookie(t, loggedOut, Tenant, "session"); cleared.MaxAge >= 0 {
		t.Fatal("logout did not clear the session cookie")
	}
	if _, err := store.Session(session.Value); err == nil {
		t.Fatal("logged-out session remains active")
	}
	if _, err := store.Session(secondSession); err != nil {
		t.Fatal("logout also revoked a separate session")
	}

	enrolled = true
	csrf = responseCookie(t, loggedOut, Tenant, "csrf")
	loggedIn = postAccess(h, "/login", loginFields, csrf)
	requireRedirect(t, loggedIn, "/")
	session = responseCookie(t, loggedIn, Tenant, "session")
	authCSRF = responseCookie(t, loggedIn, Tenant, "csrf")
	wrongPassword := url.Values{"current_password": {nextPassword}, "new_password": {nextPassword}}
	requireResponse(t, postAccess(h, "/password", wrongPassword, authCSRF, session), http.StatusUnauthorized, `role="alert"`)
	changed := postAccess(h, "/password", passwordFields, authCSRF, session)
	requireRedirect(t, changed, "/login")
	for _, token := range []string{session.Value, secondSession} {
		if _, err := store.Session(token); err == nil {
			t.Fatal("password change did not revoke all sessions")
		}
	}
	requireResponse(t, getAccess(h, "/", session), http.StatusOK, `action="/login"`)
	csrf = responseCookie(t, changed, Tenant, "csrf")
	requireResponse(t, postAccess(h, "/login", loginFields, csrf), http.StatusUnauthorized)
	loginFields.Set("password", nextPassword)
	requireRedirect(t, postAccess(h, "/login", loginFields, csrf), "/")
}

func TestLoginRevokesSessionWhenEnrollmentDisappears(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "access.db")
	store := openStore(t, dbPath, Tenant)
	invite, _, err := store.Issue(customerID, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Redeem(customerID, invite, firstPassword, ""); err != nil {
		t.Fatal(err)
	}
	reads := 0
	h := accessFor(t, Tenant, store, func(s string) bool {
		reads++
		return s == customerID && reads == 1
	})
	csrf := responseCookie(t, getAccess(h, "/"), Tenant, "csrf")
	w := postAccess(h, "/login", url.Values{"subject": {customerID}, "password": {firstPassword}}, csrf)
	requireResponse(t, w, http.StatusUnauthorized)
	if reads != 2 || w.Header().Get("Set-Cookie") != "" {
		t.Fatal("sign-in must recheck enrollment before sending any session cookie")
	}
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var sessions int
	if err := db.QueryRow("SELECT count(*) FROM sessions").Scan(&sessions); err != nil || sessions != 0 {
		t.Fatalf("sessions remaining = %d, err = %v", sessions, err)
	}
}

func authenticatorCode(t *testing.T, secret string, step int64) string {
	t.Helper()
	key, err := base32.StdEncoding.WithPadding(base32.NoPadding).DecodeString(secret)
	if err != nil {
		t.Fatal(err)
	}
	counter := binary.BigEndian.AppendUint64(nil, uint64(step))
	mac := hmac.New(sha1.New, key)
	_, _ = mac.Write(counter)
	digest := mac.Sum(nil)
	offset := digest[len(digest)-1] & 15
	return fmt.Sprintf("%06d", (binary.BigEndian.Uint32(digest[offset:])&0x7fffffff)%1_000_000)
}

func TestAdminAuthenticatorAndRoleCookies(t *testing.T) {
	const operator = "operator-01"
	dir := t.TempDir()
	adminStore := openStore(t, filepath.Join(dir, "admin.db"), Admin)
	tenantStore := openStore(t, filepath.Join(dir, "tenant.db"), Tenant)
	enrolled := func(s string) bool { return s == operator }
	admin := accessFor(t, Admin, adminStore, enrolled)
	tenant := accessFor(t, Tenant, tenantStore, enrolled)
	invite, secret, err := adminStore.Issue(operator, false)
	if err != nil {
		t.Fatal(err)
	}
	redeem := getAccess(admin, "/redeem")
	requireResponse(t, redeem, http.StatusOK, "<h1>Administration panel</h1>", `name="otp"`, `name="token"`)
	csrf := responseCookie(t, redeem, Admin, "csrf")
	fields := url.Values{"subject": {operator}, "token": {invite}, "password": {firstPassword}, "otp": {""}}
	requireResponse(t, postAccess(admin, "/redeem", fields, csrf), http.StatusUnauthorized)
	redeemOTP := authenticatorCode(t, secret, time.Now().Unix()/30)
	fields.Set("otp", redeemOTP)
	redeemed := postAccess(admin, "/redeem", fields, csrf)
	requireRedirect(t, redeemed, "/login")
	csrf = responseCookie(t, redeemed, Admin, "csrf")

	login := getAccess(admin, "/login", csrf)
	requireResponse(t, login, http.StatusOK, `name="otp"`)
	fields.Del("token")
	requireResponse(t, postAccess(admin, "/login", fields, csrf), http.StatusUnauthorized)
	fields.Set("otp", authenticatorCode(t, secret, time.Now().Unix()/30+1))
	loggedIn := postAccess(admin, "/login", fields, csrf)
	requireRedirect(t, loggedIn, "/")
	session := responseCookie(t, loggedIn, Admin, "session")
	requireResponse(t, getAccess(admin, "/", session), http.StatusOK, operator)
	requireResponse(t, getAccess(tenant, "/", session), http.StatusOK, `action="/login"`)
	// Even under the tenant cookie name, the admin token is unknown in SQLite.
	session.Name = "__Host-lemper-tenant-session"
	page := getAccess(tenant, "/", session)
	requireResponse(t, page, http.StatusOK, `action="/login"`)
	if strings.Contains(page.Body.String(), operator) {
		t.Fatal("an admin session granted tenant access")
	}
}

func TestAccessRequestValidation(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "access.db"), Tenant)
	h := accessFor(t, Tenant, store, func(string) bool { t.Fatal("invalid request checked enrollment"); return false })
	csrf := responseCookie(t, getAccess(h, "/login"), Tenant, "csrf")
	body := (url.Values{"subject": {customerID}, "password": {firstPassword}, "csrf": {csrf.Value}}).Encode()

	for i, test := range []struct {
		name   string
		change func(*http.Request)
		status int
		allow  string
	}{
		{"login method", func(r *http.Request) { r.Method = http.MethodPut }, http.StatusMethodNotAllowed, "GET, HEAD, POST"},
		{"root method", func(r *http.Request) { r.URL.Path = "/" }, http.StatusMethodNotAllowed, "GET, HEAD"},
		{"logout method", func(r *http.Request) { r.URL.Path, r.Method = "/logout", http.MethodGet }, http.StatusMethodNotAllowed, "POST"},
		{"password method", func(r *http.Request) { r.URL.Path, r.Method = "/password", http.MethodHead }, http.StatusMethodNotAllowed, "POST"},
		{"query", func(r *http.Request) { r.URL.RawQuery = "token=synthetic" }, http.StatusBadRequest, ""},
		{"missing origin", func(r *http.Request) { r.Header.Del("Origin") }, http.StatusForbidden, ""},
		{"null origin", func(r *http.Request) { r.Header.Set("Origin", "null") }, http.StatusForbidden, ""},
		{"foreign origin", func(r *http.Request) { r.Header.Set("Origin", "https://other.test") }, http.StatusForbidden, ""},
		{"wrong origin port", func(r *http.Request) { r.Header.Set("Origin", panelOrigin+":444") }, http.StatusForbidden, ""},
		{"insecure origin", func(r *http.Request) { r.Header.Set("Origin", "http://panel.test") }, http.StatusForbidden, ""},
		{"duplicate origin", func(r *http.Request) { r.Header.Add("Origin", panelOrigin) }, http.StatusForbidden, ""},
		{"forwarded host", func(r *http.Request) {
			r.Header.Set("Origin", "https://other.test")
			r.Header.Set("X-Forwarded-Host", "other.test")
		}, http.StatusForbidden, ""},
		{"json body", func(r *http.Request) { r.Header.Set("Content-Type", "application/json") }, http.StatusUnsupportedMediaType, ""},
		{"form encoding", func(r *http.Request) { r.Header.Set("Content-Encoding", "gzip") }, http.StatusUnsupportedMediaType, ""},
		{"duplicate media type", func(r *http.Request) {
			r.Header.Add("Content-Type", "application/x-www-form-urlencoded")
		}, http.StatusUnsupportedMediaType, ""},
		{"oversized length", func(r *http.Request) { r.ContentLength = maxFormBytes + 1 }, http.StatusRequestEntityTooLarge, ""},
		{"oversized chunked body", func(r *http.Request) {
			r.ContentLength = -1
			r.Body = formRequest("/login", strings.Repeat("x", maxFormBytes+1)).Body
		}, http.StatusRequestEntityTooLarge, ""},
		{"missing CSRF cookie", func(r *http.Request) { r.Header.Del("Cookie") }, http.StatusForbidden, ""},
		{"wrong CSRF cookie", func(r *http.Request) {
			r.Header.Set("Cookie", csrf.Name+"="+strings.Repeat("A", len(csrf.Value)))
		}, http.StatusForbidden, ""},
		{"duplicate CSRF cookie", func(r *http.Request) { r.AddCookie(csrf) }, http.StatusForbidden, ""},
		{"bad escape", func(r *http.Request) { r.Body = formRequest("/login", body+"%zz").Body }, http.StatusBadRequest, ""},
		{"unknown field", func(r *http.Request) { r.Body = formRequest("/login", body+"&unknown=x").Body }, http.StatusBadRequest, ""},
		{"duplicate field", func(r *http.Request) { r.Body = formRequest("/login", body+"&subject=x").Body }, http.StatusBadRequest, ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			r := formRequest("/login", body)
			r.RemoteAddr = fmt.Sprintf("192.0.2.%d:4000", i+1)
			r.AddCookie(csrf)
			test.change(r)
			w := sendAccess(h, r)
			requireResponse(t, w, test.status)
			if got := w.Header().Get("Allow"); got != test.allow {
				t.Errorf("Allow = %q, want %q", got, test.allow)
			}
			if strings.Contains(w.Body.String(), firstPassword) || w.Header().Get("Location") != "" {
				t.Fatal("invalid request returned submitted data or redirected")
			}
		})
	}
}

func TestAccessFailureThrottling(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "access.db"), Tenant)
	h := accessFor(t, Tenant, store, func(subject string) bool { return subject == customerID })
	csrf := responseCookie(t, getAccess(h, "/"), Tenant, "csrf")
	fields := url.Values{"subject": {"unknown-customer"}, "password": {firstPassword}}
	unknown := postAccess(h, "/login", fields, csrf)
	requireResponse(t, unknown, http.StatusUnauthorized)
	fields.Set("subject", customerID)
	noAccount := postAccess(h, "/login", fields, csrf)
	requireResponse(t, noAccount, http.StatusUnauthorized)
	if unknown.Body.String() != noAccount.Body.String() {
		t.Fatal("the error page disclosed whether the subject was enrolled")
	}
	badSession := &http.Cookie{Name: "__Host-lemper-tenant-session", Value: strings.Repeat("A", 43)}
	for i := 2; i < submissionsPerIP; i++ {
		requireResponse(t, getAccess(h, "/", badSession, csrf), http.StatusOK, `action="/login"`)
	}
	limited := getAccess(h, "/", badSession, csrf)
	requireResponse(t, limited, http.StatusTooManyRequests)
	if limited.Header().Get("Retry-After") == "" {
		t.Error("rate limit response is missing Retry-After")
	}
	form := formRequest("/login", fields.Encode())
	form.Header.Set("X-Forwarded-For", "192.0.2.120")
	requireResponse(t, sendAccess(h, form), http.StatusTooManyRequests)
	requireResponse(t, getAccess(h, "/login"), http.StatusOK)
	requireResponse(t, getAccess(h, "/healthz"), http.StatusOK, "tenant ready")
}

func TestAccessFailureLimitAcrossProxyClients(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "access.db"), Tenant)
	h := accessFor(t, Tenant, store, func(string) bool { return false })
	csrf := responseCookie(t, getAccess(h, "/"), Tenant, "csrf")
	body := (url.Values{"subject": {"unknown-customer"}, "password": {firstPassword}, "csrf": {csrf.Value}}).Encode()
	for i := range submissionsTotal + 1 {
		req := formRequest("/login", body)
		req.RemoteAddr = "@"
		req.Header.Set("X-Forwarded-For", fmt.Sprintf("192.0.2.%d", i+1))
		want := http.StatusUnauthorized
		if i == submissionsTotal {
			want = http.StatusTooManyRequests
		}
		requireResponse(t, sendAccess(h, req, csrf), want)
	}
}
