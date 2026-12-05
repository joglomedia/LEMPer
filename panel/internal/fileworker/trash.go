package fileworker

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
	"golang.org/x/sys/unix"
)

const (
	trashRecordName = "record.json"
	trashEntryName  = "entry"
	maxRecordBytes  = 32 << 10
	maxTrashScan    = 4 * fileops.MaxTrashItems
)

type trashRecord struct {
	Scope string `json:"scope"`
	ID    string `json:"id"`
	Path  string `json:"path"`
	Ino   uint64 `json:"ino"`
}

func randomItem() string {
	var entropy [16]byte
	rand.Read(entropy[:])
	return hex.EncodeToString(entropy[:])
}

func (s writeSession) trashScope() string {
	data := fmt.Sprintf("%s\x00%s\x00%d\x00%d\x00%d\x00%d\x00%d", s.request.subject, s.site,
		s.generation, s.grant.Dev, s.grant.Ino, s.grant.Workspace.Ino, s.grant.Workspace.PrivateIno)
	return fmt.Sprintf(".lemper-panel-trash-%x", sha256.Sum256([]byte(data)))
}

func privateDir(parent int, name string, uid uint32) (int, unix.Stat_t, error) {
	fd, info, err := openDescriptor(parent, name, unix.O_DIRECTORY, true)
	if err != nil {
		return -1, info, err
	}
	if info.Uid != uid || info.Mode != unix.S_IFDIR|0o700 || !pathMatches(parent, fd, name) {
		unix.Close(fd)
		return -1, info, errUnavailable
	}
	return fd, info, nil
}

func readNames(dir int, info unix.Stat_t, limit int) ([]string, error) {
	file, err := reopen(dir, info)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	names, err := file.Readdirnames(limit + 1)
	if len(names) > limit {
		return nil, fileops.ErrBusy
	}
	if errors.Is(err, io.EOF) {
		err = nil
	}
	return names, err
}

func (s writeSession) trashList(ctx context.Context) ([]fileops.TrashEntry, error) {
	name := s.trashScope()
	scope, info, err := privateDir(s.private, name, s.uid)
	if errors.Is(err, unix.ENOENT) {
		return []fileops.TrashEntry{}, s.current(ctx)
	}
	if err != nil {
		return nil, err
	}
	defer unix.Close(scope)
	entries, err := s.readTrash(ctx, scope, info, name, false)
	if err != nil {
		return nil, err
	}
	if err := s.current(ctx); err != nil {
		return nil, err
	}
	if !pathMatches(s.private, scope, name) {
		return nil, fileops.ErrConflict
	}
	return entries, nil
}

func (s writeSession) readTrash(ctx context.Context, scope int, info unix.Stat_t, name string, clean bool) ([]fileops.TrashEntry, error) {
	names, err := readNames(scope, info, maxTrashScan)
	if err != nil {
		return nil, err
	}
	slices.Sort(names)
	entries := make([]fileops.TrashEntry, 0)
	for _, id := range names {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if !itemPattern.MatchString(id) {
			continue
		}
		dir, _, err := privateDir(scope, id, s.uid)
		if err != nil {
			continue
		}
		record, _, err := s.readTrashItem(dir, name, id)
		if err == nil {
			entries = append(entries, fileops.TrashEntry{ID: id, Path: record.Path})
		} else if clean && errors.Is(err, unix.ENOENT) && pathMatches(s.private, scope, name) {
			// A worker can stop before trashing the entry or after restoring it.
			// Only remove a leftover record and empty directory in this scope.
			clearTrashItem(scope, id, dir)
		}
		unix.Close(dir)
		if len(entries) == fileops.MaxTrashItems {
			break
		}
	}
	return entries, nil
}

func (s writeSession) readTrashItem(dir int, scope, id string) (trashRecord, unix.Stat_t, error) {
	item := location{root: dir, dir: dir, name: trashEntryName}
	fd, stat, err := item.entry(s.uid)
	if err != nil {
		return trashRecord{}, stat, err
	}
	unix.Close(fd)
	record, err := readTrashRecord(dir, s.uid)
	if err != nil || record.ID != id || record.Scope != scope || record.Ino != stat.Ino || uint64(stat.Dev) != s.grant.Dev {
		return trashRecord{}, stat, errUnavailable
	}
	return record, stat, nil
}

func readTrashRecord(dir int, uid uint32) (trashRecord, error) {
	var record trashRecord
	fd, stat, err := openDescriptor(dir, trashRecordName, 0, true)
	if err != nil {
		return record, err
	}
	defer unix.Close(fd)
	if stat.Uid != uid || stat.Mode != unix.S_IFREG|0o600 || !pathMatches(dir, fd, trashRecordName) {
		return record, errUnavailable
	}
	data, err := readStable(fd, stat, maxRecordBytes)
	if err != nil {
		return record, err
	}
	if !utf8.Valid(data) || !json.Valid(data) || !decodeObject(data, map[string]any{"scope": &record.Scope, "id": &record.ID,
		"path": &record.Path, "ino": &record.Ino}, nil) || !validPath(record.Path) {
		return trashRecord{}, errUnavailable
	}
	return record, nil
}

