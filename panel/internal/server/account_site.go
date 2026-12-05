package server

import (
	"context"
	"crypto/hmac"
	_ "embed"
	"errors"
	"net/http"
	"regexp"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
)

//go:embed assets/account-site.html
var accountSiteHTML string

var accountSiteRoute = regexp.MustCompile(`^/accounts/site/([a-z][a-z0-9_-]{0,63})$`)
var accountLifecycleRoute = regexp.MustCompile(`^/accounts/lifecycle/([a-z][a-z0-9_-]{0,63})$`)
var accountRetentionRoute = regexp.MustCompile(`^/accounts/retention/([a-z][a-z0-9_-]{0,63})$`)

type accountSitePage struct {
	Subject     string
	Site        *accountjobs.SiteStatus
	Request     *accountjobs.SiteRequest
	CSRF        string
	Reauth      bool
	Saved       bool
	Error       string
	Lifecycle   bool
	Retention   bool
	RetainUntil string
	Path        string
}

func accountSiteCSRF(session, nonce string, input accountjobs.SiteRequest) string {
	action := "managed-site:" + input.Subject + ":" + input.Operation + ":" + input.Revision + ":" + input.RequestID
	return sessionActionCSRF(session, action, nonce)
}

func (h *accessHandler) serveAccountSite(w http.ResponseWriter, r *http.Request, execute func(context.Context, accountjobs.SiteRequest) (accountjobs.SiteStatus, error), subject, path string) {
	post := r.Method == http.MethodPost
	if !post && r.Method != http.MethodGet && r.Method != http.MethodHead {
		setHeaders(w, "'self'")
		methodNotAllowed(w, "GET, HEAD, POST")
		return
	}
	if !validAdminActionRequest(w, r, post) {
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
	actor, fresh, err := h.store.AdminSession(session)
	if err != nil {
		adminActionSignIn(w, r, post)
		return
	}
	attempt.succeeded()
	if !h.enrolled(actor) {
		requestError(w, http.StatusForbidden)
		return
	}
	view := accountSitePage{Subject: subject, Lifecycle: path == accountjobs.LifecyclePath,
		Retention: path == accountjobs.RetentionPath, Path: r.URL.Path}
	if !fresh {
		view.Reauth, view.CSRF = true, h.actionCSRF(w, r)
		h.renderPage(w, http.StatusForbidden, "account-site", view)
		return
	}
	input := accountjobs.SiteRequest{Actor: actor, Operation: "read", Subject: subject}
	if view.Lifecycle {
		input.Operation = "review"
	} else if view.Retention {
		input.Operation = "retention_review"
	}
	if post {
		form, status := parseBoundedForm(w, r, []string{"csrf", "operation", "revision", "request_id"}, false, true, accountjobs.MaxRequest)
		if status != 0 {
			requestError(w, status)
			return
		}
		input.Operation, input.Revision, input.RequestID = form.Get("operation"), form.Get("revision"), form.Get("request_id")
		if input.RequestID == "" || !input.ValidForPath(path) {
			requestError(w, http.StatusBadRequest)
			return
		}
		nonce := h.csrfToken(r)
		if nonce == "" || !hmac.Equal([]byte(accountSiteCSRF(session, nonce, input)), []byte(form.Get("csrf"))) {
			requestError(w, http.StatusForbidden)
			return
		}
	}
	if !setAdminWriteDeadline(w, accountjobs.ClientTimeout) {
		return
	}
	site, err := execute(r.Context(), input)
	if current, currentFresh, sessionErr := h.store.AdminSession(session); sessionErr != nil || current != actor || !currentFresh || !h.enrolled(actor) {
		requestError(w, http.StatusForbidden)
		return
	}
	if err == nil && !site.ValidFor(input) {
		err = accountjobs.ErrUnavailable
	}
	if err != nil {
		status, message := accountsError(err)
		switch {
		case errors.Is(err, accountjobs.ErrConflict):
			message = "This site changed after review, or its current configuration is outside the supported site setup. Reload the site status."
			if view.Lifecycle || view.Retention {
				message = "The account or site changed, or a prerequisite could not be verified. Reload the review."
			}
		case errors.Is(err, accountjobs.ErrUnavailable):
			message = "The panel could not confirm the site status. Reload the site status to check the operation."
			if view.Lifecycle || view.Retention {
				message = "The panel could not confirm the account change. Reload the review to check its status."
			}
		}
		view.Error = message
		h.renderPage(w, status, "account-site", view)
		return
	}
	view.Site = &site
	if site.Retention != nil && site.Retention.Until > 0 {
		view.RetainUntil = time.Unix(site.Retention.Until, 0).UTC().Format("2 Jan 2006 at 15:04 UTC")
	}
	status := http.StatusOK
	if site.State == "pending" {
		view.Request = site.Retry
		if post {
			status = http.StatusAccepted
		}
	} else {
		action := "pause"
		switch site.State {
		case "paused":
			action = "resume"
		case "active":
			action = "suspend"
		case "suspended":
			action = "reinstate"
			if view.Retention {
				action = "terminate"
			}
		case "retained":
			action = "recover"
		}
		view.Saved = post
		if path == accountjobs.SitePath || !post {
			view.Request = &accountjobs.SiteRequest{
				Actor: actor, Subject: subject, Operation: action, Revision: site.Revision, RequestID: newAccountRequestID(),
			}
		}
	}
	if view.Request != nil {
		view.CSRF = accountSiteCSRF(session, h.actionCSRF(w, r), *view.Request)
	}
	h.renderPage(w, status, "account-site", view)
}
