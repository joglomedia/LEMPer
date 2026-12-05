package server

import (
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

type testHosting struct {
	sites    func(string) ([]Site, *Quota, error)
	files    func(string, string, int32, string) (Listing, error)
	download func(string, string, int32, string, bool) (io.ReadCloser, int64, error)
}

func (b *testHosting) Sites(subject string) ([]Site, *Quota, error) {
	return b.sites(subject)
}

func (b *testHosting) Files(_ context.Context, subject, site string, generation int32, path string) (Listing, error) {
	return b.files(subject, site, generation, path)
}

func (b *testHosting) Download(_ context.Context, subject, site string, generation int32, path string, head bool) (io.ReadCloser, int64, error) {
	return b.download(subject, site, generation, path, head)
}

func signedInHosting(t *testing.T, backend Hosting, enrolled func(string) bool) (http.Handler, *http.Cookie) {
	t.Helper()
	store := openStore(t, filepath.Join(t.TempDir(), "access.db"), Tenant)
	invite, _, err := store.Issue(customerID, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Redeem(customerID, invite, firstPassword, ""); err != nil {
		t.Fatal(err)
	}
	session, err := store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}
	handler, err := NewHostingHandler(store, enrolled, backend)
	if err != nil {
		t.Fatal(err)
	}
	return handler, &http.Cookie{Name: "__Host-lemper-tenant-session", Value: session}
}

func TestHostingSitesAndAccount(t *testing.T) {
	sites := []Site{
		{ID: "site-first", Name: "first.test", Runtime: "PHP 8.4", Generation: 3, List: true,
			ReadDatabase: true, Database: "app_first", ReadBackup: true, Backup: &inventory.SiteBackup{
				BackedUpAt: time.Unix(1704067200, 0).UTC(), VerifiedAt: time.Unix(1704067277, 0).UTC()}},
		{ID: "site-second", Name: "second.test", Generation: 2, ReadDatabase: true},
	}
	quota := &Quota{DiskUsedKiB: 1024, DiskLimitKiB: 4096, InodesUsed: 5, InodesLimit: 200}
	var sitesErr error
	backend := &testHosting{sites: func(subject string) ([]Site, *Quota, error) {
		if subject != customerID {
			t.Fatalf("Sites subject = %q", subject)
		}
		return sites, quota, sitesErr
	}}
	enrolled := true
	handler, session := signedInHosting(t, backend, func(subject string) bool { return enrolled && subject == customerID })
	requireRedirect(t, getAccess(handler, "/sites"), "/login")
	requireResponse(t, getAccess(handler, "/", session), http.StatusOK, `href="/sites">Open hosting dashboard`, `action="/password"`)
	page := getAccess(handler, "/sites", session)
	requireResponse(t, page, http.StatusOK, `href="/sites?site=site-first" aria-current="page"`,
		`href="/sites?site=site-second"`, `src="/assets/lemper-logo.svg"`, "PHP 8.4", "Account quota",
		"<dt>Assigned database</dt>", "<bdi>app_first</bdi>", "<dt>Last verified site backup</dt>",
		`<time datetime="2024-01-01T00:00:00Z">2024-01-01 00:00:00 UTC</time>`,
		`<time datetime="2024-01-01T00:01:17Z">2024-01-01 00:01:17 UTC</time>`,
		"1024 KiB / 4096 KiB", "5 / 200", `href="/files?generation=3&amp;path=&amp;site=site-first"`)
	requireMatchingHead(t, handler, "/sites", page, session)
	if csp := page.Header().Get("Content-Security-Policy"); !strings.Contains(csp, "default-src 'none'") || page.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("personal hosting page headers = %v", page.Header())
	}
	quota = nil
	page = getAccess(handler, "/sites?site=site-second", session)
	requireResponse(t, page, http.StatusOK, `href="/sites?site=site-second" aria-current="page"`,
		"<p>Unavailable</p>", "File browsing is unavailable")
	if !strings.Contains(strings.Join(strings.Fields(page.Body.String()), " "), "<dt>Assigned database</dt> <dd>Unavailable</dd>") {
		t.Fatal("missing unavailable database status")
	}
	for _, excluded := range []string{"PHP 8.4", "Browse files", "app_first", "Last verified site backup", "<time "} {
		if strings.Contains(page.Body.String(), excluded) {
			t.Errorf("selected site exposed %q", excluded)
		}
	}
	sites[1].ReadDatabase, sites[1].ReadBackup = false, true
	page = getAccess(handler, "/sites?site=site-second", session)
	requireResponse(t, page, http.StatusOK)
	if !strings.Contains(strings.Join(strings.Fields(page.Body.String()), " "), "<dt>Last verified site backup</dt> <dd>Unavailable</dd>") {
		t.Fatal("missing unavailable backup status")
	}
	if strings.Contains(page.Body.String(), "Assigned database") || strings.Contains(page.Body.String(), "<time ") {
		t.Fatal("backup-only site with unavailable evidence exposed a database or timestamp")
	}
	page = getAccess(handler, "/sites?site=other-site", session)
	requireResponse(t, page, http.StatusForbidden, "This site is unavailable")
	if strings.Contains(page.Body.String(), "Assigned database") || strings.Contains(page.Body.String(), "Last verified site backup") {
		t.Fatal("unavailable site exposed metadata")
	}
	sites = nil
	requireResponse(t, getAccess(handler, "/sites", session), http.StatusOK, "No sites are enrolled")
	sitesErr = fmt.Errorf("private loader diagnostic: %w", ErrHostingUnavailable)
	page = getAccess(handler, "/sites", session)
	requireResponse(t, page, http.StatusServiceUnavailable, "Site information is unavailable")
	if strings.Contains(page.Body.String(), "private loader diagnostic") {
		t.Fatal("dashboard disclosed backend details")
	}
	backend.sites = func(string) ([]Site, *Quota, error) {
		t.Fatal("unenrolled session reached backend")
		return nil, nil, nil
	}
	enrolled = false
	requireResponse(t, getAccess(handler, "/sites", session), http.StatusForbidden, "Account access is unavailable")
}

