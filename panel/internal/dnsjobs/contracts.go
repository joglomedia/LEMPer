// Package dnsjobs defines the tenant DNS catalog, checks and reviewed record edits.
package dnsjobs

import (
	"context"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"net/netip"
	"regexp"
)

const (
	GatewaySocket = "/run/lemper-panel-dns/tenant.sock"
	CatalogPath   = "/v1/catalog"
	CheckPath     = "/v1/check"
	MaxRequest    = 2048
	MaxResponse   = 2 << 20
)

var (
	ErrDenied      = errors.New("DNS access denied")
	ErrConflict    = errors.New("DNS enrollment changed")
	ErrBusy        = errors.New("DNS service busy")
	ErrUnavailable = errors.New("DNS service unavailable")

	identifier  = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	incarnation = regexp.MustCompile(`^[0-9a-f]{32}$`)
	revision    = regexp.MustCompile(`^[0-9a-f]{64}$`)
	domain      = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
)

type CatalogRequest struct {
	Subject string `json:"subject"`
}

func (r CatalogRequest) Valid() bool { return identifier.MatchString(r.Subject) }

type CheckRequest struct {
	Subject     string `json:"subject"`
	Zone        string `json:"zone"`
	Generation  int32  `json:"generation"`
	Incarnation string `json:"incarnation"`
}

func (r CheckRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Zone) && r.Generation > 0 && incarnation.MatchString(r.Incarnation)
}

type Zone struct {
	ID          string `json:"id"`
	Domain      string `json:"domain"`
	Generation  int32  `json:"generation"`
	Incarnation string `json:"incarnation"`
	Provider    string `json:"provider"`
	IPv4        string `json:"ipv4"`
	MailHost    string `json:"mail_host"`
	Committed   string `json:"committed"`
	Pending     string `json:"pending"`
	Editable    bool   `json:"editable,omitzero"`
}

// An empty suggestion or revision is meaningful. Require an explicit string
// so a missing or null field cannot become a false publication status.
func (z *Zone) UnmarshalJSON(data []byte) error {
	type zone Zone
	var wire struct {
		zone      `json:",inline"`
		IPv4      *string        `json:"ipv4"`
		MailHost  *string        `json:"mail_host"`
		Committed *string        `json:"committed"`
		Pending   *string        `json:"pending"`
		Editable  jsontext.Value `json:"editable"`
	}
	if err := json.Unmarshal(data, &wire, json.RejectUnknownMembers(true)); err != nil ||
		wire.IPv4 == nil || wire.MailHost == nil || wire.Committed == nil || wire.Pending == nil {
		return ErrUnavailable
	}
	*z = Zone(wire.zone)
	z.IPv4, z.MailHost = *wire.IPv4, *wire.MailHost
	z.Committed, z.Pending = *wire.Committed, *wire.Pending
	switch string(wire.Editable) {
	case "", "false":
	case "true":
		z.Editable = true
	default:
		return ErrUnavailable
	}
	return nil
}

func validDomain(value string) bool { return len(value) <= 253 && domain.MatchString(value) }

func (z Zone) valid() bool {
	if !identifier.MatchString(z.ID) || !validDomain(z.Domain) || z.Generation < 1 || !incarnation.MatchString(z.Incarnation) {
		return false
	}
	switch z.Provider {
	case "external":
		addr, err := netip.ParseAddr(z.IPv4)
		return !z.Editable && err == nil && addr.Is4() && (z.MailHost == "" || validDomain(z.MailHost)) && z.Committed == "" && z.Pending == ""
	case "knot":
		return z.IPv4 == "" && z.MailHost == "" && (z.Committed == "" || revision.MatchString(z.Committed)) &&
			(z.Pending == "" || revision.MatchString(z.Pending))
	default:
		return false
	}
}

type Catalog struct {
	Zones []Zone `json:"zones"`
}

func (c Catalog) Valid() bool {
	if c.Zones == nil {
		return false
	}
	ids, domains := make(map[string]bool, len(c.Zones)), make(map[string]bool, len(c.Zones))
	for _, z := range c.Zones {
		if !z.valid() || ids[z.ID] || domains[z.Domain] {
			return false
		}
		ids[z.ID], domains[z.Domain] = true, true
	}
	return true
}

type Result struct {
	Zone        string `json:"zone"`
	Generation  int32  `json:"generation"`
	Incarnation string `json:"incarnation"`
	Match       bool   `json:"match"`
}

func (r *Result) UnmarshalJSON(data []byte) error {
	type result Result
	var wire struct {
		result `json:",inline"`
		Match  *bool `json:"match"`
	}
	if err := json.Unmarshal(data, &wire, json.RejectUnknownMembers(true)); err != nil || wire.Match == nil {
		return ErrUnavailable
	}
	*r = Result(wire.result)
	r.Match = *wire.Match
	return nil
}

func (r Result) ValidFor(q CheckRequest) bool {
	return r.Zone == q.Zone && r.Generation == q.Generation && r.Incarnation == q.Incarnation
}

type Backend interface {
	Catalog(context.Context, string) (Catalog, error)
	Check(context.Context, CheckRequest) (Result, error)
}
