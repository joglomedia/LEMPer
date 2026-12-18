package inventory

import (
	"bytes"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"time"
	"unicode"
)

var loginName = regexp.MustCompile("^[a-z_][a-z0-9_-]{0,31}$")
var databaseName = regexp.MustCompile("^app_[a-z0-9]{1,60}$")
var backupSnapshot = regexp.MustCompile("^[0-9a-f]{64}$")
var errDashboard = errors.New("invalid hosting dashboard")

const maxRecoveryPoints = 8

// Dashboard supplies metadata and worker routing alongside the v1 snapshot.
// Only the snapshot and the worker's own current grants authorize actions.
type Dashboard struct {
	Subject string
	Login   string
	UID     uint32
	Quota   *Allowance
	Sites   map[string]SiteDetails
}

type Allowance struct {
	DiskUsedKiB, DiskLimitKiB, InodesUsed, InodesLimit uint64
}

type SiteDetails struct {
	Generation int32
	Runtime    string
	Database   string
	Backup     *SiteBackup
}

type SiteBackup struct {
	BackedUpAt, VerifiedAt time.Time
	Restorable             bool
	RecoveryPoints         []SiteRecoveryPoint
}

type SiteRecoveryPoint struct {
	Snapshot               string
	BackedUpAt, VerifiedAt time.Time
}

func requiredObject(data []byte, fields map[string]any, optional ...string) error {
	if err := object(data, fields); err != nil {
		return errDashboard
	}
	for _, name := range optional {
		delete(fields, name)
	}
	if len(fields) != 0 {
		return errDashboard
	}
	return nil
}

func ParseDashboard(data []byte, subject string) (*Dashboard, error) {
	if !json.Valid(data) || !identifier.MatchString(subject) {
		return nil, errDashboard
	}
	var version int
	var quota json.RawMessage
	var sites []json.RawMessage
	d := Dashboard{}
	if err := requiredObject(data, map[string]any{"version": &version, "subject": &d.Subject,
		"uid": &d.UID, "login": &d.Login, "quota": &quota, "sites": &sites}); err != nil ||
		version != 1 || d.Subject != subject || !loginName.MatchString(d.Login) ||
		d.UID == 0 || d.UID == ^uint32(0) {
		return nil, errDashboard
	}
	if !bytes.Equal(quota, []byte("null")) {
		q := &Allowance{}
		if err := requiredObject(quota, map[string]any{"disk_used_kib": &q.DiskUsedKiB,
			"disk_limit_kib": &q.DiskLimitKiB, "inodes_used": &q.InodesUsed, "inodes_limit": &q.InodesLimit}); err != nil ||
			q.DiskLimitKiB == 0 || q.InodesLimit == 0 {
			return nil, errDashboard
		}
		d.Quota = q
	}

	d.Sites = make(map[string]SiteDetails, len(sites))
	for _, raw := range sites {
		var site SiteDetails
		id, err := site.decode(raw)
		if err != nil {
			return nil, errDashboard
		}
		if _, exists := d.Sites[id]; exists {
			return nil, errDashboard
		}
		d.Sites[id] = site
	}
	return &d, nil
}

func (s *SiteDetails) decode(data []byte) (string, error) {
	var id string
	var database, backup json.RawMessage
	if err := requiredObject(data, map[string]any{"id": &id, "generation": &s.Generation, "runtime": &s.Runtime,
		"database": &database, "backup": &backup}, "database", "backup"); err != nil ||
		!identifier.MatchString(id) || s.Generation <= 0 || len(s.Runtime) > 128 ||
		strings.IndexFunc(s.Runtime, unicode.IsControl) >= 0 {
		return "", errDashboard
	}
	if database != nil && !bytes.Equal(database, []byte("null")) {
		if err := json.Unmarshal(database, &s.Database); err != nil || !databaseName.MatchString(s.Database) {
			return "", errDashboard
		}
	}
	if backup != nil && !bytes.Equal(backup, []byte("null")) {
		var backedUpAt, verifiedAt int64
		var restorable bool
		var pointsRaw json.RawMessage
		if err := requiredObject(backup, map[string]any{"backed_up_at": &backedUpAt, "verified_at": &verifiedAt,
			"restorable": &restorable, "recovery_points": &pointsRaw}, "restorable", "recovery_points"); err != nil ||
			backedUpAt <= 0 || verifiedAt < backedUpAt {
			return "", errDashboard
		}
		points, err := decodeRecoveryPoints(pointsRaw)
		if err != nil || len(points) > 0 && (!restorable || points[0].BackedUpAt.Unix() != backedUpAt ||
			points[0].VerifiedAt.Unix() != verifiedAt) {
			return "", errDashboard
		}
		s.Backup = &SiteBackup{BackedUpAt: time.Unix(backedUpAt, 0).UTC(), VerifiedAt: time.Unix(verifiedAt, 0).UTC(),
			Restorable: restorable, RecoveryPoints: points}
	}
	return id, nil
}

// Recovery points are optional for compatibility with earlier publications.
// When present they must be a bounded, unique, newest-first list whose first
// entry matches the site's last verified backup.
func decodeRecoveryPoints(raw json.RawMessage) ([]SiteRecoveryPoint, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	if bytes.Equal(raw, []byte("null")) {
		return nil, errDashboard
	}
	var values []json.RawMessage
	if err := json.Unmarshal(raw, &values); err != nil || len(values) == 0 || len(values) > maxRecoveryPoints {
		return nil, errDashboard
	}
	points := make([]SiteRecoveryPoint, 0, len(values))
	seen := make(map[string]bool, len(values))
	var previous int64
	for index, value := range values {
		var snapshot string
		var backedUpAt, verifiedAt int64
		if err := requiredObject(value, map[string]any{"snapshot": &snapshot, "backed_up_at": &backedUpAt,
			"verified_at": &verifiedAt}); err != nil || !backupSnapshot.MatchString(snapshot) ||
			backedUpAt <= 0 || verifiedAt < backedUpAt || seen[snapshot] ||
			index > 0 && backedUpAt > previous {
			return nil, errDashboard
		}
		seen[snapshot] = true
		previous = backedUpAt
		points = append(points, SiteRecoveryPoint{Snapshot: snapshot,
			BackedUpAt: time.Unix(backedUpAt, 0).UTC(), VerifiedAt: time.Unix(verifiedAt, 0).UTC()})
	}
	return points, nil
}
