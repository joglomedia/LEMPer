// Package appjobs defines the tenant app catalog, runtime switch and deployment contracts.
package appjobs

import (
	"context"
	"encoding/json/jsontext"
	"encoding/json/v2"
	"errors"
	"path"
	"regexp"
	"strings"
	"unicode"
)

const (
	GatewaySocket     = "/run/lemper-panel-apps/tenant.sock"
	CatalogPath       = "/v1/catalog"
	SwitchPath        = "/v1/switch"
	DeployPath        = "/v1/deploy"
	MaxRequest        = 2048
	MaxResponse       = 2 << 20
	MaxDeployResponse = 2048
)

var (
	ErrDenied      = errors.New("app operation denied")
	ErrConflict    = errors.New("app state has changed")
	ErrBusy        = errors.New("app service is busy")
	ErrCapacity    = errors.New("hosting plan app limit reached")
	ErrUnavailable = errors.New("app service unavailable")

	identifier      = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	domain          = regexp.MustCompile(`^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$`)
	mount           = regexp.MustCompile(`^/[a-z][a-z0-9_-]{0,63}$`)
	observedRuntime = regexp.MustCompile(`^php@[0-9]{1,2}\.[0-9]{1,2}$`)
	allowedRuntime  = regexp.MustCompile(`^php@8\.[2-5]$`)
	revision        = regexp.MustCompile(`^[a-f0-9]{64}$`)
	requestID       = regexp.MustCompile(`^[a-f0-9]{32}$`)
	releaseVersion  = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)
)

type CatalogRequest struct {
	Subject string `json:"subject"`
}

func (r CatalogRequest) Valid() bool { return identifier.MatchString(r.Subject) }

type Submission struct {
	Subject    string `json:"subject"`
	App        string `json:"app"`
	Generation int32  `json:"generation"`
	Revision   string `json:"revision"`
	Runtime    string `json:"runtime"`
	RequestID  string `json:"request_id"`
}

func (s Submission) Valid() bool {
	return identifier.MatchString(s.Subject) && identifier.MatchString(s.App) && s.Generation > 0 &&
		revision.MatchString(s.Revision) && allowedRuntime.MatchString(s.Runtime) && requestID.MatchString(s.RequestID)
}

type Deployment struct {
	Application string `json:"application"`
	Version     string `json:"version"`
	Revision    string `json:"revision"`
}

// Each release version names one directory in the staged SnappyMail tree.
func validReleaseVersion(s string) bool { return len(s) <= 255 && releaseVersion.MatchString(s) }

func (d Deployment) Valid() bool {
	return d.Application == "snappymail" && validReleaseVersion(d.Version) && revision.MatchString(d.Revision)
}

type DeployRequest struct {
	Subject     string `json:"subject"`
	Site        string `json:"site"`
	Generation  int32  `json:"generation"`
	Application string `json:"application"`
	Revision    string `json:"revision"`
	RequestID   string `json:"request_id"`
}

func (s DeployRequest) Valid() bool {
	return identifier.MatchString(s.Subject) && identifier.MatchString(s.Site) && s.Generation > 0 &&
		s.Application == "snappymail" && revision.MatchString(s.Revision) && requestID.MatchString(s.RequestID)
}

type DeployResult struct {
	Site        string `json:"site"`
	Application string `json:"application"`
	Version     string `json:"version"`
	State       string `json:"state"`
}

func (r DeployResult) ValidFor(s DeployRequest) bool {
	return s.Valid() && r.Site == s.Site && r.Application == s.Application && validReleaseVersion(r.Version) &&
		(r.State == "deployed" || r.State == "recovery_required")
}

type Resource struct {
	ID           string      `json:"id"`
	Kind         string      `json:"kind"`
	Name         string      `json:"name"`
	AppType      string      `json:"app_type"`
	DocumentRoot string      `json:"document_root"`
	Mount        string      `json:"mount"`
	Runtime      string      `json:"runtime"`
	Generation   int32       `json:"generation"`
	Revision     string      `json:"revision"`
	Choices      []string    `json:"choices"`
	Deployment   *Deployment `json:"deployment,omitzero"`
}

