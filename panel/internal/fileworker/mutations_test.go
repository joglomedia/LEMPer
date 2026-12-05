package fileworker

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
	"golang.org/x/sys/unix"
)

func TestWriteManifestRequirements(t *testing.T) {
	const workspace = `,"workspace":{"ino":"12","private_ino":"13"}`
	full := strings.Replace(manifestJSON, `"actions":["site.read","files.list"]`,
		`"actions":["files.write","site.read","files.list","files.download"]`+workspace, 1)
	m, ok := parseManifest([]byte(full))
	grant, allowed := m.resolve(request{subject: "account", site: "main-site", generation: 2}, 54321, "files.write")
	if !ok || !allowed || grant.Workspace != (workspaceGrant{12, 13}) {
		t.Fatalf("unexpected write grant: %#v, %v, %v", grant, allowed, ok)
	}
	for _, bad := range []string{
		strings.Replace(full, workspace, "", 1), strings.Replace(full, `"files.write",`, "", 1),
		strings.Replace(full, `"site.read",`, "", 1), strings.Replace(full, `"files.list",`, "", 1),
		strings.Replace(full, `,"files.download"`, "", 1), strings.Replace(full, `"private_ino":"13"`, `"private_ino":"12"`, 1),
		strings.Replace(full, `"private_ino":"13"`, `"private_ino":"9007199254740993"`, 1),
		strings.Replace(full, `"ino":"12"`, `"ino":12`, 1), strings.Replace(full, workspace, workspace+workspace, 1),
		strings.Replace(full, `"private_ino":"13"`, `"private_ino":"13","other":"1"`, 1),
	} {
		if _, ok := parseManifest([]byte(bad)); ok {
			t.Errorf("accepted invalid manifest %s", bad)
		}
	}
}

func TestWriteRequestHeadersAndPath(t *testing.T) {
	const prefix = "?subject=account&site=main-site&generation=2&path="
	rev := strings.Repeat("a", 64)
	id := strings.Repeat("a", 32)
	for _, tt := range []struct {
		endpoint, path, header, value string
		valid                         bool
	}{
		{"/edit", "script.php", "", "", true},
		{"/edit", "", "", "", false},
		{"/upload", "dir%2Fcaf%C3%A9%20%26%20x.php", "", "", true},
		{"/upload", "script.php", "X-Lemper-Revision", rev, true},
		{"/save", "script.php", "X-Lemper-Revision", rev, true},
		{"/save", "script.php", "X-Lemper-Revision", strings.ToUpper(rev), false},
		{"/save", "script.php", "", "", false},
		{"/move", "script.php", "X-Lemper-Destination", url.QueryEscape("folder/café & x.php"), true},
		{"/move", "old", "X-Lemper-Destination", url.QueryEscape("old/child"), false},
		{"/move", "old", "X-Lemper-Destination", url.QueryEscape("a/../new"), false},
		{"/move", "old", "X-Lemper-Destination", "%FF", false},
		{"/move", "old", "X-Lemper-Destination", "%00", false},
		{"/trash", "old", "X-Lemper-Item", id, false},
		{"/restore", "", "X-Lemper-Item", id, true},
		{"/restore", "old", "X-Lemper-Item", id, false},
		{"/restore", "", "X-Lemper-Item", "../../out", false},
		{"/trash-list", "", "", "", true},
		{"/trash-list", "old", "", "", false},
	} {
		r := httptest.NewRequest(mutationMethod(tt.endpoint), tt.endpoint+prefix+tt.path, nil)
		if tt.header != "" {
			r.Header.Add(tt.header, tt.value)
		}
		if _, _, err := changeFromRequest(r, tt.endpoint); (err == nil) != tt.valid {
			t.Errorf("%s %s %s %s: %v", tt.endpoint, tt.path, tt.header, tt.value, err)
		}
		if tt.valid && tt.header != "" {
			r.Header.Add(tt.header, tt.value)
			if _, _, err := changeFromRequest(r, tt.endpoint); !errors.Is(err, fileops.ErrInvalid) {
				t.Errorf("%s accepted duplicate %s", tt.endpoint, tt.header)
			}
		}
	}
	for endpoint, limit := range map[string]int64{"/upload": fileops.MaxUploadBytes, "/save": fileops.MaxEditBytes} {
		r := httptest.NewRequest(http.MethodPost, endpoint+prefix+"large", nil)
		r.ContentLength = limit + 1
		r.Header.Set("X-Lemper-Revision", rev)
		if _, _, err := changeFromRequest(r, endpoint); !errors.Is(err, fileops.ErrTooLarge) {
			t.Errorf("%s accepted excess content length: %v", endpoint, err)
		}
	}
}

