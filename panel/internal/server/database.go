package server

import (
	"crypto/hmac"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"strconv"

	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
)

//go:embed assets/database.html
var databaseHTML string

type databaseForm struct {
	CSRF       string
	Site       string
	SiteName   string
	Generation int32
	RequestID  string
	Database   string
	Login      string
}

type databaseRotateForm struct {
	CSRF       string
	Site       string
	SiteName   string
	Generation int32
	RequestID  string
	Logins     []string
	Login      string
}

type databasePage struct {
	List        bool
	Sites       []databaseForm
	RotateSites []databaseRotateForm
	Resources   []databasejobs.Resource
	Message     string
	Applied     *databasejobs.Result
	Rotated     *databasejobs.RotateResult
	RequestID   string
	Retry       *databaseForm
	RotateRetry *databaseRotateForm
}

func (h *accessHandler) serveDatabase(w http.ResponseWriter, r *http.Request, rotate bool) {
	post := r.Method == http.MethodPost
	session, subject, ok := h.tenantActionSession(w, r, post)
	if !ok {
		return
	}
	if !h.enrolled(subject) {
		requestError(w, http.StatusForbidden)
		return
	}
	if post {
		if rotate {
			h.rotateDatabase(w, r, session, subject)
		} else {
			h.createDatabase(w, r, session, subject)
		}
		return
	}
	if rotate {
		methodNotAllowed(w, http.MethodPost)
		return
	}
	if r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
		requestError(w, http.StatusBadRequest)
		return
	}
	catalog, err := h.db.DatabaseCatalog(r.Context(), subject)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !catalog.Valid() {
		err = databasejobs.ErrUnavailable
	}
	if err != nil {
		h.renderDatabaseError(w, err, databasePage{Message: "Database information is temporarily unavailable."})
		return
	}
	nonce := h.actionCSRF(w, r)
	view := databasePage{List: true, Resources: catalog.Resources}
	var logins []string
	for _, resource := range catalog.Resources {
		if resource.Kind == "login" && resource.State == "active" {
			logins = append(logins, resource.Name)
		}
	}
	for _, site := range catalog.Sites {
		var id [16]byte
		rand.Read(id[:])
		input := databasejobs.CreateRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
			RequestID: hex.EncodeToString(id[:])}
		view.Sites = append(view.Sites, databaseForm{CSRF: databaseActionToken(session, nonce, "database-create",
			input.Subject, input.Site, input.Generation, input.RequestID),
			Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID})
	}
	for _, site := range catalog.RotateSites {
		var id [16]byte
		rand.Read(id[:])
		input := databasejobs.RotateRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
			RequestID: hex.EncodeToString(id[:])}
		view.RotateSites = append(view.RotateSites, databaseRotateForm{CSRF: databaseActionToken(session, nonce, "database-rotate",
			input.Subject, input.Site, input.Generation, input.RequestID),
			Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID, Logins: logins})
	}
	h.renderPage(w, http.StatusOK, "database", view)
}

func (h *accessHandler) createDatabase(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "request_id", "database", "login"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := databasejobs.CreateRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id"), Database: form.Get("database"), Login: form.Get("login")}
	nonce := h.csrfToken(r)
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(databaseActionToken(session, nonce, "database-create",
			input.Subject, input.Site, input.Generation, input.RequestID)), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	result, err := h.db.DatabaseCreate(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = databasejobs.ErrUnavailable
	}
	if err != nil {
		view := databasePage{Message: databaseError(err, false), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.Retry = &databaseForm{CSRF: form.Get("csrf"), Site: input.Site, Generation: input.Generation,
				RequestID: input.RequestID, Database: input.Database, Login: input.Login}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{Applied: &result})
}

func (h *accessHandler) rotateDatabase(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "request_id", "login"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := databasejobs.RotateRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id"), Login: form.Get("login")}
	nonce := h.csrfToken(r)
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(databaseActionToken(session, nonce, "database-rotate",
			input.Subject, input.Site, input.Generation, input.RequestID)), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	result, err := h.db.DatabaseRotate(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = databasejobs.ErrUnavailable
	}
	if err != nil {
		view := databasePage{Message: databaseError(err, true), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.RotateRetry = &databaseRotateForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID, Login: input.Login}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{Rotated: &result})
}

func (h *accessHandler) renderDatabaseError(w http.ResponseWriter, err error, view databasePage) {
	status := http.StatusServiceUnavailable
	switch {
	case errors.Is(err, databasejobs.ErrDenied):
		status = http.StatusForbidden
	case errors.Is(err, databasejobs.ErrConflict):
		status = http.StatusConflict
	case errors.Is(err, databasejobs.ErrCapacity):
		status = http.StatusUnprocessableEntity
	case errors.Is(err, databasejobs.ErrBusy):
		status = http.StatusTooManyRequests
	}
	view.List = false
	h.renderPage(w, status, "database", view)
}

func databaseError(err error, rotate bool) string {
	switch {
	case errors.Is(err, databasejobs.ErrDenied):
		if rotate {
			return "Database login rotation is not available to this site."
		}
		return "Database creation is not available to this site."
	case errors.Is(err, databasejobs.ErrCapacity):
		return "The hosting plan has no database or database-user capacity left."
	case errors.Is(err, databasejobs.ErrConflict):
		if rotate {
			return "That login is no longer available for rotation. Refresh the page and try again."
		}
		return "Those names are no longer available. Refresh the page and choose different names."
	case errors.Is(err, databasejobs.ErrBusy):
		return "Another hosting operation is in progress. Try again in a moment."
	default:
		if rotate {
			return "The panel could not confirm whether the login was rotated. Retry the same request before using a different one."
		}
		return "The panel could not confirm whether the database was created. Check the database list before retrying."
	}
}

func databaseActionToken(session, nonce, action, subject, site string, generation int32, requestID string) string {
	// Database creation accepts free-text schema and login names. Bind both
	// tokens to the site, generation and request ID that the page presented.
	review := fmt.Sprintf("%s:%s:%s:%d:%s", nonce, subject, site, generation, requestID)
	return sessionActionCSRF(session, action, review)
}
