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

type databasePage struct {
	List      bool
	Sites     []databaseForm
	Resources []databasejobs.Resource
	Message   string
	Applied   *databasejobs.Result
	RequestID string
	Retry     *databaseForm
}

func (h *accessHandler) serveDatabase(w http.ResponseWriter, r *http.Request) {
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
		h.createDatabase(w, r, session, subject)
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
	for _, site := range catalog.Sites {
		var id [16]byte
		rand.Read(id[:])
		input := databasejobs.CreateRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
			RequestID: hex.EncodeToString(id[:])}
		view.Sites = append(view.Sites, databaseForm{CSRF: databaseCreateToken(session, nonce, input),
			Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID})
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
		!hmac.Equal([]byte(databaseCreateToken(session, nonce, input)), []byte(form.Get("csrf"))) {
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
		view := databasePage{Message: databaseError(err), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.Retry = &databaseForm{CSRF: form.Get("csrf"), Site: input.Site, Generation: input.Generation,
				RequestID: input.RequestID, Database: input.Database, Login: input.Login}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{Applied: &result})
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

func databaseError(err error) string {
	switch {
	case errors.Is(err, databasejobs.ErrDenied):
		return "Database creation is not available to this site."
	case errors.Is(err, databasejobs.ErrCapacity):
		return "The hosting plan has no database or database-user capacity left."
	case errors.Is(err, databasejobs.ErrConflict):
		return "Those names are no longer available. Refresh the page and choose different names."
	case errors.Is(err, databasejobs.ErrBusy):
		return "Another hosting operation is in progress. Try again in a moment."
	default:
		return "The panel could not confirm whether the database was created. Check the database list before retrying."
	}
}

func databaseCreateToken(session, nonce string, input databasejobs.CreateRequest) string {
	// The database and login names are free text entered by the user. Bind the
	// token to the site, generation and request ID that the page presented.
	review := fmt.Sprintf("%s:%s:%s:%d:%s", nonce, input.Subject, input.Site, input.Generation, input.RequestID)
	return sessionActionCSRF(session, "database-create", review)
}
