// Package inventory reads the root-produced, per-subject panel inventory.
package inventory

import (
	"bytes"
	"encoding/json"
	"errors"
	"maps"
	"regexp"
	"slices"
	"strings"
	"unicode"

	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

var (
	identifier    = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	email         = regexp.MustCompile(`^[a-z0-9._+-]+@[a-z0-9.-]+$`)
	incarnationID = regexp.MustCompile(`^[0-9a-f]{32}$`)
)

type Grant struct {
	ID          string
	Kind        string
	Name        string
	Generation  int32
	Actions     []string
	Aliases     []string
	Incarnation string
}

// Snapshot is immutable after parsing. Callers obtain the current snapshot
// for each request and again before a queued operation commits.
type Snapshot struct {
	subject string
	role    string
	quota   string
	grants  map[string]Grant
}

func (g Grant) clone() Grant {
	g.Actions = slices.Clone(g.Actions)
	g.Aliases = slices.Clone(g.Aliases)
	return g
}

// Matches checks identity without copying the subject's resource list.
func (s *Snapshot) Matches(subject, role string) bool {
	return s != nil && s.subject == subject && s.role == role
}

// List provides the quota status and current grant generations used to build
// one subject's resource selector. Keep its ordering stable across refreshes.
func (s *Snapshot) List(subject, role string) (quota string, grants []Grant, ok bool) {
	if !s.Matches(subject, role) {
		return "", nil, false
	}
	grants = make([]Grant, 0, len(s.grants))
	for _, id := range slices.Sorted(maps.Keys(s.grants)) {
		grants = append(grants, s.grants[id].clone())
	}
	return s.quota, grants, true
}

// object decodes v1 fields by their exact names. Repeated fields, case variants
// and nulls are ambiguous in a permission document and invalidate it.
func object(data []byte, fields map[string]any) error {
	d := json.NewDecoder(bytes.NewReader(data))
	open, err := d.Token()
	if err != nil || open != json.Delim('{') {
		return errors.New("expected inventory object")
	}
	for d.More() {
		key, err := d.Token()
		if err != nil {
			return err
		}
		name, ok := key.(string)
		dest, known := fields[name]
		if !ok || !known {
			return errors.New("unknown or repeated inventory field")
		}
		delete(fields, name)
		var value json.RawMessage
		if err := d.Decode(&value); err != nil {
			return err
		}
		// An explicitly raw field (e.g. the nullable allowance) is validated
		// by its caller. All typed authorization fields require a value.
		if _, raw := dest.(*json.RawMessage); !raw && bytes.Equal(value, []byte("null")) {
			return errors.New("null inventory field")
		}
		if err := json.Unmarshal(value, dest); err != nil {
			return err
		}
	}
	_, err = d.Token()
	return err
}

var phpServiceGrant = regexp.MustCompile(`^service\.php8[2-5]\.(start|restart|stop|enable|disable)$`)

var allowed = map[string][]string{
	"stack": {"health.read", "security.read", "firewall.review", "firewall.apply", "service.nginx.reload", "service.dns.reload", "service.dns.start", "service.dns.restart", "service.dns.stop", "service.dns.enable", "service.dns.disable",
		"service.redis.start", "service.redis.restart", "service.valkey.start", "service.valkey.restart",
		"service.memcached-memcache.start", "service.memcached-memcache.restart",
		"service.memcached-www-data.start", "service.memcached-www-data.restart",
		"service.mariadb.start", "service.mariadb.restart", "service.postgres.start", "service.postgres.restart",
		"service.mongodb.start", "service.mongodb.restart", "service.pureftpd.start", "service.pureftpd.restart",
		"service.vsftpd.start", "service.vsftpd.restart", "service.postfix.start", "service.postfix.restart",
		"service.dovecot.start", "service.dovecot.restart", "service.opendkim.start", "service.opendkim.restart",
		"service.lemper-mail-author.start", "service.lemper-mail-author.restart",
		"service.fail2ban.start", "service.fail2ban.reload", "service.fail2ban.install", "service.fail2ban.update",
		"service.monit.install", "service.monit.update",
		"service.redis.stop", "service.valkey.stop", "service.mariadb.stop", "service.mongodb.stop",
		"service.memcached-memcache.stop", "service.memcached-www-data.stop", "service.pureftpd.stop", "service.vsftpd.stop",
		"service.postfix.stop", "service.dovecot.stop", "service.opendkim.stop", "service.lemper-mail-author.stop",
		"service.crowdsec.stop", "service.monit.stop", "service.fail2ban.stop",
		"service.crowdsec.start", "service.crowdsec.restart",
		"service.crowdsec.reload", "service.crowdsec.enable", "service.crowdsec.disable",
		"service.crowdsec.install", "service.crowdsec.update", "service.crowdsec.remove",
		"service.monit.start", "service.monit.restart", "service.restic.install", "service.restic.update", "service.restic.remove",
		"service.quota.install", "service.quota.update", "service.quota.remove",
		"service.imagemagick.install", "service.imagemagick.update", "service.imagemagick.remove",
		"service.bun.install", "service.bun.update", "service.bun.remove",
		"service.modsec.detect", "service.modsec.enforce", "service.modsec.install", "service.modsec.update", "service.modsec.update-crs",
		"service.modsec.remove", "service.modsec.enroll", "service.modsec.unenroll"},
	"site":      {"site.read", "site.database.read", "site.database.create", "site.database.rotate", "site.database.delete", "site.database.login.delete", "site.database.export", "site.database.download", "site.database.restore", "site.backup.read", "site.backup.restore", "site.app.deploy", "files.list", "files.download", "files.write"},
	"app":       {"app.read", "app.runtime.switch", "files.list", "files.download"},
	"directory": {"files.list", "files.download"},
	"mailbox":   {"mailbox.read", "mailbox.password.rotate"},
	"zone":      {"zone.read", "zone.edit"},
}

func unique(items []string) bool {
	seen := make(map[string]bool, len(items))
	for _, item := range items {
		if seen[item] {
			return false
		}
		seen[item] = true
	}
	return true
}

func (g *Grant) decode(data json.RawMessage) error {
	var incarnation *string
	if err := object(data, map[string]any{
		"id": &g.ID, "kind": &g.Kind, "name": &g.Name, "generation": &g.Generation,
		"actions": &g.Actions, "aliases": &g.Aliases, "incarnation": &incarnation,
	}); err != nil {
		return err
	}
	if !identifier.MatchString(g.ID) || g.Generation < 1 || g.Name == "" || len(g.Name) > 1024 ||
		strings.IndexFunc(g.Name, unicode.IsControl) >= 0 || len(g.Actions) == 0 || !unique(g.Actions) {
		return errors.New("invalid resource grant")
	}
	for _, action := range g.Actions {
		if !slices.Contains(allowed[g.Kind], action) &&
			!(g.Kind == "stack" && (phpServiceGrant.MatchString(action) || servicejobs.ComponentGrantOperation(action).PostgresCluster() != "")) {
			return errors.New("unsupported resource action")
		}
	}
	if g.Kind == "stack" && (g.Name != "localhost" || !slices.Contains(g.Actions, "health.read")) {
		for _, action := range g.Actions {
			if strings.HasPrefix(action, "service.") {
				return errors.New("incomplete local service action grant")
			}
		}
	}
	if slices.Contains(g.Actions, "security.read") &&
		(g.Kind != "stack" || g.Name != "localhost" || !slices.Contains(g.Actions, "health.read")) {
		return errors.New("incomplete local security grant")
	}
	if slices.Contains(g.Actions, "firewall.review") &&
		(g.Kind != "stack" || g.Name != "localhost" || !slices.Contains(g.Actions, "health.read") ||
			!slices.Contains(g.Actions, "security.read")) {
		return errors.New("incomplete firewall review grant")
	}
	if slices.Contains(g.Actions, "firewall.apply") &&
		(g.Kind != "stack" || g.Name != "localhost" || !slices.Contains(g.Actions, "health.read") ||
			!slices.Contains(g.Actions, "security.read") || !slices.Contains(g.Actions, "firewall.review")) {
		return errors.New("incomplete firewall apply grant")
	}
	if slices.Contains(g.Actions, "app.runtime.switch") && !slices.Contains(g.Actions, "app.read") {
		return errors.New("incomplete runtime switch grant")
	}
	if (slices.Contains(g.Actions, "site.database.read") || slices.Contains(g.Actions, "site.database.create") || slices.Contains(g.Actions, "site.database.rotate") || slices.Contains(g.Actions, "site.database.delete") || slices.Contains(g.Actions, "site.database.login.delete") || slices.Contains(g.Actions, "site.database.export") || slices.Contains(g.Actions, "site.database.download") || slices.Contains(g.Actions, "site.database.restore") ||
		slices.Contains(g.Actions, "site.backup.read") || slices.Contains(g.Actions, "site.backup.restore") || slices.Contains(g.Actions, "site.app.deploy")) &&
		!slices.Contains(g.Actions, "site.read") {
		return errors.New("incomplete site grant")
	}
	if slices.Contains(g.Actions, "site.backup.restore") && !slices.Contains(g.Actions, "site.backup.read") {
		return errors.New("incomplete backup restore grant")
	}
	if slices.Contains(g.Actions, "files.write") && (!slices.Contains(g.Actions, "site.read") ||
		!slices.Contains(g.Actions, "files.list") || !slices.Contains(g.Actions, "files.download")) {
		return errors.New("incomplete writable site grant")
	}
	if (g.Kind == "mailbox") != (g.Aliases != nil) || !unique(g.Aliases) {
		return errors.New("invalid mailbox aliases")
	}
	if incarnation != nil {
		if (g.Kind != "mailbox" && g.Kind != "zone") || !incarnationID.MatchString(*incarnation) {
			return errors.New("invalid resource incarnation")
		}
		g.Incarnation = *incarnation
	}
	if slices.Contains(g.Actions, "mailbox.password.rotate") && (!slices.Contains(g.Actions, "mailbox.read") || g.Incarnation == "") {
		return errors.New("incomplete mailbox management grant")
	}
	if slices.Contains(g.Actions, "zone.edit") && (!slices.Contains(g.Actions, "zone.read") || g.Incarnation == "") {
		return errors.New("incomplete zone edit grant")
	}
	if g.Kind == "mailbox" && !email.MatchString(g.Name) {
		return errors.New("invalid mailbox name")
	}
	for _, alias := range g.Aliases {
		if !email.MatchString(alias) {
			return errors.New("invalid alias address")
		}
	}
	return nil
}

// Parse accepts exactly one complete v1 document. No partial result is usable
// when the producer and consumer disagree.
func Parse(data []byte) (*Snapshot, error) {
	if !json.Valid(data) {
		return nil, errors.New("expected one inventory document")
	}
	s := &Snapshot{}
	var version int
	var grants []json.RawMessage
	if err := object(data, map[string]any{
		"version": &version, "subject": &s.subject, "role": &s.role, "quota": &s.quota, "grants": &grants,
	}); err != nil {
		return nil, err
	}
	if version != 1 || !identifier.MatchString(s.subject) || grants == nil {
		return nil, errors.New("incomplete or incompatible inventory")
	}
	switch s.role {
	case "operator":
		if s.quota != "inapplicable" {
			return nil, errors.New("invalid operator quota status")
		}
	case "hosting":
		if s.quota != "available" && s.quota != "unavailable" {
			return nil, errors.New("invalid hosting quota status")
		}
	default:
		return nil, errors.New("unknown inventory role")
	}

	s.grants = make(map[string]Grant, len(grants))
	seenNames := make(map[[2]string]bool)
	seenAliases := make(map[string]bool)
	for _, raw := range grants {
		var grant Grant
		if err := grant.decode(raw); err != nil {
			return nil, err
		}
		key := [2]string{grant.Kind, grant.Name}
		_, exists := s.grants[grant.ID]
		if exists || seenNames[key] || (grant.Kind == "stack") != (s.role == "operator") {
			return nil, errors.New("ambiguous or mis-scoped resource")
		}
		for _, alias := range grant.Aliases {
			if seenAliases[alias] {
				return nil, errors.New("ambiguous alias target")
			}
			seenAliases[alias] = true
		}
		seenNames[key] = true
		s.grants[grant.ID] = grant
	}
	return s, nil
}

// Resolve uses the authenticated subject and origin role plus the reviewed
// resource generation. Names, parent sites and other resources confer no rights.
func (s *Snapshot) Resolve(subject, role, id, action string, generation int32) (Grant, bool) {
	if !s.Matches(subject, role) {
		return Grant{}, false
	}
	g, ok := s.grants[id]
	if !ok || generation != g.Generation || !slices.Contains(g.Actions, action) {
		return Grant{}, false
	}
	return g.clone(), true
}
