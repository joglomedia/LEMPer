package inventory

import (
	"encoding/json"
	"errors"
	"net"
	"regexp"
	"strconv"
	"strings"
	"time"
)

type AdminDashboard struct {
	Subject, Stack, ObservedAt string
	Generation                 int32
	Components                 []AdminComponent
	Catalog                    []AdminCatalogEntry
	Accounts                   []AdminAccount
	Sites                      []AdminSite
	// Service permissions come from the matching grant in the primary publication.
	CanReloadNginx bool           `json:"-"`
	SecurityRead   bool           `json:"-"`
	FirewallReview bool           `json:"-"`
	ServiceActions []string       `json:"-"`
	Security       *AdminSecurity `json:"-"`
}

type AdminComponent struct{ Name, State string }
type AdminCatalogEntry struct {
	Name, Installation, Ownership string
	Units                         []string
}
type AdminAccount struct{ Login, State string }
type AdminSite struct{ Domain, Owner, State string }

type AdminSecurity struct {
	FirewallBackend, FirewallManaged, FirewallPending, FirewallDeadline, ListenerState string
	Listeners                                                                          []AdminListener
}

type AdminListener struct {
	Protocol, Address string
	Port              uint16
}

var (
	errAdminDashboard = errors.New("invalid administrator dashboard")
	componentName     = regexp.MustCompile(`^[a-z][a-z0-9_.@-]{0,63}$`)
	siteDomain        = regexp.MustCompile(`^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$`)
)

func ownershipState(state string) bool {
	return state == "verified" || state == "unenrolled" || state == "unverified"
}

// ParseAdminDashboard validates the redacted companion. The caller must also
// resolve the referenced stack and generation against the same publication.
func ParseAdminDashboard(data []byte, subject string) (*AdminDashboard, error) {
	var d AdminDashboard
	var version int
	var components, catalog, accounts, sites []json.RawMessage
	var security json.RawMessage
	if !identifier.MatchString(subject) || !json.Valid(data) || requiredObject(data, map[string]any{
		"version": &version, "subject": &d.Subject, "stack": &d.Stack, "generation": &d.Generation,
		"observed_at": &d.ObservedAt, "components": &components, "catalog": &catalog, "accounts": &accounts, "sites": &sites,
		"security": &security,
	}, "catalog", "security") != nil || version != 1 || d.Subject != subject || !identifier.MatchString(d.Stack) || d.Generation < 1 {
		return nil, errAdminDashboard
	}
	t, err := time.Parse(time.RFC3339, d.ObservedAt)
	if err != nil || t.UTC().Format(time.RFC3339) != d.ObservedAt {
		return nil, errAdminDashboard
	}

	seen := make(map[string]bool)
	for _, raw := range components {
		var c AdminComponent
		if requiredObject(raw, map[string]any{"name": &c.Name, "state": &c.State}) != nil ||
			!componentName.MatchString(c.Name) || seen[c.Name] {
			return nil, errAdminDashboard
		}
		switch c.State {
		case "active", "stopped", "failed", "absent", "unknown", "installed":
		default:
			return nil, errAdminDashboard
		}
		seen[c.Name] = true
		d.Components = append(d.Components, c)
	}
	seenEntries := make(map[string]bool)
	for _, raw := range catalog {
		var c AdminCatalogEntry
		if requiredObject(raw, map[string]any{"name": &c.Name, "installation": &c.Installation,
			"ownership": &c.Ownership, "units": &c.Units}) != nil ||
			!identifier.MatchString(c.Name) || seenEntries[c.Name] ||
			(c.Installation != "installed" && c.Installation != "absent" && c.Installation != "unknown") ||
			(c.Ownership != "managed" && c.Ownership != "unmarked") {
			return nil, errAdminDashboard
		}
		for _, unit := range c.Units {
			if !seen[unit] {
				return nil, errAdminDashboard
			}
			delete(seen, unit)
		}
		seenEntries[c.Name] = true
		d.Catalog = append(d.Catalog, c)
	}
	if catalog != nil && (len(catalog) == 0 || len(seen) != 0) {
		return nil, errAdminDashboard
	}
	clear(seen)
	for _, raw := range accounts {
		var a AdminAccount
		if requiredObject(raw, map[string]any{"login": &a.Login, "state": &a.State}) != nil ||
			!loginName.MatchString(a.Login) || !ownershipState(a.State) || seen[a.Login] {
			return nil, errAdminDashboard
		}
		seen[a.Login] = true
		d.Accounts = append(d.Accounts, a)
	}
	clear(seen)
	for _, raw := range sites {
		var s AdminSite
		if requiredObject(raw, map[string]any{"domain": &s.Domain, "owner": &s.Owner, "state": &s.State}) != nil ||
			len(s.Domain) > 253 || !siteDomain.MatchString(s.Domain) || !ownershipState(s.State) ||
			(s.Owner != "" && !loginName.MatchString(s.Owner)) || (s.State == "verified" && s.Owner == "") ||
			(s.State == "unverified" && s.Owner != "") || seen[strings.ToLower(s.Domain)] {
			return nil, errAdminDashboard
		}
		seen[strings.ToLower(s.Domain)] = true
		d.Sites = append(d.Sites, s)
	}
	if security != nil {
		var observed AdminSecurity
		if observed.decode(security) != nil {
			return nil, errAdminDashboard
		}
		d.Security = &observed
	}
	return &d, nil
}

func (s *AdminSecurity) decode(data []byte) error {
	var listeners []json.RawMessage
	if requiredObject(data, map[string]any{
		"firewall_backend": &s.FirewallBackend, "firewall_managed": &s.FirewallManaged,
		"firewall_pending": &s.FirewallPending, "firewall_deadline": &s.FirewallDeadline,
		"listener_state": &s.ListenerState, "listeners": &listeners,
	}) != nil {
		return errAdminDashboard
	}
	switch s.FirewallBackend {
	case "nftables", "ufw", "csf", "apf", "none", "unknown":
	default:
		return errAdminDashboard
	}
	switch s.FirewallManaged {
	case "active", "inactive", "absent", "unmanaged", "not-managed", "unknown":
	default:
		return errAdminDashboard
	}
	switch s.FirewallPending {
	case "none", "armed", "unknown":
	default:
		return errAdminDashboard
	}
	if s.FirewallDeadline != "" {
		if s.FirewallPending != "armed" {
			return errAdminDashboard
		}
		t, err := time.Parse(time.RFC3339, s.FirewallDeadline)
		if err != nil || t.UTC().Format(time.RFC3339) != s.FirewallDeadline {
			return errAdminDashboard
		}
	}
	if (s.ListenerState != "complete" && s.ListenerState != "unavailable") ||
		(s.ListenerState == "unavailable" && len(listeners) != 0) || len(listeners) > 128 {
		return errAdminDashboard
	}
	seen := make(map[string]bool, len(listeners))
	for _, raw := range listeners {
		var listener AdminListener
		if requiredObject(raw, map[string]any{"protocol": &listener.Protocol,
			"address": &listener.Address, "port": &listener.Port}) != nil || listener.Port == 0 ||
			(listener.Protocol != "tcp" && listener.Protocol != "udp") ||
			(listener.Address != "*" && net.ParseIP(listener.Address) == nil) {
			return errAdminDashboard
		}
		key := listener.Protocol + "\x00" + listener.Address + "\x00" + strconv.Itoa(int(listener.Port))
		if seen[key] {
			return errAdminDashboard
		}
		seen[key] = true
		s.Listeners = append(s.Listeners, listener)
	}
	return nil
}
