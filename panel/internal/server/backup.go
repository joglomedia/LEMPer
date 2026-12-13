package server

import (
	"crypto/hmac"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
)

type backupRestoreForm struct {
	CSRF, Site, SiteName, RequestID string
	Generation                      int32
}

type backupRestoreView struct {
	Site, Domain, RequestID, Snapshot, Staging string
	BackedUpAt, VerifiedAt                     time.Time
	Files, Bytes                               int64
}

func (h *accessHandler) serveBackupRestore(w http.ResponseWriter, r *http.Request) {
	session, subject, ok := h.tenantActionSession(w, r, true)
	if !ok {
		return
	}
	if !h.enrolled(subject) {
		requestError(w, http.StatusForbidden)
		return
	}
	fields := []string{"csrf", "site", "generation", "request_id"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := backupjobs.RestoreRequest{Subject: subject, Site: form.Get("site"), Generation: int32(generation),
		RequestID: form.Get("request_id")}
	nonce := h.csrfToken(r)
	if err != nil || raw != strconv.FormatInt(generation, 10) || nonce == "" ||
		!hmac.Equal([]byte(siteActionToken(session, nonce, "backup-restore",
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
	result, err := h.backup.BackupRestore(r.Context(), input)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = backupjobs.ErrUnavailable
	}
	if err != nil {
		view := hostingPage{Title: "Backup restore", Route: "/backup/restore", Error: backupError(err)}
		if errors.Is(err, backupjobs.ErrUnavailable) || errors.Is(err, backupjobs.ErrBusy) {
			view.RestoreRetry = &backupRestoreForm{CSRF: form.Get("csrf"), Site: input.Site,
				Generation: input.Generation, RequestID: input.RequestID}
		}
		status := http.StatusServiceUnavailable
		switch {
		case errors.Is(err, backupjobs.ErrDenied):
			status = http.StatusForbidden
		case errors.Is(err, backupjobs.ErrConflict):
			status = http.StatusConflict
		case errors.Is(err, backupjobs.ErrCapacity):
			status = http.StatusUnprocessableEntity
		case errors.Is(err, backupjobs.ErrBusy):
			status = http.StatusTooManyRequests
		}
		h.renderPage(w, status, "hosting", view)
		return
	}
	restored := &backupRestoreView{Site: result.Site, Domain: result.Domain, RequestID: result.RequestID,
		Snapshot: result.Snapshot, Staging: result.Staging, Files: result.Files, Bytes: result.Bytes,
		BackedUpAt: time.Unix(result.BackedUpAt, 0).UTC(), VerifiedAt: time.Unix(result.VerifiedAt, 0).UTC()}
	h.renderPage(w, http.StatusOK, "hosting", hostingPage{Title: "Backup restore", Route: "/backup/restore", Restored: restored})
}

func backupError(err error) string {
	switch {
	case errors.Is(err, backupjobs.ErrDenied):
		return "Backup restore is not available to this site."
	case errors.Is(err, backupjobs.ErrCapacity):
		return "The restored files would exceed the plan quota. Free space or ask the operator for a larger plan."
	case errors.Is(err, backupjobs.ErrConflict):
		return "The verified backup is no longer available. Ask the operator to create and verify a new site backup."
	case errors.Is(err, backupjobs.ErrBusy):
		return "Another hosting operation is in progress. Try again in a moment."
	default:
		return "The panel could not confirm whether the restore finished. Retry the same request before starting another."
	}
}
