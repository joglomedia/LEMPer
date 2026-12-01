// Package servicejobs defines the administrator's Nginx configuration review and reload.
package servicejobs

import (
	"context"
	"encoding/json/v2"
	"errors"
	"regexp"
)

const (
	GatewaySocket = "/run/lemper-panel-services/admin.sock"
	ReviewPath    = "/v1/nginx/review"
	ReloadPath    = "/v1/nginx/reload"
	MaxRequest    = 2048
	MaxResponse   = 128 << 10
	MaxSites      = 256
)

var (
	ErrDenied      = errors.New("service operation denied")
	ErrConflict    = errors.New("service review or request has changed")
	ErrBusy        = errors.New("another operation is running")
	ErrUnavailable = errors.New("service controls unavailable")

	identifier = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	token      = regexp.MustCompile(`^[0-9a-f]{64}$`)
	domain     = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
)

type ReviewRequest struct {
	Subject string `json:"subject"`
}

func (r ReviewRequest) Valid() bool { return identifier.MatchString(r.Subject) }

type Review struct {
	Service    string   `json:"service"`
	Generation int32    `json:"generation"`
	Revision   string   `json:"revision"`
	Validation string   `json:"validation"`
	Health     string   `json:"health"`
	Sites      []string `json:"sites"`
}

// An invalid configuration has an explicit empty revision. A missing or null
// revision is a malformed reply even when the adapter reports validation failure.
func (r *Review) UnmarshalJSON(data []byte) error {
	type review Review
	var wire struct {
		review   `json:",inline"`
		Revision *string `json:"revision"`
	}
	if err := json.Unmarshal(data, &wire, json.RejectUnknownMembers(true)); err != nil || wire.Revision == nil {
		return ErrUnavailable
	}
	*r = Review(wire.review)
	r.Revision = *wire.Revision
	return nil
}

func (r Review) Valid() bool {
	if r.Service != "nginx" || r.Generation < 1 || !validHealth(r.Health) || r.Sites == nil || len(r.Sites) > MaxSites {
		return false
	}
	for i, site := range r.Sites {
		if len(site) > 253 || !domain.MatchString(site) || (i > 0 && r.Sites[i-1] >= site) {
			return false
		}
	}
	if r.Health != "active" {
		return r.Validation == "unchecked" && r.Revision == ""
	}
	return (r.Validation == "valid" && token.MatchString(r.Revision)) ||
		(r.Validation == "invalid" && r.Revision == "")
}

type Submission struct {
	Subject    string `json:"subject"`
	Generation int32  `json:"generation"`
	Revision   string `json:"revision"`
	RequestID  string `json:"request_id"`
}

func (s Submission) Valid() bool {
	return identifier.MatchString(s.Subject) && s.Generation > 0 && token.MatchString(s.Revision) && token.MatchString(s.RequestID)
}

type Result struct {
	Service   string `json:"service"`
	RequestID string `json:"request_id"`
	State     string `json:"state"`
	Health    string `json:"health"`
}

func validHealth(health string) bool {
	return health == "active" || health == "stopped" || health == "failed" || health == "unknown"
}

func (r Result) Valid() bool {
	return r.Service == "nginx" && token.MatchString(r.RequestID) && validHealth(r.Health) &&
		(r.State == "unconfirmed" || (r.State == "reloaded" && r.Health == "active"))
}

func (r Result) ValidFor(s Submission) bool {
	return s.Valid() && r.Valid() && r.RequestID == s.RequestID
}

type Backend interface {
	Review(context.Context, string) (Review, error)
	Reload(context.Context, Submission) (Result, error)
}
