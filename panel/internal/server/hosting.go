package server

import (
	"context"
	_ "embed"
	"errors"
	"io"
	"io/fs"
	"mime"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"unicode"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

//go:embed assets/hosting.html
var hostingHTML string

// ErrHostingUnavailable signals an infrastructure failure. Other backend errors
// deny access to the requested resource.
var ErrHostingUnavailable = errors.New("hosting data unavailable")

// Hosting reads the current inventory and authorizes each operation for subject.
// Sites lists readable sites and independently granted file directories.
// A HEAD download returns the verified size without reading the file body.
type Hosting interface {
	Sites(subject string) ([]Site, *Quota, error)
	Files(ctx context.Context, subject, site string, generation int32, path string) (Listing, error)
	Download(ctx context.Context, subject, site string, generation int32, path string, head bool) (io.ReadCloser, int64, error)
}

type Site struct {
	ID, Name, Runtime string
	Directory         bool
	Generation        int32
	List, Download    bool
	Write             bool
	ReadDatabase      bool
	Database          string
	ReadBackup        bool
	RestoreBackup     bool
	Backup            *inventory.SiteBackup
}

type Quota struct {
	DiskUsedKiB, DiskLimitKiB, InodesUsed, InodesLimit uint64
}

type Listing struct {
	Entries   []Entry `json:"entries"`
	Truncated bool    `json:"truncated"`
}

type Entry struct {
	Name string `json:"name"`
	Dir  bool   `json:"dir"`
	Size int64  `json:"size"`
}

// NewHostingHandler serves the tenant account and its hosting dashboard.
func NewHostingHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting) (http.Handler, error) {
	return NewHostingAppsHandler(store, enrolled, hosting, nil)
}

// NewHostingAppsHandler adds the app catalog and runtime changes to hosting.
func NewHostingAppsHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend) (http.Handler, error) {
	return NewHostingTLSHandler(store, enrolled, hosting, apps, nil)
}

// NewHostingTLSHandler enables certificate renewal through the tenant-only socket.
func NewHostingTLSHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend, tls tlsjobs.Backend) (http.Handler, error) {
	return NewHostingMailHandler(store, enrolled, hosting, apps, tls, nil)
}

// NewHostingMailHandler adds the mailbox catalog and password rotation.
func NewHostingMailHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend, tls tlsjobs.Backend, mail mailjobs.Backend) (http.Handler, error) {
	return NewHostingDNSHandler(store, enrolled, hosting, apps, tls, mail, nil)
}

// NewHostingDNSHandler adds enrolled zones and read-only authoritative checks.
func NewHostingDNSHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend, tls tlsjobs.Backend, mail mailjobs.Backend, dns dnsjobs.Backend) (http.Handler, error) {
	return NewHostingDNSEditHandler(store, enrolled, hosting, apps, tls, mail, dns, nil)
}

// NewHostingDNSEditHandler admits reviewed edits through the dedicated tenant gateway.
func NewHostingDNSEditHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend, tls tlsjobs.Backend, mail mailjobs.Backend, dns dnsjobs.Backend, editor dnsjobs.EditBackend) (http.Handler, error) {
	return NewHostingCacheHandler(store, enrolled, hosting, apps, tls, mail, dns, editor, nil)
}

// NewHostingCacheHandler adds per-site cache controls through the tenant-only
// worker sockets. An unenrolled or stopped worker grants no browser control.
func NewHostingCacheHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend, tls tlsjobs.Backend, mail mailjobs.Backend, dns dnsjobs.Backend, editor dnsjobs.EditBackend, cache CacheBackend) (http.Handler, error) {
	if hosting == nil {
		return nil, errors.New("hosting dashboard requires a backend")
	}
	if editor != nil && dns == nil {
		return nil, errors.New("DNS editing requires a catalog")
	}
	return newAccessHandler(Tenant, store, enrolled, accessBackends{hosting: hosting, apps: apps, tls: tls, mail: mail, dns: dns, dnsEditor: editor, cache: cache})
}

