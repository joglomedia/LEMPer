// Package accountjobs defines the administrator's hosting account operations.
package accountjobs

import (
	"context"
	"encoding/base64"
	"errors"
	"regexp"
)

const (
	GatewaySocket = "/run/lemper-panel-accounts/admin.sock"
	MaxRequest    = 2048
	MaxResponse   = 2 << 20
)

var (
	ErrDenied      = errors.New("hosting account operation denied")
	ErrConflict    = errors.New("hosting account request rejected")
	ErrBusy        = errors.New("another operation is running")
	ErrUnavailable = errors.New("hosting account service unavailable")

	subjectID = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	loginName = regexp.MustCompile(`^[a-z_][a-z0-9_-]{0,31}$`)
	planName  = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,31}$`)
	domain    = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
	requestID = regexp.MustCompile(`^[a-f0-9]{32}$`)
	stage     = regexp.MustCompile(`^[a-z][a-z0-9_]{0,63}$`)
)

type CatalogRequest struct {
	Actor string `json:"actor"`
}

func (r CatalogRequest) Valid() bool { return subjectID.MatchString(r.Actor) }

type Plan struct {
	Name        string `json:"name"`
	DiskHardKiB uint64 `json:"disk_hard_kib"`
	InodeHard   uint64 `json:"inode_hard"`
}

type Account struct {
	Subject          string      `json:"subject"`
	Login            string      `json:"login"`
	Domain           string      `json:"domain"`
	Plan             string      `json:"plan"`
	State            string      `json:"state"`
	Revision         string      `json:"revision"`
	Resume           *Submission `json:"resume,omitempty"`
	LifecyclePending bool        `json:"lifecycle_pending,omitempty"`
	RetentionPending bool        `json:"retention_pending,omitempty"`
}

type Catalog struct {
	Plans    []Plan    `json:"plans"`
	Accounts []Account `json:"accounts"`
}

func (c Catalog) ValidFor(actor string) bool {
	if c.Plans == nil || c.Accounts == nil {
		return false
	}
	plans := make(map[string]bool, len(c.Plans))
	for _, p := range c.Plans {
		const maxLimit = 999999999999
		if !planName.MatchString(p.Name) || p.DiskHardKiB == 0 || p.DiskHardKiB > maxLimit ||
			p.InodeHard == 0 || p.InodeHard > maxLimit || plans[p.Name] {
			return false
		}
		plans[p.Name] = true
	}
	accounts := make(map[string]bool, len(c.Accounts))
	for _, a := range c.Accounts {
		if !subjectID.MatchString(a.Subject) || !validLogin(a.Login) || !validDomain(a.Domain) ||
			!planName.MatchString(a.Plan) || !requestID.MatchString(a.Revision) || accounts[a.Subject] {
			return false
		}
		switch a.State {
		case "active", "offboarded", "pending", "suspended", "retained":
		default:
			return false
		}
		if a.Resume != nil && !a.validResume(actor) {
			return false
		}
		if (a.LifecyclePending || a.RetentionPending) && (a.State != "pending" || a.Resume != nil ||
			(a.LifecyclePending && a.RetentionPending)) {
			return false
		}
		accounts[a.Subject] = true
	}
	return true
}

func (a Account) validResume(actor string) bool {
	s := *a.Resume
	if a.State != "pending" || !s.Valid() || s.Actor != actor || s.Subject != a.Subject {
		return false
	}
	if s.Operation == "onboard" {
		return s.RequestID == a.Revision && s.Login == a.Login && s.Domain == a.Domain && s.Plan == a.Plan
	}
	return s.Revision == a.Revision
}

type Submission struct {
	Actor     string `json:"actor"`
	RequestID string `json:"request_id"`
	Operation string `json:"operation"`
	Subject   string `json:"subject"`
	Login     string `json:"login"`
	Domain    string `json:"domain"`
	Plan      string `json:"plan"`
	Revision  string `json:"revision"`
}

func (s Submission) Valid() bool {
	if !subjectID.MatchString(s.Actor) || !requestID.MatchString(s.RequestID) || !subjectID.MatchString(s.Subject) {
		return false
	}
	switch s.Operation {
	case "onboard":
		return s.Revision == "" && validLogin(s.Login) && validDomain(s.Domain) && planName.MatchString(s.Plan)
	case "plan":
		return s.Login == "" && s.Domain == "" && planName.MatchString(s.Plan) && requestID.MatchString(s.Revision)
	case "offboard":
		return s.Login == "" && s.Domain == "" && s.Plan == "" && requestID.MatchString(s.Revision)
	}
	return false
}

func validLogin(value string) bool { return value != "root" && loginName.MatchString(value) }

func validDomain(value string) bool { return len(value) <= 250 && domain.MatchString(value) }

type Result struct {
	State      string `json:"state"`
	Stage      string `json:"stage"`
	Subject    string `json:"subject"`
	Invitation string `json:"invitation,omitempty"`
}

func (r Result) ValidFor(s Submission) bool {
	if r.Subject != s.Subject || !stage.MatchString(r.Stage) || (r.State != "complete" && r.State != "pending") {
		return false
	}
	if r.Invitation == "" {
		return true
	}
	if s.Operation != "onboard" || r.State != "complete" || len(r.Invitation) != 43 {
		return false
	}
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(r.Invitation)
	return err == nil && len(decoded) == 32
}

type Backend interface {
	Catalog(context.Context, string) (Catalog, error)
	Apply(context.Context, Submission) (Result, error)
}
