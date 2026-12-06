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
	"slices"
	"strconv"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

//go:embed assets/nginx.html
var nginxHTML string

type nginxPage struct {
	PHP       servicejobs.PHPService
	PostURL   string
	Title     string
	Action    servicejobs.PHPAction
	Actions   []panelLink
	Review    *servicejobs.Review
	Result    *servicejobs.Result
	CSRF      string
	RequestID string
	Message   string
	Reauth    bool
	Denied    bool
}

func phpRoutes(service servicejobs.PHPService, action servicejobs.PHPAction) (review, submit string) {
	prefix := "/services/php-fpm/" + service.Branch()
	if service == "php83" {
		prefix = "/services/php-fpm"
		if action == servicejobs.PHPStart {
			return prefix, prefix + "/start"
		}
	}
	path := prefix + "/" + string(action)
	return path, path
}

func phpServiceLinks(d *inventory.AdminDashboard, service servicejobs.PHPService) []panelLink {
	var links []panelLink
	for _, link := range []panelLink{
		{"start", "Start", ""},
		{"restart", "Restart", ""},
		{"enable", "Enable at boot", ""},
		{"disable", "Disable at boot", ""},
	} {
		action := servicejobs.PHPAction(link.ID)
		if slices.Contains(d.ServiceActions, service.Grant(action)) {
			link.URL, _ = phpRoutes(service, action)
			links = append(links, link)
		}
	}
	return links
}

func phpServiceRoute(path, method string) (servicejobs.PHPService, servicejobs.PHPAction, bool) {
	for _, service := range servicejobs.PHPServices() {
		for _, action := range [...]servicejobs.PHPAction{servicejobs.PHPStart, servicejobs.PHPRestart, servicejobs.PHPEnable, servicejobs.PHPDisable} {
			review, submit := phpRoutes(service, action)
			if path == review || path == submit {
				return service, action, path == submit && (submit != review || method == http.MethodPost)
			}
		}
	}
	return "", "", false
}

func servicePage(php servicejobs.PHPService, action servicejobs.PHPAction) nginxPage {
	view := nginxPage{PHP: php, Action: action, Title: "Nginx configuration", PostURL: "/services/nginx/reload"}
	if php.Valid() {
		view.Title = "PHP " + php.Branch() + " FPM"
		_, view.PostURL = phpRoutes(php, action)
	}
	return view
}

func (h *accessHandler) serveService(w http.ResponseWriter, r *http.Request, post bool, php servicejobs.PHPService, action servicejobs.PHPAction) {
	service, review, submit := "nginx", h.services.Review, h.services.Reload
	if php.Valid() {
		backend, ok := h.services.(servicejobs.PHPBackend)
		if !ok {
			http.NotFound(w, r)
			return
		}
		service = string(php)
		review = func(ctx context.Context, subject string) (servicejobs.Review, error) {
			return backend.PHPReview(ctx, php, action, subject)
		}
		submit = func(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
			return backend.PHPSubmit(ctx, php, action, input)
		}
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
	dashboard, err := h.serviceGrant(subject, php, action)
	if err != nil {
		h.serviceError(w, err, false, php, action)
		return
	}
	generation := dashboard.Generation
	if post {
		h.submitService(w, r, session, subject, service, generation, fresh, form, submit, php, action)
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ReviewTimeout) {
		return
	}
	observation, err := review(r.Context(), subject)
	if err == nil && (observation.Service != service || observation.Action != action.WireAction() || !observation.Valid()) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.serviceError(w, err, false, php, action)
		return
	}
	// The validation call can outlast a session or an inventory publication.
	current, fresh, err := h.store.AdminSession(session)
	if err != nil || current != subject {
		adminActionSignIn(w, r, false)
		return
	}
	dashboard, err = h.serviceGrant(subject, php, action)
	if err != nil {
		h.serviceError(w, err, false, php, action)
		return
	}
	if observation.Generation != generation || generation != dashboard.Generation {
		h.serviceError(w, servicejobs.ErrConflict, false, php, action)
		return
	}
	view := servicePage(php, action)
	view.Review = &observation
	if php.Valid() {
		view.Actions = phpServiceLinks(dashboard, php)
	}
	if observation.Revision != "" {
		nonce := h.actionCSRF(w, r)
		if fresh {
			var raw [32]byte
			rand.Read(raw[:])
			view.RequestID = hex.EncodeToString(raw[:])
			view.CSRF = serviceReviewCSRF(session, nonce, php, action, generation, observation.Revision, view.RequestID)
		} else {
			view.Reauth, view.CSRF = true, nonce
		}
	}
	h.renderPage(w, http.StatusOK, "nginx", view)
}