// NewHostingDatabaseHandler adds plan-limited database creation through the
// tenant application gateway.
func NewHostingDatabaseHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend, tls tlsjobs.Backend, mail mailjobs.Backend, dns dnsjobs.Backend, editor dnsjobs.EditBackend, cache CacheBackend, db databasejobs.Backend) (http.Handler, error) {
	if hosting == nil {
		return nil, errors.New("hosting dashboard requires a backend")
	}
	if editor != nil && dns == nil {
		return nil, errors.New("DNS editing requires a catalog")
	}
	return newAccessHandler(Tenant, store, enrolled, accessBackends{hosting: hosting, apps: apps, tls: tls, mail: mail, dns: dns, dnsEditor: editor, cache: cache, db: db})
}

// NewHostingBackupHandler adds verified site-file restores into root-protected
// staging through the same tenant application gateway.
func NewHostingBackupHandler(store *auth.Store, enrolled func(string) bool, hosting Hosting, apps appjobs.Backend, tls tlsjobs.Backend, mail mailjobs.Backend, dns dnsjobs.Backend, editor dnsjobs.EditBackend, cache CacheBackend, db databasejobs.Backend, backup backupjobs.Backend) (http.Handler, error) {
	if hosting == nil {
		return nil, errors.New("hosting dashboard requires a backend")
	}
	if editor != nil && dns == nil {
		return nil, errors.New("DNS editing requires a catalog")
	}
	return newAccessHandler(Tenant, store, enrolled, accessBackends{hosting: hosting, apps: apps, tls: tls, mail: mail, dns: dns, dnsEditor: editor, cache: cache, db: db, backup: backup})
}

const (
	// Match the worker's path and listing bounds before rendering links.
	maxFilePath       = 4095
	maxFileName       = 255
	maxFileDepth      = 64
	maxListingEntries = 200
	maxHostingQuery   = 3*maxFilePath + 128
)

type fileRequest struct {
	site       string
	generation int32
	path       string
}

func parseHostingQuery(raw, route string) (fileRequest, bool) {
	if len(raw) > maxHostingQuery {
		return fileRequest{}, false
	}
	query, err := url.ParseQuery(raw)
	if err != nil {
		return fileRequest{}, false
	}
	if route == "/sites" && len(query) == 0 {
		return fileRequest{}, raw == ""
	}
	site := query.Get("site")
	if len(query["site"]) != 1 || !subjectID.MatchString(site) {
		return fileRequest{}, false
	}
	if route == "/sites" {
		return fileRequest{site: site}, len(query) == 1 && !strings.ContainsRune(raw, '&')
	}
	rel := query.Get("path")
	if strings.Count(raw, "&") != 2 || len(query) != 3 || len(query["generation"]) != 1 || len(query["path"]) != 1 ||
		(rel == "" && route == "/download") || (rel != "" && !validFilePath(rel)) {
		return fileRequest{}, false
	}
	for field := range strings.SplitSeq(raw, "&") {
		if !strings.ContainsRune(field, '=') {
			return fileRequest{}, false
		}
	}
	value := query.Get("generation")
	generation, err := strconv.ParseInt(value, 10, 32)
	if err != nil || generation < 1 || value != strconv.FormatInt(generation, 10) {
		return fileRequest{}, false
	}
	return fileRequest{site, int32(generation), rel}, true
}

func validFilePath(rel string) bool {
	if len(rel) > maxFilePath || rel == "." || !fs.ValidPath(rel) ||
		strings.Count(rel, "/") >= maxFileDepth || strings.ContainsRune(rel, '\\') ||
		strings.IndexFunc(rel, func(r rune) bool { return unicode.IsControl(r) || unicode.Is(unicode.Bidi_Control, r) }) >= 0 {
		return false
	}
	for part := range strings.SplitSeq(rel, "/") {
		if len(part) > maxFileName {
			return false
		}
	}
	return true
}

