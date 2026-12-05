package main

import (
	"errors"
	"io"
	"os"
	"syscall"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

const (
	maxInventoryBytes = 2 << 20
	// Linux O_PATH opens search-only directories without requiring read access.
	searchDirectory = 0x200000 | syscall.O_DIRECTORY | syscall.O_NOFOLLOW | syscall.O_CLOEXEC
)

var errDenied = errors.New("panel access denied")

// Keep the primary inode open while reading companions, then check it is
// still published. A request racing replacement must discard its result.
func withCurrentSnapshot(role server.Role, subject string, use func(*inventory.Snapshot) error) error {
	if !validRoleSubject(role, subject) {
		return errDenied
	}
	file, before, err := openSnapshot(role, subject)
	if err != nil {
		return errDenied
	}
	defer file.Close()
	snapshot, ok := subjectSnapshot(file, role, subject)
	if !ok {
		return errDenied
	}
	if use != nil {
		if err := use(snapshot); err != nil {
			return err
		}
	}
	check, after, err := openSnapshot(role, subject)
	if err != nil {
		return errDenied
	}
	check.Close()
	if before.Dev != after.Dev || before.Ino != after.Ino {
		return errDenied
	}
	return nil
}

func readCompanion(role server.Role, subject string) ([]byte, error) {
	file, _, err := openRoleFile(role, subject+".dashboard.json")
	if err != nil {
		return nil, err
	}
	defer file.Close()
	return readBounded(file, maxInventoryBytes)
}

func enrolled(role server.Role, subject string) bool {
	return withCurrentSnapshot(role, subject, nil) == nil
}

func subjectSnapshot(file io.Reader, role server.Role, subject string) (*inventory.Snapshot, bool) {
	data, err := readBounded(file, maxInventoryBytes)
	if err != nil {
		return nil, false
	}
	snapshot, err := inventory.Parse(data)
	if err != nil {
		return nil, false
	}
	wireRole := "hosting"
	if role == server.Admin {
		wireRole = "operator"
	}
	return snapshot, snapshot.Matches(subject, wireRole)
}

func openSnapshot(role server.Role, subject string) (*os.File, syscall.Stat_t, error) {
	return openRoleFile(role, subject+".json")
}

func openRoleFile(role server.Role, name string) (*os.File, syscall.Stat_t, error) {
	fd, err := syscall.Open("/", searchDirectory, 0)
	if err != nil {
		return nil, syscall.Stat_t{}, err
	}
	defer func() { syscall.Close(fd) }()
	gid := uint32(os.Getegid())
	for _, dir := range []struct {
		name string
		gid  uint32
		mode uint32
	}{
		{"run", 0, 0o755},
		{"lemper-panel-inventory", 0, 0o711},
		{"current", 0, 0o711},
		{string(role), gid, 0o710},
	} {
		next, err := syscall.Openat(fd, dir.name, searchDirectory, 0)
		if err != nil {
			return nil, syscall.Stat_t{}, err
		}
		syscall.Close(fd)
		fd = next
		var stat syscall.Stat_t
		if err := syscall.Fstat(fd, &stat); err != nil {
			return nil, syscall.Stat_t{}, err
		}
		if stat.Uid != 0 || stat.Gid != dir.gid || stat.Mode != syscall.S_IFDIR|dir.mode {
			return nil, syscall.Stat_t{}, errors.New("unexpected inventory directory ownership or mode")
		}
	}
	return openProtectedFile(fd, name, gid, 0o640)
}

func openProtectedFile(dir int, path string, gid, mode uint32) (*os.File, syscall.Stat_t, error) {
	fd, err := syscall.Openat(dir, path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, syscall.Stat_t{}, err
	}
	var stat syscall.Stat_t
	if err := syscall.Fstat(fd, &stat); err != nil || stat.Mode != syscall.S_IFREG|mode ||
		stat.Uid != 0 || stat.Gid != gid || stat.Nlink != 1 {
		syscall.Close(fd)
		return nil, stat, errors.New("unexpected panel file ownership, type or mode")
	}
	return os.NewFile(uintptr(fd), path), stat, nil
}
