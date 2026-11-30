package server

import (
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
)

//go:embed assets/accounts.html
var accountsHTML string

type accountRow struct {
	accountjobs.Account
	PlanRequest     string
	OffboardRequest string
}

type accountsPage struct {
	Actor          string
	CSRF           string
	Catalog        *accountjobs.Catalog
	Rows           []accountRow
	OnboardRequest string
	TLSRenewal     bool
	Reauth         bool
	Message        string
	Result         *accountjobs.Result
	Onboarded      bool
	Stage          string
	Retry          *accountjobs.Submission
	RetryLabel     string
}

func (h *accessHandler) serveAccounts(w http.ResponseWriter, r *http.Request, post bool) {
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
		accountsSignIn(w, r, post)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	var form url.Values
	if post {
		fields := []string{"csrf", "request_id", "operation", "subject", "login", "domain", "plan", "revision"}
		var status int
		form, status = parseBoundedForm(w, r, fields, false, true, accountjobs.MaxRequest)
		if status != 0 {
			requestError(w, status)
			return
		}
		if !h.validCSRF(r, form.Get("csrf")) {
			requestError(w, http.StatusForbidden)
			return
		}
	}
	actor, fresh, err := h.store.AdminSession(cookieValue(cookies, 256))
	if err != nil {
		accountsSignIn(w, r, post)
		return
	}
	attempt.succeeded()
	view := accountsPage{Actor: actor, TLSRenewal: h.tls != nil}
	if !h.enrolled(actor) {
		view.Message = "Administrator access is unavailable for this account."
		renderPage(w, http.StatusForbidden, "accounts", view)
		return
	}
	if post {
		h.submitAccount(w, r, view, fresh, form)
		return
	}
	h.listAccounts(w, r, view, fresh)
}

func accountsSignIn(w http.ResponseWriter, r *http.Request, post bool) {
	if post {
		requestError(w, http.StatusUnauthorized)
		return
	}
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

func newAccountRequestID() string {
	var raw [16]byte
	rand.Read(raw[:])
	return hex.EncodeToString(raw[:])
}

func (h *accessHandler) listAccounts(w http.ResponseWriter, r *http.Request, view accountsPage, fresh bool) {
	if !setAccountWriteDeadline(w, accountjobs.CatalogTimeout) {
		return
	}
	catalog, err := h.accounts.Catalog(r.Context(), view.Actor)
	if err == nil && !catalog.ValidFor(view.Actor) {
		err = accountjobs.ErrUnavailable
	}
	if err != nil {
		status, message := accountsError(err)
		view.Message = message
		if status == http.StatusServiceUnavailable && !errors.Is(err, accountjobs.ErrBusy) {
			view.Message = "The hosting account catalog is temporarily unavailable."
		}
		renderPage(w, status, "accounts", view)
		return
	}
	view.Catalog, view.Reauth = &catalog, !fresh
	if fresh && len(catalog.Plans) != 0 {
		view.OnboardRequest = newAccountRequestID()
	}
	for _, account := range catalog.Accounts {
		row := accountRow{Account: account}
		if fresh && account.State == "active" {
			row.OffboardRequest = newAccountRequestID()
			if len(catalog.Plans) != 0 {
				row.PlanRequest = newAccountRequestID()
			}
		}
		view.Rows = append(view.Rows, row)
	}
	h.renderAccountsForm(w, r, http.StatusOK, view)
}

func (h *accessHandler) renderAccountsForm(w http.ResponseWriter, r *http.Request, status int, view accountsPage) {
	view.CSRF = h.csrfToken(r)
	if view.CSRF == "" {
		view.CSRF = h.newCSRF(w)
	}
	renderPage(w, status, "accounts", view)
}

func (h *accessHandler) submitAccount(w http.ResponseWriter, r *http.Request, view accountsPage, fresh bool, form url.Values) {
	input := accountjobs.Submission{
		Actor: view.Actor, RequestID: form.Get("request_id"), Operation: form.Get("operation"),
		Subject: form.Get("subject"), Login: form.Get("login"), Domain: form.Get("domain"),
		Plan: form.Get("plan"), Revision: form.Get("revision"),
	}
	if !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	if !fresh {
		view.Reauth = true
		h.renderAccountsForm(w, r, http.StatusForbidden, view)
		return
	}
	if !setAccountWriteDeadline(w, accountjobs.ClientTimeout) {
		return
	}
	result, err := h.accounts.Apply(r.Context(), input)
	if err == nil && !result.ValidFor(input) {
		err = accountjobs.ErrUnavailable
	}
	if err != nil {
		status, message := accountsError(err)
		view.Message = message
		if status == http.StatusServiceUnavailable {
			view.Retry, view.RetryLabel = &input, "Retry this request"
			h.renderAccountsForm(w, r, status, view)
			return
		}
		renderPage(w, status, "accounts", view)
		return
	}
	view.Result = &result
	if result.State == "pending" {
		view.Stage = strings.ReplaceAll(result.Stage, "_", " ")
		view.Retry, view.RetryLabel = &input, "Resume this request"
		h.renderAccountsForm(w, r, http.StatusAccepted, view)
		return
	}
	view.Onboarded = input.Operation == "onboard"
	renderPage(w, http.StatusOK, "accounts", view)
}

func setAccountWriteDeadline(w http.ResponseWriter, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout + 2*time.Second)
	if err := http.NewResponseController(w).SetWriteDeadline(deadline); err != nil && !errors.Is(err, http.ErrNotSupported) {
		requestError(w, http.StatusServiceUnavailable)
		return false
	}
	return true
}

func accountsError(err error) (int, string) {
	switch {
	case errors.Is(err, accountjobs.ErrDenied):
		return http.StatusForbidden, "Hosting account management is unavailable to your account."
	case errors.Is(err, accountjobs.ErrConflict):
		return http.StatusConflict, "The server rejected this request. Review the current account, plan limits, and disk or inode usage before trying again."
	case errors.Is(err, accountjobs.ErrBusy):
		return http.StatusServiceUnavailable, "A server operation is in progress. Wait for it to finish, then try again."
	default:
		return http.StatusServiceUnavailable, "The panel could not confirm the result. Retry this request to check its status and resume any unfinished work."
	}
}
