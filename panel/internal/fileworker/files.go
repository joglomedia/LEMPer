package fileworker

import (
	"cmp"
	"context"
	"errors"
	"os"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

var errUnavailable = errors.New("worker file unavailable")

// openDescriptor accepts one component. O_PATH inspects the entry without
// activating a device or opening a FIFO. Never traverse a symlink, including
// procfs magic links. Compare kernel mount IDs even for same-device bind mounts.
func openDescriptor(dir int, name string, flags int, stayOnMount bool) (int, unix.Stat_t, error) {
	var stat unix.Stat_t
	if name == "" || name == ".." || strings.ContainsRune(name, '/') {
		return -1, stat, errUnavailable
	}
	fd, err := unix.Openat(dir, name, unix.O_PATH|unix.O_NOFOLLOW|unix.O_CLOEXEC|flags, 0)
	if err != nil {
		return -1, stat, err
	}
	if err := unix.Fstat(fd, &stat); err != nil || stat.Mode&unix.S_IFMT == unix.S_IFLNK ||
		(stayOnMount && !sameMount(dir, fd)) {
		unix.Close(fd)
		return -1, stat, errUnavailable
	}
	return fd, stat, nil
}

func sameMount(first, second int) bool {
	a, aOK := mountID(first)
	b, bOK := mountID(second)
	return aOK && bOK && a == b
}

func differentMount(first, second int) bool {
	a, aOK := mountID(first)
	b, bOK := mountID(second)
	return aOK && bOK && a != b
}

func mountID(fd int) (uint64, bool) {
	var stat unix.Statx_t
	const flags = unix.AT_EMPTY_PATH | unix.AT_SYMLINK_NOFOLLOW
	if unix.Statx(fd, "", flags, unix.STATX_MNT_ID, &stat) == nil && stat.Mask&unix.STATX_MNT_ID != 0 && stat.Mnt_id != 0 {
		return stat.Mnt_id, true
	}
	// Some syscall translators report a supported statx field but return
	// zero. The kernel also publishes the mount ID for the same held fd.
	return procMountID(fd)
}

func procMountID(fd int) (uint64, bool) {
	data, err := os.ReadFile("/proc/self/fdinfo/" + strconv.Itoa(fd))
	if err != nil {
		return 0, false
	}
	for line := range strings.SplitSeq(string(data), "\n") {
		if value, found := strings.CutPrefix(line, "mnt_id:"); found {
			id, ok := decimal(strings.TrimSpace(value), 64)
			return id, ok && id != 0
		}
	}
	return 0, false
}

func openRun() (int, error) {
	root, err := unix.Open("/", unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, err
	}
	defer unix.Close(root)
	var stat unix.Stat_t
	if err := unix.Fstat(root, &stat); err != nil || stat.Uid != 0 || stat.Mode&0o022 != 0 {
		return -1, errUnavailable
	}
	// /run is normally a separate filesystem.
	fd, stat, err := openDescriptor(root, "run", unix.O_DIRECTORY, false)
	if err != nil {
		return -1, err
	}
	if stat.Uid != 0 || stat.Gid != 0 || stat.Mode != unix.S_IFDIR|0o755 {
		unix.Close(fd)
		return -1, errUnavailable
	}
	return fd, nil
}

func openSite(run int, site siteGrant, uid uint32) (int, error) {
	parent, stat, err := openDescriptor(run, "lemper-panel-files", unix.O_DIRECTORY, false)
	if err != nil {
		return -1, err
	}
	defer unix.Close(parent)
	if stat.Uid != 0 || stat.Mode&0o022 != 0 {
		return -1, errUnavailable
	}
	// Allow crossing the operator's bind mount only while selecting the site alias.
	root, stat, err := openDescriptor(parent, site.ID, unix.O_DIRECTORY, false)
	if err != nil {
		return -1, err
	}
	var fs unix.Statfs_t
	if stat.Uid != uid || uint64(stat.Dev) != site.Dev || stat.Ino != site.Ino ||
		(site.Directory && !differentMount(parent, root)) ||
		unix.Fstatfs(root, &fs) != nil || fs.Flags&unix.ST_RDONLY == 0 {
		unix.Close(root)
		return -1, errUnavailable
	}
	return root, nil
}

func ownedEntry(stat unix.Stat_t, uid uint32) bool {
	mode := stat.Mode & unix.S_IFMT
	return stat.Uid == uid && (mode == unix.S_IFDIR || (mode == unix.S_IFREG && stat.Nlink == 1))
}

func sameInode(first, second unix.Stat_t) bool {
	return first.Dev == second.Dev && first.Ino == second.Ino
}

// Compare the kernel's current names for pinned descriptors. A directory
// can be moved by a hosting process outside the worker's read-only namespace
// while it is being traversed. Fail closed on detached or renamed entries.
func pathMatches(root, fd int, path string) bool {
	base, err := os.Readlink("/proc/self/fd/" + strconv.Itoa(root))
	if err != nil || !strings.HasPrefix(base, "/") || strings.HasSuffix(base, " (deleted)") {
		return false
	}
	current, err := os.Readlink("/proc/self/fd/" + strconv.Itoa(fd))
	if path != "." && path != "" {
		base += "/" + path
	}
	return err == nil && !strings.HasSuffix(current, " (deleted)") && current == base
}

func openPath(root int, path string, uid uint32) (int, unix.Stat_t, error) {
	if path == "" {
		path = "."
	}
	parent := root
	remaining := path
	for {
		name, rest, more := strings.Cut(remaining, "/")
		var flags int
		if more {
			flags = unix.O_DIRECTORY
		}
		fd, stat, err := openDescriptor(parent, name, flags, true)
		if parent != root {
			unix.Close(parent)
		}
		if err != nil {
			return -1, stat, err
		}
		if !ownedEntry(stat, uid) {
			unix.Close(fd)
			return -1, stat, errUnavailable
		}
		if !more {
			if !pathMatches(root, fd, path) {
				unix.Close(fd)
				return -1, stat, errUnavailable
			}
			return fd, stat, nil
		}
		parent, remaining = fd, rest
	}
}

func reopen(fd int, original unix.Stat_t) (*os.File, error) {
	mode := original.Mode & unix.S_IFMT
	if mode != unix.S_IFDIR && mode != unix.S_IFREG {
		return nil, errUnavailable
	}
	// O_PATH inspects special files without invoking their open handlers. Only
	// callers that verified the type may reopen this exact, still-held descriptor.
	readFD, err := unix.Open("/proc/self/fd/"+strconv.Itoa(fd), unix.O_RDONLY|unix.O_CLOEXEC|unix.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	var stat unix.Stat_t
	if unix.Fstat(readFD, &stat) != nil || !sameInode(original, stat) || stat.Mode != original.Mode ||
		stat.Uid != original.Uid || stat.Gid != original.Gid || stat.Nlink != original.Nlink ||
		(mode == unix.S_IFREG && stat.Size != original.Size) {
		unix.Close(readFD)
		return nil, errUnavailable
	}
	return os.NewFile(uintptr(readFD), "panel file"), nil
}

const (
	maxListEntries = 200
	maxScanEntries = 2048
	maxScanReads   = 64
)

type entry struct {
	Name string `json:"name"`
	Dir  bool   `json:"dir"`
	Size int64  `json:"size"`
}

type listing struct {
	Entries   []entry `json:"entries"`
	Truncated bool    `json:"truncated"`
}

func readListing(ctx context.Context, dir int, uid uint32) (listing, error) {
	page := listing{Entries: make([]entry, 0)}
	seen := make(map[string]bool)
	buf := make([]byte, 8192)
	scanned := 0
	for read := range maxScanReads {
		if err := ctx.Err(); err != nil {
			return listing{}, err
		}
		n, err := unix.ReadDirent(dir, buf)
		if err != nil {
			return listing{}, err
		}
		if n == 0 {
			break
		}
		_, _, names := unix.ParseDirent(buf[:n], -1, nil)
		for _, name := range names {
			if scanned >= maxScanEntries {
				page.Truncated = true
				break
			}
			scanned++
			if seen[name] || !safeName(name) {
				continue
			}
			fd, stat, err := openDescriptor(dir, name, 0, true)
			if err != nil {
				continue
			}
			unix.Close(fd)
			if !ownedEntry(stat, uid) {
				continue
			}
			if len(page.Entries) == maxListEntries {
				page.Truncated = true
				break
			}
			item := entry{Name: name, Dir: stat.Mode&unix.S_IFMT == unix.S_IFDIR}
			if !item.Dir {
				item.Size = stat.Size
			}
			seen[name] = true
			page.Entries = append(page.Entries, item)
		}
		if page.Truncated {
			break
		}
		if read == maxScanReads-1 {
			page.Truncated = true
		}
	}
	slices.SortFunc(page.Entries, func(a, b entry) int { return cmp.Compare(a.Name, b.Name) })
	return page, nil
}
