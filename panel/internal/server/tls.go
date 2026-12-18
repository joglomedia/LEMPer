package server

import (
	"crypto/hmac"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

//go:embed assets/tls.html
var tlsHTML string

var (
	tlsID          = regexp.MustCompile(`^[a-f0-9]{32}$`)
	tlsFingerprint = regexp.MustCompile(`^[a-f0-9]{64}$`)
)

func tlsRoute(path string) bool {
	switch path {
	case "/tls", "/tls/review", "/tls/renew", "/tls/job":
		return true
	}
	return false
}

type tlsRequest struct {
	site       string
	generation int32
	id         string
}

func parseTLSQuery(r *http.Request, path string) (tlsRequest, bool) {
	raw := r.URL.RawQuery
	switch path {
	case "/tls", "/tls/renew":
		return tlsRequest{}, raw == "" && !r.URL.ForceQuery
	case "/tls/review", "/tls/job":
		if len(raw) > 512 {
			return tlsRequest{}, false
		}
	}
	query, err := url.ParseQuery(raw)
	if err != nil {
		return tlsRequest{}, false
	}
	if path == "/tls/job" {
		id := query.Get("id")
		return tlsRequest{id: id}, len(query) == 1 && len(query["id"]) == 1 && !strings.ContainsRune(raw, '&') && tlsID.MatchString(id)
	}
	site := query.Get("site")
	generation, ok := parseTLSGeneration(query.Get("generation"))
	return tlsRequest{site: site, generation: generation}, ok && subjectID.MatchString(site) && len(query) == 2 &&
		len(query["site"]) == 1 && len(query["generation"]) == 1 && strings.Count(raw, "&") == 1
}

func parseTLSGeneration(value string) (int32, bool) {
	n, err := strconv.ParseInt(value, 10, 32)
	return int32(n), err == nil && n > 0 && value == strconv.FormatInt(n, 10)
}

type tlsPage struct {
	Tenant     bool
	Title      string
	Actor      string
	CSRF       string
	Message    string
	SignIn     bool
	Reauth     bool
	List       bool
	Targets    []tlsjobs.Target
	Target     *tlsjobs.Target
	Expires    string
	Submission *tlsjobs.Submission
	Button     string
	Job        *tlsjobs.Job
	Status     tlsStatus
	StatusURL  string
}

func (h *accessHandler) serveTLS(w http.ResponseWriter, r *http.Request, path string) {
	setHeaders(w, "'self'")
	post := path == "/tls/renew"
	if post && r.Method != http.MethodPost {
		methodNotAllowed(w, "POST")
		return
	}
	if !post && r.Method != http.MethodGet && r.Method != http.MethodHead {
		methodNotAllowed(w, "GET, HEAD")
		return
	}
	request, ok := parseTLSQuery(r, path)
	if !ok {
		requestError(w, http.StatusBadRequest)
		return
	}
	if post && !sameOrigin(r) {
		requestError(w, http.StatusForbidden)
		return
	}

	cookies := r.CookiesNamed(h.sessionName)
	if len(cookies) == 0 {
		h.tlsSignIn(w, r, post)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	session := cookieValue(cookies, 256)
	var actor string
	var err error
	fresh := false
	if h.role == Tenant {
		actor, err = h.store.Session(session)
		fresh = err == nil
	} else {
		actor, fresh, err = h.store.AdminSession(session)
	}
	if err != nil {
		h.tlsSignIn(w, r, post)
		return
	}
	attempt.succeeded()
	if !h.enrolled(actor) {
		h.renderTLS(w, http.StatusForbidden, tlsPage{Title: "TLS certificates", Message: "Certificate access is unavailable for this account."})
		return
	}

	// Allow the gateway to return a verified result or a bounded error even
	// when site inspection takes longer than the usual HTTP write deadline.
	deadline := time.Now().Add(tlsjobs.ClientTimeout + 10*time.Second)
	if err := http.NewResponseController(w).SetWriteDeadline(deadline); err != nil && !errors.Is(err, http.ErrNotSupported) {
		requestError(w, http.StatusServiceUnavailable)
		return
	}

	switch path {
	case "/tls", "/tls/review":
		h.serveTLSTargets(w, r, path, actor, fresh, request)
	case "/tls/renew":
		h.submitTLS(w, r, actor, fresh)
	case "/tls/job":
		h.serveTLSJob(w, r, actor, request.id)
	}
}

// Recheck a hosting session around gateway calls and after receiving a POST body.
func (h *accessHandler) tlsSessionCurrent(w http.ResponseWriter, r *http.Request, actor string) bool {
	if h.role == Tenant {
		current, err := h.store.Session(cookieValue(r.CookiesNamed(h.sessionName), 256))
		if err != nil || current != actor {
			h.tlsSignIn(w, r, r.Method == http.MethodPost)
			return false
		}
		if !h.enrolled(actor) {
			requestError(w, http.StatusForbidden)
			return false
		}
	}
	return true
}

func (h *accessHandler) renderTLS(w http.ResponseWriter, status int, view tlsPage) {
	view.Tenant = h.role == Tenant
	h.renderPage(w, status, "tls", view)
}

func (h *accessHandler) tlsSignIn(w http.ResponseWriter, r *http.Request, post bool) {
	if !post {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	h.renderTLS(w, http.StatusUnauthorized, tlsPage{Title: "Request TLS renewal", Message: "Sign in to request a certificate renewal.", SignIn: true})
}

func (h *accessHandler) serveTLSTargets(w http.ResponseWriter, r *http.Request, path, actor string, fresh bool, request tlsRequest) {
	view := tlsPage{Title: "TLS certificates", Actor: actor, List: path == "/tls"}
	if !view.List {
		view.Title = "Review TLS renewal"
	}
	targets, err := h.tls.List(r.Context(), actor)
	if !h.tlsSessionCurrent(w, r, actor) {
		return
	}
	if err != nil {
		status, message := tlsError(err)
		view.Message = message
		h.renderTLS(w, status, view)
		return
	}
	for _, target := range targets {
		if !view.List && (target.Site != request.site || target.Generation != request.generation) {
			continue
		}
		expires, err := time.Parse(time.RFC3339, target.Expires)
		_, offset := expires.Zone()
		if err != nil || offset != 0 || !subjectID.MatchString(target.Site) || target.Generation < 1 ||
			target.Domain == "" || !tlsFingerprint.MatchString(target.Fingerprint) {
			status, message := tlsError(tlsjobs.ErrUnavailable)
			view.Message = message
			h.renderTLS(w, status, view)
			return
		}
		if view.List {
			continue
		}
		view.Target = &target
		view.Expires = expires.UTC().Format("2006-01-02 15:04:05 UTC")
		view.Reauth = !fresh
		if fresh {
			var raw [16]byte
			rand.Read(raw[:])
			view.Submission = &tlsjobs.Submission{Site: target.Site, Generation: target.Generation,
				Baseline: target.Fingerprint, RequestID: hex.EncodeToString(raw[:])}
			view.Button = "Request renewal"
		}
		h.renderTLSForm(w, r, http.StatusOK, view)
		return
	}
	if !view.List {
		status, message := tlsError(tlsjobs.ErrDenied)
		view.Message = message
		h.renderTLS(w, status, view)
		return
	}
	view.Targets = targets
	h.renderTLS(w, http.StatusOK, view)
}

func (h *accessHandler) renderTLSForm(w http.ResponseWriter, r *http.Request, status int, view tlsPage) {
	view.CSRF = h.csrfToken(r)
	if view.CSRF == "" {
		view.CSRF = h.newCSRF(w)
	}
	if h.role == Tenant {
		view.CSRF = sessionActionCSRF(cookieValue(r.CookiesNamed(h.sessionName), 256), "tls-renew", view.CSRF)
	}
	h.renderTLS(w, status, view)
}

func (h *accessHandler) submitTLS(w http.ResponseWriter, r *http.Request, actor string, fresh bool) {
	fields := []string{"csrf", "site", "generation", "baseline", "request_id"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	valid := h.validCSRF(r, form.Get("csrf"))
	if h.role == Tenant {
		nonce := h.csrfToken(r)
		token := sessionActionCSRF(cookieValue(r.CookiesNamed(h.sessionName), 256), "tls-renew", nonce)
		valid = nonce != "" && hmac.Equal([]byte(token), []byte(form.Get("csrf")))
	}
	if !valid {
		requestError(w, http.StatusForbidden)
		return
	}
	site, baseline, requestID := form.Get("site"), form.Get("baseline"), form.Get("request_id")
	generation, ok := parseTLSGeneration(form.Get("generation"))
	if !ok || !subjectID.MatchString(site) || !tlsFingerprint.MatchString(baseline) || !tlsID.MatchString(requestID) {
		requestError(w, http.StatusBadRequest)
		return
	}
	view := tlsPage{Title: "Request TLS renewal", Actor: actor}
	if !h.tlsSessionCurrent(w, r, actor) {
		return
	}
	if !fresh {
		view.Reauth = true
		h.renderTLSForm(w, r, http.StatusForbidden, view)
		return
	}

	submission := tlsjobs.Submission{Actor: actor, Site: site, Generation: generation, Baseline: baseline, RequestID: requestID}
	job, err := h.tls.Submit(r.Context(), submission)
	if !h.tlsSessionCurrent(w, r, actor) {
		return
	}
	if err == nil && (!validTLSJob(job) || job.Site != site || job.Generation != generation) {
		err = tlsjobs.ErrUnavailable
	}
	if err == nil {
		http.Redirect(w, r, tlsStatusURL(job.ID), http.StatusSeeOther)
		return
	}
	status, view.Message = tlsError(err)
	if status == http.StatusServiceUnavailable {
		view.Submission = &submission
		view.Button = "Retry this request"
		if errors.Is(err, tlsjobs.ErrBusy) {
			view.Message = "A server operation is in progress. Wait for it to finish, then retry this request."
		} else {
			view.Message = "The panel could not confirm the submission. Retry this request to recover its status without creating a duplicate job."
		}
		h.renderTLSForm(w, r, status, view)
		return
	}
	h.renderTLS(w, status, view)
}

type tlsStatus struct{ Label, Detail string }

var tlsStatuses = map[string]tlsStatus{
	"queued":       {"Queued", "The renewal request is waiting to run. Check again in a moment."},
	"running":      {"Running", "The server is checking or renewing the certificate. Check again in a moment."},
	"renewed":      {"Renewed", "The server verified that the site is serving the renewed certificate."},
	"not_due":      {"Not due", "The verified certificate is still valid and renewal is not due."},
	"failed":       {"Failed", "Check the server audit and certificate state before requesting another renewal."},
	"needs_review": {"Needs review", "The server could not reconcile this job with the served certificate. Ask a server operator to verify the certificate and audit using the job ID before trying again."},
}

func validTLSJob(job tlsjobs.Job) bool {
	_, known := tlsStatuses[job.State]
	return known && tlsID.MatchString(job.ID) && subjectID.MatchString(job.Site) && job.Generation > 0 && job.Domain != ""
}

func tlsStatusURL(id string) string { return "/tls/job?id=" + id }

func (h *accessHandler) serveTLSJob(w http.ResponseWriter, r *http.Request, actor, id string) {
	view := tlsPage{Title: "TLS renewal status", Actor: actor}
	job, err := h.tls.Status(r.Context(), actor, id)
	if !h.tlsSessionCurrent(w, r, actor) {
		return
	}
	if err == nil && (!validTLSJob(job) || job.ID != id) {
		err = tlsjobs.ErrUnavailable
	}
	if err != nil {
		status, message := tlsError(err)
		view.Message = message
		if status == http.StatusServiceUnavailable {
			view.StatusURL = tlsStatusURL(id)
		}
		h.renderTLS(w, status, view)
		return
	}
	view.Job, view.Status = &job, tlsStatuses[job.State]
	if job.State == "queued" || job.State == "running" || job.State == "needs_review" {
		view.StatusURL = tlsStatusURL(id)
	}
	h.renderTLS(w, http.StatusOK, view)
}

func tlsError(err error) (int, string) {
	switch {
	case errors.Is(err, tlsjobs.ErrDenied):
		return http.StatusForbidden, "This TLS target or job is unavailable to your account."
	case errors.Is(err, tlsjobs.ErrConflict):
		return http.StatusConflict, "The reviewed certificate or site state has changed. Open TLS certificates and review the current certificate before requesting renewal again."
	case errors.Is(err, tlsjobs.ErrBusy):
		return http.StatusServiceUnavailable, "A server operation is in progress. Wait for it to finish, then try again."
	default:
		return http.StatusServiceUnavailable, "The TLS renewal service is temporarily unavailable. Try again in a moment."
	}
}
