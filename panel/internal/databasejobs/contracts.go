// Package databasejobs describes the tenant's managed MariaDB resources.
package databasejobs

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"unicode/utf8"
)

const (
	// The database operations share the tenant application gateway so the
	// tenant process never needs direct MariaDB or hosting-state access.
	GatewaySocket = "/run/lemper-panel-apps/tenant.sock"
	CatalogPath   = "/v1/database/catalog"
	CreatePath    = "/v1/database/create"
	MaxRequest    = 4 << 10
	MaxResponse   = 16 << 10
)

var (
	ErrDenied      = errors.New("database operation denied")
	ErrConflict    = errors.New("database state has changed")
	ErrCapacity    = errors.New("database plan limit reached")
	ErrBusy        = errors.New("another operation is running")
	ErrUnavailable = errors.New("database service unavailable")

	identifier = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	domain     = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
	database   = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]{0,63}$`)
	login      = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}$`)
	requestID  = regexp.MustCompile(`^[0-9a-f]{32}$`)
)

type CatalogRequest struct {
	Subject string `json:"subject"`
}

func (r CatalogRequest) Valid() bool { return identifier.MatchString(r.Subject) }

type Site struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Generation int32  `json:"generation"`
}

type Resource struct {
	Kind  string `json:"kind"`
	Name  string `json:"name"`
	State string `json:"state"`
}

type Catalog struct {
	Sites     []Site     `json:"sites"`
	Resources []Resource `json:"resources"`
}

func (c Catalog) Valid() bool {
	if c.Sites == nil || c.Resources == nil {
		return false
	}
	sites := make(map[string]bool, len(c.Sites))
	for _, site := range c.Sites {
		if !identifier.MatchString(site.ID) || len(site.Name) > 253 || !domain.MatchString(site.Name) ||
			site.Generation < 1 || sites[site.ID] {
			return false
		}
		sites[site.ID] = true
	}
	resources := make(map[string]bool, len(c.Resources))
	for _, resource := range c.Resources {
		key := resource.Kind + " " + resource.Name
		if resources[key] || (resource.Kind != "database" && resource.Kind != "login") ||
			(resource.Kind == "database" && !database.MatchString(resource.Name)) ||
			(resource.Kind == "login" && (!login.MatchString(resource.Name) || resource.Name == "root" || resource.Name == "lemper")) ||
			(resource.State != "active" && resource.State != "pending") {
			return false
		}
		resources[key] = true
	}
	return true
}

type CreateRequest struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Database   string `json:"database"`
	Login      string `json:"login"`
}

func (r CreateRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && database.MatchString(r.Database) && r.Database == strings.ToLower(r.Database) &&
		login.MatchString(r.Login) && r.Login != "root" && r.Login != "lemper"
}

type Result struct {
	Database  string `json:"database"`
	Login     string `json:"login"`
	RequestID string `json:"request_id"`
	State     string `json:"state"`
	Password  string `json:"password"`
}

func (r Result) ValidFor(request CreateRequest) bool {
	return request.Valid() && r.Database == request.Database && r.Login == request.Login &&
		r.RequestID == request.RequestID && r.State == "applied" && len(r.Password) >= 24 && len(r.Password) <= 128 &&
		utf8.ValidString(r.Password) && !strings.ContainsAny(r.Password, "\x00\r\n")
}

type Backend interface {
	DatabaseCatalog(context.Context, string) (Catalog, error)
	DatabaseCreate(context.Context, CreateRequest) (Result, error)
}
