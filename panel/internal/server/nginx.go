package server

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"net/http"
	"net/url"
	"strconv"

	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

//go:embed assets/nginx.html
var nginxHTML string

type nginxPage struct {
	PHP       bool
	Review    *servicejobs.Review
	Result    *servicejobs.Result
	CSRF      string
	RequestID string
	Message   string
	Reauth    bool
	Denied    bool
}

func (h *accessHandler) serveService(w http.ResponseWriter, r *http.Request, post, php bool) {
	service, review, submit := "nginx", h.services.Review, h.services.Reload
	if php {
		backend, ok := h.services.(servicejobs.PHPBackend)
		if !ok {
			http.NotFound(w, r)
			return
		}
		service, review, submit = "php83", backend.PHPReview, backend.PHPStart
	}
	if !validAdminActionRequest(w, r, post) {
		return
	}
	if !post && (r.ContentLength != 0 || len(r.TransferEncoding) != 0) {
		requestError(w, http.StatusBadRequest)
		return
	}
	session := cookieValue(r.CookiesNamed(h.sessionName), 256)
	if session == "" {
		adminActionSignIn(w, r, post)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	var form url.Values
	if post {
		fields := []string{"csrf", "generation", "revision", "request_id", "totp"}
		var status int
		form, status = parseBoundedForm(w, r, fields, false, true, servicejobs.MaxRequest)
		if status != 0 {
			requestError(w, status)
			return
		}
	}
	subject, fresh, err := h.store.AdminSession(session)
	if err != nil {
		adminActionSignIn(w, r, post)
		return
	}
	attempt.succeeded()
	generation, err := h.serviceGrant(subject, php)
	if err != nil {
		h.serviceError(w, err, false, php)
		return
	}
	if post {
		h.submitService(w, r, session, subject, service, generation, fresh, form, submit, php)
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ReviewTimeout) {
		return
	}
	observation, err := review(r.Context(), subject)
	if err == nil && (observation.Service != service || !observation.Valid()) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.serviceError(w, err, false, php)
		return
	}
	// The validation call can outlast a session or an inventory publication.
	current, fresh, err := h.store.AdminSession(session)
	if err != nil || current != subject {
		adminActionSignIn(w, r, false)
		return
	}
	currentGeneration, err := h.serviceGrant(subject, php)
	if err != nil {
		h.serviceError(w, err, false, php)
		return
	}
	if observation.Generation != generation || generation != currentGeneration {
		h.serviceError(w, servicejobs.ErrConflict, false, php)
		return
	}
	view := nginxPage{PHP: php, Review: &observation}
	if observation.Validation == "valid" {
		nonce := h.actionCSRF(w, r)
		if fresh {
			var raw [32]byte
			rand.Read(raw[:])
			view.RequestID = hex.EncodeToString(raw[:])
			view.CSRF = serviceReviewCSRF(session, nonce, service, generation, observation.Revision, view.RequestID)
		} else {
			view.Reauth, view.CSRF = true, nonce
		}
	}
	h.renderPage(w, http.StatusOK, "nginx", view)
}

func (h *accessHandler) serviceGrant(subject string, php bool) (int32, error) {
	if !h.enrolled(subject) {
		return 0, servicejobs.ErrDenied
	}
	dashboard, err := h.overview(subject)
	if err != nil && !errors.Is(err, ErrAdminUnavailable) {
		return 0, servicejobs.ErrDenied
	}
	if err != nil || dashboard == nil || dashboard.Subject != subject || dashboard.Generation < 1 {
		return 0, servicejobs.ErrUnavailable
	}
	if (php && !dashboard.CanStartPHP) || (!php && !dashboard.CanReloadNginx) {
		return 0, servicejobs.ErrDenied
	}
	return dashboard.Generation, nil
}

// Bind the service, review and request ID to both the admin session and CSRF cookie.
func serviceReviewCSRF(session, nonce, service string, generation int32, revision, id string) string {
	action := "service.nginx.reload:"
	if service == "php83" {
		action = "service.php83.start:"
	}
	action += strconv.FormatInt(int64(generation), 10) + ":" + revision + ":" + id
	return sessionActionCSRF(session, action, nonce)
}

func (h *accessHandler) submitService(w http.ResponseWriter, r *http.Request, session, subject, service string, currentGeneration int32,
	fresh bool, form url.Values, submit func(context.Context, servicejobs.Submission) (servicejobs.Result, error), php bool) {
	generation, ok := parseTLSGeneration(form.Get("generation"))
	input := servicejobs.Submission{Subject: subject, Generation: generation, Revision: form.Get("revision"), RequestID: form.Get("request_id")}
	if !ok || !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	nonce := h.csrfToken(r)
	csrf := serviceReviewCSRF(session, nonce, service, generation, input.Revision, input.RequestID)
	if nonce == "" || !hmac.Equal([]byte(csrf), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if currentGeneration != generation {
		h.serviceError(w, servicejobs.ErrConflict, true, php)
		return
	}
	if !fresh {
		h.renderPage(w, http.StatusForbidden, "nginx", nginxPage{PHP: php, Reauth: true, CSRF: nonce})
		return
	}
	if h.store.ConfirmAdminTOTP(session, form.Get("totp")) != nil {
		h.renderPage(w, http.StatusForbidden, "nginx", nginxPage{PHP: php, Message: "The authenticator code could not be verified. Review the service again and enter a new code."})
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ClientTimeout) {
		return
	}
	result, err := submit(r.Context(), input)
	if err == nil && (result.Service != service || !result.ValidFor(input)) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.serviceError(w, err, true, php)
		return
	}
	status := http.StatusOK
	if result.State == "unconfirmed" {
		status = http.StatusServiceUnavailable
	}
	h.renderPage(w, status, "nginx", nginxPage{PHP: php, Result: &result})
}

func (h *accessHandler) serviceError(w http.ResponseWriter, err error, submitted, php bool) {
	status := http.StatusServiceUnavailable
	if php {
		message := "The PHP 8.3 FPM review is temporarily unavailable."
		switch {
		case errors.Is(err, servicejobs.ErrDenied):
			status, message = http.StatusForbidden, "PHP 8.3 FPM controls are unavailable for this account."
		case errors.Is(err, servicejobs.ErrConflict):
			status, message = http.StatusConflict, "This review is stale. Review the current PHP 8.3 FPM configuration and state."
		case errors.Is(err, servicejobs.ErrBusy):
			message = "Another server operation is running. Review the service again after it finishes."
		case submitted:
			message = "The panel could not confirm the start. Check PHP 8.3 FPM on the host."
		}
		h.renderPage(w, status, "nginx", nginxPage{PHP: true, Message: message, Denied: status == http.StatusForbidden})
		return
	}
	message := "The Nginx configuration review is temporarily unavailable."
	switch {
	case errors.Is(err, servicejobs.ErrDenied):
		status, message = http.StatusForbidden, "Nginx controls are unavailable for this account or service."
	case errors.Is(err, servicejobs.ErrConflict):
		status, message = http.StatusConflict, "This review is stale. Review the current configuration and service health before reloading."
	case errors.Is(err, servicejobs.ErrBusy):
		message = "Another server operation is running. Review Nginx again after it finishes."
	case submitted:
		message = "The panel could not confirm the reload. Check Nginx health before submitting another request."
	}
	h.renderPage(w, status, "nginx", nginxPage{Message: message, Denied: status == http.StatusForbidden})
}