// A read-only revision must be present as an empty string. A deployment offer
// may be omitted, but must be a complete object when present.
func (r *Resource) UnmarshalJSON(data []byte) error {
	type resource Resource
	var wire struct {
		resource   `json:",inline"`
		Revision   *string        `json:"revision"`
		Deployment jsontext.Value `json:"deployment"`
	}
	if err := json.Unmarshal(data, &wire, json.RejectUnknownMembers(true)); err != nil || wire.Revision == nil {
		return ErrUnavailable
	}
	*r = Resource(wire.resource)
	r.Revision = *wire.Revision
	if wire.Deployment != nil {
		var offer Deployment
		if err := json.Unmarshal(wire.Deployment, &offer, json.RejectUnknownMembers(true)); err != nil || !offer.Valid() {
			return ErrUnavailable
		}
		r.Deployment = &offer
	}
	return nil
}

func (r Resource) Key() string {
	if r.Kind == "app" {
		return r.Name + r.Mount
	}
	return r.Name
}

func (r Resource) valid() bool {
	if !identifier.MatchString(r.ID) || len(r.Name) > 253 || !domain.MatchString(r.Name) || r.Generation < 1 ||
		!validText(r.AppType, 128) || strings.TrimSpace(r.AppType) == "" ||
		!validText(r.DocumentRoot, 4095) || r.DocumentRoot == "/" || !path.IsAbs(r.DocumentRoot) || path.Clean(r.DocumentRoot) != r.DocumentRoot ||
		(r.Runtime != "unknown" && !validRuntime(r.Runtime)) || r.Choices == nil || len(r.Choices) > 4 {
		return false
	}
	if r.Deployment != nil && (!r.Deployment.Valid() || r.Kind != "site" || r.AppType != r.Deployment.Application ||
		r.DocumentRoot != "/var/www/lemper-panel-projects/"+r.ID+"/public") {
		return false
	}
	switch r.Kind {
	case "site":
		if r.Mount != "/" || len(r.Choices) != 0 {
			return false
		}
	case "app":
		if !mount.MatchString(r.Mount) {
			return false
		}
	default:
		return false
	}
	if len(r.Choices) == 0 {
		return r.Revision == ""
	}
	if r.AppType != "laravel" || !observedRuntime.MatchString(r.Runtime) || !revision.MatchString(r.Revision) {
		return false
	}
	seen := make(map[string]bool, len(r.Choices))
	for _, choice := range r.Choices {
		if !allowedRuntime.MatchString(choice) || choice == r.Runtime || seen[choice] {
			return false
		}
		seen[choice] = true
	}
	return true
}

func validText(s string, maxBytes int) bool {
	return s != "" && len(s) <= maxBytes && strings.IndexFunc(s, func(r rune) bool {
		return unicode.IsControl(r) || unicode.Is(unicode.Bidi_Control, r)
	}) < 0
}

func validRuntime(s string) bool { return s == "static" || observedRuntime.MatchString(s) }

type Catalog struct {
	Resources []Resource `json:"resources"`
}

func (c Catalog) Valid() bool {
	if c.Resources == nil {
		return false
	}
	ids := make(map[string]bool, len(c.Resources))
	keys := make(map[string]bool, len(c.Resources))
	for _, r := range c.Resources {
		key := strings.ToLower(r.Key())
		if !r.valid() || ids[r.ID] || keys[key] {
			return false
		}
		ids[r.ID] = true
		keys[key] = true
	}
	return true
}

type Result struct {
	App     string `json:"app"`
	Runtime string `json:"runtime"`
	State   string `json:"state"`
}

func (r Result) ValidFor(s Submission) bool {
	if r.App != s.App {
		return false
	}
	switch r.State {
	case "applied", "unchanged":
		return r.Runtime == s.Runtime
	case "rolled_back":
		return validRuntime(r.Runtime)
	case "recovery_required":
		return r.Runtime == "unknown" || validRuntime(r.Runtime)
	default:
		return false
	}
}

type Backend interface {
	Catalog(context.Context, string) (Catalog, error)
	Switch(context.Context, Submission) (Result, error)
	Deploy(context.Context, DeployRequest) (DeployResult, error)
}
