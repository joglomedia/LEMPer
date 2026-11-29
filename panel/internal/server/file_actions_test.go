package server

import (
	"context"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
)

const testRevision = "955c2d69b4e14a73e09dbf446ca7546cf99461c857a6c879e04fa3e80f062113"
const testTrashID = "afe673f237ac02ff9d767379cf55d9db"

type testFileWriter struct {
	*testHosting
	editor  fileops.Editor
	items   []fileops.TrashEntry
	mutate  func(context.Context, fileops.Change, io.Reader) error
	readErr error
}

func (b *testFileWriter) Edit(_ context.Context, _, _ string, _ int32, _ string) (fileops.Editor, error) {
	return b.editor, b.readErr
}

func (b *testFileWriter) Trash(_ context.Context, _, _ string, _ int32) ([]fileops.TrashEntry, error) {
	return b.items, b.readErr
}

func (b *testFileWriter) Mutate(ctx context.Context, subject, site string, generation int32, change fileops.Change, body io.Reader) error {
	if subject != customerID || site != "pilot-site" || generation != 8 {
		return fmt.Errorf("unexpected write grant %s %s %d", subject, site, generation)
	}
	return b.mutate(ctx, change, body)
}

func writableBackend() (*testFileWriter, *Site) {
	site := &Site{ID: "pilot-site", Name: "pilot.test", Generation: 8, List: true, Download: true, Write: true}
	return &testFileWriter{
		testHosting: &testHosting{
			sites: func(string) ([]Site, *Quota, error) { return []Site{*site}, nil, nil },
			files: func(string, string, int32, string) (Listing, error) {
				return Listing{Entries: []Entry{{Name: "file.txt", Size: 42}, {Name: "folder", Dir: true}}}, nil
			},
		},
		editor: fileops.Editor{Text: "\n<p>Hello & welcome</p>\n", Revision: testRevision},
		items:  []fileops.TrashEntry{{ID: testTrashID, Path: "archived/<a>.txt"}},
	}, site
}

func pilotURL(route, rel string) string {
	return "/" + route + "?generation=8&path=" + url.QueryEscape(rel) + "&site=pilot-site"
}

func TestWritableFileViewsAndGrant(t *testing.T) {
	backend, site := writableBackend()
	enrolled := true
	h, session := signedInHosting(t, backend, func(string) bool { return enrolled })
	listing := getAccess(h, pilotURL("files", "docs"), session)
	csrf := responseCookie(t, listing, Tenant, "csrf")
	requireResponse(t, listing, http.StatusOK, `enctype="multipart/form-data"`, `action="/mkdir?`,
		`href="/edit?generation=8&amp;path=docs%2Ffile.txt`, `action="/move?`, `action="/trash?`, `href="/trash?`,
		`name="csrf" value="`+csrf.Value+`"`, `value="docs/folder"`, "Upload a new file",
		`<script src="/assets/upload-progress.js" defer></script>`, `aria-label="Upload progress" hidden`,
		`class="upload-status" role="status"`)
	csp := listing.Header().Get("Content-Security-Policy")
	for _, directive := range []string{"form-action 'self'", "script-src 'self'", "connect-src 'self'"} {
		if !strings.Contains(csp, directive) {
			t.Errorf("writable listing CSP lacks %s", directive)
		}
	}
	editURL := pilotURL("edit", "docs/file.txt")
	edit := getAccess(h, editURL, session, csrf)
	requireResponse(t, edit, http.StatusOK, `src="/assets/lemper-logo.svg"`, `action="/save?`,
		`name="revision" value="`+testRevision+`"`, "\n\n&lt;p&gt;Hello &amp; welcome&lt;/p&gt;\n", `name="text"`)
	requireMatchingHead(t, h, editURL, edit, session, csrf)
	trashURL := pilotURL("trash", "")
	trash := getAccess(h, trashURL, session, csrf)
	requireResponse(t, trash, http.StatusOK, `action="/restore?`,
		`name="item" value="`+testTrashID+`"`, "archived/&lt;a&gt;.txt")
	for _, page := range []*httptest.ResponseRecorder{edit, trash, getAccess(h, "/sites", session, csrf)} {
		requireNoUploadScript(t, page)
	}
	backend.items = nil
	requireResponse(t, getAccess(h, trashURL, session, csrf), http.StatusOK, "Trash is empty.")
	for _, flag := range []*bool{&site.Write, &site.Download, &site.List} {
		*flag = false
		requireResponse(t, getAccess(h, editURL, session, csrf), http.StatusForbidden)
		requireResponse(t, getAccess(h, trashURL, session, csrf), http.StatusForbidden)
		requireResponse(t, postAccess(h, pilotURL("mkdir", ""), url.Values{"name": {"never"}}, csrf, session), http.StatusForbidden)
		readOnly := getAccess(h, pilotURL("files", ""), session, csrf)
		requireNoUploadScript(t, readOnly)
		body := readOnly.Body.String()
		if strings.Contains(body, `action="/upload?`) || strings.Contains(body, `href="/edit?`) {
			t.Fatal("partial grant exposed write controls")
		}
		*flag = true
	}
	site.Generation++
	requireResponse(t, getAccess(h, editURL, session, csrf), http.StatusForbidden)
	site.Generation--
	enrolled = false
	requireResponse(t, getAccess(h, editURL, session, csrf), http.StatusForbidden)
	readOnly, readOnlySession := signedInHosting(t, backend.testHosting, func(string) bool { return true })
	requireResponse(t, getAccess(readOnly, trashURL, readOnlySession), http.StatusForbidden)
	if body := getAccess(readOnly, pilotURL("files", ""), readOnlySession).Body.String(); strings.Contains(body, `action="/upload?`) {
		t.Fatal("read-only backend exposed an upload form")
	}
}

