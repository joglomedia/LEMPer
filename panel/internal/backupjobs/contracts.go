// Package backupjobs describes tenant restores of verified site-file backups
// into root-protected staging.
package backupjobs

import (
	"context"
	"errors"
	"regexp"
)

const (
	// Restores share the tenant application gateway so the tenant process never
	// reads the backup repository or hosting state directly.
	GatewaySocket = "/run/lemper-panel-apps/tenant.sock"
	RestorePath   = "/v1/backup/restore"
	MaxRequest    = 4 << 10
	MaxResponse   = 8 << 10
)

var (
	ErrDenied      = errors.New("backup operation denied")
	ErrConflict    = errors.New("backup restore point has changed")
	ErrCapacity    = errors.New("backup restore exceeds plan capacity")
	ErrBusy        = errors.New("another operation is running")
	ErrUnavailable = errors.New("backup service unavailable")

	identifier = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	domain     = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
	requestID  = regexp.MustCompile(`^[0-9a-f]{32}$`)
	snapshotID = regexp.MustCompile(`^[0-9a-f]{64}$`)
	staging    = regexp.MustCompile(`^[0-9a-f]{64}/[0-9a-f]{32}$`)
)

type RestoreRequest struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	RequestID  string `json:"request_id"`
	Snapshot   string `json:"snapshot"`
}

func (r RestoreRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && identifier.MatchString(r.Site) && r.Generation > 0 &&
		requestID.MatchString(r.RequestID) && snapshotID.MatchString(r.Snapshot)
}

type RestoreResult struct {
	Site       string `json:"site"`
	Domain     string `json:"domain"`
	RequestID  string `json:"request_id"`
	State      string `json:"state"`
	Snapshot   string `json:"snapshot"`
	BackedUpAt int64  `json:"backed_up_at"`
	VerifiedAt int64  `json:"verified_at"`
	Files      int64  `json:"files"`
	Bytes      int64  `json:"bytes"`
	Staging    string `json:"staging"`
}

func (r RestoreResult) ValidFor(request RestoreRequest) bool {
	return request.Valid() && r.Site == request.Site && r.RequestID == request.RequestID &&
		domain.MatchString(r.Domain) && r.State == "applied" && r.Snapshot == request.Snapshot &&
		r.BackedUpAt > 0 && r.VerifiedAt >= r.BackedUpAt && r.Files >= 0 && r.Bytes >= 0 &&
		staging.MatchString(r.Staging)
}

type Backend interface {
	BackupRestore(context.Context, RestoreRequest) (RestoreResult, error)
}
