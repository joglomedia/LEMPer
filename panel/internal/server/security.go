package server

import (
	_ "embed"
	"errors"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

//go:embed assets/security.html
var securityHTML string

type securityPage struct {
	Dashboard   *inventory.AdminDashboard
	Security    *inventory.AdminSecurity
	Observed    string
	Deadline    string
	Error       string
	Protections []securityProtection
}

type securityProtection struct {
	Name, Installation, Ownership string
	Instances                     []inventory.AdminComponent
}

func securityProtections(d *inventory.AdminDashboard) []securityProtection {
	interesting := map[string]bool{"nftables": true, "fail2ban": true, "crowdsec": true, "modsec": true}
	var protections []securityProtection
	for _, row := range stackComponents(d, false, nil, false) {
		if interesting[row.Name] {
			protections = append(protections, securityProtection{
				Name: row.Name, Installation: row.Installation, Ownership: row.Ownership, Instances: row.Instances,
			})
		}
	}
	if len(d.Catalog) != 0 {
		return protections
	}
	for _, component := range d.Components {
		if interesting[component.Name] {
			protections = append(protections, securityProtection{
				Name: component.Name, Installation: component.State, Ownership: "unknown",
				Instances: []inventory.AdminComponent{component},
			})
		}
	}
	return protections
}

func (h *accessHandler) serveSecurity(w http.ResponseWriter, r *http.Request) {
	setHeaders(w, "'none'")
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		methodNotAllowed(w, "GET, HEAD")
		return
	}
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		requestError(w, http.StatusBadRequest)
		return
	}
	cookies := r.CookiesNamed(h.sessionName)
	if len(cookies) == 0 {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	subject, err := h.store.Session(cookieValue(cookies, 256))
	if err != nil {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	attempt.succeeded()
	if !h.enrolled(subject) {
		h.securityError(w, http.StatusForbidden)
		return
	}
	dashboard, err := h.overview(subject)
	if err != nil && !errors.Is(err, ErrAdminUnavailable) {
		h.securityError(w, http.StatusForbidden)
		return
	}
	if err != nil || dashboard == nil {
		h.securityError(w, http.StatusServiceUnavailable)
		return
	}
	if !dashboard.SecurityRead {
		h.securityError(w, http.StatusForbidden)
		return
	}
	if dashboard.Security == nil {
		h.securityError(w, http.StatusServiceUnavailable)
		return
	}
	observed, err := time.Parse(time.RFC3339, dashboard.ObservedAt)
	if err != nil {
		h.securityError(w, http.StatusServiceUnavailable)
		return
	}
	deadline := ""
	if dashboard.Security.FirewallDeadline != "" {
		if observedDeadline, err := time.Parse(time.RFC3339, dashboard.Security.FirewallDeadline); err == nil {
			deadline = observedDeadline.UTC().Format("2006-01-02 15:04:05 UTC")
		}
	}
	h.renderPage(w, http.StatusOK, "security", securityPage{
		Dashboard: dashboard, Security: dashboard.Security,
		Observed: observed.UTC().Format("2006-01-02 15:04:05 UTC"), Deadline: deadline,
		Protections: securityProtections(dashboard),
	})
}

func (h *accessHandler) securityError(w http.ResponseWriter, status int) {
	message := "Security access is unavailable for this account."
	if status == http.StatusServiceUnavailable {
		message = "The published security inventory is unavailable."
	}
	h.renderPage(w, status, "security", securityPage{Error: message})
}
