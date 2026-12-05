package fileworker

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func TestRequestQueries(t *testing.T) {
	const prefix = "subject=account&site=main-site&generation=2&path="
	query, ok := parseRequest(prefix+"portal%2Fcaf%C3%A9.php", false)
	if !ok || query != (request{"account", "main-site", "portal/café.php", 2}) {
		t.Fatalf("unexpected query: %#v, %v", query, ok)
	}
	if _, ok := parseRequest(prefix, true); !ok {
		t.Fatal("root list rejected")
	}
	for _, path := range []string{"", "/absolute", "dot/../escape", "dot/./nested", "two//parts", "trailing/", "a%5Cb", "a%00", "a%0A", "%ff", "%E2%80%AEphp", "bad%", "a&extra=x"} {
		if _, ok := parseRequest(prefix+path, false); ok {
			t.Errorf("accepted invalid path %q", path)
		}
	}
	for _, query := range []string{
		"subject=account&site=main-site&generation=2&path", "subject=account&site=main-site&generation=2&path=x&",
		"subject=account&site=main-site&generation=2&generation=2", "subject=account&site=main-site&generation=02&path=x",
		"subject=account&site=main-site&generation=2147483648&path=x", "subject=account&site=../main-site&generation=2&path=x",
	} {
		if _, ok := parseRequest(query, true); ok {
			t.Errorf("accepted invalid query %q", query)
		}
	}
}

const manifestJSON = `{"version":1,"subject":"account","uid":54321,"sites":[{"id":"main-site","generation":2,"dev":"18446744073709551615","ino":"9007199254740993","actions":["site.read","files.list"]}]}`

func TestManifestScopeAndWireFormat(t *testing.T) {
	m, ok := parseManifest([]byte(manifestJSON))
	if !ok {
		t.Fatal("valid manifest rejected")
	}
	query := request{subject: "account", site: "main-site", generation: 2}
	site, ok := m.resolve(query, 54321, "files.list")
	if !ok || site.Dev != ^uint64(0) || site.Ino != 9007199254740993 {
		t.Fatalf("unexpected grant: %#v, %v", site, ok)
	}
	if _, ok := m.resolve(query, 54321, "files.download"); ok {
		t.Fatal("list grant authorized download")
	}
	if _, ok := m.resolve(query, 54322, "files.list"); ok {
		t.Fatal("manifest authorized a different worker UID")
	}
	wrongSubject, stale := query, query
	wrongSubject.subject, stale.generation = "other", 1
	for _, bad := range []request{wrongSubject, stale} {
		if _, ok := m.resolve(bad, 54321, "files.list"); ok {
			t.Fatalf("manifest authorized the wrong request: %#v", bad)
		}
	}
	for _, replacement := range [][2]string{
		{`"version":1`, `"version":1,"version":1`}, {`"generation":2`, `"Generation":2`},
		{`"sites":[`, `"sites":[null,`}, {`"id":"main-site"`, `"id":"main-site","root":"/private"`},
		{`"ino":"9007199254740993"`, `"ino":9007199254740993`},
		{`"dev":"18446744073709551615"`, `"dev":"18446744073709551616"`},
		{`"files.list"`, `"files.list","files.list"`}, {`"site.read"`, `"app.read"`},
	} {
		if _, ok := parseManifest([]byte(strings.Replace(manifestJSON, replacement[0], replacement[1], 1))); ok {
			t.Errorf("accepted malformed field %s", replacement[1])
		}
	}
}

func TestUnixPeerAndHealth(t *testing.T) {
	socket := filepath.Join(t.TempDir(), "worker.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	client, err := net.Dial("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	conn, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	ctx := ConnContext(context.Background(), conn)
	if uid, ok := ctx.Value(peerKey{}).(uint32); !ok || uid != uint32(os.Geteuid()) {
		t.Fatalf("worker peer credential = %d, %v", uid, ok)
	}
	handler, err := New()
	if err != nil {
		t.Fatal(err)
	}
	rootPeer := context.WithValue(context.Background(), peerKey{}, uint32(0))
	for _, ctx := range []context.Context{rootPeer, context.Background()} {
		list := httptest.NewRecorder()
		handler.ServeHTTP(list, httptest.NewRequestWithContext(ctx, http.MethodGet, "/list", nil))
		if list.Code != http.StatusForbidden {
			t.Fatalf("untrusted file request returned %d", list.Code)
		}
		health := httptest.NewRecorder()
		handler.ServeHTTP(health, httptest.NewRequestWithContext(ctx, http.MethodGet, "/healthz", nil))
		if health.Code != http.StatusOK || health.Body.String() != "worker ready\n" {
			t.Fatalf("health changed: %d %q", health.Code, health.Body.String())
		}
	}
}

func writeFile(t *testing.T, path, text string, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(path, []byte(text), mode); err != nil {
		t.Fatal(err)
	}
}

func testDir(t *testing.T, path string, flags int) int {
	t.Helper()
	fd, err := unix.Open(path, flags|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Close(fd) })
	return fd
}

