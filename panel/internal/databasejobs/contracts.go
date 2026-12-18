// Package databasejobs describes the tenant's managed MariaDB resources.
package databasejobs

import (
	"context"
	"errors"
	"io"
	"regexp"
	"strings"
	"unicode/utf8"
)

const (
	// The database operations share the tenant application gateway so the
	// tenant process never needs direct MariaDB or hosting-state access.
	GatewaySocket   = "/run/lemper-panel-apps/tenant.sock"
	CatalogPath     = "/v1/database/catalog"
	CreatePath      = "/v1/database/create"
	RotatePath      = "/v1/database/rotate"
	DeletePath      = "/v1/database/delete"
	LoginDeletePath = "/v1/database/login-delete"
	ExportPath      = "/v1/database/export"
	DownloadPath    = "/v1/database/download"
	RestorePath     = "/v1/database/restore"
	MaxRequest      = 4 << 10
	MaxResponse     = 16 << 10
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
	staging    = regexp.MustCompile(`^[0-9a-f]{64}/[0-9a-f]{32}/database[.]sql[.]gz$`)
	digest     = regexp.MustCompile(`^[0-9a-f]{64}$`)
	restore    = regexp.MustCompile(`^lemper_restore_[0-9a-f]{32}$`)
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
	Kind    string `json:"kind"`
	Name    string `json:"name"`
	State   string `json:"state"`
	Managed bool   `json:"managed,omitempty"`
	Bytes   *int64 `json:"bytes,omitempty"`
}

type Catalog struct {
	Sites            []Site          `json:"sites"`
	RotateSites      []Site          `json:"rotate_sites"`
	DeleteSites      []Site          `json:"delete_sites"`
	LoginDeleteSites []Site          `json:"login_delete_sites"`
	ExportSites      []Site          `json:"export_sites"`
	RestoreSites     []Site          `json:"restore_sites"`
	RecoveryPoints   []RecoveryPoint `json:"recovery_points"`
	Resources        []Resource      `json:"resources"`
}

