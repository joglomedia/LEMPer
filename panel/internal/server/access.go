package server

import (
	"bytes"
	"crypto/rand"
	"crypto/subtle"
	_ "embed"
	"encoding/base64"
	"errors"
	"html/template"
	"io"
	"mime"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

//go:embed assets/index.html
var indexHTML string

var (
	pages = template.Must(template.New("index").Parse(
		`{{define "island"}}` + islandHTML + `{{end}}{{define "activity"}}` + activityHTML + `{{end}}` +
			indexHTML + hostingHTML + fileActionsHTML + stackHTML + tlsHTML + accountsHTML + contactsHTML +
			accountSiteHTML + plansHTML + appsHTML + mailHTML + dnsHTML + nginxHTML + cacheHTML + securityHTML + databaseHTML))
	subjectID = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
)

const (
	maxFormBytes = 8 << 10
	csrfBytes    = 32
)

type accessBackends struct {
	hosting   Hosting
	cache     CacheBackend
	backup    backupjobs.Backend
	db        databasejobs.Backend
	mail      mailjobs.Backend
	dns       dnsjobs.Backend
	dnsEditor dnsjobs.EditBackend
	apps      appjobs.Backend
	overview  func(string) (*inventory.AdminDashboard, error)
	tls       tlsjobs.Backend
	accounts  accountjobs.Backend
	services  servicejobs.Backend
}

type accessHandler struct {
	accessBackends
	role         Role
	title        string
	store        *auth.Store
	enrolled     func(string) bool
	static       http.Handler
	sessionName  string
	csrfName     string
	failures     submissionLimiter
	dnsReviewKey [32]byte
}

// NewAccessHandler serves account access for a web role. enrolled must check
// the current subject snapshot for that role each time it is called.
func NewAccessHandler(role Role, store *auth.Store, enrolled func(subject string) bool) (http.Handler, error) {
	return newAccessHandler(role, store, enrolled, accessBackends{})
}

func newAccessHandler(role Role, store *auth.Store, enrolled func(string) bool, backends accessBackends) (http.Handler, error) {
	var title string
	switch role {
	case Tenant:
		title = "Hosting panel"
	case Admin:
		title = "Administration panel"
	default:
		return nil, errors.New("account access requires a web panel role")
	}
	if store == nil || enrolled == nil {
		return nil, errors.New("account access requires a store and enrollment check")
	}
	static, err := NewHandler(role)
	if err != nil {
		return nil, err
	}
	prefix := "__Host-lemper-" + string(role)
	h := &accessHandler{
		role: role, title: title, store: store, enrolled: enrolled, static: static, accessBackends: backends,
		sessionName: prefix + "-session", csrfName: prefix + "-csrf",
	}
	if backends.dnsEditor != nil {
		rand.Read(h.dnsReviewKey[:])
	}
	return h, nil
}

func (h *accessHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodHead {
		w = headResponse{w}
	}
	path := r.URL.EscapedPath()
	var get, post bool
	switch path {
	case "/":
		get = true
	case "/login", "/redeem":
		get, post = true, true
	case "/password", "/logout":
		post = true
	default:
		if route := cacheRoute.FindStringSubmatch(path); h.role == Tenant && h.cache != nil && route != nil {
			h.serveCache(w, r, route)
			return
		}
		if h.role == Tenant && h.dns != nil && (path == "/dns" || path == "/dns/check") {
			h.serveDNS(w, r, path == "/dns/check")
			return
		}
		if h.role == Tenant && h.dnsEditor != nil && (path == "/dns/records" || path == "/dns/preview" || path == "/dns/apply") {
			h.serveDNSEdit(w, r, path)
			return
		}
		if h.role == Tenant && h.mail != nil && (path == "/mail" || path == "/mail/password") {
			h.serveMail(w, r, path == "/mail/password")
			return
		}
		if h.role == Tenant && h.db != nil && (path == "/database" || path == "/database/rotate" ||
			path == "/database/delete" || path == "/database/login-delete" || path == "/database/export" ||
			path == "/database/export/download" || path == "/database/restore") {
			action := ""
			switch path {
			case "/database/rotate":
				action = "rotate"
			case "/database/delete":
				action = "delete"
			case "/database/login-delete":
				action = "login-delete"
			case "/database/export":
				action = "export"
			case "/database/export/download":
				action = "download"
			case "/database/restore":
				action = "restore"
			}
			h.serveDatabase(w, r, action)
			return
		}
		if h.role == Tenant && h.backup != nil && path == "/backup/restore" {
			h.serveBackupRestore(w, r)
			return
		}
		if h.role == Tenant && h.apps != nil && (path == "/apps" || path == "/apps/runtime" || path == "/apps/deploy") {
			h.serveApps(w, r, path)
			return
		}
		if h.hosting != nil && (path == "/sites" || path == "/files" || path == "/download" || fileActionRoute(path)) {
			h.serveHosting(w, r, path)
			return
		}
		if h.role == Admin && h.overview != nil && (path == "/stack" || path == "/api/v1/stack" || consolePath(path)) {
			h.serveStack(w, r)
			return
		}
		if h.role == Admin && h.overview != nil {
			if path == "/security" {
				h.serveSecurity(w, r)
				return
			}
			if path == "/security/firewall" {
				h.serveSecurityFirewall(w, r)
				return
			}
			if path == "/security/firewall/policy" {
				h.serveSecurityFirewallPolicy(w, r)
				return
			}
		}
		if h.role == Admin && h.services != nil && (path == "/services/nginx" || path == "/services/nginx/reload") {
			h.serveService(w, r, path == "/services/nginx/reload", "", "", servicejobs.ComponentOperation{}, "")
			return
		}
		if h.role == Admin && h.services != nil {
			if base, api := strings.CutPrefix(path, "/api/v1/"); api {
				if operation, id := servicejobs.PackageReceiptOperation("/" + base); operation.IsPackage() && id != "" {
					h.servePackageReceipt(w, r, operation, id)
					return
				}
			}
			if path == servicejobs.ComponentSiteChooserPath {
				h.serveEnrollmentChooser(w, r)
				return
			}
			if operation, site := servicejobs.ComponentSiteServiceOperation(path); operation.IsSiteBound() {
				h.serveService(w, r, r.Method == http.MethodPost, "", "", operation, site)
				return
			}
			if operation, id := servicejobs.PackageReceiptOperation(path); operation.IsPackage() {
				h.servePackageReceipt(w, r, operation, id)
				return
			}
			if operation := servicejobs.ComponentServiceOperation(path); operation.Valid() {
				h.serveService(w, r, r.Method == http.MethodPost, "", "", operation, "")
				return
			}
			if service, action, post := phpServiceRoute(path, r.Method); service.Valid() {
				h.serveService(w, r, post, service, action, servicejobs.ComponentOperation{}, "")
				return
			}
		}
		if h.tls != nil && tlsRoute(path) {
			h.serveTLS(w, r, path)
			return
		}
		if h.role == Admin && h.accounts != nil && (path == "/accounts" || path == "/accounts/apply") {
			h.serveAccounts(w, r, path == "/accounts/apply")
			return
		}
		if contacts, ok := h.accounts.(accountjobs.ContactsBackend); h.role == Admin && ok {
			if route := contactRoute.FindStringSubmatch(path); route != nil {
				h.serveContact(w, r, contacts, route[1])
				return
			}
		}
		if sites, ok := h.accounts.(accountjobs.SiteBackend); h.role == Admin && ok {
			if route := accountSiteRoute.FindStringSubmatch(path); route != nil {
				h.serveAccountSite(w, r, sites.Site, route[1], accountjobs.SitePath)
				return
			}
		}
		if lifecycle, ok := h.accounts.(accountjobs.LifecycleBackend); h.role == Admin && ok {
			if route := accountLifecycleRoute.FindStringSubmatch(path); route != nil {
				h.serveAccountSite(w, r, lifecycle.Lifecycle, route[1], accountjobs.LifecyclePath)
				return
			}
		}
		if retention, ok := h.accounts.(accountjobs.RetentionBackend); h.role == Admin && ok {
			if route := accountRetentionRoute.FindStringSubmatch(path); route != nil {
				h.serveAccountSite(w, r, retention.Retention, route[1], accountjobs.RetentionPath)
				return
			}
		}
		if plans, ok := h.accounts.(accountjobs.PlansBackend); h.role == Admin && ok &&
			(path == "/plans" || path == "/plans/review" || path == "/plans/apply") {
			h.servePlans(w, r, plans, path)
			return
		}
		h.static.ServeHTTP(w, r)
		return
	}
	setHeaders(w, "'self'")
	read := r.Method == http.MethodGet || r.Method == http.MethodHead
	if !(get && read || post && r.Method == http.MethodPost) {
		switch {
		case get && post:
			methodNotAllowed(w, "GET, HEAD, POST")
		case get:
			methodNotAllowed(w, "GET, HEAD")
		default:
			methodNotAllowed(w, "POST")
		}
		return
	}
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		requestError(w, http.StatusBadRequest)
		return
	}
	if read {
		h.view(w, r, path)
		return
	}
	if !sameOrigin(r) {
		requestError(w, http.StatusForbidden)
		return
	}
	h.submit(w, r, path)
}

