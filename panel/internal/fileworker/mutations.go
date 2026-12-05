package fileworker

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"regexp"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
	"golang.org/x/sys/unix"
)

const maxConcurrentUploads = 4

var (
	revisionPattern        = regexp.MustCompile(`^[0-9a-f]{64}$`)
	itemPattern            = regexp.MustCompile(`^[0-9a-f]{32}$`)
	errWriteInfrastructure = errors.New("worker write infrastructure unavailable")
)

func mutationMethod(endpoint string) string {
	switch endpoint {
	case "/edit", "/trash-list":
		return http.MethodGet
	case "/upload", "/save", "/mkdir", "/move", "/trash", "/restore":
		return http.MethodPost
	default:
		return ""
	}
}

func changeFromRequest(r *http.Request, endpoint string) (request, fileops.Change, error) {
	change := fileops.Change{Operation: strings.TrimPrefix(endpoint, "/")}
	empty := endpoint == "/trash-list" || endpoint == "/restore"
	query, ok := parseRequest(r.URL.RawQuery, empty)
	if !ok || (query.path == "") != empty {
		return request{}, change, fileops.ErrInvalid
	}
	change.Path = query.path
	dest := r.Header.Values("X-Lemper-Destination")
	rev := r.Header.Values("X-Lemper-Revision")
	item := r.Header.Values("X-Lemper-Item")
	if len(dest) > 1 || len(rev) > 1 || len(item) > 1 ||
		(len(dest) != 0) != (endpoint == "/move") || (len(item) != 0) != (endpoint == "/restore") ||
		(len(rev) != 0 && endpoint != "/save" && endpoint != "/upload") {
		return request{}, change, fileops.ErrInvalid
	}
	if len(dest) == 1 {
		var err error
		change.Destination, err = url.QueryUnescape(dest[0])
		if err != nil || !validPath(change.Destination) || change.Destination == query.path || strings.HasPrefix(change.Destination, query.path+"/") {
			return request{}, change, fileops.ErrInvalid
		}
	}
	if len(rev) == 1 {
		change.Revision = rev[0]
	}
	if (change.Revision != "" || endpoint == "/save") && !revisionPattern.MatchString(change.Revision) {
		return request{}, change, fileops.ErrInvalid
	}
	if len(item) == 1 {
		change.Item = item[0]
		if !itemPattern.MatchString(change.Item) {
			return request{}, change, fileops.ErrInvalid
		}
	}
	switch endpoint {
	case "/upload":
		if r.ContentLength > fileops.MaxUploadBytes {
			return request{}, change, fileops.ErrTooLarge
		}
	case "/save":
		if r.ContentLength > fileops.MaxEditBytes {
			return request{}, change, fileops.ErrTooLarge
		}
	default:
		if r.ContentLength != 0 {
			return request{}, change, fileops.ErrInvalid
		}
	}
	return query, change, nil
}

func respondFileError(w http.ResponseWriter, err error) {
	status := http.StatusServiceUnavailable
	switch {
	case errors.Is(err, fileops.ErrInvalid):
		status = http.StatusBadRequest
	case errors.Is(err, unix.EACCES), errors.Is(err, unix.EPERM), errors.Is(err, unix.EXDEV):
		status = http.StatusForbidden
	case errors.Is(err, errUnavailable), errors.Is(err, unix.ENOENT), errors.Is(err, unix.ENOTDIR), errors.Is(err, unix.ELOOP):
		status = http.StatusNotFound
	case errors.Is(err, fileops.ErrConflict), errors.Is(err, unix.EEXIST), errors.Is(err, unix.ENOTEMPTY):
		status = http.StatusConflict
	case errors.Is(err, fileops.ErrTooLarge):
		status = http.StatusRequestEntityTooLarge
	case errors.Is(err, fileops.ErrBusy):
		status = http.StatusTooManyRequests
	case errors.Is(err, fileops.ErrQuota), errors.Is(err, unix.EDQUOT), errors.Is(err, unix.ENOSPC), errors.Is(err, unix.EFBIG):
		status = http.StatusInsufficientStorage
	}
	http.Error(w, http.StatusText(status), status)
}

