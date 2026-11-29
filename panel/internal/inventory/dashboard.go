package inventory

import (
	"bytes"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"unicode"
)

var loginName = regexp.MustCompile("^[a-z_][a-z0-9_-]{0,31}$")
var errDashboard = errors.New("invalid hosting dashboard")

// Dashboard supplies metadata and worker routing alongside the v1 snapshot.
// Only the snapshot and the worker's own current grants authorize actions.
type Dashboard struct {
	Login string
	UID   uint32
	Quota *Allowance
	Sites map[string]SiteDetails
}

type Allowance struct {
	DiskUsedKiB, DiskLimitKiB, InodesUsed, InodesLimit uint64
}

type SiteDetails struct {
	Generation int32
	Runtime    string
}

func requiredObject(data []byte, fields map[string]any) error {
	if err := object(data, fields); err != nil || len(fields) != 0 {
		return errDashboard
	}
	return nil
}

func ParseDashboard(data []byte, subject string) (*Dashboard, error) {
	if !json.Valid(data) || !identifier.MatchString(subject) {
		return nil, errDashboard
	}
	var version int
	var owner string
	var quota json.RawMessage
	var sites []json.RawMessage
	d := Dashboard{}
	if err := requiredObject(data, map[string]any{"version": &version, "subject": &owner,
		"uid": &d.UID, "login": &d.Login, "quota": &quota, "sites": &sites}); err != nil ||
		version != 1 || owner != subject || !loginName.MatchString(d.Login) ||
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
		var id string
		var site SiteDetails
		if err := requiredObject(raw, map[string]any{"id": &id, "generation": &site.Generation, "runtime": &site.Runtime}); err != nil ||
			!identifier.MatchString(id) || site.Generation <= 0 || len(site.Runtime) > 128 ||
			strings.IndexFunc(site.Runtime, unicode.IsControl) >= 0 {
			return nil, errDashboard
		}
		if _, exists := d.Sites[id]; exists {
			return nil, errDashboard
		}
		d.Sites[id] = site
	}
	return &d, nil
}
