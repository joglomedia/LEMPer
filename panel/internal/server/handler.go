package server

import (
	"bytes"
	_ "embed"
	"fmt"
	"html/template"
	"io"
	"net/http"
	"strconv"
)

type Role string

const (
	Tenant Role = "tenant"
	Admin  Role = "admin"
	Worker Role = "worker"
)

//go:embed assets/index.html
var indexHTML string

//go:embed assets/panel.css
var panelCSS string

//go:embed assets/lemper-logo.svg
var logoSVG string

//go:embed assets/lemper-icon.svg
var iconSVG string

var index = template.Must(template.New("index").Parse(indexHTML))

type response struct {
	contentType string
	body        string
}

// NewHandler binds the service role at startup. Only web roles serve the public
// landing page and embedded brand assets.
func NewHandler(role Role) (http.Handler, error) {
	var title string
	switch role {
	case Tenant:
		title = "Hosting panel"
	case Admin:
		title = "Administration panel"
	case Worker:
	default:
		return nil, fmt.Errorf("invalid panel role %q", role)
	}

	routes := map[string]response{
		"/healthz": {"text/plain; charset=utf-8", string(role) + " ready\n"},
	}
	if title != "" {
		var page bytes.Buffer
		if err := index.Execute(&page, title); err != nil {
			return nil, fmt.Errorf("render panel landing page: %w", err)
		}
		routes["/"] = response{"text/html; charset=utf-8", page.String()}
		routes["/assets/panel.css"] = response{"text/css; charset=utf-8", panelCSS}
		routes["/assets/lemper-logo.svg"] = response{"image/svg+xml", logoSVG}
		routes["/assets/lemper-icon.svg"] = response{"image/svg+xml", iconSVG}
	}

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")

		page, ok := routes[r.URL.EscapedPath()]
		if !ok {
			http.NotFound(w, r)
			return
		}
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", "GET, HEAD")
			http.Error(w, http.StatusText(http.StatusMethodNotAllowed), http.StatusMethodNotAllowed)
			return
		}
		w.Header().Set("Content-Type", page.contentType)
		w.Header().Set("Content-Length", strconv.Itoa(len(page.body)))
		if r.Method == http.MethodGet {
			io.WriteString(w, page.body)
		}
	}), nil
}