func writeTrashRecord(dir int, record trashRecord) error {
	fd, err := unix.Openat(dir, trashRecordName, unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_WRONLY|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return err
	}
	file := os.NewFile(uintptr(fd), "panel trash record")
	defer file.Close()
	if err := json.NewEncoder(file).Encode(record); err != nil {
		return err
	}
	return file.Sync()
}

func clearTrashItem(scope int, id string, dir int) {
	var stat unix.Stat_t
	if !pathMatches(scope, dir, id) || !errors.Is(unix.Fstatat(dir, trashEntryName, &stat, unix.AT_SYMLINK_NOFOLLOW), unix.ENOENT) {
		return
	}
	_ = unix.Unlinkat(dir, trashRecordName, 0)
	_ = unix.Unlinkat(scope, id, unix.AT_REMOVEDIR)
}

func (s writeSession) trash(ctx context.Context, source location, stat unix.Stat_t) error {
	name := s.trashScope()
	if err := unix.Mkdirat(s.private, name, 0o700); err != nil && !errors.Is(err, unix.EEXIST) {
		return err
	}
	scope, info, err := privateDir(s.private, name, s.uid)
	if err != nil {
		return err
	}
	defer unix.Close(scope)
	items, err := s.readTrash(ctx, scope, info, name, true)
	if err != nil {
		return err
	}
	if len(items) >= fileops.MaxTrashItems {
		return fileops.ErrBusy
	}
	id := randomItem()
	if err := unix.Mkdirat(scope, id, 0o700); err != nil {
		return err
	}
	dir, _, err := privateDir(scope, id, s.uid)
	if err != nil {
		return err
	}
	defer unix.Close(dir)
	defer clearTrashItem(scope, id, dir)
	record := trashRecord{Scope: name, ID: id, Path: s.path, Ino: stat.Ino}
	if err := writeTrashRecord(dir, record); err != nil {
		return err
	}
	if err := s.current(ctx); err != nil {
		return err
	}
	actual, err := readTrashRecord(dir, s.uid)
	if err != nil || actual != record || !pathMatches(s.private, dir, name+"/"+id) || !source.entryCurrent(s.uid, stat) {
		return fileops.ErrConflict
	}
	return unix.Renameat2(source.dir, source.name, dir, trashEntryName, unix.RENAME_NOREPLACE)
}

func (s writeSession) restore(ctx context.Context, id string) error {
	name := s.trashScope()
	scope, _, err := privateDir(s.private, name, s.uid)
	if err != nil {
		return err
	}
	defer unix.Close(scope)
	dir, _, err := privateDir(scope, id, s.uid)
	if err != nil {
		return err
	}
	defer unix.Close(dir)
	record, stat, err := s.readTrashItem(dir, name, id)
	if err != nil {
		return err
	}
	// The record only supplies a relative name. Resolve the destination from
	// the independently pinned public root and never overwrite an entry.
	destination, err := openLocation(s.public, record.Path, s.uid)
	if err != nil {
		return err
	}
	defer destination.close()
	if err := destination.available(); err != nil {
		return err
	}
	if err := validateSubtree(ctx, dir, trashEntryName, record.Path, s.uid); err != nil {
		return err
	}
	if err := s.current(ctx); err != nil {
		return err
	}
	current, latest, err := s.readTrashItem(dir, name, id)
	if err != nil || current != record || !snapshotEqual(stat, latest) || !pathMatches(s.private, dir, name+"/"+id) || !destination.current() {
		return fileops.ErrConflict
	}
	if err := unix.Renameat2(dir, trashEntryName, destination.dir, destination.name, unix.RENAME_NOREPLACE); err != nil {
		return err
	}
	clearTrashItem(scope, id, dir)
	return nil
}

const maxMoveEntries = 4096

func validateSubtree(ctx context.Context, dir int, name, destination string, uid uint32) error {
	remaining := maxMoveEntries
	return scanSubtree(ctx, dir, name, len(destination), strings.Count(destination, "/"), uid, &remaining)
}

func scanSubtree(ctx context.Context, dir int, name string, length, depth int, uid uint32, remaining *int) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if length > 4095 || depth >= 64 {
		return fileops.ErrInvalid
	}
	if *remaining == 0 {
		return fileops.ErrBusy
	}
	*remaining--
	fd, stat, err := openDescriptor(dir, name, 0, true)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	if !ownedEntry(stat, uid) || !pathMatches(dir, fd, name) {
		return errUnavailable
	}
	if stat.Mode&unix.S_IFMT == unix.S_IFREG {
		return nil
	}
	names, err := readNames(fd, stat, *remaining)
	if err != nil {
		return err
	}
	for _, child := range names {
		if !safeName(child) {
			return fileops.ErrInvalid
		}
		if err := scanSubtree(ctx, fd, child, length+1+len(child), depth+1, uid, remaining); err != nil {
			return err
		}
	}
	return nil
}
