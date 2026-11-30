// Package mailjobs describes the tenant's granted mailboxes and password rotations.
package mailjobs

import (
	"context"
	"encoding/json/v2"
	"errors"
	"regexp"
	"strings"
	"unicode/utf8"
)

const (
	GatewaySocket = "/run/lemper-panel-mail/tenant.sock"
	CatalogPath   = "/v1/catalog"
	RotatePath    = "/v1/rotate"
	// Allow JSON escaping of a password and the reviewed request fields.
	MaxRequest  = 8 << 10
	MaxResponse = 2 << 20
)

var (
	ErrDenied      = errors.New("mail operation denied")
	ErrConflict    = errors.New("mailbox state has changed")
	ErrBusy        = errors.New("mail service is busy")
	ErrUnavailable = errors.New("mail service unavailable")

	identifier = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	requestID  = regexp.MustCompile(`^[0-9a-f]{32}$`)
	revision   = regexp.MustCompile(`^[0-9a-f]{64}$`)
	localPart  = regexp.MustCompile(`^[a-z0-9][a-z0-9._+-]{0,63}$`)
	domain     = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
)

type CatalogRequest struct {
	Subject string `json:"subject"`
}

func (r CatalogRequest) Valid() bool { return identifier.MatchString(r.Subject) }

type Submission struct {
	Subject    string `json:"subject"`
	Mailbox    string `json:"mailbox"`
	Generation int32  `json:"generation"`
	Revision   string `json:"revision"`
	RequestID  string `json:"request_id"`
	Password   string `json:"password"`
}

func (s Submission) Valid() bool {
	return identifier.MatchString(s.Subject) && identifier.MatchString(s.Mailbox) && s.Generation > 0 &&
		revision.MatchString(s.Revision) && requestID.MatchString(s.RequestID) &&
		len(s.Password) >= 12 && len(s.Password) <= 511 && utf8.ValidString(s.Password) &&
		!strings.ContainsAny(s.Password, "\x00\r\n")
}

type Mailbox struct {
	ID         string   `json:"id"`
	Address    string   `json:"address"`
	Generation int32    `json:"generation"`
	Aliases    []string `json:"aliases"`
	CanRotate  bool     `json:"can_rotate"`
	Revision   string   `json:"revision"`
}

// False and the empty string are meaningful for read-only grants. Require
// those fields to be explicitly present even when their values are zero.
func (m *Mailbox) UnmarshalJSON(data []byte) error {
	type mailbox Mailbox
	var wire struct {
		mailbox   `json:",inline"`
		CanRotate *bool   `json:"can_rotate"`
		Revision  *string `json:"revision"`
	}
	if err := json.Unmarshal(data, &wire, json.RejectUnknownMembers(true)); err != nil || wire.CanRotate == nil || wire.Revision == nil {
		return ErrUnavailable
	}
	*m = Mailbox(wire.mailbox)
	m.CanRotate, m.Revision = *wire.CanRotate, *wire.Revision
	return nil
}

func validAddress(s string) bool {
	local, host, ok := strings.Cut(s, "@")
	return ok && len(s) <= 254 && localPart.MatchString(local) && !strings.Contains(local, "..") &&
		!strings.HasSuffix(local, ".") && domain.MatchString(host)
}

type Catalog struct {
	Mailboxes []Mailbox `json:"mailboxes"`
}

func (c Catalog) Valid() bool {
	if c.Mailboxes == nil {
		return false
	}
	ids := make(map[string]bool, len(c.Mailboxes))
	addresses := make(map[string]bool, len(c.Mailboxes))
	for _, m := range c.Mailboxes {
		if !identifier.MatchString(m.ID) || ids[m.ID] || !validAddress(m.Address) || addresses[m.Address] ||
			m.Generation < 1 || m.Aliases == nil || (m.CanRotate && !revision.MatchString(m.Revision)) ||
			(!m.CanRotate && m.Revision != "") {
			return false
		}
		ids[m.ID], addresses[m.Address] = true, true
		for _, alias := range m.Aliases {
			if !validAddress(alias) || addresses[alias] {
				return false
			}
			addresses[alias] = true
		}
	}
	return true
}

type Result struct {
	Mailbox    string `json:"mailbox"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	State      string `json:"state"`
}

func (r Result) ValidFor(s Submission) bool {
	return r.Mailbox == s.Mailbox && r.Generation == s.Generation && r.RequestID == s.RequestID && r.State == "applied"
}

type Backend interface {
	Catalog(context.Context, string) (Catalog, error)
	Rotate(context.Context, Submission) (Result, error)
}