type headResponse struct{ http.ResponseWriter }

func (headResponse) Write(data []byte) (int, error) { return len(data), nil }
func (w headResponse) Unwrap() http.ResponseWriter  { return w.ResponseWriter }

func sameOrigin(r *http.Request) bool {
	// The TLS-only Nginx vhost sets Host to its configured public hostname
	// before proxying over the private Unix listener.
	origins := r.Header.Values("Origin")
	if len(origins) != 1 || r.Host == "" {
		return false
	}
	origin := strings.TrimSuffix(origins[0], ":443")
	host := strings.TrimSuffix(r.Host, ":443")
	return strings.EqualFold(origin, "https://"+host)
}

func cookieValue(cookies []*http.Cookie, maxLength int) string {
	if len(cookies) == 1 && len(cookies[0].Value) <= maxLength {
		return cookies[0].Value
	}
	return ""
}

func setCookie(w http.ResponseWriter, name, value string, maxAge int) {
	http.SetCookie(w, &http.Cookie{
		Name: name, Value: value, Path: "/", MaxAge: maxAge,
		Secure: true, HttpOnly: true, SameSite: http.SameSiteStrictMode,
	})
}

func (h *accessHandler) newCSRF(w http.ResponseWriter) string {
	var raw [csrfBytes]byte
	rand.Read(raw[:])
	token := base64.RawURLEncoding.EncodeToString(raw[:])
	setCookie(w, h.csrfName, token, 0)
	return token
}

