package server

import (
	"context"
	"crypto/hmac"
	_ "embed"
	"errors"
	"fmt"
	"net/http"
	"regexp"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
	"github.com/joglomedia/LEMPer/panel/internal/cacheworker"
)

//go:embed assets/cache.html
var cacheHTML string

var cacheRoute = regexp.MustCompile(`^/cache(?:/([a-z][a-z0-9_-]{0,47})(?:/(purge|change)|/(jobs|changes)/([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}))?)?$`)

type CacheBackend interface {
	Cache(context.Context, cacheworker.PanelRequest) (cacheworker.PanelResult, error)
	Control(context.Context, cacheworker.ControlRequest) (cacheworker.ControlStatus, error)
}

type cacheForm struct {
	Site, CSRF, Operation, Revision, RequestID, Path string
}

func (f cacheForm) token(session, nonce string, generation int32) string {
	return sessionActionCSRF(session, fmt.Sprintf("cache:%s:%d:%s:%s:%s", f.Site, generation, f.Operation, f.Revision, f.RequestID), nonce)
}

type cachePage struct {
	List     bool
	Sites    []Site
	Site     Site
	Backend  string
	Message  string
	JobID    string
	JobState string
	Forms    []cacheForm
	Notice   string
	Change   *cacheForm
	Receipt  *cacheworker.ControlReceipt
}

func (h *accessHandler) serveCache(w http.ResponseWriter, r *http.Request, route []string) {
	post := route[2] != ""
	session, subject, ok := h.tenantActionSession(w, r, post)
	if !ok || !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if !post && (r.ContentLength != 0 || len(r.TransferEncoding) != 0) {
		requestError(w, http.StatusBadRequest)
		return
	}
	sites, _, err := h.hosting.Sites(subject)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err != nil {
		h.renderCacheError(w, cachePage{}, cacheworker.ErrCacheUnavailable)
		return
	}
	view := cachePage{List: route[1] == ""}
	for _, site := range sites {
		read := cacheworker.PanelRequest{PanelTarget: cacheworker.PanelTarget{Site: site.ID, Subject: subject, Generation: site.Generation}, Operation: "read"}
		if site.Directory || !read.Valid() {
			continue
		}
		if view.List {
			view.Sites = append(view.Sites, site)
		} else if site.ID == route[1] {
			view.Site = site
			break
		}
	}
	if view.List {
		h.renderPage(w, http.StatusOK, "cache", view)
		return
	}
	if view.Site.ID == "" {
		requestError(w, http.StatusForbidden)
		return
	}
	target := cacheworker.PanelTarget{Site: view.Site.ID, Subject: subject, Generation: view.Site.Generation}
	if post {
		if route[2] == "change" {
			h.changeCache(w, r, session, target, view)
		} else {
			h.purgeCache(w, r, session, target, view)
		}
		return
	}
	if route[3] != "jobs" && h.cacheControls(w, r, session, target, route[4], &view) {
		return
	}
	res, err := h.cache.Cache(r.Context(), cacheworker.PanelRequest{PanelTarget: target, Operation: "read", JobID: route[4]})
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err != nil {
		if errors.Is(err, cacheworker.ErrCacheUnavailable) && view.Notice != "" {
			h.renderPage(w, http.StatusOK, "cache", view)
			return
		}
		h.renderCacheError(w, view, err)
		return
	}
	if res.Cache != nil {
		view.Backend = map[string]string{"fastcgi": "FastCGI", "proxy": "Reverse proxy"}[res.Cache.Backend]
		if res.Cache.PurgeURL || res.Cache.PurgeSite {
			nonce := h.actionCSRF(w, r)
			add := func(operation string) {
				form := cacheForm{Site: target.Site, Operation: operation, Revision: res.Cache.Revision, RequestID: cachecontract.NewRequestID()}
				form.CSRF = form.token(session, nonce, target.Generation)
				view.Forms = append(view.Forms, form)
			}
			if res.Cache.PurgeURL {
				add("purge_url")
			}
			if res.Cache.PurgeSite {
				add("purge_site")
			}
		}
	} else {
		view.JobID = res.JobID
		view.JobState = map[string]string{
			"queued": "Queued", "running": "Running", "verified": "Verified", "failed": "Failed", "revoked": "Revoked",
		}[res.State]
		view.Message = map[string]string{
			"binding_changed":            "Cache access changed.",
			"configuration_changed":      "Cache configuration changed. Review the site before submitting a new purge.",
			"authorization_check_failed": "The worker could not confirm cache access.",
			"prepare_failed":             "The worker could not read the current cache configuration.",
			"invalidation_failed":        "The worker could not complete the purge.",
			"verification_failed":        "The purge was applied, but the worker could not verify the refreshed cache.",
		}[res.Reason]
	}
	h.renderPage(w, http.StatusOK, "cache", view)
}

