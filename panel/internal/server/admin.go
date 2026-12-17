package server

import (
	"context"
	_ "embed"
	"errors"
	"net/http"
	"slices"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

//go:embed assets/stack.html
var stackHTML string

// ErrAdminUnavailable signals an infrastructure failure. Other overview errors
// deny access to the stack.
var ErrAdminUnavailable = errors.New("stack overview unavailable")

// NewAdminHandler serves the administrator account and its local stack overview.
// overview must check the current stack health grant for subject on each call.
func NewAdminHandler(store *auth.Store, enrolled func(string) bool, overview func(string) (*inventory.AdminDashboard, error)) (http.Handler, error) {
	return NewAdminTLSHandler(store, enrolled, overview, nil)
}

// NewAdminTLSHandler adds the TLS renewal routes when backend is configured.
func NewAdminTLSHandler(store *auth.Store, enrolled func(string) bool, overview func(string) (*inventory.AdminDashboard, error), backend tlsjobs.Backend) (http.Handler, error) {
	return NewAdminAccountsHandler(store, enrolled, overview, backend, nil)
}

// NewAdminAccountsHandler adds hosting account management to the admin panel.
func NewAdminAccountsHandler(store *auth.Store, enrolled func(string) bool, overview func(string) (*inventory.AdminDashboard, error), tls tlsjobs.Backend, accounts accountjobs.Backend) (http.Handler, error) {
	return NewAdminServicesHandler(store, enrolled, overview, tls, accounts, nil)
}

// NewAdminServicesHandler adds Nginx controls for operators with the local stack reload grant.
func NewAdminServicesHandler(store *auth.Store, enrolled func(string) bool, overview func(string) (*inventory.AdminDashboard, error), tls tlsjobs.Backend, accounts accountjobs.Backend, services servicejobs.Backend) (http.Handler, error) {
	if overview == nil {
		return nil, errors.New("stack overview requires a backend")
	}
	return newAccessHandler(Admin, store, enrolled, accessBackends{overview: overview, tls: tls, accounts: accounts, services: services})
}

type stackPage struct {
	Live      bool
	Checked   string
	Dashboard *inventory.AdminDashboard
	Observed  string
	Error     string
	ShowNginx bool
	Catalog   []stackComponent
	PHPLinks  []panelLink
}

type stackComponent struct {
	inventory.AdminCatalogEntry
	Instances []inventory.AdminComponent
	Actions   []panelLink
}

func stackComponents(d *inventory.AdminDashboard, nginx bool, phpLinks []panelLink, components bool) []stackComponent {
	observed := make(map[string]inventory.AdminComponent, len(d.Components))
	for _, unit := range d.Components {
		observed[unit.Name] = unit
	}
	rows := make([]stackComponent, 0, len(d.Catalog))
	for _, entry := range d.Catalog {
		row := stackComponent{AdminCatalogEntry: entry}
		for _, name := range entry.Units {
			row.Instances = append(row.Instances, observed[name])
		}
		switch entry.Name {
		case "nginx":
			if nginx {
				row.Actions = []panelLink{{"nginx", "Review reload", "/services/nginx"}}
			}
		case "php":
			row.Actions = phpLinks
		default:
			if components {
				row.Actions = componentServiceLinks(d, entry.Name)
			}
		}
		rows = append(rows, row)
	}
	return rows
}

func (h *accessHandler) serveStack(w http.ResponseWriter, r *http.Request) {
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
		h.stackError(w, http.StatusForbidden)
		return
	}

	dashboard, err := h.overview(subject)
	if err != nil && !errors.Is(err, ErrAdminUnavailable) {
		h.stackError(w, http.StatusForbidden)
		return
	}
	if err != nil || dashboard == nil {
		h.stackError(w, http.StatusServiceUnavailable)
		return
	}
	observed, err := time.Parse(time.RFC3339, dashboard.ObservedAt)
	if err != nil {
		h.stackError(w, http.StatusServiceUnavailable)
		return
	}
	var phpLinks []panelLink
	if _, php := h.services.(servicejobs.PHPBackend); php {
		for _, service := range servicejobs.PHPServices() {
			if links := phpServiceLinks(dashboard, service); len(links) > 0 {
				phpLinks = append(phpLinks, panelLink{string(service), "PHP " + service.Branch() + " FPM", links[0].URL})
			}
		}
	}
	_, components := h.services.(servicejobs.ComponentBackend)
	probe, live := h.services.(interface {
		UnitStates(context.Context, []string) map[string]string
	})
	checked := ""
	if live {
		copyDashboard := *dashboard
		copyDashboard.Components = slices.Clone(dashboard.Components)
		dashboard = &copyDashboard
		var names []string
		for _, unit := range dashboard.Components {
			if unit.State != "installed" {
				names = append(names, unit.Name)
			}
		}
		states := probe.UnitStates(r.Context(), names)
		for i, unit := range dashboard.Components {
			if unit.State == "installed" {
				continue
			}
			state := states[unit.Name]
			if state == "" {
				state = "unknown"
			}
			dashboard.Components[i].State = state
		}
		if len(states) > 0 {
			checked = time.Now().UTC().Format("15:04:05 UTC")
		}
		w.Header().Set("Content-Security-Policy", w.Header().Get("Content-Security-Policy")+"; script-src 'self'; connect-src 'self'")
	}
	showNginx := h.services != nil && dashboard.CanReloadNginx
	h.renderPage(w, http.StatusOK, "stack", stackPage{
		Live: live, Checked: checked,
		Dashboard: dashboard, Observed: observed.UTC().Format("2006-01-02 15:04:05 UTC"),
		ShowNginx: showNginx, PHPLinks: phpLinks, Catalog: stackComponents(dashboard, showNginx, phpLinks, components),
	})
}

func (h *accessHandler) stackError(w http.ResponseWriter, status int) {
	message := "Stack overview access is unavailable for this account."
	if status == http.StatusServiceUnavailable {
		message = "The published stack overview is unavailable."
	}
	h.renderPage(w, status, "stack", stackPage{Error: message})
}

func validAdminActionRequest(w http.ResponseWriter, r *http.Request, post bool) bool {
	setHeaders(w, "'self'")
	if post && r.Method != http.MethodPost {
		methodNotAllowed(w, "POST")
		return false
	}
	if !post && r.Method != http.MethodGet && r.Method != http.MethodHead {
		methodNotAllowed(w, "GET, HEAD")
		return false
	}
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		requestError(w, http.StatusBadRequest)
		return false
	}
	if post && !sameOrigin(r) {
		requestError(w, http.StatusForbidden)
		return false
	}
	return true
}

func adminActionSignIn(w http.ResponseWriter, r *http.Request, post bool) {
	if post {
		requestError(w, http.StatusUnauthorized)
		return
	}
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

func setAdminWriteDeadline(w http.ResponseWriter, timeout time.Duration) bool {
	deadline := time.Now().Add(timeout + 2*time.Second)
	if err := http.NewResponseController(w).SetWriteDeadline(deadline); err != nil && !errors.Is(err, http.ErrNotSupported) {
		requestError(w, http.StatusServiceUnavailable)
		return false
	}
	return true
}