func TestProtectedManifestRevalidation(t *testing.T) {
	if os.Geteuid() != 0 || os.Getegid() != 0 {
		t.Skip("requires root-owned manifest fixtures")
	}
	dir := t.TempDir()
	run := testDir(t, dir, unix.O_PATH)
	current := filepath.Join(dir, "lemper-panel-inventory", "current")
	workers := filepath.Join(current, "workers")
	file := filepath.Join(workers, "54321.json")
	makeManifest := func() {
		t.Helper()
		if err := os.MkdirAll(workers, 0o711); err != nil {
			t.Fatal(err)
		}
		for _, path := range []string{filepath.Dir(current), current, workers} {
			if err := os.Chmod(path, 0o711); err != nil {
				t.Fatal(err)
			}
		}
		writeFile(t, file, manifestJSON, 0o640)
		if err := os.Chmod(file, 0o640); err != nil {
			t.Fatal(err)
		}
	}
	makeManifest()
	m, err := openManifest(run, 54321, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer m.file.Close()
	if !m.current(run, 54321, 0) || m.current(run, 54321, 1) {
		t.Fatal("manifest revalidation ignored the protected file's group")
	}
	writeFile(t, file, strings.Replace(manifestJSON, `"generation":2`, `"generation":3`, 1), 0o640)
	if m.current(run, 54321, 0) {
		t.Fatal("stale manifest survived an in-place change")
	}
	if err := os.Rename(current, current+".previous"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(current+".previous", current); err != nil {
		t.Fatal(err)
	}
	if _, err := openManifest(run, 54321, 0); err == nil {
		t.Fatal("symlinked publication accepted")
	}
	if err := os.Remove(current); err != nil {
		t.Fatal(err)
	}
	makeManifest()
	if m.current(run, 54321, 0) {
		t.Fatal("old descriptor survived republishing identical bytes")
	}
}

func TestFilesStayUnderDescriptorRoot(t *testing.T) {
	dir := t.TempDir()
	root := testDir(t, dir, unix.O_PATH)
	uid := uint32(os.Geteuid())
	writeFile(t, filepath.Join(dir, "safe"), "served bytes", 0o600)
	writeFile(t, filepath.Join(dir, "linked"), "private bytes", 0o600)
	for _, err := range []error{
		os.Symlink("safe", filepath.Join(dir, "symlink")),
		os.Link(filepath.Join(dir, "linked"), filepath.Join(dir, "alias")),
		unix.Mkfifo(filepath.Join(dir, "fifo"), 0o600),
	} {
		if err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"symlink", "linked", "alias", "fifo"} {
		if fd, _, err := openPath(root, name, uid); err == nil {
			unix.Close(fd)
			t.Errorf("opened disallowed entry %q", name)
		}
	}
	if fd, _, err := openPath(root, "safe", uid+1); err == nil {
		unix.Close(fd)
		t.Fatal("opened a file belonging to another UID")
	}
	fd, stat, err := openPath(root, "safe", uid)
	if err != nil {
		t.Fatal(err)
	}
	defer unix.Close(fd)
	if err := os.Rename(filepath.Join(dir, "safe"), filepath.Join(dir, "moved")); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(dir, "safe"), "replacement", 0o600)
	if pathMatches(root, fd, "safe") {
		t.Fatal("replaced path still matched the opened descriptor")
	}
	file, err := reopen(fd, stat)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	data, err := io.ReadAll(file)
	if err != nil || string(data) != "served bytes" {
		t.Fatalf("descriptor switched objects: %q, %v", data, err)
	}
	if _, err := os.Stat("/proc/self"); err == nil {
		fs := testDir(t, "/", unix.O_PATH)
		if fd, _, err := openDescriptor(fs, "proc", unix.O_DIRECTORY, true); err == nil {
			unix.Close(fd)
			t.Fatal("relative lookup crossed the proc mount")
		}
	}
}

func TestBoundedListing(t *testing.T) {
	dir := t.TempDir()
	uid := uint32(os.Geteuid())
	writeFile(t, filepath.Join(dir, "z-file"), "test", 0o600)
	writeFile(t, filepath.Join(dir, "x\xff"), "invalid UTF-8", 0o600)
	if err := os.Mkdir(filepath.Join(dir, "a-dir"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("z-file", filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	page, err := readListing(context.Background(), testDir(t, dir, unix.O_RDONLY), uid)
	if err != nil || page.Truncated || len(page.Entries) != 2 ||
		page.Entries[0] != (entry{Name: "a-dir", Dir: true}) || page.Entries[1] != (entry{Name: "z-file", Size: 4}) {
		t.Fatalf("unexpected listing: %#v, %v", page, err)
	}
	for i := range maxListEntries {
		writeFile(t, filepath.Join(dir, fmt.Sprintf("item-%04d", i)), "", 0o600)
	}
	page, err = readListing(context.Background(), testDir(t, dir, unix.O_RDONLY), uid)
	if err != nil || !page.Truncated || len(page.Entries) != maxListEntries {
		t.Fatalf("listing cap: %d entries, truncated %v, %v", len(page.Entries), page.Truncated, err)
	}
	for i, item := range page.Entries[1:] {
		if page.Entries[i].Name >= item.Name {
			t.Fatalf("listing out of order at %q", item.Name)
		}
	}
	skipped := t.TempDir()
	for i := range maxScanEntries + 1 {
		if err := os.Symlink("unused", filepath.Join(skipped, fmt.Sprintf("link-%04d", i))); err != nil {
			t.Fatal(err)
		}
	}
	page, err = readListing(context.Background(), testDir(t, skipped, unix.O_RDONLY), uid)
	if err != nil || !page.Truncated || len(page.Entries) != 0 {
		t.Fatalf("scan cap: %#v, %v", page, err)
	}
}
