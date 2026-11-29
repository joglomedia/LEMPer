// Package fileworker serves scoped file requests over the worker socket.
package fileworker

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/user"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"unicode"
	"unicode/utf8"

	"github.com/joglomedia/LEMPer/panel/internal/server"
	"golang.org/x/sys/unix"
)

type peerKey struct{}

// ConnContext records the UID supplied by the kernel for a Unix stream peer.
func ConnContext(ctx context.Context, conn net.Conn) context.Context {
	peer, ok := conn.(*net.UnixConn)
	if !ok {
		return ctx
	}
	raw, err := peer.SyscallConn()
	if err != nil {
		return ctx
	}
	var credentials *unix.Ucred
	err = raw.Control(func(fd uintptr) {
		credentials, _ = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	})
	if err != nil || credentials == nil {
		return ctx
	}
	return context.WithValue(ctx, peerKey{}, credentials.Uid)
}

// New serves health and accepts file operations from the dedicated tenant web service.
func New() (http.Handler, error) {
	health, err := server.NewHandler(server.Worker)
	if err != nil {
		return nil, err
	}
	return &worker{health: health, uid: uint32(os.Geteuid()), gid: uint32(os.Getegid())}, nil
}

type worker struct {
	health   http.Handler
	uid, gid uint32
	commit   sync.Mutex
	staging  atomic.Int32
}

type request struct {
	subject, site, path string
	generation          int32
}

var identifier = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)

func decimal(value string, bits int) (uint64, bool) {
	n, err := strconv.ParseUint(value, 10, bits)
	return n, err == nil && strconv.FormatUint(n, 10) == value
}

func safeName(name string) bool {
	return len(name) > 0 && len(name) <= 255 && name != "." && name != ".." &&
		utf8.ValidString(name) && !strings.ContainsAny(name, `/\`) &&
		strings.IndexFunc(name, func(r rune) bool { return unicode.IsControl(r) || unicode.Is(unicode.Bidi_Control, r) }) < 0
}

func validPath(path string) bool {
	if len(path) > 4095 || strings.Count(path, "/") >= 64 {
		return false
	}
	for name := range strings.SplitSeq(path, "/") {
		if !safeName(name) {
			return false
		}
	}
	return true
}

func parseRequest(raw string, list bool) (request, bool) {
	if len(raw) > 16<<10 || strings.Count(raw, "&") != 3 {
		return request{}, false
	}
	for field := range strings.SplitSeq(raw, "&") {
		if !strings.Contains(field, "=") {
			return request{}, false
		}
	}
	values, err := url.ParseQuery(raw)
	if err != nil || len(values) != 4 || len(values["subject"]) != 1 || len(values["site"]) != 1 ||
		len(values["generation"]) != 1 || len(values["path"]) != 1 {
		return request{}, false
	}
	query := request{subject: values.Get("subject"), site: values.Get("site"), path: values.Get("path")}
	generation, ok := decimal(values.Get("generation"), 31)
	if !ok || generation == 0 || !identifier.MatchString(query.subject) || !identifier.MatchString(query.site) {
		return request{}, false
	}
	query.generation = int32(generation)
	if query.path == "" {
		return query, list
	}
	return query, validPath(query.path)
}

func (h *worker) tenantPeer(ctx context.Context) bool {
	uid, ok := ctx.Value(peerKey{}).(uint32)
	if !ok || uid == 0 || h.uid == 0 || uid == h.uid {
		return false
	}
	account, err := user.Lookup("lemper-panel-tenant")
	return err == nil && account.Uid == strconv.FormatUint(uint64(uid), 10)
}

func (h *worker) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	endpoint := r.URL.EscapedPath()
	list := endpoint == "/list"
	readOnly := list || endpoint == "/download"
	writeMethod := mutationMethod(endpoint)
	if !readOnly && writeMethod == "" {
		h.health.ServeHTTP(w, r)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if !h.tenantPeer(r.Context()) {
		http.Error(w, http.StatusText(http.StatusForbidden), http.StatusForbidden)
		return
	}
	if !readOnly {
		h.serveWrite(w, r, endpoint, writeMethod)
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, http.StatusText(http.StatusMethodNotAllowed), http.StatusMethodNotAllowed)
		return
	}
	query, ok := parseRequest(r.URL.RawQuery, list)
	if !ok {
		http.Error(w, http.StatusText(http.StatusBadRequest), http.StatusBadRequest)
		return
	}
	if !h.serveFiles(w, r, query, list) {
		http.NotFound(w, r)
	}
}

func (h *worker) serveFiles(w http.ResponseWriter, r *http.Request, query request, list bool) bool {
	run, err := openRun()
	if err != nil {
		return false
	}
	defer unix.Close(run)
	manifest, err := openManifest(run, h.uid, h.gid)
	if err != nil {
		return false
	}
	defer manifest.file.Close()
	action := "files.download"
	if list {
		action = "files.list"
	}
	site, ok := manifest.resolve(query, h.uid, action)
	if !ok {
		return false
	}
	root, err := openSite(run, site, h.uid)
	if err != nil {
		return false
	}
	defer unix.Close(root)
	fd, stat, err := openPath(root, query.path, h.uid)
	if err != nil {
		return false
	}
	defer unix.Close(fd)
	if (stat.Mode&unix.S_IFMT == unix.S_IFDIR) != list {
		return false
	}
	file, err := reopen(fd, stat)
	if err != nil {
		return false
	}
	defer file.Close()

	size := stat.Size
	contentType := "application/octet-stream"
	var body []byte
	if list {
		page, err := readListing(r.Context(), int(file.Fd()), h.uid)
		if err != nil {
			return false
		}
		body, err = json.Marshal(page)
		if err != nil {
			return false
		}
		size, contentType = int64(len(body)), "application/json"
	}
	// Publication can revoke the grant while the site or file is being opened.
	currentRoot, err := openSite(run, site, h.uid)
	if err != nil {
		return false
	}
	defer unix.Close(currentRoot)
	current, currentStat, err := openPath(currentRoot, query.path, h.uid)
	if err != nil {
		return false
	}
	unix.Close(current)
	if !sameInode(stat, currentStat) || !manifest.current(run, h.uid, h.gid) {
		return false
	}

	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	if r.Method == http.MethodHead {
		return true
	}
	if list {
		w.Write(body)
	} else if _, err := io.CopyN(w, file, size); err != nil {
		panic(http.ErrAbortHandler)
	}
	return true
}