func (h *accessHandler) csrfToken(r *http.Request) string {
	token := cookieValue(r.CookiesNamed(h.csrfName), base64.RawURLEncoding.EncodedLen(csrfBytes))
	if decoded, err := base64.RawURLEncoding.Strict().DecodeString(token); err == nil && len(decoded) == csrfBytes {
		return token
	}
	return ""
}

type page struct {
	Title         string
	View          string
	Subject       string
	CSRF          string
	Admin         bool
	Failed        bool
	Dashboard     bool
	AppCatalog    bool
	Database      bool
	MailCatalog   bool
	DNSCatalog    bool
	StackOverview bool
	TLSRenewal    bool
	AccountOps    bool
}

func (h *accessHandler) render(w http.ResponseWriter, r *http.Request, status int, view, subject string, failed bool) {
	token := h.csrfToken(r)
	if token == "" {
		token = h.newCSRF(w)
	}
	h.renderPage(w, status, "index", page{
		Title: h.title, View: view, Subject: subject, CSRF: token,
		Admin: h.role == Admin, Failed: failed, Dashboard: h.hosting != nil, AppCatalog: h.apps != nil, Database: h.db != nil, MailCatalog: h.mail != nil,
		StackOverview: h.overview != nil, TLSRenewal: h.tls != nil, AccountOps: h.accounts != nil, DNSCatalog: h.dns != nil,
	})
}