func (h *accessHandler) serviceGrant(subject string, php servicejobs.PHPService, action servicejobs.PHPAction) (*inventory.AdminDashboard, error) {
	if !h.enrolled(subject) {
		return nil, servicejobs.ErrDenied
	}
	dashboard, err := h.overview(subject)
	if err != nil && !errors.Is(err, ErrAdminUnavailable) {
		return nil, servicejobs.ErrDenied
	}
	if err != nil || dashboard == nil || dashboard.Subject != subject || dashboard.Generation < 1 {
		return nil, servicejobs.ErrUnavailable
	}
	if (php.Valid() && !slices.Contains(dashboard.ServiceActions, php.Grant(action))) || (!php.Valid() && !dashboard.CanReloadNginx) {
		return nil, servicejobs.ErrDenied
	}
	return dashboard, nil
}

// Bind the service, review and request ID to both the admin session and CSRF cookie.
func serviceReviewCSRF(session, nonce string, php servicejobs.PHPService, action servicejobs.PHPAction, generation int32, revision, id string) string {
	scope := "service.nginx.reload:"
	if php.Valid() {
		scope = php.Grant(action) + ":"
	}
	scope += strconv.FormatInt(int64(generation), 10) + ":" + revision + ":" + id
	return sessionActionCSRF(session, scope, nonce)
}

func (h *accessHandler) submitService(w http.ResponseWriter, r *http.Request, session, subject, service string, currentGeneration int32,
	fresh bool, form url.Values, submit func(context.Context, servicejobs.Submission) (servicejobs.Result, error), php servicejobs.PHPService, action servicejobs.PHPAction) {
	view := servicePage(php, action)
	generation, ok := parseTLSGeneration(form.Get("generation"))
	input := servicejobs.Submission{Subject: subject, Generation: generation, Revision: form.Get("revision"), RequestID: form.Get("request_id")}
	if !ok || !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	nonce := h.csrfToken(r)
	csrf := serviceReviewCSRF(session, nonce, php, action, generation, input.Revision, input.RequestID)
	if nonce == "" || !hmac.Equal([]byte(csrf), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if currentGeneration != generation {
		h.serviceError(w, servicejobs.ErrConflict, true, php, action)
		return
	}
	if !fresh {
		view.Reauth, view.CSRF = true, nonce
		h.renderPage(w, http.StatusForbidden, "nginx", view)
		return
	}
	if h.store.ConfirmAdminTOTP(session, form.Get("totp")) != nil {
		view.Message = "The authenticator code could not be verified. Review the service again and enter a new code."
		h.renderPage(w, http.StatusForbidden, "nginx", view)
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ClientTimeout) {
		return
	}
	result, err := submit(r.Context(), input)
	if err == nil && (result.Service != service || result.Action != action.WireAction() || !result.ValidFor(input)) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.serviceError(w, err, true, php, action)
		return
	}
	status := http.StatusOK
	if result.State == "unconfirmed" {
		status = http.StatusServiceUnavailable
	}
	view.Result = &result
	h.renderPage(w, status, "nginx", view)
}

func (h *accessHandler) serviceError(w http.ResponseWriter, err error, submitted bool, php servicejobs.PHPService, action servicejobs.PHPAction) {
	view := servicePage(php, action)
	status := http.StatusServiceUnavailable
	if php.Valid() {
		message := "The " + view.Title + " review is temporarily unavailable."
		switch {
		case errors.Is(err, servicejobs.ErrDenied):
			status, message = http.StatusForbidden, view.Title+" controls are unavailable for this account."
		case errors.Is(err, servicejobs.ErrConflict):
			status, message = http.StatusConflict, "This review is stale. Review the current "+view.Title+" configuration and state."
		case errors.Is(err, servicejobs.ErrBusy):
			message = "Another server operation is running. Review the service again after it finishes."
		case submitted:
			message = "The panel could not confirm the operation. Check " + view.Title + " on the host."
		}
		view.Message, view.Denied = message, status == http.StatusForbidden
		h.renderPage(w, status, "nginx", view)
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
	view.Message, view.Denied = message, status == http.StatusForbidden
	h.renderPage(w, status, "nginx", view)
}
