package server

import (
	"context"
	_ "embed"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"path"
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
)

//go:embed assets/file-actions.html
var fileActionsHTML string

// FileWriter extends Hosting for a site that explicitly grants file writes.
// Mutate must consume a supplied body through EOF before committing a change.
type FileWriter interface {
	Edit(ctx context.Context, subject, site string, generation int32, path string) (fileops.Editor, error)
	Trash(ctx context.Context, subject, site string, generation int32) ([]fileops.TrashEntry, error)
	Mutate(ctx context.Context, subject, site string, generation int32, change fileops.Change, body io.Reader) error
}

const (
	maxUploadMiB   = fileops.MaxUploadBytes >> 20
	maxEditorBytes = fileops.MaxEditBytes
	maxEditorForm  = 6*maxEditorBytes + maxFormBytes // A textarea newline may be sent as %0D%0A.
)

var (
	editorRevision = regexp.MustCompile(`^[0-9a-f]{64}$`)
	trashItemID    = regexp.MustCompile(`^[0-9a-f]{32}$`)
)

func fileActionRoute(route string) bool {
	switch route {
	case "/edit", "/trash", "/upload", "/mkdir", "/move", "/save", "/restore":
		return true
	}
	return false
}

func validActionPath(route string, post bool, rel string) bool {
	switch route {
	case "/edit", "/move", "/save":
		return rel != ""
	case "/restore":
		return rel == ""
	case "/trash":
		return (rel != "") == post
	}
	return true
}

func (h *accessHandler) writableSite(site Site) (FileWriter, bool) {
	writer, ok := h.hosting.(FileWriter)
	return writer, ok && !site.Directory && site.List && site.Download && site.Write
}

func (h *accessHandler) actionCSRF(w http.ResponseWriter, r *http.Request) string {
	if token := h.csrfToken(r); token != "" {
		return token
	}
	return h.newCSRF(w)
}

func parentFolder(rel string) string {
	if parent := path.Dir(rel); parent != "." {
		return parent
	}
	return ""
}

func childPath(folder, name string) (string, bool) {
	if strings.ContainsRune(name, '/') || !validFilePath(name) {
		return "", false
	}
	rel := path.Join(folder, name)
	return rel, validFilePath(rel)
}

type fileActionPage struct {
	Title, Mode, Error                     string
	Site                                   Site
	SiteURL, FilesURL, TrashURL, ActionURL string
	CSRF, Path, Text, Revision, RefreshURL string
	Draft, Conflict                        bool
	Items                                  []fileops.TrashEntry
}

func (h *accessHandler) serveFileAction(w http.ResponseWriter, r *http.Request, route, subject string, target fileRequest) {
	site, writer, err := h.currentWriteGrant(subject, target.site, target.generation)
	if err != nil {
		message := "File changes are unavailable for this site. Select a site again to refresh its access."
		if errors.Is(err, ErrHostingUnavailable) {
			message = "Site information is unavailable."
		}
		h.hostingError(w, route, hostingStatus(err), message)
		return
	}
	setHeaders(w, "'self'")
	if r.Method == http.MethodPost {
		h.mutateFile(w, r, writer, route, subject, site, target.path)
	} else {
		h.viewFileAction(w, r, writer, route, subject, site, target.path)
	}
}

func (h *accessHandler) currentWriteGrant(subject, id string, generation int32) (Site, FileWriter, error) {
	sites, _, err := h.hosting.Sites(subject)
	if err != nil {
		return Site{}, nil, err
	}
	for _, site := range sites {
		if site.ID != id || site.Generation != generation {
			continue
		}
		if writer, ok := h.writableSite(site); ok {
			return site, writer, nil
		}
		break
	}
	return Site{}, nil, fs.ErrPermission
}

func actionPage(site Site, folder string) fileActionPage {
	return fileActionPage{
		Site: site, SiteURL: siteURL(site.ID), FilesURL: fileURL("/files", site, folder),
		TrashURL: fileURL("/trash", site, ""),
	}
}

func editorPage(site Site, rel string, editor fileops.Editor, csrf string) fileActionPage {
	data := actionPage(site, parentFolder(rel))
	data.Title, data.Mode = "Edit file", "edit"
	data.ActionURL = fileURL("/save", site, rel)
	data.CSRF, data.Path, data.Text, data.Revision = csrf, rel, editor.Text, editor.Revision
	return data
}

func validEditorText(text string) bool {
	return utf8.ValidString(text) && !strings.ContainsRune(text, 0)
}

func (h *accessHandler) viewFileAction(w http.ResponseWriter, r *http.Request, writer FileWriter, route, subject string, site Site, rel string) {
	if route == "/edit" {
		editor, err := writer.Edit(r.Context(), subject, site.ID, site.Generation, rel)
		if err == nil && (len(editor.Text) > maxEditorBytes || !validEditorText(editor.Text) || !editorRevision.MatchString(editor.Revision)) {
			err = ErrHostingUnavailable
		}
		if err != nil {
			h.fileActionError(w, site, parentFolder(rel), fileActionStatus(err))
			return
		}
		h.renderPage(w, http.StatusOK, "file-actions", editorPage(site, rel, editor, h.actionCSRF(w, r)))
		return
	}
	items, err := writer.Trash(r.Context(), subject, site.ID, site.Generation)
	if err == nil && !validTrash(items) {
		err = ErrHostingUnavailable
	}
	if err != nil {
		h.fileActionError(w, site, "", fileActionStatus(err))
		return
	}
	data := actionPage(site, "")
	data.Title, data.Mode = "Trash", "trash"
	data.CSRF, data.Items = h.actionCSRF(w, r), items
	data.ActionURL = fileURL("/restore", site, "")
	h.renderPage(w, http.StatusOK, "file-actions", data)
}