func TestHostingFileListing(t *testing.T) {
	site := Site{ID: "site-first", Name: "first.test", Generation: 8, List: true, Download: true}
	entries := []Entry{
		{Name: "images", Dir: true},
		{Name: `résumé <draft>&".html`, Size: 41},
		{Name: "../outside.html", Size: 18},
		{Name: ".", Dir: true},
	}
	for i := len(entries); i < maxListingEntries; i++ {
		entries = append(entries, Entry{Name: fmt.Sprintf("file-%d", i)})
	}
	entries = append(entries, Entry{Name: "beyond-limit.html"})
	backend := &testHosting{
		sites: func(string) ([]Site, *Quota, error) { return []Site{site}, nil, nil },
		files: func(subject, id string, generation int32, rel string) (Listing, error) {
			if subject != customerID || id != site.ID || generation != site.Generation {
				t.Fatalf("Files got %q %q %d", subject, id, generation)
			}
			switch rel {
			case "":
				return Listing{}, nil
			case "public/assets":
				return Listing{Entries: entries}, nil
			default:
				return Listing{}, errors.New("private absolute path /srv/private")
			}
		},
	}
	handler, session := signedInHosting(t, backend, func(string) bool { return true })
	root := "/files?generation=8&path=&site=site-first"
	nested := "/files?generation=8&path=public%2Fassets&site=site-first"
	requireResponse(t, getAccess(handler, root, session), http.StatusOK, `aria-current="page">Site root`, "This folder is empty")
	page := getAccess(handler, nested, session)
	requireResponse(t, page, http.StatusOK, "first.test", "public/assets", "Only part of this folder is shown", "41 B",
		`href="/files?generation=8&amp;path=public&amp;site=site-first">Parent folder`,
		`href="/files?generation=8&amp;path=public%2Fassets%2Fimages&amp;site=site-first"`,
		`href="/download?generation=8&amp;path=public%2Fassets%2Fr%C3%A9sum%C3%A9&#43;%3Cdraft%3E%26%22.html&amp;site=site-first"`,
		`<bdi>résumé &lt;draft&gt;&amp;&#34;.html</bdi>`)
	requireMatchingHead(t, handler, nested, page, session)
	for _, excluded := range []string{"beyond-limit.html", "outside.html", `<script`, `href="#ZgotmplZ"`} {
		if strings.Contains(page.Body.String(), excluded) {
			t.Fatalf("unexpected listing content %q", excluded)
		}
	}
	site.Download = false
	if page := getAccess(handler, nested, session); page.Code != http.StatusOK || strings.Contains(page.Body.String(), "href=\"/download?") {
		t.Fatal("listing exposed download actions without permission")
	}
	denied := getAccess(handler, "/files?generation=8&path=unavailable&site=site-first", session)
	requireResponse(t, denied, http.StatusForbidden, "This folder is unavailable")
	if strings.Contains(denied.Body.String(), "/srv/private") {
		t.Fatal("listing disclosed a private absolute path")
	}
	site.Generation++
	requireResponse(t, getAccess(handler, nested, session), http.StatusForbidden, "refresh its access")
}

type readTracker struct {
	*strings.Reader
	reads, closes int
}

func (r *readTracker) Read(data []byte) (int, error) {
	r.reads++
	return r.Reader.Read(data)
}

