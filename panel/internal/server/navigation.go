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
	filesURL, showNginx, showPHP := "", false, false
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
		showPHP = view.ShowPHP
	case nginxPage:
		showNginx, showPHP = !view.PHP && !view.Denied, view.PHP && !view.Denied
		if showPHP {
			nav.Active = "php-fpm"
		}
	case accountSitePage:
		nav.Active = "accounts"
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
		add(h.accounts != nil, "accounts", "Hosting accounts", "/accounts")
		_, plans := h.accounts.(accountjobs.PlansBackend)
		add(plans, "plans", "Hosting plans", "/plans")
		add(showNginx, "nginx", "Nginx configuration", "/services/nginx")
		add(showPHP, "php-fpm", "PHP 8.3 FPM", "/services/php-fpm")
	} else {
		add(h.hosting != nil, "hosting", "Sites and directories", "/sites")
		add(showApps, "apps", "Web apps", "/apps")
		add(filesURL != "", "files", "File manager", filesURL)
		add(h.mail != nil, "mail", "Mailboxes", "/mail")
		add(h.dns != nil, "dns", "DNS zones", "/dns")
		add(h.cache != nil, "cache", "Site cache", "/cache")
	}
	add(h.tls != nil, "tls", "TLS certificates", "/tls")
	add(true, "index", "Account", "/")
	return nav
}
