package server

import (
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
)

func TestWebAssets(t *testing.T) {
	for _, role := range []Role{Tenant, Admin} {
		t.Run(string(role), func(t *testing.T) {
			handler, err := NewHandler(role)
			if err != nil {
				t.Fatal(err)
			}
			for _, route := range []struct {
				path        string
				contentType string
				contents    []string
			}{
				{"/assets/panel.css", "text/css; charset=utf-8", []string{"#f7faf3", "#166534", ":focus-visible"}},
				{"/assets/fonts/archivo.woff2", "font/woff2", []string{"wOF2"}},
				{"/assets/fonts/commissioner.woff2", "font/woff2", []string{"wOF2"}},
				{"/assets/fonts/source-code-pro.woff2", "font/woff2", []string{"wOF2"}},
				{"/assets/lemper-logo.svg", "image/svg+xml", []string{"<svg", "<title id=\"lemper-logo-title\">LEMPer</title>"}},
				{"/assets/lemper-icon.svg", "image/svg+xml", []string{"<svg", "LEMPer icon</title>"}},
			} {
				request := httptest.NewRequest(http.MethodGet, route.path, nil)
				response := httptest.NewRecorder()
				handler.ServeHTTP(response, request)
				if response.Code != http.StatusOK || response.Header().Get("Content-Type") != route.contentType {
					t.Errorf("GET %s = %d %q, want 200 %q", route.path, response.Code, response.Header().Get("Content-Type"), route.contentType)
				}
				for _, expected := range route.contents {
					if !strings.Contains(response.Body.String(), expected) {
						t.Errorf("GET %s missing %q", route.path, expected)
					}
				}
				if response.Header().Get("Content-Security-Policy") == "" || response.Header().Get("Set-Cookie") != "" {
					t.Errorf("GET %s unexpected headers %v", route.path, response.Header())
				}
				head := httptest.NewRecorder()
				handler.ServeHTTP(head, httptest.NewRequest(http.MethodHead, route.path, nil))
				if head.Code != http.StatusOK || head.Body.Len() != 0 ||
					head.Header().Get("Content-Type") != route.contentType ||
					head.Header().Get("Content-Length") != strconv.Itoa(response.Body.Len()) {
					t.Errorf("HEAD %s = %d %v %d bytes", route.path, head.Code, head.Header(), head.Body.Len())
				}
			}
		})
	}
}

func TestRequestLimits(t *testing.T) {
	for _, role := range []Role{Tenant, Admin, Worker} {
		t.Run(string(role), func(t *testing.T) {
			handler, err := NewHandler(role)
			if err != nil {
				t.Fatal(err)
			}
			for _, tt := range []struct {
				method string
				target string
				status int
				body   string
			}{
				{http.MethodGet, "/healthz?role=admin", http.StatusOK, string(role) + " ready\n"},
				{http.MethodHead, "/healthz", http.StatusOK, ""},
				{http.MethodPost, "/healthz", http.StatusMethodNotAllowed, "Method Not Allowed\n"},
				{http.MethodGet, "/login", http.StatusNotFound, "404 page not found\n"},
				{http.MethodGet, "/files", http.StatusNotFound, "404 page not found\n"},
				{http.MethodPost, "/jobs", http.StatusNotFound, "404 page not found\n"},
				{http.MethodGet, "/assets/", http.StatusNotFound, "404 page not found\n"},
				{http.MethodGet, "/assets/index.html", http.StatusNotFound, "404 page not found\n"},
			} {
				request := httptest.NewRequest(tt.method, tt.target, nil)
				request.Header.Set("X-Panel-Role", "admin")
				response := httptest.NewRecorder()
				handler.ServeHTTP(response, request)
				if response.Code != tt.status || response.Body.String() != tt.body || response.Header().Get("Content-Type") != "text/plain; charset=utf-8" {
					t.Errorf("%s %s = %d %q (%s), want %d %q (text/plain)", tt.method, tt.target, response.Code, response.Body.String(), response.Header().Get("Content-Type"), tt.status, tt.body)
				}
			}
			if role == Worker {
				for _, path := range []string{"/", "/assets/panel.css", "/assets/lemper-logo.svg", "/assets/lemper-icon.svg", "/assets/fonts/archivo.woff2"} {
					response := httptest.NewRecorder()
					handler.ServeHTTP(response, httptest.NewRequest(http.MethodGet, path, nil))
					if response.Code != http.StatusNotFound {
						t.Errorf("worker GET %s = %d, want 404", path, response.Code)
					}
				}
			}
		})
	}
}

func TestAdminIslandAssets(t *testing.T) {
	for _, fragment := range []string{islandHTML, activityHTML} {
		if strings.Contains(fragment, "<script>") || strings.Contains(fragment, "<style") ||
			!strings.Contains(fragment, `src="/assets/islands/runtime.js"`) {
			t.Fatal("island requires an external bootstrap under the panel CSP")
		}
	}
	for _, role := range []Role{Tenant, Admin, Worker} {
		handler, err := NewHandler(role)
		if err != nil {
			t.Fatal(err)
		}
		for _, name := range []string{"runtime.js", "stack.css", "activity.css"} {
			asset := sendAccess(handler, httptest.NewRequest(http.MethodGet, "/assets/islands/"+name, nil))
			if role == Admin {
				requireResponse(t, asset, http.StatusOK, "astro-island")
			} else {
				requireResponse(t, asset, http.StatusNotFound)
			}
		}
	}
}

func TestUploadProgressAsset(t *testing.T) {
	const path = "/assets/upload-progress.js"
	for _, role := range []Role{Tenant, Admin, Worker} {
		handler, err := NewHandler(role)
		if err != nil {
			t.Fatal(err)
		}
		asset := sendAccess(handler, httptest.NewRequest(http.MethodGet, path, nil))
		if role != Tenant {
			requireResponse(t, asset, http.StatusNotFound)
			continue
		}
		requireResponse(t, asset, http.StatusOK, "XMLHttpRequest")
		if asset.Header().Get("Content-Type") != "text/javascript; charset=utf-8" ||
			asset.Header().Get("X-Content-Type-Options") != "nosniff" {
			t.Errorf("progress asset headers = %v", asset.Header())
		}
		head := sendAccess(handler, httptest.NewRequest(http.MethodHead, path, nil))
		requireResponse(t, head, http.StatusOK)
		if head.Body.Len() != 0 || head.Header().Get("Content-Length") != strconv.Itoa(asset.Body.Len()) {
			t.Errorf("HEAD progress asset = %v, %d bytes", head.Header(), head.Body.Len())
		}
	}
}