func validTrash(items []fileops.TrashEntry) bool {
	if len(items) > fileops.MaxTrashItems {
		return false
	}
	ids := make(map[string]bool, len(items))
	for _, item := range items {
		if ids[item.ID] || !trashItemID.MatchString(item.ID) || !validFilePath(item.Path) {
			return false
		}
		ids[item.ID] = true
	}
	return true
}

func (h *accessHandler) mutateFile(w http.ResponseWriter, r *http.Request, writer FileWriter, route, subject string, site Site, rel string) {
	if route == "/upload" {
		h.uploadFile(w, r, writer, subject, site, rel)
		return
	}
	operation := strings.TrimPrefix(route, "/")
	change := fileops.Change{Operation: operation, Path: rel}
	folder := parentFolder(rel)
	fields := []string{"csrf"}
	maxBytes := int64(maxFormBytes)
	switch route {
	case "/mkdir":
		fields = append(fields, "name")
		folder = rel
	case "/move":
		fields = append(fields, "destination")
		maxBytes += 3 * maxFilePath
	case "/save":
		fields = append(fields, "revision", "text")
		maxBytes = maxEditorForm
	case "/restore":
		fields = append(fields, "item")
	}
	form, status := parseBoundedForm(w, r, fields, false, true, maxBytes)
	if status != 0 {
		h.fileActionError(w, site, folder, status)
		return
	}
	if !h.validCSRF(r, form.Get("csrf")) {
		h.fileActionError(w, site, folder, http.StatusForbidden)
		return
	}
	var body io.Reader
	var text string
	valid := true
	switch route {
	case "/mkdir":
		change.Path, valid = childPath(folder, form.Get("name"))
	case "/move":
		change.Destination = form.Get("destination")
		valid = validFilePath(change.Destination) && change.Destination != rel
	case "/save":
		change.Revision = form.Get("revision")
		// HTML forms submit textarea newlines as CRLF. Keep Unix line endings
		// in files saved through the browser editor.
		text = strings.ReplaceAll(form.Get("text"), "\r\n", "\n")
		if len(text) > maxEditorBytes {
			h.fileActionError(w, site, folder, http.StatusRequestEntityTooLarge)
			return
		}
		valid = validEditorText(text) && editorRevision.MatchString(change.Revision)
		body = strings.NewReader(text)
	case "/restore":
		change.Item = form.Get("item")
		valid = trashItemID.MatchString(change.Item)
	}
	if !valid {
		h.fileActionError(w, site, folder, http.StatusBadRequest)
		return
	}
	if err := writer.Mutate(r.Context(), subject, site.ID, site.Generation, change, body); err != nil {
		status := fileActionStatus(err)
		if route == "/save" {
			data := editorPage(site, rel, fileops.Editor{Text: text, Revision: change.Revision}, form.Get("csrf"))
			data.Draft, data.Error = true, fileActionMessage(status)
			if status == http.StatusConflict {
				data.Conflict = true
				data.Error = "The file changed since you opened it. Your draft is below."
			}
			data.RefreshURL = fileURL("/edit", site, rel)
			h.renderPage(w, status, "file-actions", data)
		} else {
			h.fileActionError(w, site, folder, status)
		}
		return
	}
	if route == "/restore" {
		http.Redirect(w, r, fileURL("/trash", site, "")+"#restore-complete", http.StatusSeeOther)
		return
	}
	if route == "/move" {
		folder = parentFolder(change.Destination)
	}
	http.Redirect(w, r, fileURL("/files", site, folder)+"#"+operation+"-complete", http.StatusSeeOther)
}

func fileActionStatus(err error) int {
	switch {
	case errors.Is(err, fileops.ErrInvalid):
		return http.StatusBadRequest
	case errors.Is(err, fileops.ErrConflict):
		return http.StatusConflict
	case errors.Is(err, fileops.ErrTooLarge):
		return http.StatusRequestEntityTooLarge
	case errors.Is(err, fileops.ErrBusy):
		return http.StatusTooManyRequests
	case errors.Is(err, fileops.ErrQuota):
		return http.StatusInsufficientStorage
	case errors.Is(err, fs.ErrNotExist):
		return http.StatusNotFound
	default:
		return hostingStatus(err)
	}
}

func fileActionMessage(status int) string {
	switch status {
	case http.StatusBadRequest:
		return "Check the file name, path, or form values and try again. The editor accepts UTF-8 text."
	case http.StatusForbidden:
		return "This action is unavailable. Return to your files and try again if you still have access."
	case http.StatusNotFound:
		return "The file or folder could not be found."
	case http.StatusConflict:
		return "A file has changed, the destination already exists, or the original folder is unavailable. No change was made."
	case http.StatusRequestEntityTooLarge:
		return "This file exceeds the size limit for this action."
	case http.StatusUnsupportedMediaType:
		return "This form’s encoding is unsupported. Return to your files and submit the form again."
	case http.StatusTooManyRequests:
		return "File changes are busy. Try again in a moment."
	case http.StatusInsufficientStorage:
		return "The change exceeds the available disk space, file count, or trash capacity."
	default:
		return "File changes are temporarily unavailable. Try again later."
	}
}

func (h *accessHandler) fileActionError(w http.ResponseWriter, site Site, folder string, status int) {
	data := actionPage(site, folder)
	data.Title, data.Error = "File action unavailable", fileActionMessage(status)
	h.renderPage(w, status, "file-actions", data)
}
