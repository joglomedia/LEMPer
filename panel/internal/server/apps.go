package server

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"net/http"
	"strconv"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
)

//go:embed assets/apps.html
var appsHTML string

type appRow struct {
	appjobs.Resource
	RequestID string
}

type appsPage struct {
	CSRF      string
	Rows      []appRow
	List      bool
	Message   string
	State     string
	Result    *appjobs.Result
	Retry     *appjobs.Submission
	RequestID string
}

func (h *accessHandler) serveApps(w http.ResponseWriter, r *http.Request, post bool) {
	setHeaders(w, "'self'")
	w.Header().Set("Referrer-Policy", "no-referrer")
	if post && r.Method != http.MethodPost {
		methodNotAllowed(w, "POST")
		return
	}
	if !post && r.Method != http.MethodGet && r.Method != http.MethodHead {
		methodNotAllowed(w, "GET, HEAD")
		return
	}
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		requestError(w, http.StatusBadRequest)
		return
	}
	if post && !sameOrigin(r) {
		requestError(w, http.StatusForbidden)
		return
	}
	cookies := r.CookiesNamed(h.sessionName)
	if len(cookies) == 0 {
		appsSignIn(w, r, post)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	session := cookieValue(cookies, 256)
	subject, err := h.store.Session(session)
	if err != nil {
		setCookie(w, h.sessionName, "", -1)
		appsSignIn(w, r, post)
		return
	}
	attempt.succeeded()
	if !h.enrolled(subject) {
		renderPage(w, http.StatusForbidden, "apps", appsPage{Message: "Account access is unavailable."})
		return
	}
	if post {
		h.submitAppSwitch(w, r, session, subject)
		return
	}
	h.listApps(w, r, session, subject)
}

func appsSignIn(w http.ResponseWriter, r *http.Request, post bool) {
	if post {
		requestError(w, http.StatusUnauthorized)
		return
	}
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

func (h *accessHandler) appSessionCurrent(w http.ResponseWriter, r *http.Request, session, subject string) bool {
	current, err := h.store.Session(session)
	if err != nil || current != subject {
		appsSignIn(w, r, r.Method == http.MethodPost)
		return false
	}
	if !h.enrolled(subject) {
		renderPage(w, http.StatusForbidden, "apps", appsPage{Message: "Account access is unavailable."})
		return false
	}
	return true
}

func sessionActionCSRF(session, action, nonce string) string {
	mac := hmac.New(sha256.New, []byte(session))
	mac.Write([]byte("lemper:" + action + ":" + nonce))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func (h *accessHandler) listApps(w http.ResponseWriter, r *http.Request, session, subject string) {
	catalog, err := h.apps.Catalog(r.Context(), subject)
	if !h.appSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !catalog.Valid() {
		err = appjobs.ErrUnavailable
	}
	if err != nil {
		status, message := appError(err)
		renderPage(w, status, "apps", appsPage{Message: message})
		return
	}
	view := appsPage{List: true, Rows: make([]appRow, 0, len(catalog.Resources))}
	for _, resource := range catalog.Resources {
		row := appRow{Resource: resource}
		if len(resource.Choices) != 0 {
			if view.CSRF == "" {
				view.CSRF = sessionActionCSRF(session, "apps-runtime", h.actionCSRF(w, r))
			}
			var raw [16]byte
			rand.Read(raw[:])
			row.RequestID = hex.EncodeToString(raw[:])
		}
		view.Rows = append(view.Rows, row)
	}
	renderPage(w, http.StatusOK, "apps", view)
}

func (h *accessHandler) submitAppSwitch(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "app", "generation", "revision", "runtime", "request_id"}
	form, status := parseBoundedForm(w, r, fields, false, true, appjobs.MaxRequest)
	if status != 0 {
		requestError(w, status)
		return
	}
	nonce := h.csrfToken(r)
	if nonce == "" || !hmac.Equal([]byte(sessionActionCSRF(session, "apps-runtime", nonce)), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := appjobs.Submission{Subject: subject, App: form.Get("app"), Generation: int32(generation),
		Revision: form.Get("revision"), Runtime: form.Get("runtime"), RequestID: form.Get("request_id")}
	if err != nil || raw != strconv.FormatInt(generation, 10) || !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	result, err := h.apps.Switch(r.Context(), input)
	if !h.appSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = appjobs.ErrUnavailable
	}
	if err != nil {
		status, message := appError(err)
		view := appsPage{Message: message}
		if status == http.StatusServiceUnavailable {
			view.State, view.RequestID, view.Retry = "pending", input.RequestID, &input
			view.CSRF = sessionActionCSRF(session, "apps-runtime", nonce)
			if !errors.Is(err, appjobs.ErrBusy) {
				view.Message = "The panel could not verify the result. Retry this same request to check its outcome."
			}
		}
		renderPage(w, status, "apps", view)
		return
	}
	renderPage(w, http.StatusOK, "apps", appsPage{State: result.State, Result: &result, RequestID: input.RequestID})
}

func appError(err error) (int, string) {
	switch {
	case errors.Is(err, appjobs.ErrDenied):
		return http.StatusForbidden, "Access to this application or action is unavailable."
	case errors.Is(err, appjobs.ErrConflict):
		return http.StatusConflict, "The reviewed app state is no longer current. Review its runtime before trying again."
	case errors.Is(err, appjobs.ErrBusy):
		return http.StatusServiceUnavailable, "Another server operation is in progress. Wait a moment before trying again."
	default:
		return http.StatusServiceUnavailable, "Application information is temporarily unavailable."
	}
}
