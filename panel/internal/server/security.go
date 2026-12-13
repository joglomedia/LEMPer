package server

import (
	_ "embed"
	"errors"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

//go:embed assets/security.html
var securityHTML string

type securityPage struct {
	Dashboard      *inventory.AdminDashboard
	Security       *inventory.AdminSecurity
	Observed       string
	Deadline       string
	Error          string
	Protections    []securityProtection
	FirewallReview bool
	CSRF           string
	Ports          string
	Review         *servicejobs.FirewallReview
	ReviewError    string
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
	setHeaders(w, "'self'")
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
	dashboard, status := h.securityDashboard(subject)
	if status != 0 {
		h.securityError(w, status)
		return
	}
	token := h.csrfToken(r)
	if token == "" {
		token = h.newCSRF(w)
	}
	view, err := securityPageData(dashboard, token, "")
	if err != nil {
		h.securityError(w, http.StatusServiceUnavailable)
		return
	}
	h.renderPage(w, http.StatusOK, "security", view)
}

func (h *accessHandler) securityDashboard(subject string) (*inventory.AdminDashboard, int) {
	dashboard, err := h.overview(subject)
	if err != nil && !errors.Is(err, ErrAdminUnavailable) {
		return nil, http.StatusForbidden
	}
	if err != nil || dashboard == nil {
		return nil, http.StatusServiceUnavailable
	}
	if dashboard.Subject != subject || dashboard.Generation < 1 {
		return nil, http.StatusServiceUnavailable
	}
	if !dashboard.SecurityRead {
		return nil, http.StatusForbidden
	}
	if dashboard.Security == nil {
		return nil, http.StatusServiceUnavailable
	}
	return dashboard, 0
}

func securityPageData(dashboard *inventory.AdminDashboard, csrf, ports string) (securityPage, error) {
	observed, err := time.Parse(time.RFC3339, dashboard.ObservedAt)
	if err != nil {
		return securityPage{}, err
	}
	deadline := ""
	if dashboard.Security != nil && dashboard.Security.FirewallDeadline != "" {
		if observedDeadline, err := time.Parse(time.RFC3339, dashboard.Security.FirewallDeadline); err == nil {
			deadline = observedDeadline.UTC().Format("2006-01-02 15:04:05 UTC")
		}
	}
	return securityPage{
		Dashboard: dashboard, Security: dashboard.Security,
		Observed: observed.UTC().Format("2006-01-02 15:04:05 UTC"), Deadline: deadline,
		Protections: securityProtections(dashboard), FirewallReview: dashboard.FirewallReview,
		CSRF: csrf, Ports: ports,
	}, nil
}

func parseFirewallPorts(value string) ([]uint16, bool) {
	parts := strings.FieldsFunc(strings.TrimSpace(value), func(r rune) bool {
		return r == ',' || unicode.IsSpace(r)
	})
	if len(parts) < 1 || len(parts) > 20 {
		return nil, false
	}
	seen := make(map[uint16]bool, len(parts))
	ports := make([]uint16, 0, len(parts))
	for _, part := range parts {
		if len(part) == 0 || len(part) > 5 || (len(part) > 1 && part[0] == '0') {
			return nil, false
		}
		number, err := strconv.ParseUint(part, 10, 16)
		if err != nil || number == 0 || seen[uint16(number)] {
			return nil, false
		}
		seen[uint16(number)] = true
		ports = append(ports, uint16(number))
	}
	slices.Sort(ports)
	return ports, true
}

func (h *accessHandler) serveSecurityFirewall(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodGet || r.Method == http.MethodHead {
		h.serveSecurity(w, r)
		return
	}
	if r.Method != http.MethodPost {
		methodNotAllowed(w, "GET, HEAD, POST")
		return
	}
	if !validAdminActionRequest(w, r, true) {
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
	subject, _, err := h.store.AdminSession(cookieValue(cookies, 256))
	if err != nil {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	attempt.succeeded()
	if !h.enrolled(subject) {
		h.securityError(w, http.StatusForbidden)
		return
	}
	dashboard, status := h.securityDashboard(subject)
	if status != 0 || !dashboard.FirewallReview {
		h.securityError(w, http.StatusForbidden)
		return
	}
	backend, ok := h.services.(servicejobs.FirewallBackend)
	if !ok {
		h.securityReviewFailure(w, http.StatusServiceUnavailable, dashboard, h.csrfToken(r),
			"", securityReviewMessage(http.StatusServiceUnavailable))
		return
	}
	form, status := parseBoundedForm(w, r, []string{"csrf", "ports"}, false, true, servicejobs.MaxRequest)
	if status != 0 {
		requestError(w, status)
		return
	}
	if !h.validCSRF(r, form.Get("csrf")) {
		requestError(w, http.StatusForbidden)
		return
	}
	ports, ok := parseFirewallPorts(form.Get("ports"))
	if !ok {
		requestError(w, http.StatusBadRequest)
		return
	}
	token := h.csrfToken(r)
	if !setAdminWriteDeadline(w, servicejobs.ReviewTimeout) {
		return
	}
	result, err := backend.FirewallReview(r.Context(), servicejobs.FirewallReviewRequest{Subject: subject, Ports: ports})
	if err != nil {
		status = http.StatusServiceUnavailable
		if errors.Is(err, servicejobs.ErrDenied) {
			status = http.StatusForbidden
		} else if errors.Is(err, servicejobs.ErrConflict) {
			status = http.StatusConflict
		} else if errors.Is(err, servicejobs.ErrBusy) {
			status = http.StatusTooManyRequests
		}
		h.securityReviewFailure(w, status, dashboard, token, form.Get("ports"), securityReviewMessage(status))
		return
	}
	if !result.ValidFor(servicejobs.FirewallReviewRequest{Subject: subject, Ports: ports}) {
		h.securityReviewFailure(w, http.StatusServiceUnavailable, dashboard, token, form.Get("ports"), securityReviewMessage(http.StatusServiceUnavailable))
		return
	}
	current, _, err := h.store.AdminSession(cookieValue(r.CookiesNamed(h.sessionName), 256))
	if err != nil || current != subject {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	refreshed, status := h.securityDashboard(subject)
	if status != 0 || !refreshed.FirewallReview || refreshed.Generation != dashboard.Generation || result.Generation != dashboard.Generation {
		h.securityReviewFailure(w, http.StatusConflict, dashboard, token, form.Get("ports"), securityReviewMessage(http.StatusConflict))
		return
	}
	view, err := securityPageData(refreshed, token, form.Get("ports"))
	if err != nil {
		h.securityError(w, http.StatusServiceUnavailable)
		return
	}
	view.Review = &result
	h.renderPage(w, http.StatusOK, "security", view)
}

func securityReviewMessage(status int) string {
	switch status {
	case http.StatusForbidden:
		return "Firewall review access is unavailable for this account."
	case http.StatusConflict:
		return "The published stack inventory changed during the review. Reload and try again."
	case http.StatusTooManyRequests:
		return "Another host operation is running. Try the review again shortly."
	default:
		return "The firewall review is unavailable."
	}
}

func (h *accessHandler) securityReviewFailure(w http.ResponseWriter, status int, dashboard *inventory.AdminDashboard, csrf, ports, message string) {
	view, err := securityPageData(dashboard, csrf, ports)
	if err != nil {
		h.securityError(w, http.StatusServiceUnavailable)
		return
	}
	view.ReviewError = message
	h.renderPage(w, status, "security", view)
}

func (h *accessHandler) securityError(w http.ResponseWriter, status int) {
	message := "Security access is unavailable for this account."
	if status == http.StatusServiceUnavailable {
		message = "The published security inventory is unavailable."
	}
	h.renderPage(w, status, "security", securityPage{Error: message})
}
