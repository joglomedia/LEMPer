package server

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
)

//go:embed assets/apps.html
var appsHTML string

type appRow struct {
	appjobs.Resource
	RequestID  string
	CSRF       string
	DeployForm *appDeployForm
}

type appDeployForm struct {
	appjobs.DeployRequest
	Version string
	CSRF    string
	Retry   bool
}

type appsPage struct {
	CSRF         string
	Rows         []appRow
	List         bool
	Message      string
	State        string
	Result       *appjobs.Result
	Recovery     *appjobs.Submission
	Retry        *appjobs.Submission
	DeployResult *appjobs.DeployResult
	DeployRetry  *appDeployForm
	RequestID    string
}

func (h *accessHandler) serveApps(w http.ResponseWriter, r *http.Request, path string) {
	session, subject, ok := h.tenantActionSession(w, r, path != "/apps")
	if !ok {
		return
	}
	if !h.enrolled(subject) {
		h.renderPage(w, http.StatusForbidden, "apps", appsPage{Message: "Account access is unavailable."})
		return
	}
	switch path {
	case "/apps/runtime":
		h.submitAppSwitch(w, r, session, subject)
	case "/apps/deploy":
		h.submitAppDeploy(w, r, session, subject)
	default:
		h.listApps(w, r, session, subject)
	}
}

func (h *accessHandler) appSessionCurrent(w http.ResponseWriter, r *http.Request, session, subject string) bool {
	current, err := h.store.Session(session)
	if err != nil || current != subject {
		tenantActionSignIn(w, r, r.Method == http.MethodPost)
		return false
	}
	if !h.enrolled(subject) {
		h.renderPage(w, http.StatusForbidden, "apps", appsPage{Message: "Account access is unavailable."})
		return false
	}
	return true
}

func sessionActionCSRF(session, action, nonce string) string {
	mac := hmac.New(sha256.New, []byte(session))
	mac.Write([]byte("lemper:" + action + ":" + nonce))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func appSwitchToken(session, nonce string, input appjobs.Submission, retry bool) string {
	review := fmt.Sprintf("%s:%s:%s:%d:%s:%s", nonce, input.Subject, input.App, input.Generation, input.Revision, input.RequestID)
	if retry {
		return "retry." + sessionActionCSRF(session, "apps-runtime-retry", review+":"+input.Runtime)
	}
	return sessionActionCSRF(session, "apps-runtime", review)
}

// Bind the visible version to the request so its receipt can still be checked
// after deployment consumes the staged release and its catalog offer.
func (f appDeployForm) token(session, nonce string) string {
	review := fmt.Sprintf("%s:%s:%s:%d:%s:%s:%s:%s", nonce, f.Subject, f.Site, f.Generation, f.Application, f.Revision, f.RequestID, f.Version)
	return f.Version + ":" + f.Revision + ":" + sessionActionCSRF(session, "apps-deploy", review)
}

func appRequestID() string {
	var raw [16]byte
	rand.Read(raw[:])
	return hex.EncodeToString(raw[:])
}

func appGeneration(raw string) int32 {
	n, err := strconv.ParseInt(raw, 10, 32)
	if err != nil || raw != strconv.FormatInt(n, 10) {
		return 0
	}
	return int32(n)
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
		h.renderPage(w, status, "apps", appsPage{Message: message})
		return
	}
	view := appsPage{List: true, Rows: make([]appRow, 0, len(catalog.Resources))}
	var nonce string
	for _, resource := range catalog.Resources {
		row := appRow{Resource: resource}
		if nonce == "" && (len(resource.Choices) != 0 || resource.Deployment != nil) {
			nonce = h.actionCSRF(w, r)
		}
		if len(resource.Choices) != 0 {
			row.RequestID = appRequestID()
			row.CSRF = appSwitchToken(session, nonce, appjobs.Submission{
				Subject: subject, App: resource.ID, Generation: resource.Generation,
				Revision: resource.Revision, RequestID: row.RequestID,
			}, false)
		}
		if offer := resource.Deployment; offer != nil {
			form := appDeployForm{Version: offer.Version, DeployRequest: appjobs.DeployRequest{
				Subject: subject, Site: resource.ID, Generation: resource.Generation,
				Application: offer.Application, Revision: offer.Revision, RequestID: appRequestID(),
			}}
			form.CSRF = form.token(session, nonce)
			row.DeployForm = &form
		}
		view.Rows = append(view.Rows, row)
	}
	h.renderPage(w, http.StatusOK, "apps", view)
}