func (h *accessHandler) serveHosting(w http.ResponseWriter, r *http.Request, route string) {
	setHeaders(w, "'none'")
	read := r.Method == http.MethodGet || r.Method == http.MethodHead
	post := r.Method == http.MethodPost
	allow := "GET, HEAD"
	switch route {
	case "/trash":
		allow = "GET, HEAD, POST"
	case "/upload", "/mkdir", "/move", "/save", "/restore":
		allow = "POST"
	}
	if !(read && allow != "POST" || post && allow != "GET, HEAD") {
		methodNotAllowed(w, allow)
		return
	}
	target, ok := parseHostingQuery(r.URL.RawQuery, route)
	if !ok || !validActionPath(route, post, target.path) {
		requestError(w, http.StatusBadRequest)
		return
	}
	if post && !sameOrigin(r) {
		requestError(w, http.StatusForbidden)
		return
	}

	cookies := r.CookiesNamed(h.sessionName)
	if len(cookies) == 0 {
		hostingSignIn(w, r, route, post)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	subject, err := h.store.Session(cookieValue(cookies, 256))
	if err != nil {
		setCookie(w, h.sessionName, "", -1)
		hostingSignIn(w, r, route, post)
		return
	}
	attempt.succeeded()
	if !h.enrolled(subject) {
		if route == "/download" {
			requestError(w, http.StatusForbidden)
			return
		}
		h.hostingError(w, route, http.StatusForbidden, "Account access is unavailable.")
		return
	}
	if route == "/download" {
		h.serveDownload(w, r, subject, target)
		return
	}
	if fileActionRoute(route) {
		h.serveFileAction(w, r, route, subject, target)
		return
	}
	h.serveHostingPage(w, r, route, subject, target)
}

func hostingSignIn(w http.ResponseWriter, r *http.Request, route string, post bool) {
	if route == "/download" || post {
		requestError(w, http.StatusForbidden)
		return
	}
	http.Redirect(w, r, "/login", http.StatusSeeOther)
}

func hostingStatus(err error) int {
	if errors.Is(err, ErrHostingUnavailable) {
		return http.StatusServiceUnavailable
	}
	return http.StatusForbidden
}

func (h *accessHandler) serveDownload(w http.ResponseWriter, r *http.Request, subject string, target fileRequest) {
	head := r.Method == http.MethodHead
	file, size, err := h.hosting.Download(r.Context(), subject, target.site, target.generation, target.path, head)
	if file != nil {
		defer file.Close()
	}
	if err != nil {
		requestError(w, hostingStatus(err))
		return
	}
	if size < 0 || (file == nil && !head) {
		requestError(w, http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": path.Base(target.path)}))
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Accel-Buffering", "no")
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	w.WriteHeader(http.StatusOK)
	if !head && size > 0 {
		if _, err := io.CopyN(w, file, size); err != nil {
			panic(http.ErrAbortHandler)
		}
	}
}

type hostingPage struct {
	Title, Route, Error           string
	AppCatalog                    bool
	Sites                         []siteLink
	Site                          *Site
	Quota                         *Quota
	BrowseURL, SiteURL, ParentURL string
	Folder                        string
	Entries                       []fileEntry
	Truncated                     bool
	UploadURL, MkdirURL, TrashURL string
	CSRF                          string
	MaxUploadMiB                  int
	RestorePoints                 []backupRestoreForm
	Restored                      *backupRestoreView
	RestoreRetry                  *backupRestoreForm
}

type siteLink struct {
	Name, URL          string
	Current, Directory bool
}

type fileEntry struct {
	Entry
	URL, EditURL, MoveURL, TrashURL, Path string
}

func (h *accessHandler) hostingError(w http.ResponseWriter, route string, status int, message string) {
	title := "Sites"
	if route != "/sites" {
		title = "Files"
	}
	h.renderPage(w, status, "hosting", hostingPage{Title: title, Route: route, Error: message})
}

func (h *accessHandler) serveHostingPage(w http.ResponseWriter, r *http.Request, route, subject string, target fileRequest) {
	sites, quota, err := h.hosting.Sites(subject)
	if err != nil {
		h.hostingError(w, route, hostingStatus(err), "Site information is unavailable.")
		return
	}
	if route == "/sites" {
		h.serveSites(w, r, subject, sites, quota, target.site)
		return
	}
	for _, site := range sites {
		if site.ID == target.site && site.Generation == target.generation && site.List {
			h.serveFiles(w, r, subject, site, target.path)
			return
		}
	}
	h.hostingError(w, route, http.StatusForbidden, "File browsing is unavailable for this site. Select a site again to refresh its access.")
}

func siteURL(site string) string {
	return "/sites?" + (url.Values{"site": {site}}).Encode()
}

func fileURL(route string, site Site, rel string) string {
	return route + "?" + (url.Values{
		"site": {site.ID}, "generation": {strconv.FormatInt(int64(site.Generation), 10)}, "path": {rel},
	}).Encode()
}

func (h *accessHandler) serveSites(w http.ResponseWriter, r *http.Request, subject string, sites []Site, quota *Quota, selected string) {
	data := hostingPage{Title: "Sites and directories", Route: "/sites", Quota: quota, AppCatalog: h.apps != nil}
	if selected == "" && len(sites) > 0 {
		selected = sites[0].ID
	}
	for _, site := range sites {
		current := site.ID == selected
		data.Sites = append(data.Sites, siteLink{site.Name, siteURL(site.ID), current, site.Directory})
		if current {
			data.Site = &site
			if site.List {
				data.BrowseURL = fileURL("/files", site, "")
			}
			if site.RestoreBackup && site.Backup != nil && site.Backup.Restorable {
				if session := cookieValue(r.CookiesNamed(h.sessionName), 256); session != "" {
					nonce := h.actionCSRF(w, r)
					for _, point := range site.Backup.RecoveryPoints {
						input := backupjobs.RestoreRequest{Subject: subject, Site: site.ID, Generation: site.Generation,
							RequestID: appRequestID(), Snapshot: point.Snapshot}
						data.RestorePoints = append(data.RestorePoints, backupRestoreForm{
							CSRF: siteBackupRestoreToken(session, nonce, input.Subject, input.Site,
								input.Generation, input.RequestID, input.Snapshot),
							Site: input.Site, SiteName: site.Name, Generation: input.Generation,
							RequestID: input.RequestID, Snapshot: input.Snapshot,
							BackedUpAt: point.BackedUpAt, VerifiedAt: point.VerifiedAt})
					}
				}
			}
		}
	}
	status := http.StatusOK
	if selected != "" && data.Site == nil {
		status = http.StatusForbidden
		data.Error = "This site is unavailable. Select a site from the list."
	}
	h.renderPage(w, status, "hosting", data)
}

func (h *accessHandler) serveFiles(w http.ResponseWriter, r *http.Request, subject string, site Site, rel string) {
	data := hostingPage{
		Title: "Files", Route: "/files", Site: &site, SiteURL: siteURL(site.ID), Folder: rel,
		BrowseURL: fileURL("/files", site, ""), AppCatalog: h.apps != nil,
	}
	if parent := path.Dir(rel); parent != "." {
		data.ParentURL = fileURL("/files", site, parent)
	}
	listing, err := h.hosting.Files(r.Context(), subject, site.ID, site.Generation, rel)
	if err != nil {
		data.Error = "This folder is unavailable. Select another folder."
		h.renderPage(w, hostingStatus(err), "hosting", data)
		return
	}
	if _, ok := h.writableSite(site); ok {
		setHeaders(w, "'self'")
		csp := w.Header().Get("Content-Security-Policy")
		w.Header().Set("Content-Security-Policy", csp+"; script-src 'self'; connect-src 'self'")
		data.CSRF = h.actionCSRF(w, r)
		data.UploadURL = fileURL("/upload", site, rel)
		data.MkdirURL = fileURL("/mkdir", site, rel)
		data.TrashURL = fileURL("/trash", site, "")
		data.MaxUploadMiB = maxUploadMiB
	}
	limit := min(len(listing.Entries), maxListingEntries)
	data.Truncated = listing.Truncated || limit < len(listing.Entries)
	for _, entry := range listing.Entries[:limit] {
		// Validate names before joining them to the requested folder. Only a
		// single child component may become a link.
		if entry.Size < 0 || strings.ContainsRune(entry.Name, '/') || !validFilePath(entry.Name) {
			data.Truncated = true
			continue
		}
		child := path.Join(rel, entry.Name)
		if len(child) > maxFilePath || strings.Count(child, "/") >= maxFileDepth {
			data.Truncated = true
			continue
		}
		row := fileEntry{Entry: entry, Path: child}
		if entry.Dir {
			row.URL = fileURL("/files", site, child)
		} else if site.Download {
			row.URL = fileURL("/download", site, child)
		}
		if data.CSRF != "" {
			row.MoveURL = fileURL("/move", site, child)
			row.TrashURL = fileURL("/trash", site, child)
			if !entry.Dir && entry.Size <= maxEditorBytes {
				row.EditURL = fileURL("/edit", site, child)
			}
		}
		data.Entries = append(data.Entries, row)
	}
	h.renderPage(w, http.StatusOK, "hosting", data)
}
