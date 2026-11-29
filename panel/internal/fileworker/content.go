package fileworker

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"unicode"
	"unicode/utf8"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
	"golang.org/x/sys/unix"
)

func snapshotEqual(a, b unix.Stat_t) bool {
	return sameInode(a, b) && a.Mode == b.Mode && a.Uid == b.Uid && a.Gid == b.Gid && a.Nlink == b.Nlink &&
		a.Size == b.Size && a.Ctim == b.Ctim && a.Mtim == b.Mtim
}

func readStable(fd int, stat unix.Stat_t, limit int64) ([]byte, error) {
	if stat.Mode&unix.S_IFMT != unix.S_IFREG || stat.Nlink != 1 {
		return nil, fileops.ErrInvalid
	}
	if stat.Size > limit {
		return nil, fileops.ErrTooLarge
	}
	file, err := reopen(fd, stat)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := readBounded(file, limit)
	if err != nil {
		return nil, err
	}
	var after unix.Stat_t
	if unix.Fstat(fd, &after) != nil || !snapshotEqual(stat, after) || int64(len(data)) != stat.Size {
		return nil, fileops.ErrConflict
	}
	return data, nil
}

func readBounded(reader io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(reader, limit+1))
	if int64(len(data)) > limit {
		return nil, fileops.ErrTooLarge
	}
	return data, err
}

func validText(data []byte) bool {
	if !utf8.Valid(data) {
		return false
	}
	return bytes.IndexFunc(data, func(r rune) bool {
		return unicode.IsControl(r) && r != '\t' && r != '\r' && r != '\n'
	}) == -1
}

func revision(data []byte, stat unix.Stat_t) string {
	hash := sha256.New()
	fmt.Fprintf(hash, "%d:%d:%d:%d:%d:%d:%d:%d:%d:%d\x00", stat.Dev, stat.Ino, stat.Mode, stat.Uid,
		stat.Gid, stat.Size, stat.Mtim.Sec, stat.Mtim.Nsec, stat.Ctim.Sec, stat.Ctim.Nsec)
	hash.Write(data)
	return hex.EncodeToString(hash.Sum(nil))
}

func (l location) entry(uid uint32) (int, unix.Stat_t, error) {
	fd, stat, err := openDescriptor(l.dir, l.name, 0, true)
	if err != nil {
		return -1, stat, err
	}
	if !ownedEntry(stat, uid) || !l.current() || !pathMatches(l.dir, fd, l.name) {
		unix.Close(fd)
		return -1, stat, errUnavailable
	}
	return fd, stat, nil
}

func (l location) entryCurrent(uid uint32, original unix.Stat_t) bool {
	fd, fresh, err := l.entry(uid)
	if err != nil {
		return false
	}
	unix.Close(fd)
	return snapshotEqual(original, fresh)
}

func (s writeSession) edit(ctx context.Context) (fileops.Editor, error) {
	l, err := openLocation(s.readOnly, s.path, s.uid)
	if err != nil {
		return fileops.Editor{}, err
	}
	defer l.close()
	fd, stat, err := l.entry(s.uid)
	if err != nil {
		return fileops.Editor{}, err
	}
	defer unix.Close(fd)
	data, err := readStable(fd, stat, fileops.MaxEditBytes)
	if err != nil {
		return fileops.Editor{}, err
	}
	if !validText(data) {
		return fileops.Editor{}, fileops.ErrInvalid
	}
	if err := s.current(ctx); err != nil {
		return fileops.Editor{}, err
	}
	if !l.entryCurrent(s.uid, stat) {
		return fileops.Editor{}, fileops.ErrConflict
	}
	return fileops.Editor{Text: string(data), Revision: revision(data, stat)}, nil
}

func (l location) baseline(uid uint32, want string) (unix.Stat_t, error) {
	if want == "" {
		return unix.Stat_t{}, l.available()
	}
	fd, stat, err := l.entry(uid)
	if errors.Is(err, unix.ENOENT) || errors.Is(err, errUnavailable) {
		return stat, fileops.ErrConflict
	}
	if err != nil {
		return stat, err
	}
	defer unix.Close(fd)
	data, err := readStable(fd, stat, fileops.MaxEditBytes)
	if errors.Is(err, fileops.ErrTooLarge) || errors.Is(err, fileops.ErrInvalid) || errors.Is(err, errUnavailable) ||
		(err == nil && revision(data, stat) != want) {
		return stat, fileops.ErrConflict
	}
	return stat, err
}