func testWriteSession(t *testing.T) (writeSession, string, string) {
	t.Helper()
	dir := t.TempDir()
	public, private := filepath.Join(dir, "public"), filepath.Join(dir, "private")
	for _, name := range []string{public, private} {
		if err := os.Mkdir(name, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	publicFD := testDir(t, public, unix.O_PATH)
	privateFD := testDir(t, private, unix.O_PATH)
	ws := workspace{readOnly: publicFD, public: publicFD, private: privateFD}
	if err := withWriteScope(ws, func() error { return nil }); errors.Is(err, errWriteInfrastructure) {
		t.Skip("requires enabled Landlock ABI 2 or newer")
	} else if err != nil {
		t.Fatal(err)
	}
	var stat unix.Stat_t
	if err := unix.Fstat(publicFD, &stat); err != nil {
		t.Fatal(err)
	}
	s := writeSession{workspace: ws, request: request{subject: "example", site: "site", generation: 2}, uid: uint32(os.Geteuid()),
		grant: siteGrant{Dev: uint64(stat.Dev), Ino: stat.Ino}, current: func(ctx context.Context) error { return ctx.Err() }}
	return s, public, private
}

func TestWriteScopeStopsDetachedParent(t *testing.T) {
	s, public, private := testWriteSession(t)
	outside := filepath.Join(filepath.Dir(public), "outside")
	if err := os.Mkdir(filepath.Join(public, "detached"), 0o700); err != nil {
		t.Fatal(err)
	}
	parent := testDir(t, filepath.Join(public, "detached"), unix.O_PATH)
	started, release := make(chan struct{}), make(chan struct{})
	result := make(chan error, 1)
	go func() {
		result <- withWriteScope(s.workspace, func() error {
			close(started)
			<-release
			return unix.Mkdirat(parent, "escape", 0o700)
		})
	}()
	select {
	case <-started:
	case err := <-result:
		t.Fatalf("unable to set write scope: %v", err)
	}
	if err := os.Rename(filepath.Join(public, "detached"), outside); err != nil {
		close(release)
		t.Fatal(err)
	}
	close(release)
	err := <-result
	if !errors.Is(err, unix.EACCES) && !errors.Is(err, unix.EPERM) {
		t.Fatalf("detached parent escaped Landlock: %v", err)
	}
	for _, dir := range []string{outside, private} {
		if files, err := os.ReadDir(dir); err != nil || len(files) != 0 {
			t.Fatalf("unexpected entries in %s: %v, %v", dir, files, err)
		}
	}
	// The goroutine which received the result must not inherit the write scope.
	if err := os.Mkdir(filepath.Join(outside, "ordinary"), 0o700); err != nil {
		t.Fatal(err)
	}
}

func TestConcurrentSavesAndSafeModes(t *testing.T) {
	s, public, private := testWriteSession(t)
	w := new(worker)
	ctx := context.Background()
	s.path = "portal.php"
	filename := filepath.Join(public, s.path)
	writeFile(t, filename, "original", 0o600)
	if err := unix.Chmod(filename, 0o2677); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(private, stageFileName), "left from a stopped worker", 0o600)
	editor, err := s.edit(ctx)
	if err != nil || editor.Text != "original" || !revisionPattern.MatchString(editor.Revision) {
		t.Fatalf("editor: %#v, %v", editor, err)
	}
	result := make(chan error, 2)
	change := fileops.Change{Operation: "save", Revision: editor.Revision}
	for _, text := range []string{"first", "second"} {
		go func() { result <- w.writeContent(ctx, s, change, strings.NewReader(text)) }()
	}
	a, b := <-result, <-result
	if a != nil {
		a, b = b, a
	}
	if a != nil || !errors.Is(b, fileops.ErrConflict) {
		t.Fatalf("CAS results: %v, %v", a, b)
	}
	stat, err := os.Stat(filename)
	if err != nil || stat.Mode() != 0o655 {
		t.Fatalf("replacement permissions: %v, %v", stat, err)
	}
	replacement, err := s.edit(ctx)
	if err != nil || replacement.Revision == editor.Revision || (replacement.Text != "first" && replacement.Text != "second") {
		t.Fatalf("replacement content: %#v, %v", replacement, err)
	}
	if files, err := os.ReadDir(private); err != nil || len(files) != 0 {
		t.Fatalf("unexpected staging artifacts: %v, %v", files, err)
	}
}

type stagedReader struct {
	started chan struct{}
	release chan struct{}
	state   int
}

func (r *stagedReader) Read(buf []byte) (int, error) {
	r.state++
	switch r.state {
	case 1:
		return copy(buf, "partial"), nil
	case 2:
		close(r.started)
		<-r.release
		return copy(buf, " data"), nil
	default:
		return 0, io.EOF
	}
}

type failedReader struct{ err error }

func (r failedReader) Read([]byte) (int, error) { return 0, r.err }

func TestStagingCancelRevokeQuotaAndRetry(t *testing.T) {
	for _, reason := range []string{"cancel", "revoked"} {
		t.Run(reason, func(t *testing.T) {
			s, public, private := testWriteSession(t)
			s.path = "notes & café.txt"
			w := new(worker)
			change := fileops.Change{Operation: "upload"}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			var revoked atomic.Bool
			s.current = func(ctx context.Context) error {
				if revoked.Load() {
					return errUnavailable
				}
				return ctx.Err()
			}
			reader := &stagedReader{started: make(chan struct{}), release: make(chan struct{})}
			result := make(chan error, 1)
			go func() { result <- w.writeContent(ctx, s, change, reader) }()
			select {
			case <-reader.started:
			case err := <-result:
				t.Fatalf("upload failed before staging: %v", err)
			}
			if !w.commit.TryLock() {
				close(reader.release)
				t.Fatal("streaming upload held the mutation lock")
			}
			w.commit.Unlock()
			expected := errUnavailable
			if reason == "cancel" {
				cancel()
				expected = context.Canceled
			} else {
				revoked.Store(true)
			}
			close(reader.release)
			if err := <-result; !errors.Is(err, expected) {
				t.Fatalf("aborted upload returned %v", err)
			}
			if _, err := os.Stat(filepath.Join(public, s.path)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("aborted upload published content: %v", err)
			}
			revoked.Store(false)
			ctx = context.Background()
			quotaBody := io.MultiReader(strings.NewReader("prefix"), failedReader{unix.EDQUOT})
			err := w.writeContent(ctx, s, change, quotaBody)
			status := httptest.NewRecorder()
			respondFileError(status, err)
			if !errors.Is(err, unix.EDQUOT) || status.Code != http.StatusInsufficientStorage {
				t.Fatalf("quota error: %v, %d", err, status.Code)
			}
			if files, err := os.ReadDir(private); err != nil || len(files) != 0 {
				t.Fatalf("unexpected staging artifacts: %v, %v", files, err)
			}
			if err := w.writeContent(ctx, s, change, strings.NewReader("retry")); err != nil {
				t.Fatal(err)
			}
			if err := w.writeContent(ctx, s, change, strings.NewReader("different")); !errors.Is(err, fileops.ErrConflict) {
				t.Fatalf("create-only retry clobbered the destination: %v", err)
			}
			if data, err := os.ReadFile(filepath.Join(public, s.path)); err != nil || string(data) != "retry" {
				t.Fatalf("published bytes: %q, %v", data, err)
			}
		})
	}
}

func TestScopedTrashAndNonClobberingRestore(t *testing.T) {
	s, public, private := testWriteSession(t)
	ctx := context.Background()
	w := new(worker)
	s.path = "nested"
	if err := os.Mkdir(filepath.Join(private, stageDirectoryName), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := w.applyChange(ctx, s, fileops.Change{Operation: "mkdir"}); err != nil {
		t.Fatal(err)
	}
	filename := filepath.Join(public, "nested", "file")
	writeFile(t, filename, "content", 0o600)
	link := filepath.Join(public, "nested", "link")
	if err := os.Symlink("file", link); err != nil {
		t.Fatal(err)
	}
	if err := w.applyChange(ctx, s, fileops.Change{Operation: "trash"}); !errors.Is(err, errUnavailable) {
		t.Fatalf("trashed a directory with a symlink: %v", err)
	}
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
	if err := w.applyChange(ctx, s, fileops.Change{Operation: "trash"}); err != nil {
		t.Fatal(err)
	}
	s.path = ""
	items, err := s.trashList(ctx)
	if err != nil || len(items) != 1 || items[0].Path != "nested" || !itemPattern.MatchString(items[0].ID) {
		t.Fatalf("trash listing: %v, %v", items, err)
	}
	change := fileops.Change{Operation: "restore", Item: items[0].ID}
	for _, foreign := range []request{{subject: "other", site: s.site, generation: s.generation},
		{subject: s.subject, site: "other", generation: s.generation}, {subject: s.subject, site: s.site, generation: s.generation + 1}} {
		wrong := s
		wrong.request = foreign
		if err := w.applyChange(ctx, wrong, change); !errors.Is(err, unix.ENOENT) {
			t.Fatalf("foreign scope restored a trash item: %#v, %v", foreign, err)
		}
	}
	if err := os.Mkdir(filepath.Join(public, "nested"), 0o700); err != nil {
		t.Fatal(err)
	}
	// A fresh worker can restore an item after restart without overwriting a replacement.
	w = new(worker)
	if err := w.applyChange(ctx, s, change); !errors.Is(err, fileops.ErrConflict) {
		t.Fatalf("restore collision: %v", err)
	}
	if err := os.Remove(filepath.Join(public, "nested")); err != nil {
		t.Fatal(err)
	}
	if err := w.applyChange(ctx, s, change); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(filename); err != nil || string(data) != "content" {
		t.Fatalf("restored content: %q, %v", data, err)
	}
	items, err = s.trashList(ctx)
	if err != nil || items == nil || len(items) != 0 {
		t.Fatalf("restored item remained in trash: %v, %v", items, err)
	}
}
