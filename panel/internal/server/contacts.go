package server

import (
	"crypto/hmac"
	_ "embed"
	"errors"
	"net/http"
	"regexp"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
)

//go:embed assets/account-contact.html
var contactsHTML string

var contactRoute = regexp.MustCompile(`^/accounts/contact/([a-z][a-z0-9_-]{0,63})$`)

type contactPage struct {
	Subject string
	Contact *accountjobs.Contact
	CSRF    string
	Reauth  bool
	Saved   bool
	Error   string
}

func contactCSRF(session, nonce, subject, revision string) string {
	return sessionActionCSRF(session, "account-contact:"+subject+":"+revision, nonce)
}

func (h *accessHandler) serveContact(w http.ResponseWriter, r *http.Request, backend accountjobs.ContactsBackend, subject string) {
	post := r.Method == http.MethodPost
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
	view := contactPage{Subject: subject}
	if !fresh {
		view.Reauth, view.CSRF = true, h.actionCSRF(w, r)
		h.renderPage(w, http.StatusForbidden, "account-contact", view)
		return
	}
	input := accountjobs.ContactRequest{Actor: actor, Action: "read", Subject: subject}
	if post {
		form, status := parseBoundedForm(w, r, []string{"csrf", "revision", "display_name", "email"}, false, true, accountjobs.MaxRequest)
		if status != 0 {
			requestError(w, status)
			return
		}
		input.Action, input.Revision = "save", form.Get("revision")
		nonce := h.csrfToken(r)
		if nonce == "" || !hmac.Equal([]byte(contactCSRF(session, nonce, subject, input.Revision)), []byte(form.Get("csrf"))) {
			requestError(w, http.StatusForbidden)
			return
		}
		input.DisplayName, input.Email = strings.Trim(form.Get("display_name"), " "), strings.Trim(form.Get("email"), " ")
		if !input.Valid() {
			view.Error = "Enter a display name of at most 120 bytes and a valid email address. Either field can be blank."
			h.renderPage(w, http.StatusUnprocessableEntity, "account-contact", view)
			return
		}
	}
	if !setAdminWriteDeadline(w, accountjobs.CatalogTimeout) {
		return
	}
	contact, err := backend.Contact(r.Context(), input)
	if current, currentFresh, sessionErr := h.store.AdminSession(session); sessionErr != nil || current != actor || !currentFresh || !h.enrolled(actor) {
		requestError(w, http.StatusForbidden)
		return
	}
	if err == nil && !contact.ValidFor(input) {
		err = accountjobs.ErrUnavailable
	}
	if err != nil {
		status, message := accountsError(err)
		switch {
		case errors.Is(err, accountjobs.ErrConflict):
			message = "The account or its contact details changed, or the server could not verify the account. Reload the details before editing again."
		case errors.Is(err, accountjobs.ErrUnavailable):
			message = "The panel could not confirm the contact details. Reload to check the current values."
		}
		view.Error = message
		h.renderPage(w, status, "account-contact", view)
		return
	}
	view.Contact, view.Saved = &contact, post
	view.CSRF = contactCSRF(session, h.actionCSRF(w, r), subject, contact.Revision)
	h.renderPage(w, http.StatusOK, "account-contact", view)
}