type RecoveryPoint struct {
	Site       string `json:"site"`
	SiteName   string `json:"site_name"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Database   string `json:"database"`
	SHA256     string `json:"sha256"`
	Bytes      int64  `json:"bytes"`
	Download   bool   `json:"download"`
	Restore    bool   `json:"restore"`
}

func (p RecoveryPoint) Valid() bool {
	return identifier.MatchString(p.Site) && domain.MatchString(p.SiteName) && p.Generation > 0 &&
		requestID.MatchString(p.RequestID) &&
		database.MatchString(p.Database) && p.Database == strings.ToLower(p.Database) &&
		digest.MatchString(p.SHA256) && p.Bytes > 0 && p.Bytes <= 9007199254740991 &&
		(p.Download || p.Restore)
}

func (c Catalog) Valid() bool {
	if c.Sites == nil || c.RotateSites == nil || c.DeleteSites == nil || c.LoginDeleteSites == nil ||
		c.ExportSites == nil || c.RestoreSites == nil || c.RecoveryPoints == nil || c.Resources == nil {
		return false
	}
	if !validSites(c.Sites) || !validSites(c.RotateSites) || !validSites(c.DeleteSites) ||
		!validSites(c.LoginDeleteSites) || !validSites(c.ExportSites) || !validSites(c.RestoreSites) {
		return false
	}
	points := make(map[string]bool, len(c.RecoveryPoints))
	for _, point := range c.RecoveryPoints {
		if !point.Valid() || points[point.RequestID] {
			return false
		}
		points[point.RequestID] = true
	}
	resources := make(map[string]bool, len(c.Resources))
	for _, resource := range c.Resources {
		key := resource.Kind + " " + resource.Name
		if resources[key] || (resource.Kind != "database" && resource.Kind != "login") ||
			(resource.Kind == "database" && !database.MatchString(resource.Name)) ||
			(resource.Kind == "login" && (!login.MatchString(resource.Name) || resource.Name == "root" || resource.Name == "lemper")) ||
			(resource.State != "active" && resource.State != "pending") ||
			(resource.Bytes != nil && (resource.Kind != "database" || *resource.Bytes < 0 ||
				*resource.Bytes > 9007199254740991)) {
			return false
		}
		resources[key] = true
	}
	return true
}

func validSites(sites []Site) bool {
	seen := make(map[string]bool, len(sites))
	for _, site := range sites {
		if !identifier.MatchString(site.ID) || len(site.Name) > 253 || !domain.MatchString(site.Name) ||
			site.Generation < 1 || seen[site.ID] {
			return false
		}
		seen[site.ID] = true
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

type RotateRequest struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Login      string `json:"login"`
}

func (r RotateRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && login.MatchString(r.Login) && r.Login != "root" && r.Login != "lemper"
}

type RotateResult struct {
	Login     string `json:"login"`
	RequestID string `json:"request_id"`
	State     string `json:"state"`
	Password  string `json:"password"`
}

func (r RotateResult) ValidFor(request RotateRequest) bool {
	return request.Valid() && r.Login == request.Login && r.RequestID == request.RequestID &&
		r.State == "applied" && len(r.Password) >= 24 && len(r.Password) <= 128 &&
		utf8.ValidString(r.Password) && !strings.ContainsAny(r.Password, "\x00\r\n")
}

type DeleteRequest struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Database   string `json:"database"`
}

func (r DeleteRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && database.MatchString(r.Database) && r.Database == strings.ToLower(r.Database)
}

type DeleteResult struct {
	Database  string `json:"database"`
	RequestID string `json:"request_id"`
	State     string `json:"state"`
}

func (r DeleteResult) ValidFor(request DeleteRequest) bool {
	return request.Valid() && r.Database == request.Database && r.RequestID == request.RequestID && r.State == "applied"
}

type LoginDeleteRequest struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Login      string `json:"login"`
}

func (r LoginDeleteRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && login.MatchString(r.Login) && r.Login != "root" && r.Login != "lemper"
}

type LoginDeleteResult struct {
	Login     string `json:"login"`
	RequestID string `json:"request_id"`
	State     string `json:"state"`
}

func (r LoginDeleteResult) ValidFor(request LoginDeleteRequest) bool {
	return request.Valid() && r.Login == request.Login && r.RequestID == request.RequestID && r.State == "applied"
}

type ExportRequest struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Database   string `json:"database"`
}

func (r ExportRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && database.MatchString(r.Database) && r.Database == strings.ToLower(r.Database)
}

type ExportResult struct {
	Database  string `json:"database"`
	RequestID string `json:"request_id"`
	State     string `json:"state"`
	Staging   string `json:"staging"`
	SHA256    string `json:"sha256"`
	Bytes     int64  `json:"bytes"`
	Download  bool   `json:"download"`
	Restore   bool   `json:"restore"`
}

func (r ExportResult) ValidFor(request ExportRequest) bool {
	return request.Valid() && r.Database == request.Database && r.RequestID == request.RequestID &&
		r.State == "applied" && staging.MatchString(r.Staging) && digest.MatchString(r.SHA256) &&
		r.Bytes > 0 && r.Bytes <= 9007199254740991
}

type DownloadRequest struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Database   string `json:"database"`
}

func (r DownloadRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && database.MatchString(r.Database) && r.Database == strings.ToLower(r.Database)
}

func (r ExportResult) ValidForDownload(request DownloadRequest) bool {
	return r.ValidFor(ExportRequest(request))
}

type RestoreRequest struct {
	Subject         string `json:"subject"`
	Site            string `json:"site"`
	Generation      int32  `json:"generation"`
	RequestID       string `json:"request_id"`
	SourceRequestID string `json:"source_request_id"`
	Database        string `json:"database"`
}

func (r RestoreRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && requestID.MatchString(r.SourceRequestID) &&
		database.MatchString(r.Database) && r.Database == strings.ToLower(r.Database)
}

type RestoreResult struct {
	Database        string `json:"database"`
	RequestID       string `json:"request_id"`
	SourceRequestID string `json:"source_request_id"`
	Target          string `json:"target"`
	State           string `json:"state"`
	Tables          int64  `json:"tables"`
	Bytes           int64  `json:"bytes"`
}

func (r RestoreResult) ValidFor(request RestoreRequest) bool {
	return request.Valid() && r.Database == request.Database && r.RequestID == request.RequestID &&
		r.SourceRequestID == request.SourceRequestID && restore.MatchString(r.Target) &&
		r.State == "applied" && r.Tables >= 0 && r.Tables <= 1000000 &&
		r.Bytes > 0 && r.Bytes <= 9007199254740991
}

type Backend interface {
	DatabaseCatalog(context.Context, string) (Catalog, error)
	DatabaseCreate(context.Context, CreateRequest) (Result, error)
	DatabaseRotate(context.Context, RotateRequest) (RotateResult, error)
	DatabaseDelete(context.Context, DeleteRequest) (DeleteResult, error)
	DatabaseLoginDelete(context.Context, LoginDeleteRequest) (LoginDeleteResult, error)
	DatabaseExport(context.Context, ExportRequest) (ExportResult, error)
}

// DownloadBackend resolves an applied export receipt on the root gateway.
type DownloadBackend interface {
	DatabaseDownload(context.Context, DownloadRequest) (ExportResult, error)
}

// Downloader streams one verified archive from the root gateway.
type Downloader interface {
	DownloadDatabaseExport(context.Context, DownloadRequest) (io.ReadCloser, int64, error)
}

// RestoreBackend restores one applied export into an isolated managed schema.
type RestoreBackend interface {
	DatabaseRestore(context.Context, RestoreRequest) (RestoreResult, error)
}
