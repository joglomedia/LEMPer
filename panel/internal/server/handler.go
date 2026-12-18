package server

import (
	"embed"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
)

type Role string

const (
	Tenant Role = "tenant"
	Admin  Role = "admin"
	Worker Role = "worker"
)

//go:embed assets/panel.css
var panelCSS string

//go:embed assets/lemper-logo.svg
var logoSVG string

//go:embed assets/lemper-icon.svg
var iconSVG string

//go:embed all:assets/web/assets/islands
var islands embed.FS

//go:embed assets/web/index.html
var islandHTML string

//go:embed assets/web/activity/index.html
var activityHTML string

func enableIslands(w http.ResponseWriter) {
	w.Header().Set("Content-Security-Policy", w.Header().Get("Content-Security-Policy")+"; script-src 'self'; connect-src 'self'")
}

//go:embed assets/upload-progress.js
var uploadProgressJS string

//go:embed assets/fonts/archivo.woff2
var archivoFont string

//go:embed assets/fonts/commissioner.woff2
var commissionerFont string

//go:embed assets/fonts/source-code-pro.woff2
var sourceCodeProFont string

type response struct {
	contentType string
	body        string
}

// NewHandler serves role-specific health and embedded assets.
func NewHandler(role Role) (http.Handler, error) {
	switch role {
	case Tenant, Admin, Worker:
	default:
		return nil, fmt.Errorf("invalid panel role %q", role)
	}

	routes := map[string]response{
		"/healthz": {"text/plain; charset=utf-8", string(role) + " ready\n"},
	}
	if role != Worker {
		routes["/assets/panel.css"] = response{"text/css; charset=utf-8", panelCSS}
		routes["/assets/lemper-logo.svg"] = response{"image/svg+xml", logoSVG}
		routes["/assets/lemper-icon.svg"] = response{"image/svg+xml", iconSVG}
		routes["/assets/fonts/archivo.woff2"] = response{"font/woff2", archivoFont}
		routes["/assets/fonts/commissioner.woff2"] = response{"font/woff2", commissionerFont}
		routes["/assets/fonts/source-code-pro.woff2"] = response{"font/woff2", sourceCodeProFont}
	}
	if role == Admin {
		const dir = "assets/web/assets/islands"
		files, err := islands.ReadDir(dir)
		if err != nil {
			return nil, err
		}
		for _, file := range files {
			name := file.Name()
			kind := "text/javascript; charset=utf-8"
			if strings.HasSuffix(name, ".css") {
				kind = "text/css; charset=utf-8"
			} else if !strings.HasSuffix(name, ".js") {
				continue
			}
			body, err := islands.ReadFile(dir + "/" + name)
			if err != nil {
				return nil, err
			}
			routes["/assets/islands/"+name] = response{kind, string(body)}
		}
	}
	if role == Tenant {
		routes["/assets/upload-progress.js"] = response{"text/javascript; charset=utf-8", uploadProgressJS}
	}

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		setHeaders(w, "'none'")

		page, ok := routes[r.URL.EscapedPath()]
		if !ok {
			http.NotFound(w, r)
			return
		}
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			methodNotAllowed(w, "GET, HEAD")
			return
		}
		w.Header().Set("Content-Type", page.contentType)
		w.Header().Set("Content-Length", strconv.Itoa(len(page.body)))
		if r.Method == http.MethodGet {
			io.WriteString(w, page.body)
		}
	}), nil
}

func setHeaders(w http.ResponseWriter, formAction string) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	// Browser form POSTs need their origin for sameOrigin. A no-referrer
	// document can send a null Origin even on a same-origin navigation.
	w.Header().Set("Referrer-Policy", "same-origin")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'self'; img-src 'self'; font-src 'self'; base-uri 'none'; form-action "+formAction+"; frame-ancestors 'none'")
}

func methodNotAllowed(w http.ResponseWriter, allow string) {
	w.Header().Set("Allow", allow)
	requestError(w, http.StatusMethodNotAllowed)
}

func requestError(w http.ResponseWriter, status int) {
	http.Error(w, http.StatusText(status), status)
}