func requireNoUploadScript(t *testing.T, page *httptest.ResponseRecorder) {
	t.Helper()
	csp := page.Header().Get("Content-Security-Policy")
	if strings.Contains(csp, "script-src") || strings.Contains(csp, "connect-src") ||
		strings.Contains(page.Body.String(), "/assets/upload-progress.js") {
		t.Fatal("page without a writable upload form enabled upload scripts or connections")
	}
}

func TestWritableFileMutations(t *testing.T) {
	backend, _ := writableBackend()
	h, session := signedInHosting(t, backend, func(string) bool { return true })
	csrf := responseCookie(t, getAccess(h, pilotURL("files", ""), session), Tenant, "csrf")
	tests := []struct {
		route, rel string
		form       url.Values
		change     fileops.Change
		text       string
		redirect   string
	}{
		{"mkdir", "docs", url.Values{"name": {"new dir"}}, fileops.Change{Operation: "mkdir", Path: "docs/new dir"}, "", pilotURL("files", "docs") + "#mkdir-complete"},
		{"move", "docs/one", url.Values{"destination": {"latest/two"}}, fileops.Change{Operation: "move", Path: "docs/one", Destination: "latest/two"}, "", pilotURL("files", "latest") + "#move-complete"},
		{"save", "docs/file.txt", url.Values{"revision": {testRevision}, "text": {"new contents\r\n"}}, fileops.Change{Operation: "save", Path: "docs/file.txt", Revision: testRevision}, "new contents\n", pilotURL("files", "docs") + "#save-complete"},
		{"trash", "docs/file.txt", url.Values{}, fileops.Change{Operation: "trash", Path: "docs/file.txt"}, "", pilotURL("files", "docs") + "#trash-complete"},
		{"restore", "", url.Values{"item": {testTrashID}}, fileops.Change{Operation: "restore", Item: testTrashID}, "", pilotURL("trash", "") + "#restore-complete"},
	}
	for _, test := range tests {
		t.Run(test.route, func(t *testing.T) {
			calls := 0
			backend.mutate = func(_ context.Context, change fileops.Change, body io.Reader) error {
				calls++
				if change != test.change || (body != nil) != (test.route == "save") {
					t.Fatalf("change = %+v, body present = %t", change, body != nil)
				}
				if body != nil {
					text, err := io.ReadAll(body)
					if err != nil || string(text) != test.text {
						t.Fatalf("unexpected save content %q, %v", text, err)
					}
				}
				return nil
			}
			requireRedirect(t, postAccess(h, pilotURL(test.route, test.rel), test.form, csrf, session), test.redirect)
			if calls != 1 {
				t.Fatalf("backend mutation calls = %d", calls)
			}
		})
	}
	backend.mutate = func(context.Context, fileops.Change, io.Reader) error {
		return fmt.Errorf("private diagnostic: %w", fileops.ErrConflict)
	}
	conflict := postAccess(h, pilotURL("save", "docs/file.txt"), url.Values{"revision": {testRevision}, "text": {"<script>draft & notes</script>"}}, csrf, session)
	requireResponse(t, conflict, http.StatusConflict, "Your unsaved draft", "&lt;script&gt;draft &amp; notes&lt;/script&gt;", "Open latest file in a new tab", testRevision)
	if strings.Contains(conflict.Body.String(), "private diagnostic") || strings.Contains(conflict.Body.String(), `<script>`) {
		t.Fatal("conflict exposed raw draft or private error")
	}
}

