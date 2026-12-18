package databasejobs

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
	"golang.org/x/sys/unix"
)

// ExportRoot holds staged tenant archives outside every tenant-readable root.
const ExportRoot = "/var/lib/lemper-panel-exports"

var errArchive = errors.New("database export archive unavailable")

// OpenArchive opens one archived export for verified streaming. The caller
// still owns closing the file.
func OpenArchive(stagingPath, wantDigest string, wantBytes int64) (*os.File, error) {
	return OpenArchiveAt(ExportRoot, stagingPath, wantDigest, wantBytes)
}

// OpenArchiveAt is the testable form of OpenArchive. Every path component is
// checked before the final no-follow open, and the digest is verified before
// any bytes are returned to a response.
func OpenArchiveAt(root, stagingPath, wantDigest string, wantBytes int64) (*os.File, error) {
	if !staging.MatchString(stagingPath) || !digest.MatchString(wantDigest) ||
		wantBytes <= 0 || wantBytes > 9007199254740991 ||
		!filepath.IsAbs(root) || filepath.Clean(root) != root || !gateway.TrustedDirectories(root) {
		return nil, errArchive
	}
	path := filepath.Join(root, stagingPath)
	parent := filepath.Dir(path)
	parentInfo, err := os.Lstat(parent)
	if err != nil {
		return nil, errArchive
	}
	parentOwner, ownerOK := parentInfo.Sys().(*syscall.Stat_t)
	if !ownerOK || !parentInfo.IsDir() || parentInfo.Mode().Perm() != 0o700 ||
		parentOwner.Uid != 0 || !gateway.TrustedDirectories(parent) {
		return nil, errArchive
	}
	file, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, errArchive
	}
	closeWithError := func() (*os.File, error) {
		file.Close()
		return nil, errArchive
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0o600 || info.Size() != wantBytes {
		return closeWithError()
	}
	owner, ok := info.Sys().(*syscall.Stat_t)
	if !ok || owner.Uid != 0 || owner.Gid != 0 || owner.Nlink != 1 {
		return closeWithError()
	}
	hash := sha256.New()
	if _, err := io.CopyN(hash, file, wantBytes); err != nil || hex.EncodeToString(hash.Sum(nil)) != wantDigest {
		return closeWithError()
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return closeWithError()
	}
	return file, nil
}
