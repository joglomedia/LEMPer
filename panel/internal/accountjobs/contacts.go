package accountjobs

import (
	"context"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	ContactPath     = "/v1/contact"
	MaxDisplayName  = 120
	MaxContactEmail = 254
)

var (
	contactLocalPart = regexp.MustCompile("^[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(\\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*$")
	contactDomain    = regexp.MustCompile(`^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$`)
)

type ContactRequest struct {
	Actor       string `json:"actor"`
	Action      string `json:"action"`
	Subject     string `json:"subject"`
	Revision    string `json:"revision"`
	DisplayName string `json:"display_name"`
	Email       string `json:"email"`
}

func (r ContactRequest) Valid() bool {
	if !subjectID.MatchString(r.Actor) || !subjectID.MatchString(r.Subject) {
		return false
	}
	switch r.Action {
	case "read":
		return r.Revision == "" && r.DisplayName == "" && r.Email == ""
	case "save":
		return requestID.MatchString(r.Revision) && validContact(r.DisplayName, r.Email)
	}
	return false
}

func validContact(name, email string) bool {
	if len(name) > MaxDisplayName || !utf8.ValidString(name) || strings.Trim(name, " ") != name ||
		strings.ContainsFunc(name, func(r rune) bool {
			return unicode.In(r, unicode.Cc, unicode.Cf, unicode.Zl, unicode.Zp)
		}) {
		return false
	}
	if email == "" {
		return true
	}
	local, host, ok := strings.Cut(email, "@")
	return ok && len(email) <= MaxContactEmail && len(local) <= 64 &&
		contactLocalPart.MatchString(local) && contactDomain.MatchString(host)
}

type Contact struct {
	Subject     string `json:"subject"`
	Revision    string `json:"revision"`
	DisplayName string `json:"display_name"`
	Email       string `json:"email"`
}

func (c Contact) ValidFor(r ContactRequest) bool {
	return c.Subject == r.Subject && requestID.MatchString(c.Revision) && validContact(c.DisplayName, c.Email) &&
		(r.Action == "read" || (c.DisplayName == r.DisplayName && c.Email == r.Email))
}

type ContactsBackend interface {
	Contact(context.Context, ContactRequest) (Contact, error)
}

func (c *client) Contact(ctx context.Context, input ContactRequest) (Contact, error) {
	if !input.Valid() {
		return Contact{}, ErrConflict
	}
	ctx, cancel := context.WithTimeout(ctx, CatalogTimeout)
	defer cancel()
	var contact Contact
	if err := c.call(ctx, ContactPath, input, &contact); err != nil {
		return Contact{}, err
	}
	if !contact.ValidFor(input) {
		return Contact{}, ErrUnavailable
	}
	return contact, nil
}