func TestWritableFileRequestValidation(t *testing.T) {
	backend, _ := writableBackend()
	h, session := signedInHosting(t, backend, func(string) bool { return true })
	csrf := responseCookie(t, getAccess(h, pilotURL("files", ""), session), Tenant, "csrf")
	post := func(route, rel, body string) *http.Request {
		return formRequest(pilotURL(route, rel), "csrf="+csrf.Value+"&"+body)
	}
	for _, req := range []*http.Request{
		post("mkdir", "", "name=one&name=two"), post("mkdir", "", "name=one&extra=two"), post("mkdir", "", "name=one&"),
		post("mkdir", "", "name=one%2Ftwo"), post("move", "docs/one", "destination=%2Foutside"), post("move", "docs/one", "destination=docs%2Fone"),
		post("restore", "forbidden", "item="+testTrashID), post("restore", "", "item=invalid"), post("trash", "", "name=invalid"),
		post("save", "", "revision="+testRevision+"&text=x"), post("save", "file.txt", "revision=invalid&text=x"),
		post("save", "file.txt", "revision="+testRevision+"&text=%FF"), post("save", "file.txt", "revision="+testRevision+"&text"),
	} {
		requireResponse(t, sendAccess(h, req, session, csrf), http.StatusBadRequest)
	}
	req := post("mkdir", "", "name=one")
	req.Header.Set("Origin", "https://unrelated.test")
	requireResponse(t, sendAccess(h, req, session, csrf), http.StatusForbidden)
	requireResponse(t, sendAccess(h, post("mkdir", "", "name=one"), csrf), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(pilotURL("mkdir", ""), "name=one&csrf=wrong"), session, csrf), http.StatusForbidden)
	req = post("mkdir", "", "name=one")
	req.Header.Set("Content-Encoding", "gzip")
	requireResponse(t, sendAccess(h, req, session, csrf), http.StatusUnsupportedMediaType)
	requireResponse(t, getAccess(h, pilotURL("save", "one"), session), http.StatusMethodNotAllowed)
	requireResponse(t, getAccess(h, pilotURL("trash", "one"), session), http.StatusBadRequest)
	requireResponse(t, getAccess(h, pilotURL("edit", ""), session), http.StatusBadRequest)
	requireResponse(t, getAccess(h, pilotURL("edit", "one")+"&csrf="+csrf.Value, session), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, post("save", "file.txt", "revision="+testRevision+"&text="+strings.Repeat("x", maxEditorBytes+1)), session, csrf), http.StatusRequestEntityTooLarge)
	backend.mutate = func(_ context.Context, _ fileops.Change, body io.Reader) error {
		n, err := io.Copy(io.Discard, body)
		if err != nil || n != maxEditorBytes {
			t.Fatalf("save boundary size %d, %v", n, err)
		}
		return nil
	}
	requireResponse(t, sendAccess(h, post("save", "file.txt", "revision="+testRevision+"&text="+strings.Repeat("%0D%0A", maxEditorBytes)), session, csrf), http.StatusSeeOther)
}

func TestFileActionStatuses(t *testing.T) {
	backend, _ := writableBackend()
	h, session := signedInHosting(t, backend, func(string) bool { return true })
	for err, status := range map[error]int{
		fileops.ErrConflict: http.StatusConflict, fileops.ErrInvalid: http.StatusBadRequest,
		fileops.ErrTooLarge: http.StatusRequestEntityTooLarge, fileops.ErrBusy: http.StatusTooManyRequests,
		fileops.ErrQuota: http.StatusInsufficientStorage, ErrHostingUnavailable: http.StatusServiceUnavailable,
		fs.ErrPermission: http.StatusForbidden, fs.ErrNotExist: http.StatusNotFound,
	} {
		backend.readErr = fmt.Errorf("private worker diagnostic: %w", err)
		w := getAccess(h, pilotURL("edit", "file.txt"), session)
		requireResponse(t, w, status)
		if strings.Contains(w.Body.String(), "private worker diagnostic") {
			t.Fatal("response disclosed worker error")
		}
	}
}