func (h *accessHandler) submitAppSwitch(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "app", "generation", "revision", "runtime", "request_id"}
	form, status := parseBoundedForm(w, r, fields, false, true, appjobs.MaxRequest)
	if status != 0 {
		requestError(w, status)
		return
	}
	input := appjobs.Submission{Subject: subject, App: form.Get("app"), Generation: appGeneration(form.Get("generation")),
		Revision: form.Get("revision"), Runtime: form.Get("runtime"), RequestID: form.Get("request_id")}
	if !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	nonce, token := h.csrfToken(r), form.Get("csrf")
	if nonce == "" || !hmac.Equal([]byte(appSwitchToken(session, nonce, input, strings.HasPrefix(token, "retry."))), []byte(token)) {
		requestError(w, http.StatusForbidden)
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
			view.CSRF = appSwitchToken(session, nonce, input, true)
			if !errors.Is(err, appjobs.ErrBusy) {
				view.Message = "The panel could not verify the result. Retry this same request to check its outcome."
			}
		}
		h.renderPage(w, status, "apps", view)
		return
	}
	view := appsPage{State: result.State, Result: &result, RequestID: input.RequestID}
	if result.State == "recovery_required" {
		view.Recovery = &input
	}
	h.renderPage(w, http.StatusOK, "apps", view)
}

func (h *accessHandler) submitAppDeploy(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "application", "revision", "request_id"}
	form, status := parseBoundedForm(w, r, fields, false, true, appjobs.MaxRequest)
	if status != 0 {
		requestError(w, status)
		return
	}
	input := appjobs.DeployRequest{Subject: subject, Site: form.Get("site"), Generation: appGeneration(form.Get("generation")),
		Application: form.Get("application"), Revision: form.Get("revision"), RequestID: form.Get("request_id")}
	if !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	csrf := form.Get("csrf")
	version, proof, _ := strings.Cut(csrf, ":")
	reviewedRevision, _, _ := strings.Cut(proof, ":")
	review := appDeployForm{DeployRequest: input, Version: version, CSRF: csrf}
	review.Revision = reviewedRevision
	nonce := h.csrfToken(r)
	offer := appjobs.Deployment{Application: input.Application, Revision: reviewedRevision, Version: version}
	if nonce == "" || !offer.Valid() || !hmac.Equal([]byte(csrf), []byte(review.token(session, nonce))) {
		requestError(w, http.StatusForbidden)
		return
	}
	const conflict = "The site or staged release changed. Return to Web apps to review the current deployment."
	if input.Revision != reviewedRevision {
		h.renderPage(w, http.StatusConflict, "apps", appsPage{Message: conflict})
		return
	}
	if !h.appSessionCurrent(w, r, session, subject) {
		return
	}
	result, err := h.apps.Deploy(r.Context(), input)
	if !h.appSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && (!result.ValidFor(input) || result.Version != version) {
		err = appjobs.ErrUnavailable
	}
	if err != nil {
		status, message := appError(err)
		view := appsPage{Message: message}
		switch status {
		case http.StatusConflict:
			view.Message = conflict
		case http.StatusServiceUnavailable:
			review.Retry = true
			view.State, view.RequestID, view.DeployRetry = "pending", input.RequestID, &review
			if !errors.Is(err, appjobs.ErrBusy) {
				view.Message = "The panel could not verify the deployment. Retry this same request to check its outcome."
			}
		}
		h.renderPage(w, status, "apps", view)
		return
	}
	h.renderPage(w, http.StatusOK, "apps", appsPage{State: result.State, RequestID: input.RequestID, DeployResult: &result})
}

func appError(err error) (int, string) {
	switch {
	case errors.Is(err, appjobs.ErrDenied):
		return http.StatusForbidden, "Access to this application or action is unavailable."
	case errors.Is(err, appjobs.ErrConflict):
		return http.StatusConflict, "The reviewed app state is no longer current. Review its runtime before trying again."
	case errors.Is(err, appjobs.ErrCapacity):
		return http.StatusUnprocessableEntity, "Your hosting plan’s managed app limit is reached. Contact your hosting provider to review deployments, reservations, or your plan."
	case errors.Is(err, appjobs.ErrBusy):
		return http.StatusServiceUnavailable, "Another server operation is in progress. Wait a moment before trying again."
	default:
		return http.StatusServiceUnavailable, "Application information is temporarily unavailable."
	}
}
