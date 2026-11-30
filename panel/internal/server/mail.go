package server

import (
	"crypto/hmac"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"net/http"
	"strconv"

	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
)

//go:embed assets/mail.html
var mailHTML string

// Only these non-secret values can be carried over into a retry form.
type mailForm struct {
	CSRF       string
	Mailbox    string
	Generation int32
	Revision   string
	RequestID  string
}

type mailRow struct {
	Address string
	Aliases []string
	Rotate  *mailForm
}

type mailPage struct {
	List      bool
	Rows      []mailRow
	Message   string
	Applied   bool
	RequestID string
	Retry     *mailForm
}

func (h *accessHandler) serveMail(w http.ResponseWriter, r *http.Request, post bool) {
	session, subject, ok := h.tenantActionSession(w, r, post)
	if !ok {
		return
	}
	if !h.enrolled(subject) {
		requestError(w, http.StatusForbidden)
		return
	}
	if post {
		h.rotateMailPassword(w, r, session, subject)
		return
	}
	if r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
		requestError(w, http.StatusBadRequest)
		return
	}
	catalog, err := h.mail.Catalog(r.Context(), subject)
	if !h.mailSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !catalog.Valid() {
		err = mailjobs.ErrUnavailable
	}
	if err != nil {
		status, message := mailError(err)
		renderPage(w, status, "mail", mailPage{Message: message})
		return
	}
	var csrf string
	view := mailPage{List: true}
	for _, m := range catalog.Mailboxes {
		row := mailRow{Address: m.Address, Aliases: m.Aliases}
		if m.CanRotate {
			if csrf == "" {
				csrf = sessionActionCSRF(session, "mail-password", h.actionCSRF(w, r))
			}
			var id [16]byte
			rand.Read(id[:])
			row.Rotate = &mailForm{CSRF: csrf, Mailbox: m.ID, Generation: m.Generation,
				Revision: m.Revision, RequestID: hex.EncodeToString(id[:])}
		}
		view.Rows = append(view.Rows, row)
	}
	renderPage(w, http.StatusOK, "mail", view)
}

func (h *accessHandler) mailSessionCurrent(w http.ResponseWriter, r *http.Request, session, subject string) bool {
	current, err := h.store.Session(session)
	if err != nil || current != subject {
		tenantActionSignIn(w, r, r.Method == http.MethodPost)
		return false
	}
	if !h.enrolled(subject) {
		requestError(w, http.StatusForbidden)
		return false
	}
	return true
}

func (h *accessHandler) rotateMailPassword(w http.ResponseWriter, r *http.Request, session, subject string) {
	fields := []string{"csrf", "mailbox", "generation", "revision", "request_id", "password"}
	form, status := parseBoundedForm(w, r, fields, false, true, maxFormBytes)
	if status != 0 {
		requestError(w, status)
		return
	}
	nonce := h.csrfToken(r)
	csrf := sessionActionCSRF(session, "mail-password", nonce)
	if nonce == "" || !hmac.Equal([]byte(csrf), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	raw := form.Get("generation")
	generation, err := strconv.ParseInt(raw, 10, 32)
	input := mailjobs.Submission{Subject: subject, Mailbox: form.Get("mailbox"), Generation: int32(generation),
		Revision: form.Get("revision"), RequestID: form.Get("request_id"), Password: form.Get("password")}
	if err != nil || raw != strconv.FormatInt(generation, 10) || !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	// Reading a slow POST can outlast the current session or enrollment.
	if !h.mailSessionCurrent(w, r, session, subject) {
		return
	}
	result, err := h.mail.Rotate(r.Context(), input)
	if !h.mailSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = mailjobs.ErrUnavailable
	}
	if err != nil {
		status, message := mailError(err)
		view := mailPage{Message: message}
		if status == http.StatusServiceUnavailable {
			if !errors.Is(err, mailjobs.ErrBusy) {
				view.Message = "The panel could not confirm whether the password changed."
			}
			view.RequestID = input.RequestID
			view.Retry = &mailForm{CSRF: csrf, Mailbox: input.Mailbox, Generation: input.Generation,
				Revision: input.Revision, RequestID: input.RequestID}
		}
		renderPage(w, status, "mail", view)
		return
	}
	renderPage(w, http.StatusOK, "mail", mailPage{Applied: true, RequestID: result.RequestID})
}

func mailError(err error) (int, string) {
	switch {
	case errors.Is(err, mailjobs.ErrDenied):
		return http.StatusForbidden, "Mailbox access is unavailable."
	case errors.Is(err, mailjobs.ErrConflict):
		return http.StatusConflict, "This request is no longer current. Review your mailboxes before trying again."
	case errors.Is(err, mailjobs.ErrBusy):
		return http.StatusServiceUnavailable, "Another mail operation is in progress. Try again in a moment."
	default:
		return http.StatusServiceUnavailable, "Mailbox information is temporarily unavailable."
	}
}