func (h *accessHandler) purgeCache(w http.ResponseWriter, r *http.Request, session string, target cacheworker.PanelTarget, view cachePage) {
	values, status := parseBoundedForm(w, r, []string{"csrf", "revision", "operation", "request_id", "path"}, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	form := cacheForm{Site: target.Site, CSRF: values.Get("csrf"), Revision: values.Get("revision"), Operation: values.Get("operation"),
		RequestID: values.Get("request_id"), Path: values.Get("path")}
	input := cacheworker.PanelRequest{PanelTarget: target, Operation: form.Operation, RequestID: form.RequestID,
		Revision: form.Revision, Path: form.Path}
	nonce := h.csrfToken(r)
	if nonce == "" || !hmac.Equal([]byte(form.CSRF), []byte(form.token(session, nonce, target.Generation))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if input.Operation == "read" || !input.Valid() {
		view.Forms = []cacheForm{form}
		view.Message = "Enter an escaped site path beginning with /, without a query or fragment."
		h.renderPage(w, http.StatusBadRequest, "cache", view)
		return
	}
	res, err := h.cache.Cache(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, target.Subject) {
		return
	}
	if err != nil {
		if errors.Is(err, cacheworker.ErrCacheUnavailable) || errors.Is(err, cacheworker.ErrCacheBusy) {
			view.Forms = []cacheForm{form}
		}
		h.renderCacheError(w, view, err)
		return
	}
	if !cacheRoute.MatchString("/cache/" + target.Site + "/jobs/" + res.JobID) {
		h.renderCacheError(w, view, cacheworker.ErrCacheUnavailable)
		return
	}
	http.Redirect(w, r, "/cache/"+target.Site+"/jobs/"+res.JobID, http.StatusSeeOther)
}

func (h *accessHandler) renderCacheError(w http.ResponseWriter, view cachePage, err error) {
	status := http.StatusServiceUnavailable
	view.Message = "The cache service is temporarily unavailable. Retry in a moment."
	switch {
	case errors.Is(err, cacheworker.ErrCacheDenied):
		status, view.Message = http.StatusForbidden, "Your account does not have permission for this cache action."
	case errors.Is(err, cacheworker.ErrCacheMissing):
		status, view.Message = http.StatusNotFound, "This cache job is unavailable."
	case errors.Is(err, cacheworker.ErrCacheConflict):
		status, view.Message = http.StatusConflict, "Cache configuration or request details changed. Return to the site cache and review the action again."
	case errors.Is(err, cacheworker.ErrCacheBusy):
		status, view.Message = http.StatusTooManyRequests, "The cache queue is full. Try again later."
	}
	h.renderPage(w, status, "cache", view)
}

// Return true when the lifecycle page is complete. Provider-managed sites
// still get purge controls from their existing independent worker.
func (h *accessHandler) cacheControls(w http.ResponseWriter, r *http.Request, session string, target cacheworker.PanelTarget, id string, view *cachePage) bool {
	status, err := h.cache.Control(r.Context(), cacheworker.ControlRequest{PanelTarget: target, Operation: "read", RequestID: id})
	if !h.tenantSessionCurrent(w, r, session, target.Subject) {
		return true
	}
	if err != nil {
		if id == "" && errors.Is(err, cacheworker.ErrCacheUnavailable) {
			return false
		}
		h.renderCacheError(w, *view, err)
		return true
	}
	form := func(operation, revision, requestID, path string) {
		n := h.actionCSRF(w, r)
		f := &cacheForm{Site: target.Site, Operation: operation, Revision: revision, RequestID: requestID, Path: path}
		f.CSRF = f.token(session, n, target.Generation)
		view.Change = f
	}
	if q := status.Receipt; q != nil && (id != "" || q.Outcome != "verified") {
		view.Receipt = q
		if q.Outcome == "pending" {
			form(q.Operation, q.Revision, q.RequestID, q.Path)
			h.renderPage(w, http.StatusOK, "cache", *view)
			return true
		}
	}
	if id != "" {
		h.renderPage(w, http.StatusOK, "cache", *view)
		return true
	}
	finish := true
	switch status.State {
	case "off":
		view.Notice = "Cache is off."
		form("enable", status.Revision, cachecontract.NewRequestID(), "/")
	case "on":
		form("disable", status.Revision, cachecontract.NewRequestID(), "")
		finish = false
	case "capacity":
		view.Notice = "Cache is off. The cache capacity limit for your account or server has been reached."
	case "review":
		view.Notice = "This site configuration needs provider review before you can enable caching."
	case "unavailable":
		view.Notice = "The cache service is unavailable. Retry in a moment or contact your hosting provider."
	case "excluded":
		view.Notice = "Your hosting provider can enable cache self-service for your account."
		finish = false
	case "provider":
		view.Notice = "Your hosting provider manages cache settings for this site."
		finish = false
	}
	if finish {
		h.renderPage(w, http.StatusOK, "cache", *view)
	}
	return finish
}

func (h *accessHandler) changeCache(w http.ResponseWriter, r *http.Request, session string, target cacheworker.PanelTarget, view cachePage) {
	values, code := parseBoundedForm(w, r, []string{"csrf", "revision", "operation", "request_id", "path"}, false, true, maxFormBytes)
	if code != 0 {
		requestError(w, code)
		return
	}
	form := cacheForm{Site: target.Site, CSRF: values.Get("csrf"), Revision: values.Get("revision"),
		Operation: values.Get("operation"), RequestID: values.Get("request_id"), Path: values.Get("path")}
	nonce := h.csrfToken(r)
	if nonce == "" || !hmac.Equal([]byte(form.CSRF), []byte(form.token(session, nonce, target.Generation))) {
		requestError(w, http.StatusForbidden)
		return
	}
	input := cacheworker.ControlRequest{PanelTarget: target, Operation: form.Operation,
		RequestID: form.RequestID, Revision: form.Revision, Path: form.Path}
	if input.Operation == "read" || !input.Valid() {
		view.Change = &form
		view.Message = "Enter an escaped public site path beginning with /, without a query or fragment."
		h.renderPage(w, http.StatusBadRequest, "cache", view)
		return
	}
	_, err := h.cache.Control(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, target.Subject) {
		return
	}
	if err != nil {
		if errors.Is(err, cacheworker.ErrCacheUnavailable) || errors.Is(err, cacheworker.ErrCacheBusy) {
			view.Change = &form
		}
		h.renderCacheError(w, view, err)
		return
	}
	http.Redirect(w, r, "/cache/"+target.Site+"/changes/"+input.RequestID, http.StatusSeeOther)
}