func (r *readTracker) Close() error {
	r.closes++
	return nil
}

func TestHostingDownloads(t *testing.T) {
	const filename = `résumé "draft".html`
	const rel = "public/" + filename
	var file *readTracker
	var sawHead bool
	var downloadErr error
	var calls int
	backend := &testHosting{download: func(subject, site string, generation int32, path string, head bool) (io.ReadCloser, int64, error) {
		calls++
		if subject != customerID || site != "site-first" || generation != 8 || path != rel {
			t.Fatalf("Download got (%q, %q, %d, %q)", subject, site, generation, path)
		}
		sawHead = head
		if downloadErr != nil {
			return nil, 0, downloadErr
		}
		file = &readTracker{Reader: strings.NewReader("helloextra")}
		return file, 5, nil
	}}
	enrolled := true
	handler, session := signedInHosting(t, backend, func(string) bool { return enrolled })
	location := "/download?site=site-first&generation=8&path=" + url.QueryEscape(rel)
	requireResponse(t, getAccess(handler, location), http.StatusForbidden)
	if calls != 0 {
		t.Fatal("an anonymous download reached the backend")
	}
	w := getAccess(handler, location, session)
	requireResponse(t, w, http.StatusOK)
	if sawHead || file.reads == 0 || file.closes != 1 || w.Body.String() != "hello" {
		t.Fatalf("GET download head=%t, reads=%d, closes=%d, body=%q", sawHead, file.reads, file.closes, w.Body.String())
	}
	disposition := w.Header().Get("Content-Disposition")
	kind, params, err := mime.ParseMediaType(disposition)
	if err != nil || kind != "attachment" || params["filename"] != filename ||
		w.Header().Get("Content-Type") != "application/octet-stream" || w.Header().Get("Content-Length") != "5" ||
		w.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("unsafe download response headers: %v", w.Header())
	}
	head := sendAccess(handler, httptest.NewRequest(http.MethodHead, panelOrigin+location, nil), session)
	requireResponse(t, head, http.StatusOK)
	if !sawHead || file.reads != 0 || file.closes != 1 || head.Body.Len() != 0 ||
		head.Header().Get("Content-Length") != "5" || head.Header().Get("Content-Disposition") != disposition {
		t.Fatalf("HEAD download head=%t, reads=%d, closes=%d, body=%q, headers=%v", sawHead, file.reads, file.closes, head.Body.String(), head.Header())
	}
	downloadErr = errors.New("stale or reassigned site")
	w = getAccess(handler, location, session)
	requireResponse(t, w, http.StatusForbidden)
	if w.Header().Get("Content-Disposition") != "" || strings.Contains(w.Body.String(), downloadErr.Error()) {
		t.Fatalf("denied download returned resource details: %v", w)
	}
	downloadErr = ErrHostingUnavailable
	requireResponse(t, getAccess(handler, location, session), http.StatusServiceUnavailable)
	enrolled = false
	requireResponse(t, getAccess(handler, location, session), http.StatusForbidden)
	if calls != 4 {
		t.Fatalf("download backend reached %d times, want 4", calls)
	}
}

func TestHostingRequestValidation(t *testing.T) {
	handler, session := signedInHosting(t, &testHosting{}, func(string) bool {
		t.Fatal("invalid request checked enrollment")
		return false
	})
	for _, target := range []string{
		"/sites?subject=customer-02", "/sites?site=", "/sites?site=site-first&site=site-second",
		"/files?generation=1&site=site-first", "/files?path&generation=1&site=site-first",
		"/files?site=site-first&generation=1&path=/absolute", "/files?site=site-first&generation=1&path=one//two",
		"/files?site=site-first&generation=1&path=one%2f..%2ftwo", "/files?site=site-first&generation=1&path=one%5Ctwo",
		"/files?site=site-first&generation=1&path=" + strings.Repeat("a/", maxFileDepth) + "file",
		"/download?site=site-first&generation=1&path=", "/download?site=site-first&generation=2147483648&path=file",
		"/download?site=site-first&generation=1&path=file%0d%0aInjected", "/download?site=site-first&generation=1&path=file%E2%80%AE",
	} {
		t.Run(target, func(t *testing.T) {
			requireResponse(t, getAccess(handler, target, session), http.StatusBadRequest)
		})
	}
	for _, route := range []string{"/sites", "/files", "/download"} {
		post := sendAccess(handler, httptest.NewRequest(http.MethodPost, panelOrigin+route, nil), session)
		requireResponse(t, post, http.StatusMethodNotAllowed)
		if post.Header().Get("Allow") != "GET, HEAD" {
			t.Errorf("Allow for %s = %q", route, post.Header().Get("Allow"))
		}
	}
}
