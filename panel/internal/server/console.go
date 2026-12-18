package server

import (
	"slices"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

type serviceConsole struct {
	Title, Parent, Installation, Ownership, Notice string
	Units                                          []consoleUnit
	Groups                                         []actionGroup
}

type consoleUnit struct {
	Name, Health, Boot string
	CanStop            bool
}
type actionGroup struct {
	Title string
	Links []panelLink
}

func consolePath(path string) bool {
	rest, ok := strings.CutPrefix(path, "/services/")
	if !ok || !strings.HasSuffix(rest, "/") {
		return false
	}
	name := strings.TrimSuffix(rest, "/")
	if branch, ok := strings.CutPrefix(name, "php-fpm/"); ok {
		name = branch
	}
	return name != "" && !strings.Contains(name, "/")
}

func phpConsole(s servicejobs.PHPService) string { return "/services/php-fpm/" + s.Branch() + "/" }

func (h *accessHandler) console(path string, d *inventory.AdminDashboard, rows []stackComponent, states map[string]servicejobs.UnitState) *serviceConsole {
	for _, row := range rows {
		if row.Name != "php" && path != row.Manage.URL {
			continue
		}
		c := &serviceConsole{Title: row.Name, Parent: "/stack", Installation: row.Installation, Ownership: row.Ownership}
		for _, u := range row.Instances {
			if u.State == "installed" {
				continue
			}
			s := states[u.Name]
			if s.Health == "" {
				s.Health = "unknown"
			}
			if s.Boot == "" {
				s.Boot = "unknown"
			}
			c.Units = append(c.Units, consoleUnit{u.Name, s.Health, s.Boot, s.CanStop})
		}
		var links []panelLink
		switch row.Name {
		case "php":
			var branches []panelLink
			var selected servicejobs.PHPService
			for _, s := range servicejobs.PHPServices() {
				unit := "php" + s.Branch() + "-fpm"
				if !slices.Contains(row.Units, unit) {
					continue
				}
				title := "PHP " + s.Branch() + " FPM"
				branches = append(branches, panelLink{string(s), title, phpConsole(s)})
				if path == phpConsole(s) {
					selected = s
					c.Title, c.Parent = title, "/services/php/"
					c.Units = slices.DeleteFunc(c.Units, func(u consoleUnit) bool { return u.Name != unit })
				}
			}
			if path == "/services/php/" {
				c.add("PHP-FPM branches", branches)
				if len(branches) == 0 {
					c.Notice = "No supported PHP-FPM branch was reported."
				}
				return c
			}
			if !selected.Valid() {
				continue
			}
			if _, ok := h.services.(servicejobs.PHPBackend); ok {
				links = phpServiceLinks(d, selected)
			}
		case "nginx":
			if h.services != nil && d.CanReloadNginx {
				links = []panelLink{{"reload", "Review reload", "/services/nginx"}}
			}
		default:
			if _, ok := h.services.(servicejobs.ComponentBackend); ok {
				links = componentServiceLinks(d, row.Name)
			}
		}
		_, site := h.services.(servicejobs.ComponentSiteBackend)
		_, packages := h.services.(servicejobs.PackageStatusBackend)
		c.actions(row.Name, links, site, packages)
		return c
	}
	return nil
}

func (c *serviceConsole) add(title string, links []panelLink) {
	if len(links) > 0 {
		c.Groups = append(c.Groups, actionGroup{title, links})
	}
}

// Keep keyboard and visual order independent of the registry and grant order.
func actionOrder(id string) int {
	return slices.Index([]string{
		"start", "reload", "restart", "stop",
		"enable", "disable",
		"install", "update", "update-crs", "remove",
		"detect", "enforce", "enrollment",
	}, id)
}

func (c *serviceConsole) actions(component string, links []panelLink, site, packages bool) {
	var lifecycle, boot, pkg, other []panelLink
	for _, link := range links {
		op := servicejobs.ComponentServiceOperation(link.URL)
		if op.IsPackage() && !packages {
			continue
		}
		if link.ID == "install" {
			if c.Installation == "absent" {
				pkg = append(pkg, link)
			}
			continue
		}
		if c.Installation != "installed" || c.Ownership != "managed" {
			continue
		}
		switch link.ID {
		case "update", "remove", "update-crs":
			if component == "crowdsec" {
				u := c.target(component, op)
				if link.ID == "update" && u.Health != "active" || link.ID == "remove" && (u.Health != "stopped" || u.Boot != "disabled") {
					continue
				}
			}
			pkg = append(pkg, link)
		case "detect", "enforce":
			other = append(other, link)
		case "enrollment":
			if site {
				other = append(other, link)
			}
		default:
			u := c.target(component, op)
			switch link.ID {
			case "start":
				if u.Health == "stopped" {
					lifecycle = append(lifecycle, link)
				}
			case "stop":
				if u.Health == "active" && u.CanStop {
					if component == "mailer" && op.Component != "postfix" && c.target("mailer", servicejobs.ComponentOperation{Component: "postfix"}).Health != "stopped" {
						continue
					}
					lifecycle = append(lifecycle, link)
				}
			case "restart", "reload":
				if u.Health == "active" {
					lifecycle = append(lifecycle, link)
				}
			case "enable", "disable":
				if (u.Health == "active" || u.Health == "stopped") && ((link.ID == "enable" && u.Boot == "disabled") || (link.ID == "disable" && u.Boot == "enabled")) {
					boot = append(boot, link)
				}
			}
		}
	}
	for _, group := range [][]panelLink{lifecycle, boot, pkg, other} {
		slices.SortStableFunc(group, func(a, b panelLink) int {
			return actionOrder(a.ID) - actionOrder(b.ID)
		})
	}
	c.add("Service", lifecycle)
	c.add("Startup", boot)
	c.add("Packages", pkg)
	c.add("Configuration", other)
	if len(c.Groups) == 0 {
		switch {
		case c.Installation == "absent":
			c.Notice = "Install is unavailable for this component or account. Use host tooling or lemperctl."
		case component == "crowdsec" && c.Installation == "unknown":
			c.Notice = "CrowdSec installation could not be verified. Check the package job and run dpkg --audit on the host."
		case c.Installation != "installed":
			c.Notice = "Installation could not be verified. Refresh the host inventory."
		case c.Ownership != "managed":
			c.Notice = "No LEMPer ownership marker was reported. Check ownership on the host."
		default:
			c.Notice = "No actions are available for the current service state and your permissions."
		}
	}
}

// Match multi-instance grants to their own live unit, never a sibling.
func (c *serviceConsole) target(component string, op servicejobs.ComponentOperation) consoleUnit {
	switch component {
	case "mailer", "memcached", "postgres":
		name := op.Component
		if instance := op.MemcachedInstance(); instance != "" {
			name = "memcached@" + instance
		}
		if cluster := op.PostgresCluster(); cluster != "" {
			name = "postgresql@" + strings.Replace(cluster, "/", "-", 1)
		}
		if name == "postgres" && len(c.Units) == 1 && strings.HasSuffix(c.Units[0].Name, "-main") {
			return c.Units[0]
		}
		for _, u := range c.Units {
			if u.Name == name {
				return u
			}
		}
	default:
		if len(c.Units) == 1 {
			return c.Units[0]
		}
	}
	return consoleUnit{}
}

func (v nginxPage) ConsoleURL() string {
	if v.PHP.Valid() {
		return phpConsole(v.PHP)
	}
	switch v.Component {
	case "":
		if v.Enrollment {
			return "/services/modsec/"
		}
		return "/services/nginx/"
	case "postfix", "dovecot", "opendkim", "lemper-mail-author":
		return "/services/mailer/"
	}
	component, _, _ := strings.Cut(v.Component, "-")
	return "/services/" + component + "/"
}
