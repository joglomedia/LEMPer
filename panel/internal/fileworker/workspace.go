package fileworker

import (
	"context"
	"errors"
	"path"
	"runtime"
	"unsafe"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
	"golang.org/x/sys/unix"
)

type workspace struct {
	readOnly, root, public, private int
}

func (ws workspace) close() {
	for _, fd := range []int{ws.private, ws.public, ws.root, ws.readOnly} {
		if fd >= 0 {
			unix.Close(fd)
		}
	}
}

func openWorkspace(run int, site siteGrant, uid uint32) (workspace, error) {
	ws := workspace{-1, -1, -1, -1}
	var err error
	ws.readOnly, err = openSite(run, site, uid)
	if err == nil {
		err = ws.openWritable(run, site, uid)
	}
	if err != nil {
		ws.close()
		return workspace{}, err
	}
	return ws, nil
}

func (ws *workspace) openWritable(run int, site siteGrant, uid uint32) error {
	parent, stat, err := openDescriptor(run, "lemper-panel-write", unix.O_DIRECTORY, false)
	if err != nil {
		return err
	}
	defer unix.Close(parent)
	if stat.Uid != 0 || stat.Mode&0o022 != 0 {
		return errUnavailable
	}
	ws.root, stat, err = openDescriptor(parent, site.ID, unix.O_DIRECTORY, false)
	if err != nil {
		return err
	}
	var fs unix.Statfs_t
	if stat.Uid != 0 || stat.Mode&0o022 != 0 || uint64(stat.Dev) != site.Dev || stat.Ino != site.Workspace.Ino ||
		!differentMount(parent, ws.root) || !differentMount(ws.readOnly, ws.root) ||
		unix.Fstatfs(ws.root, &fs) != nil || fs.Flags&unix.ST_RDONLY != 0 || !pathMatches(parent, ws.root, site.ID) {
		return errUnavailable
	}
	ws.public, stat, err = openDescriptor(ws.root, "public", unix.O_DIRECTORY, true)
	if err != nil {
		return err
	}
	if stat.Uid != uid || uint64(stat.Dev) != site.Dev || stat.Ino != site.Ino || !pathMatches(ws.root, ws.public, "public") {
		return errUnavailable
	}
	ws.private, stat, err = openDescriptor(ws.root, "private", unix.O_DIRECTORY, true)
	if err != nil {
		return err
	}
	if stat.Uid != uid || stat.Mode != unix.S_IFDIR|0o700 || uint64(stat.Dev) != site.Dev || stat.Ino != site.Workspace.PrivateIno ||
		!pathMatches(ws.root, ws.private, "private") {
		return errUnavailable
	}
	return nil
}

func sameDescriptor(a, b int) bool {
	var first, second unix.Stat_t
	return unix.Fstat(a, &first) == nil && unix.Fstat(b, &second) == nil && sameInode(first, second) && sameMount(a, b)
}

type writeSession struct {
	workspace
	request
	grant   siteGrant
	uid     uint32
	current func(context.Context) error
}

func currentWriteSession(ctx context.Context, originalRun int, original workspace, m manifest, grant siteGrant, uid, gid uint32) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	run, err := openRun()
	if err != nil {
		return err
	}
	defer unix.Close(run)
	if !sameDescriptor(originalRun, run) {
		return errUnavailable
	}
	fresh, err := openWorkspace(run, grant, uid)
	if err != nil {
		return err
	}
	defer fresh.close()
	for _, pair := range [][2]int{{original.readOnly, fresh.readOnly}, {original.root, fresh.root}, {original.public, fresh.public}, {original.private, fresh.private}} {
		if !sameDescriptor(pair[0], pair[1]) {
			return errUnavailable
		}
	}
	if !m.current(run, uid, gid) {
		return errUnavailable
	}
	return ctx.Err()
}

type location struct {
	root, dir int
	parent    string
	name      string
}

func openLocation(root int, name string, uid uint32) (location, error) {
	parent, name := path.Split(name)
	if parent != "" {
		parent = parent[:len(parent)-1]
	}
	fd, stat, err := openPath(root, parent, uid)
	if err != nil {
		return location{}, err
	}
	if stat.Mode&unix.S_IFMT != unix.S_IFDIR {
		unix.Close(fd)
		return location{}, unix.ENOTDIR
	}
	return location{root: root, dir: fd, parent: parent, name: name}, nil
}

func (l location) close() { unix.Close(l.dir) }

func (l location) current() bool { return pathMatches(l.root, l.dir, l.parent) }

func (l location) available() error {
	var stat unix.Stat_t
	err := unix.Fstatat(l.dir, l.name, &stat, unix.AT_SYMLINK_NOFOLLOW)
	if err == nil {
		return fileops.ErrConflict
	}
	if errors.Is(err, unix.ENOENT) {
		return nil
	}
	return err
}

// Landlock checks the directory's current ancestry inside the VFS operation,
// including when a hosting process renames a directory after a userspace check.
// Leave the goroutine locked so Go retires the irreversibly restricted thread.
func withWriteScope(ws workspace, operation func() error) error {
	result := make(chan error, 1)
	go func() {
		runtime.LockOSThread()
		if err := restrictWrites(ws.public, ws.private); err != nil {
			runtime.UnlockOSThread()
			result <- err
			return
		}
		result <- operation()
	}()
	return <-result
}

func restrictWrites(public, private int) error {
	version, _, errno := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET, 0, 0, unix.LANDLOCK_CREATE_RULESET_VERSION)
	if errno != 0 || version < 2 {
		return errWriteInfrastructure
	}
	const allowed = unix.LANDLOCK_ACCESS_FS_WRITE_FILE | unix.LANDLOCK_ACCESS_FS_MAKE_DIR | unix.LANDLOCK_ACCESS_FS_MAKE_REG |
		unix.LANDLOCK_ACCESS_FS_REMOVE_DIR | unix.LANDLOCK_ACCESS_FS_REMOVE_FILE | unix.LANDLOCK_ACCESS_FS_REFER
	handled := uint64(allowed | unix.LANDLOCK_ACCESS_FS_MAKE_SYM | unix.LANDLOCK_ACCESS_FS_MAKE_FIFO |
		unix.LANDLOCK_ACCESS_FS_MAKE_SOCK | unix.LANDLOCK_ACCESS_FS_MAKE_BLOCK | unix.LANDLOCK_ACCESS_FS_MAKE_CHAR)
	if version >= 3 {
		handled |= unix.LANDLOCK_ACCESS_FS_TRUNCATE
	}
	fd, _, errno := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET, uintptr(unsafe.Pointer(&handled)), unsafe.Sizeof(handled), 0)
	if errno != 0 {
		return errWriteInfrastructure
	}
	defer unix.Close(int(fd))
	for _, root := range []int{public, private} {
		attr := unix.LandlockPathBeneathAttr{Parent_fd: int32(root), Allowed_access: allowed}
		if _, _, errno := unix.Syscall6(unix.SYS_LANDLOCK_ADD_RULE, fd, unix.LANDLOCK_RULE_PATH_BENEATH,
			uintptr(unsafe.Pointer(&attr)), 0, 0, 0); errno != 0 {
			return errWriteInfrastructure
		}
	}
	if unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != nil {
		return errWriteInfrastructure
	}
	if _, _, errno := unix.Syscall(unix.SYS_LANDLOCK_RESTRICT_SELF, fd, 0, 0); errno != 0 {
		return errWriteInfrastructure
	}
	return nil
}
