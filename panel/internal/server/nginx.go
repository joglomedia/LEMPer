package server

import (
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
	Review    *servicejobs.Review
	Result    *servicejobs.Result
	CSRF      string
	RequestID string
	Message   string
	Reauth    bool
	Denied    bool
}

func (h *accessHandler) serveNginx(w http.ResponseWriter, r *http.Request, post bool) {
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
	generation, err := h.nginxGrant(subject)
	if err != nil {
		h.nginxError(w, err, false)
		return
	}
	if post {
		h.reloadNginx(w, r, session, subject, generation, fresh, form)
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ReviewTimeout) {
		return
	}
	review, err := h.services.Review(r.Context(), subject)
	if err == nil && !review.Valid() {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.nginxError(w, err, false)
		return
	}
	// The validation call can outlast a session or an inventory publication.
	current, fresh, err := h.store.AdminSession(session)
	if err != nil || current != subject {
		adminActionSignIn(w, r, false)
		return
	}
	currentGeneration, err := h.nginxGrant(subject)
	if err != nil {
		h.nginxError(w, err, false)
		return
	}
	if review.Generation != generation || generation != currentGeneration {
		h.nginxError(w, servicejobs.ErrConflict, false)
		return
	}
	view := nginxPage{Review: &review}
	if review.Validation == "valid" && review.Health == "active" {
		nonce := h.actionCSRF(w, r)
		if fresh {
			var raw [32]byte
			rand.Read(raw[:])
			view.RequestID = hex.EncodeToString(raw[:])
			view.CSRF = nginxReviewCSRF(session, nonce, generation, review.Revision, view.RequestID)
		} else {
			view.Reauth, view.CSRF = true, nonce
		}
	}
	h.renderPage(w, http.StatusOK, "nginx", view)
}

func (h *accessHandler) nginxGrant(subject string) (int32, error) {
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
	if !dashboard.CanReloadNginx {
		return 0, servicejobs.ErrDenied
	}
	return dashboard.Generation, nil
}

// Bind the submitted review and request ID to both the admin session and CSRF cookie.
func nginxReviewCSRF(session, nonce string, generation int32, revision, id string) string {
	action := "service.nginx.reload:" + strconv.FormatInt(int64(generation), 10) + ":" + revision + ":" + id
	return sessionActionCSRF(session, action, nonce)
}

func (h *accessHandler) reloadNginx(w http.ResponseWriter, r *http.Request, session, subject string, currentGeneration int32, fresh bool, form url.Values) {
	generation, ok := parseTLSGeneration(form.Get("generation"))
	input := servicejobs.Submission{Subject: subject, Generation: generation, Revision: form.Get("revision"), RequestID: form.Get("request_id")}
	if !ok || !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	nonce := h.csrfToken(r)
	csrf := nginxReviewCSRF(session, nonce, generation, input.Revision, input.RequestID)
	if nonce == "" || !hmac.Equal([]byte(csrf), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if currentGeneration != generation {
		h.nginxError(w, servicejobs.ErrConflict, true)
		return
	}
	if !fresh {
		h.renderPage(w, http.StatusForbidden, "nginx", nginxPage{Reauth: true, CSRF: nonce})
		return
	}
	if h.store.ConfirmAdminTOTP(session, form.Get("totp")) != nil {
		h.renderPage(w, http.StatusForbidden, "nginx", nginxPage{Message: "The authenticator code could not be verified. Review Nginx again and enter a new code."})
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ClientTimeout) {
		return
	}
	result, err := h.services.Reload(r.Context(), input)
	if err == nil && !result.ValidFor(input) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.nginxError(w, err, true)
		return
	}
	status := http.StatusOK
	if result.State == "unconfirmed" {
		status = http.StatusServiceUnavailable
	}
	h.renderPage(w, status, "nginx", nginxPage{Result: &result})
}

func (h *accessHandler) nginxError(w http.ResponseWriter, err error, submitted bool) {
	status := http.StatusServiceUnavailable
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