func (h *worker) writeContent(ctx context.Context, s writeSession, operation fileops.Change, body io.Reader) error {
	if h.staging.Add(1) > maxConcurrentUploads {
		h.staging.Add(-1)
		return fileops.ErrBusy
	}
	defer h.staging.Add(-1)
	l, err := openLocation(s.public, s.path, s.uid)
	if err != nil {
		return err
	}
	defer l.close()
	if _, err := l.baseline(s.uid, operation.Revision); err != nil {
		return err
	}
	return withWriteScope(s.workspace, func() error {
		limit := int64(fileops.MaxUploadBytes)
		if operation.Operation == "save" {
			data, err := readBounded(body, fileops.MaxEditBytes)
			if err != nil {
				return err
			}
			if !validText(data) {
				return fileops.ErrInvalid
			}
			body, limit = bytes.NewReader(data), fileops.MaxEditBytes
		}
		if err := s.current(ctx); err != nil {
			return err
		}
		if operation.Revision != "" {
			// A killed worker can leave the brief publication link in private.
			// Reclaim its space before allocating the replacement upload.
			h.commit.Lock()
			err := s.current(ctx)
			if err == nil {
				err = s.recoverStage(stageFileName, unix.S_IFREG)
			}
			h.commit.Unlock()
			if err != nil {
				return err
			}
		}
		file, err := stageContent(ctx, s.private, body, limit)
		if err != nil {
			return err
		}
		defer file.Close()
		h.commit.Lock()
		defer h.commit.Unlock()
		return s.publishContent(ctx, l, file, operation.Revision)
	})
}

type contextReader struct {
	ctx    context.Context
	reader io.Reader
}

func (r contextReader) Read(data []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.reader.Read(data)
}

func stageContent(ctx context.Context, private int, body io.Reader, limit int64) (*os.File, error) {
	fd, err := unix.Openat(private, ".", unix.O_TMPFILE|unix.O_WRONLY|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(fd), "panel upload")
	body = contextReader{ctx: ctx, reader: body}
	n, err := io.Copy(file, io.LimitReader(body, limit))
	if err == nil && n == limit {
		var extra [1]byte
		if _, readErr := io.ReadFull(body, extra[:]); readErr == nil {
			err = fileops.ErrTooLarge
		} else if readErr != io.EOF {
			err = readErr
		}
	}
	if err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}

func prepareContent(file *os.File, prior unix.Stat_t, replace bool) error {
	fd := int(file.Fd())
	mode := uint32(0o644)
	if replace {
		mode = prior.Mode & 0o755
		var stat unix.Stat_t
		if err := unix.Fstat(fd, &stat); err != nil {
			return err
		}
		if stat.Gid != prior.Gid {
			if err := unix.Fchown(fd, -1, int(prior.Gid)); err != nil {
				return err
			}
		}
	}
	if err := unix.Fchmod(fd, mode); err != nil {
		return err
	}
	return file.Sync()
}

func (s writeSession) publishContent(ctx context.Context, l location, file *os.File, want string) error {
	if err := s.current(ctx); err != nil {
		return err
	}
	if !l.current() {
		return fileops.ErrConflict
	}
	baseline, err := l.baseline(s.uid, want)
	if err != nil {
		return err
	}
	if err := prepareContent(file, baseline, want != ""); err != nil {
		return err
	}
	fdPath := "/proc/self/fd/" + strconv.FormatUint(uint64(file.Fd()), 10)
	if want == "" {
		if err := s.current(ctx); err != nil {
			return err
		}
		if !l.current() || !s.anonymousContent(file) {
			return fileops.ErrConflict
		}
		return unix.Linkat(unix.AT_FDCWD, fdPath, l.dir, l.name, unix.AT_SYMLINK_FOLLOW)
	}
	return s.replaceContent(ctx, l, file, fdPath, baseline)
}

func (s writeSession) anonymousContent(file *os.File) bool {
	fd := int(file.Fd())
	var stat unix.Stat_t
	return unix.Fstat(fd, &stat) == nil && stat.Uid == s.uid && stat.Mode&unix.S_IFMT == unix.S_IFREG &&
		stat.Nlink == 0 && sameMount(s.private, fd)
}

const stageFileName = ".lemper-panel-stage-file"

func (s writeSession) replaceContent(ctx context.Context, l location, file *os.File, fdPath string, baseline unix.Stat_t) error {
	if !s.anonymousContent(file) {
		return fileops.ErrConflict
	}
	if err := unix.Linkat(unix.AT_FDCWD, fdPath, s.private, stageFileName, unix.AT_SYMLINK_FOLLOW); err != nil {
		return err
	}
	defer func() {
		if stagedEntry(s.private, stageFileName, file) {
			_ = unix.Unlinkat(s.private, stageFileName, 0)
		}
	}()
	if err := s.current(ctx); err != nil {
		return err
	}
	if !l.entryCurrent(s.uid, baseline) || !stagedEntry(s.private, stageFileName, file) {
		return fileops.ErrConflict
	}
	return unix.Renameat2(s.private, stageFileName, l.dir, l.name, 0)
}

func stagedEntry(private int, name string, file *os.File) bool {
	var original, entry unix.Stat_t
	return unix.Fstat(int(file.Fd()), &original) == nil &&
		unix.Fstatat(private, name, &entry, unix.AT_SYMLINK_NOFOLLOW) == nil &&
		entry.Mode&unix.S_IFMT == unix.S_IFREG && entry.Nlink == 1 && sameInode(original, entry)
}
