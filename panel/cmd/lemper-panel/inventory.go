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

func enrolled(role server.Role, subject string) bool {
	if !validRoleSubject(role, subject) {
		return false
	}
	file, stat, err := openSnapshot(role, subject)
	if err != nil {
		return false
	}
	defer file.Close()
	wireRole := "hosting"
	if role == server.Admin {
		wireRole = "operator"
	}
	if !inventoryLists(file, subject, wireRole) {
		return false
	}
	// Publication replaces the entire current directory. Confirm this snapshot
	// is still published after parsing it.
	current, currentStat, err := openSnapshot(role, subject)
	if err != nil {
		return false
	}
	current.Close()
	return stat.Dev == currentStat.Dev && stat.Ino == currentStat.Ino
}

func inventoryLists(file io.Reader, subject, wireRole string) bool {
	data, err := io.ReadAll(io.LimitReader(file, maxInventoryBytes+1))
	if err != nil || len(data) > maxInventoryBytes {
		return false
	}
	snapshot, err := inventory.Parse(data)
	if err != nil {
		return false
	}
	_, _, ok := snapshot.List(subject, wireRole)
	return ok
}

func openSnapshot(role server.Role, subject string) (*os.File, syscall.Stat_t, error) {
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
	return openProtectedFile(fd, subject+".json", gid, 0o640)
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