func (h *accessHandler) renderPage(w http.ResponseWriter, status int, name string, data any) {
	var out bytes.Buffer
	view := struct {
		Navigation panelNavigation
		Content    any
	}{h.navigation(name, data), data}
	if err := pages.ExecuteTemplate(&out, name, view); err != nil {
		requestError(w, http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Content-Length", strconv.Itoa(out.Len()))
	w.WriteHeader(status)
	_, _ = out.WriteTo(w)
}

func (h *accessHandler) view(w http.ResponseWriter, r *http.Request, path string) {
	if path == "/" {
		path = "/login"
	}
	cookies := r.CookiesNamed(h.sessionName)
	if len(cookies) == 0 {
		h.render(w, r, http.StatusOK, path, "", false)
		return
	}

	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	token := cookieValue(cookies, 256)
	if token != "" {
		subject, err := h.store.Session(token)
		if err == nil {
			if !h.enrolled(subject) {
				h.render(w, r, http.StatusForbidden, "/unavailable", "", false)
				return
			}
			attempt.succeeded()
			if r.URL.Path != "/" {
				http.Redirect(w, r, "/", http.StatusSeeOther)
				return
			}
			h.render(w, r, http.StatusOK, "/account", subject, false)
			return
		}
	}
	setCookie(w, h.sessionName, "", -1)
	h.render(w, r, http.StatusOK, path, "", false)
}

func parseForm(w http.ResponseWriter, r *http.Request, fields []string, optionalOTP bool) (url.Values, int) {
	return parseBoundedForm(w, r, fields, optionalOTP, false, maxFormBytes)
}

func parseBoundedForm(w http.ResponseWriter, r *http.Request, fields []string, optionalOTP, strict bool, maxBytes int64) (url.Values, int) {
	types := r.Header.Values("Content-Type")
	if len(types) != 1 || len(r.Header.Values("Content-Encoding")) != 0 {
		return nil, http.StatusUnsupportedMediaType
	}
	media, params, err := mime.ParseMediaType(types[0])
	if err != nil || media != "application/x-www-form-urlencoded" ||
		(len(params) > 0 && !(len(params) == 1 && strings.EqualFold(params["charset"], "utf-8"))) {
		return nil, http.StatusUnsupportedMediaType
	}
	if r.ContentLength > maxBytes {
		return nil, http.StatusRequestEntityTooLarge
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	data, err := io.ReadAll(r.Body)
	var limit *http.MaxBytesError
	if errors.As(err, &limit) {
		return nil, http.StatusRequestEntityTooLarge
	}
	if err != nil {
		return nil, http.StatusBadRequest
	}
	raw := string(data)
	if strict {
		for field := range strings.SplitSeq(raw, "&") {
			if _, _, ok := strings.Cut(field, "="); !ok {
				return nil, http.StatusBadRequest
			}
		}
	}
	form, err := url.ParseQuery(raw)
	if err != nil {
		return nil, http.StatusBadRequest
	}
	expected := len(fields)
	if optionalOTP && len(form["otp"]) == 1 && form.Get("otp") == "" {
		expected++
	}
	if len(form) != expected {
		return nil, http.StatusBadRequest
	}
	for _, name := range fields {
		if len(form[name]) != 1 {
			return nil, http.StatusBadRequest
		}
	}
	return form, 0
}

func (h *accessHandler) validCSRF(r *http.Request, submitted string) bool {
	csrf := h.csrfToken(r)
	return csrf != "" && subtle.ConstantTimeCompare([]byte(csrf), []byte(submitted)) == 1
}

func (h *accessHandler) submit(w http.ResponseWriter, r *http.Request, path string) {
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	fields := []string{"csrf"}
	switch path {
	case "/login":
		fields = append(fields, "subject", "password")
	case "/redeem":
		fields = append(fields, "subject", "token", "password")
	case "/password":
		fields = append(fields, "current_password", "new_password")
	}
	credentialForm := path == "/login" || path == "/redeem"
	if credentialForm && h.role == Admin {
		fields = append(fields, "otp")
	}
	form, status := parseForm(w, r, fields, credentialForm && h.role == Tenant)
	if status != 0 {
		requestError(w, status)
		return
	}
	if !h.validCSRF(r, form.Get("csrf")) {
		requestError(w, http.StatusForbidden)
		return
	}

	token := cookieValue(r.CookiesNamed(h.sessionName), 256)
	next := "/login"
	switch path {
	case "/login", "/redeem":
		if token != "" {
			if subject, err := h.store.Session(token); err == nil {
				if !h.enrolled(subject) {
					h.render(w, r, http.StatusForbidden, "/unavailable", "", false)
					return
				}
				attempt.succeeded()
				http.Redirect(w, r, "/", http.StatusSeeOther)
				return
			}
		}
		subject := form.Get("subject")
		if !subjectID.MatchString(subject) || !h.enrolled(subject) {
			h.render(w, r, http.StatusUnauthorized, path, "", true)
			return
		}
		if path == "/login" {
			session, err := h.store.Login(subject, form.Get("password"), form.Get("otp"))
			if err != nil {
				h.render(w, r, http.StatusUnauthorized, path, "", true)
				return
			}
			if !h.enrolled(subject) {
				_ = h.store.Logout(session)
				h.render(w, r, http.StatusUnauthorized, path, "", true)
				return
			}
			setCookie(w, h.sessionName, session, 0)
			next = "/"
		} else {
			if err := h.store.Redeem(subject, form.Get("token"), form.Get("password"), form.Get("otp")); err != nil {
				h.render(w, r, http.StatusUnauthorized, path, "", true)
				return
			}
			setCookie(w, h.sessionName, "", -1)
		}
	case "/password":
		if token == "" {
			requestError(w, http.StatusUnauthorized)
			return
		}
		subject, err := h.store.Session(token)
		if err != nil {
			setCookie(w, h.sessionName, "", -1)
			requestError(w, http.StatusUnauthorized)
			return
		}
		if !h.enrolled(subject) {
			h.render(w, r, http.StatusForbidden, "/unavailable", "", false)
			return
		}
		if err := h.store.ChangePassword(token, form.Get("current_password"), form.Get("new_password")); err != nil {
			if !h.enrolled(subject) {
				h.render(w, r, http.StatusForbidden, "/unavailable", "", false)
				return
			}
			h.render(w, r, http.StatusUnauthorized, "/account", subject, true)
			return
		}
		setCookie(w, h.sessionName, "", -1)
	case "/logout":
		if token != "" {
			if err := h.store.Logout(token); err != nil {
				requestError(w, http.StatusServiceUnavailable)
				return
			}
		}
		setCookie(w, h.sessionName, "", -1)
	}
	attempt.succeeded()
	h.newCSRF(w)
	http.Redirect(w, r, next, http.StatusSeeOther)
}