func (h *worker) serveWrite(w http.ResponseWriter, r *http.Request, endpoint, method string) {
	if r.Method != method {
		w.Header().Set("Allow", method)
		http.Error(w, http.StatusText(http.StatusMethodNotAllowed), http.StatusMethodNotAllowed)
		return
	}
	query, change, err := changeFromRequest(r, endpoint)
	if err != nil {
		respondFileError(w, err)
		return
	}
	run, err := openRun()
	if err != nil {
		respondFileError(w, err)
		return
	}
	defer unix.Close(run)
	manifest, err := openManifest(run, h.uid, h.gid)
	if err != nil {
		respondFileError(w, err)
		return
	}
	defer manifest.file.Close()
	site, ok := manifest.resolve(query, h.uid, "files.write")
	if !ok {
		respondFileError(w, errUnavailable)
		return
	}
	ws, err := openWorkspace(run, site, h.uid)
	if err != nil {
		respondFileError(w, err)
		return
	}
	defer ws.close()
	session := writeSession{workspace: ws, request: query, grant: site, uid: h.uid, current: func(ctx context.Context) error {
		return currentWriteSession(ctx, run, ws, manifest, site, h.uid, h.gid)
	}}
	ctx := r.Context()
	var response any
	switch endpoint {
	case "/edit":
		response, err = session.edit(ctx)
	case "/trash-list":
		h.commit.Lock()
		response, err = session.trashList(ctx)
		h.commit.Unlock()
	case "/upload", "/save":
		err = h.writeContent(ctx, session, change, r.Body)
	default:
		err = h.applyChange(ctx, session, change)
	}
	if err != nil {
		respondFileError(w, err)
		return
	}
	if method == http.MethodGet {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(response)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (h *worker) applyChange(ctx context.Context, s writeSession, change fileops.Change) error {
	h.commit.Lock()
	defer h.commit.Unlock()
	if err := s.current(ctx); err != nil {
		return err
	}
	return withWriteScope(s.workspace, func() error {
		if change.Operation == "restore" {
			return s.restore(ctx, change.Item)
		}
		l, err := openLocation(s.public, s.path, s.uid)
		if err != nil {
			return err
		}
		defer l.close()
		if change.Operation == "mkdir" {
			return s.mkdir(ctx, l)
		}
		fd, stat, err := l.entry(s.uid)
		if err != nil {
			return err
		}
		defer unix.Close(fd)
		destination := s.path
		if change.Operation == "move" {
			destination = change.Destination
		}
		if err := validateSubtree(ctx, l.dir, l.name, destination, s.uid); err != nil {
			return err
		}
		if change.Operation == "trash" {
			return s.trash(ctx, l, stat)
		}
		return s.move(ctx, l, stat, destination)
	})
}

const stageDirectoryName = ".lemper-panel-stage-directory"

// The per-worker commit lock covers both slots. Reclaim a staging inode left
// by a previous process only at its reserved name and without recursion.
func (s writeSession) recoverStage(name string, kind uint32) error {
	fd, stat, err := openDescriptor(s.private, name, 0, true)
	if errors.Is(err, unix.ENOENT) {
		return nil
	}
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	if !ownedEntry(stat, s.uid) || stat.Mode&unix.S_IFMT != kind || !pathMatches(s.private, fd, name) {
		return errUnavailable
	}
	flags := 0
	if kind == unix.S_IFDIR {
		flags = unix.AT_REMOVEDIR
	}
	return unix.Unlinkat(s.private, name, flags)
}

func (s writeSession) mkdir(ctx context.Context, destination location) error {
	if err := destination.available(); err != nil {
		return err
	}
	name := stageDirectoryName
	if err := s.recoverStage(name, unix.S_IFDIR); err != nil {
		return err
	}
	if err := unix.Mkdirat(s.private, name, 0o700); err != nil {
		return err
	}
	fd, stat, err := privateDir(s.private, name, s.uid)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	defer func() {
		if pathMatches(s.private, fd, name) {
			_ = unix.Unlinkat(s.private, name, unix.AT_REMOVEDIR)
		}
	}()
	file, err := reopen(fd, stat)
	if err != nil {
		return err
	}
	defer file.Close()
	if err := file.Chmod(0o755); err != nil {
		return err
	}
	if err := s.current(ctx); err != nil {
		return err
	}
	if !destination.current() || !pathMatches(s.private, fd, name) {
		return fileops.ErrConflict
	}
	return unix.Renameat2(s.private, name, destination.dir, destination.name, unix.RENAME_NOREPLACE)
}

func (s writeSession) move(ctx context.Context, source location, stat unix.Stat_t, path string) error {
	destination, err := openLocation(s.public, path, s.uid)
	if err != nil {
		return err
	}
	defer destination.close()
	if err := s.current(ctx); err != nil {
		return err
	}
	if !source.entryCurrent(s.uid, stat) || !destination.current() {
		return fileops.ErrConflict
	}
	return unix.Renameat2(source.dir, source.name, destination.dir, destination.name, unix.RENAME_NOREPLACE)
}
