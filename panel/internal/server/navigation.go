package server

import "github.com/joglomedia/LEMPer/panel/internal/accountjobs"

type panelNavigation struct {
	Visible bool
	Role    string
	Active  string
	Links   []panelLink
}

type panelLink struct {
	ID, Label, URL string
}

func (h *accessHandler) navigation(name string, data any) panelNavigation {
	nav := panelNavigation{Visible: true, Role: "Hosting", Active: name}
	filesURL, showNginx := "", false
	showSecurity := false
	showApps := h.apps != nil
	switch view := data.(type) {
	case page:
		nav.Visible = view.View == "/account"
	case hostingPage:
		filesURL = view.BrowseURL
		showApps = showApps && (view.Site == nil || !view.Site.Directory)
		if view.Route != "/sites" {
			nav.Active = "files"
		}
	case fileActionPage:
		filesURL, nav.Active = view.FilesURL, "files"
	case stackPage:
		showNginx = view.ShowNginx
		showSecurity = view.Dashboard != nil && view.Dashboard.SecurityRead
	case securityPage:
		nav.Active = "security"
		showSecurity = view.Dashboard != nil && view.Dashboard.SecurityRead
	case nginxPage:
		showNginx = !view.PHP.Valid() && view.Component == "" && !view.Denied
		if view.PHP.Valid() || view.Component != "" {
			nav.Active = "stack"
		}
	case accountSitePage:
		nav.Active = "accounts"
	case databasePage:
		nav.Active = "database"
	case tlsPage:
		nav.Visible = !view.SignIn
	}

	add := func(enabled bool, id, label, url string) {
		if enabled {
			nav.Links = append(nav.Links, panelLink{id, label, url})
		}
	}
	if h.role == Admin {
		nav.Role = "Admin"
		add(h.overview != nil, "stack", "Stack overview", "/stack")
		add(h.overview != nil && showSecurity, "security", "Security", "/security")
		add(h.accounts != nil, "accounts", "Hosting accounts", "/accounts")
		_, plans := h.accounts.(accountjobs.PlansBackend)
		add(plans, "plans", "Hosting plans", "/plans")
		add(showNginx, "nginx", "Nginx configuration", "/services/nginx/")
	} else {
		add(h.hosting != nil, "hosting", "Sites and directories", "/sites")
		add(showApps, "apps", "Web apps", "/apps")
		add(h.db != nil, "database", "Databases", "/database")
		add(filesURL != "", "files", "File manager", filesURL)
		add(h.mail != nil, "mail", "Mailboxes", "/mail")
		add(h.dns != nil, "dns", "DNS zones", "/dns")
		add(h.cache != nil, "cache", "Site cache", "/cache")
	}
	add(h.tls != nil, "tls", "TLS certificates", "/tls")
	add(true, "index", "Account", "/")
	return nav
}
