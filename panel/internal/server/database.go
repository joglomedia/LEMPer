package server

import (
	"crypto/hmac"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"mime"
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

type databaseDeleteForm struct {
	CSRF       string
	Site       string
	SiteName   string
	Generation int32
	RequestID  string
	Database   string
}

type databaseLoginDeleteForm struct {
	CSRF       string
	Site       string
	SiteName   string
	Generation int32
	RequestID  string
	Login      string
}

type databaseExportForm struct {
	CSRF       string
	Site       string
	SiteName   string
	Generation int32
	RequestID  string
	Database   string
}

type databaseDownloadForm struct {
	CSRF       string
	Site       string
	SiteName   string
	Generation int32
	RequestID  string
	Database   string
}

type databaseRestoreForm struct {
	CSRF            string
	Site            string
	SiteName        string
	Generation      int32
	RequestID       string
	SourceRequestID string
	Database        string
}

type databaseRecoveryForm struct {
	SiteName  string
	Database  string
	RequestID string
	Bytes     int64
	Download  *databaseDownloadForm
	Restore   *databaseRestoreForm
}

type databasePage struct {
	List             bool
	Sites            []databaseForm
	RotateSites      []databaseRotateForm
	Deletes          []databaseDeleteForm
	LoginDeletes     []databaseLoginDeleteForm
	Exports          []databaseExportForm
	CanDelete        bool
	CanDeleteLogins  bool
	CanExport        bool
	Resources        []databasejobs.Resource
	Message          string
	Applied          *databasejobs.Result
	Rotated          *databasejobs.RotateResult
	Deleted          *databasejobs.DeleteResult
	LoginDeleted     *databasejobs.LoginDeleteResult
	Exported         *databasejobs.ExportResult
	Download         *databaseDownloadForm
	Restored         *databasejobs.RestoreResult
	RequestID        string
	Retry            *databaseForm
	RotateRetry      *databaseRotateForm
	DeleteRetry      *databaseDeleteForm
	LoginDeleteRetry *databaseLoginDeleteForm
	ExportRetry      *databaseExportForm
	DownloadRetry    *databaseDownloadForm
	Restore          *databaseRestoreForm
	RestoreRetry     *databaseRestoreForm
	Recovery         []databaseRecoveryForm
}

func (h *accessHandler) serveDatabase(w http.ResponseWriter, r *http.Request, action string) {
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
		switch action {
		case "rotate":
			h.rotateDatabase(w, r, session, subject)
		case "delete":
			h.deleteDatabase(w, r, session, subject)
		case "login-delete":
			h.deleteDatabaseLogin(w, r, session, subject)
		case "export":
			h.exportDatabase(w, r, session, subject)
		case "download":
			h.downloadDatabaseExport(w, r, session, subject)
		case "restore":
			h.restoreDatabase(w, r, session, subject)
		default:
			h.createDatabase(w, r, session, subject)
		}
		return
	}
	if action != "" {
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
	view := databasePage{List: true, Resources: catalog.Resources, CanDelete: len(catalog.DeleteSites) > 0,
		CanDeleteLogins: len(catalog.LoginDeleteSites) > 0, CanExport: len(catalog.ExportSites) > 0}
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
		view.Sites = append(view.Sites, databaseForm{CSRF: siteActionToken(session, nonce, "database-create",
			input.Subject, input.Site, input.Generation, input.RequestID),
			Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID})
	}
	for _, site := range catalog.RotateSites {
		var id [16]byte
		rand.Read(id[:])
		input := databasejobs.RotateRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
			RequestID: hex.EncodeToString(id[:])}
		view.RotateSites = append(view.RotateSites, databaseRotateForm{CSRF: siteActionToken(session, nonce, "database-rotate",
			input.Subject, input.Site, input.Generation, input.RequestID),
			Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID, Logins: logins})
	}
	for _, site := range catalog.DeleteSites {
		for _, resource := range catalog.Resources {
			if resource.Kind != "database" || resource.State != "active" || !resource.Managed {
				continue
			}
			var id [16]byte
			rand.Read(id[:])
			input := databasejobs.DeleteRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
				RequestID: hex.EncodeToString(id[:]), Database: resource.Name}
			view.Deletes = append(view.Deletes, databaseDeleteForm{CSRF: siteDatabaseDeleteToken(session, nonce,
				input.Subject, input.Site, input.Generation, input.RequestID, input.Database),
				Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID,
				Database: input.Database})
		}
	}
	for _, site := range catalog.LoginDeleteSites {
		for _, resource := range catalog.Resources {
			if resource.Kind != "login" || resource.State != "active" || !resource.Managed {
				continue
			}
			var id [16]byte
			rand.Read(id[:])
			input := databasejobs.LoginDeleteRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
				RequestID: hex.EncodeToString(id[:]), Login: resource.Name}
			view.LoginDeletes = append(view.LoginDeletes, databaseLoginDeleteForm{CSRF: siteDatabaseLoginDeleteToken(
				session, nonce, input.Subject, input.Site, input.Generation, input.RequestID, input.Login),
				Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID,
				Login: input.Login})
		}
	}
	for _, site := range catalog.ExportSites {
		for _, resource := range catalog.Resources {
			if resource.Kind != "database" || resource.State != "active" || !resource.Managed {
				continue
			}
			var id [16]byte
			rand.Read(id[:])
			input := databasejobs.ExportRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
				RequestID: hex.EncodeToString(id[:]), Database: resource.Name}
			view.Exports = append(view.Exports, databaseExportForm{CSRF: siteDatabaseExportToken(session, nonce,
				input.Subject, input.Site, input.Generation, input.RequestID, input.Database),
				Site: site.ID, SiteName: site.Name, Generation: site.Generation, RequestID: input.RequestID,
				Database: input.Database})
		}
	}
	for _, point := range catalog.RecoveryPoints {
		item := databaseRecoveryForm{SiteName: point.SiteName, Database: point.Database,
			RequestID: point.RequestID, Bytes: point.Bytes}
		if point.Download {
			input := databasejobs.DownloadRequest{Subject: subject, Site: point.Site, Generation: point.Generation,
				RequestID: point.RequestID, Database: point.Database}
			item.Download = &databaseDownloadForm{CSRF: siteDatabaseDownloadToken(session, nonce, input.Subject,
				input.Site, input.Generation, input.RequestID, input.Database), Site: point.Site,
				SiteName: point.SiteName, Generation: point.Generation, RequestID: point.RequestID,
				Database: point.Database}
		}
		if point.Restore {
			var id [16]byte
			rand.Read(id[:])
			input := databasejobs.RestoreRequest{Subject: subject, Site: point.Site, Generation: point.Generation,
				RequestID: hex.EncodeToString(id[:]), SourceRequestID: point.RequestID, Database: point.Database}
			item.Restore = &databaseRestoreForm{CSRF: siteDatabaseRestoreToken(session, nonce, input.Subject,
				input.Site, input.Generation, input.RequestID, input.SourceRequestID, input.Database),
				Site: point.Site, SiteName: point.SiteName, Generation: point.Generation, RequestID: input.RequestID,
				SourceRequestID: input.SourceRequestID, Database: input.Database}
		}
		view.Recovery = append(view.Recovery, item)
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
		!hmac.Equal([]byte(siteActionToken(session, nonce, "database-create",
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
		view := databasePage{Message: databaseError(err, "create"), RequestID: input.RequestID}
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
		!hmac.Equal([]byte(siteActionToken(session, nonce, "database-rotate",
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
		view := databasePage{Message: databaseError(err, "rotate"), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.RotateRetry = &databaseRotateForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID, Login: input.Login}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{Rotated: &result})
}

func (h *accessHandler) deleteDatabase(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "request_id", "database", "confirm"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := databasejobs.DeleteRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id"), Database: form.Get("database")}
	nonce := h.csrfToken(r)
	if form.Get("confirm") != "delete" {
		requestError(w, http.StatusBadRequest)
		return
	}
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(siteDatabaseDeleteToken(session, nonce, input.Subject, input.Site, input.Generation,
			input.RequestID, input.Database)), []byte(form.Get("csrf"))) {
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
	result, err := h.db.DatabaseDelete(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = databasejobs.ErrUnavailable
	}
	if err != nil {
		view := databasePage{Message: databaseError(err, "delete"), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.DeleteRetry = &databaseDeleteForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID, Database: input.Database}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{Deleted: &result})
}

func (h *accessHandler) deleteDatabaseLogin(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "request_id", "login", "confirm"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := databasejobs.LoginDeleteRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id"), Login: form.Get("login")}
	nonce := h.csrfToken(r)
	if form.Get("confirm") != "delete" {
		requestError(w, http.StatusBadRequest)
		return
	}
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(siteDatabaseLoginDeleteToken(session, nonce, input.Subject, input.Site, input.Generation,
			input.RequestID, input.Login)), []byte(form.Get("csrf"))) {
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
	result, err := h.db.DatabaseLoginDelete(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = databasejobs.ErrUnavailable
	}
	if err != nil {
		view := databasePage{Message: databaseError(err, "login-delete"), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.LoginDeleteRetry = &databaseLoginDeleteForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID, Login: input.Login}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{LoginDeleted: &result})
}

func (h *accessHandler) exportDatabase(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "request_id", "database"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := databasejobs.ExportRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id"), Database: form.Get("database")}
	nonce := h.csrfToken(r)
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(siteDatabaseExportToken(session, nonce, input.Subject, input.Site, input.Generation,
			input.RequestID, input.Database)), []byte(form.Get("csrf"))) {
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
	result, err := h.db.DatabaseExport(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = databasejobs.ErrUnavailable
	}
	if err != nil {
		view := databasePage{Message: databaseError(err, "export"), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.ExportRetry = &databaseExportForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID, Database: input.Database}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	var download *databaseDownloadForm
	if result.Download {
		download = &databaseDownloadForm{CSRF: siteDatabaseDownloadToken(session, nonce, input.Subject, input.Site,
			input.Generation, input.RequestID, input.Database), Site: input.Site, Generation: input.Generation,
			RequestID: input.RequestID, Database: input.Database}
	}
	var restore *databaseRestoreForm
	if result.Restore {
		var id [16]byte
		rand.Read(id[:])
		restoreID := hex.EncodeToString(id[:])
		restore = &databaseRestoreForm{CSRF: siteDatabaseRestoreToken(session, nonce, input.Subject, input.Site,
			input.Generation, restoreID, input.RequestID, input.Database), Site: input.Site,
			Generation: input.Generation, RequestID: restoreID, SourceRequestID: input.RequestID,
			Database: input.Database}
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{Exported: &result, Download: download, Restore: restore})
}

func (h *accessHandler) downloadDatabaseExport(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "request_id", "database"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := databasejobs.DownloadRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id"), Database: form.Get("database")}
	nonce := h.csrfToken(r)
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(siteDatabaseDownloadToken(session, nonce, input.Subject, input.Site, input.Generation,
			input.RequestID, input.Database)), []byte(form.Get("csrf"))) {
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
	streamer, ok := h.db.(databasejobs.Downloader)
	if !ok {
		h.renderDatabaseError(w, databasejobs.ErrUnavailable, databasePage{Message: databaseError(databasejobs.ErrUnavailable, "download"), RequestID: input.RequestID})
		return
	}
	file, size, err := streamer.DownloadDatabaseExport(r.Context(), input)
	if file != nil {
		defer file.Close()
	}
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err != nil || size <= 0 {
		if err == nil {
			err = databasejobs.ErrUnavailable
		}
		view := databasePage{Message: databaseError(err, "download"), RequestID: input.RequestID,
			DownloadRetry: &databaseDownloadForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID, Database: input.Database}}
		h.renderDatabaseError(w, err, view)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Type", "application/gzip")
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment",
		map[string]string{"filename": input.Database + "-" + input.RequestID + ".sql.gz"}))
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	w.WriteHeader(http.StatusOK)
	if _, err := io.CopyN(w, file, size); err != nil {
		panic(http.ErrAbortHandler)
	}
}

func (h *accessHandler) restoreDatabase(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "site", "generation", "request_id", "source_request_id", "database"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := databasejobs.RestoreRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id"), SourceRequestID: form.Get("source_request_id"),
		Database: form.Get("database")}
	nonce := h.csrfToken(r)
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(siteDatabaseRestoreToken(session, nonce, input.Subject, input.Site, input.Generation,
			input.RequestID, input.SourceRequestID, input.Database)), []byte(form.Get("csrf"))) {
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
	restorer, ok := h.db.(databasejobs.RestoreBackend)
	if !ok {
		h.renderDatabaseError(w, databasejobs.ErrUnavailable, databasePage{
			Message: databaseError(databasejobs.ErrUnavailable, "restore"), RequestID: input.RequestID})
		return
	}
	result, err := restorer.DatabaseRestore(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = databasejobs.ErrUnavailable
	}
	if err != nil {
		view := databasePage{Message: databaseError(err, "restore"), RequestID: input.RequestID}
		if errors.Is(err, databasejobs.ErrUnavailable) || errors.Is(err, databasejobs.ErrBusy) {
			view.RestoreRetry = &databaseRestoreForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID,
				SourceRequestID: input.SourceRequestID, Database: input.Database}
		}
		h.renderDatabaseError(w, err, view)
		return
	}
	h.renderPage(w, http.StatusOK, "database", databasePage{Restored: &result})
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

func databaseError(err error, action string) string {
	switch {
	case errors.Is(err, databasejobs.ErrDenied):
		switch action {
		case "rotate":
			return "Database login rotation is not available to this site."
		case "delete":
			return "Database deletion is not available to this site."
		case "login-delete":
			return "Database login deletion is not available to this site."
		case "export":
			return "Database export is not available to this site."
		case "download":
			return "Database export download is not available to this site."
		case "restore":
			return "Database restore into an isolated schema is not available to this site."
		}
		return "Database creation is not available to this site."
	case errors.Is(err, databasejobs.ErrCapacity):
		return "The hosting plan has no database or database-user capacity left."
	case errors.Is(err, databasejobs.ErrConflict):
		switch action {
		case "rotate":
			return "That login is no longer available for rotation. Refresh the page and try again."
		case "delete":
			return "That database is no longer available for deletion or is still referenced by a site. Refresh the page and try again."
		case "login-delete":
			return "That login is no longer available for deletion or still grants access to a live database. Refresh the page and try again."
		case "export":
			return "That database is no longer available for export. Refresh the page and try again."
		case "download":
			return "That staged database export is no longer available. Export the database again before downloading."
		case "restore":
			return "That staged export is no longer available for restore. Export the database again before retrying."
		}
		return "Those names are no longer available. Refresh the page and choose different names."
	case errors.Is(err, databasejobs.ErrBusy):
		return "Another hosting operation is in progress. Try again in a moment."
	default:
		switch action {
		case "rotate":
			return "The panel could not confirm whether the login was rotated. Retry the same request before using a different one."
		case "delete":
			return "The panel could not confirm whether the database was deleted. Retry the same request before reusing that name."
		case "login-delete":
			return "The panel could not confirm whether the login was deleted. Retry the same request before reusing that name."
		case "export":
			return "The panel could not confirm the database export. Retry the same request before starting another one."
		case "download":
			return "The panel could not confirm the staged archive. Retry the same download request."
		case "restore":
			return "The panel could not confirm the isolated restore. Retry the same request before starting another one."
		}
		return "The panel could not confirm whether the database was created. Check the database list before retrying."
	}
}

func siteActionToken(session, nonce, action, subject, site string, generation int32, requestID string) string {
	// Site actions accept free-text names. Bind each token to the site,
	// generation and request ID that the page presented.
	review := fmt.Sprintf("%s:%s:%s:%d:%s", nonce, subject, site, generation, requestID)
	return sessionActionCSRF(session, action, review)
}

func siteDatabaseDeleteToken(session, nonce, subject, site string, generation int32, requestID, database string) string {
	review := fmt.Sprintf("%s:%s:%s:%d:%s:%s", nonce, subject, site, generation, requestID, database)
	return sessionActionCSRF(session, "database-delete", review)
}

func siteDatabaseLoginDeleteToken(session, nonce, subject, site string, generation int32, requestID, login string) string {
	review := fmt.Sprintf("%s:%s:%s:%d:%s:%s", nonce, subject, site, generation, requestID, login)
	return sessionActionCSRF(session, "database-login-delete", review)
}

func siteDatabaseExportToken(session, nonce, subject, site string, generation int32, requestID, database string) string {
	review := fmt.Sprintf("%s:%s:%s:%d:%s:%s", nonce, subject, site, generation, requestID, database)
	return sessionActionCSRF(session, "database-export", review)
}

func siteDatabaseDownloadToken(session, nonce, subject, site string, generation int32, requestID, database string) string {
	review := fmt.Sprintf("%s:%s:%s:%d:%s:%s", nonce, subject, site, generation, requestID, database)
	return sessionActionCSRF(session, "database-download", review)
}

func siteDatabaseRestoreToken(session, nonce, subject, site string, generation int32, requestID, sourceRequestID, database string) string {
	review := fmt.Sprintf("%s:%s:%s:%d:%s:%s:%s", nonce, subject, site, generation, requestID, sourceRequestID, database)
	return sessionActionCSRF(session, "database-restore", review)
}
