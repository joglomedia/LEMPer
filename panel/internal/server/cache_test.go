package server

import (
	"context"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/cacheworker"
)

type cacheControlsFixture struct {
	apply func(cacheworker.ControlRequest)
}

func (f cacheControlsFixture) Cache(context.Context, cacheworker.PanelRequest) (cacheworker.PanelResult, error) {
	return cacheworker.PanelResult{}, cacheworker.ErrCacheUnavailable
}

func (f cacheControlsFixture) Control(_ context.Context, input cacheworker.ControlRequest) (cacheworker.ControlStatus, error) {
	if input.Operation != "read" {
		f.apply(input)
	}
	return cacheworker.ControlStatus{State: "off", Revision: strings.Repeat("a", 64)}, nil
}

func TestCacheEnableBindsTheSiteAndForm(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	calls := 0
	backend := cacheControlsFixture{apply: func(input cacheworker.ControlRequest) {
		calls++
		if input.Site != "customer-site" || input.Generation != 3 || input.Subject != customerID ||
			input.Operation != "enable" || input.Path != "/" {
			t.Fatalf("unexpected cache change: %+v", input)
		}
	}}
	hosting := &testHosting{sites: func(string) ([]Site, *Quota, error) {
		return []Site{{ID: "customer-site", Name: "shop.example", Generation: 3}}, nil, nil
	}}
	h, err := NewHostingCacheHandler(store, func(string) bool { return true }, hosting, nil, nil, nil, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	const pagePath = "/cache/customer-site"
	page := getAccess(h, pagePath, session)
	requireResponse(t, page, 200, "Cache is off.", "Enable cache", "Public verification path")
	if got := page.Header().Get("Referrer-Policy"); got != "same-origin" {
		t.Fatalf("cache form referrer policy = %q, want same-origin to preserve the browser's Origin", got)
	}
	form := url.Values{"path": {"/"}}
	for _, name := range []string{"csrf", "operation", "revision", "request_id"} {
		pattern := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`)
		value := pattern.FindStringSubmatch(page.Body.String())
		if len(value) != 2 {
			t.Fatalf("missing %s in enable form", name)
		}
		form.Set(name, value[1])
	}
	nonce := responseCookie(t, page, Tenant, "csrf")
	for _, origin := range []string{"null", "https://other.example", ""} {
		r := formRequest(pagePath+"/change", form.Encode())
		if origin == "" {
			r.Header.Del("Origin")
		} else {
			r.Header.Set("Origin", origin)
		}
		requireResponse(t, sendAccess(h, r, session, nonce), 403)
	}
	requireResponse(t, sendAccess(h, formRequest("/cache/another-site/change", form.Encode()), session, nonce), 403)
	form.Set("path", "https://shop.example/article/")
	requireResponse(t, sendAccess(h, formRequest(pagePath+"/change", form.Encode()), session, nonce), 400)
	form.Set("path", "/")
	requireRedirect(t, sendAccess(h, formRequest(pagePath+"/change", form.Encode()), session, nonce),
		pagePath+"/changes/"+form.Get("request_id"))
	if calls != 1 {
		t.Fatalf("gateway received %d calls", calls)
	}
}
