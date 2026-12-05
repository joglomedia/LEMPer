package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

var (
	errSubjectReserved  = errors.New("panel subject already has an authentication account")
	subjectPattern      = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	installationPattern = regexp.MustCompile(`^[a-f0-9]{64}\n$`)
)

func validRoleSubject(role server.Role, subject string) bool {
	return (role == server.Tenant || role == server.Admin) && subjectPattern.MatchString(subject)
}

func roleIdentity(role server.Role) bool {
	uid, gid := os.Geteuid(), os.Getegid()
	if uid == 0 || gid == 0 || uid != os.Getuid() || gid != os.Getgid() {
		return false
	}
	account, err := user.Lookup("lemper-panel-" + string(role))
	return err == nil && account.Uid == strconv.Itoa(uid) && account.Gid == strconv.Itoa(gid)
}

func openAccess(role server.Role) (*auth.Store, error) {
	if !roleIdentity(role) {
		return nil, errors.New("panel access requires its dedicated service account")
	}
	syscall.Umask(0o077)
	for _, parent := range []string{"/var", "/var/lib"} {
		info, err := os.Lstat(parent)
		if err != nil || !info.IsDir() || info.Mode().Perm()&0o022 != 0 ||
			info.Sys().(*syscall.Stat_t).Uid != 0 {
			return nil, errors.New("panel state parent directory must be trusted")
		}
	}
	dir := "/var/lib/lemper-panel-" + string(role)
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode() != os.ModeDir|0o700 {
		return nil, errors.New("panel state directory must be private")
	}
	owner := info.Sys().(*syscall.Stat_t)
	if owner.Uid != uint32(os.Geteuid()) || owner.Gid != uint32(os.Getegid()) {
		return nil, errors.New("panel state directory has an unexpected owner")
	}

	const currentDirectory = -100 // Linux AT_FDCWD. The path below is absolute.
	lifetime, _, err := openProtectedFile(currentDirectory, "/var/lib/lemper-panel-installation", 0, 0o644)
	if err != nil {
		return nil, errors.New("panel installation state is unavailable")
	}
	defer lifetime.Close()
	id, err := io.ReadAll(io.LimitReader(lifetime, 66))
	if err != nil || !installationPattern.Match(id) {
		return nil, errors.New("panel installation state is invalid")
	}

	db := filepath.Join(dir, "access.db")
	// SQLite may create or remove sidecar files while another process opens the store.
	for _, suffix := range []string{"", "-journal", "-wal", "-shm"} {
		if err := checkStateFile(db + suffix); err != nil {
			return nil, err
		}
	}
	store, err := auth.Open(db, string(role))
	if err != nil {
		return nil, err
	}
	if err := store.SetInstallationID(string(id[:64])); err != nil {
		store.Close()
		return nil, err
	}
	return store, nil
}

func checkStateFile(path string) error {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil || info.Mode() != 0o600 {
		return errors.New("panel state files must be private regular files")
	}
	owner := info.Sys().(*syscall.Stat_t)
	if owner.Uid != uint32(os.Geteuid()) || owner.Gid != uint32(os.Getegid()) || owner.Nlink != 1 {
		return errors.New("panel state file has unexpected ownership or links")
	}
	return nil
}

func manageAccess(operation string, role server.Role, subject string, stdout io.Writer) error {
	if !roleIdentity(role) {
		return errors.New("panel access requires its dedicated service account")
	}
	const credentialFD = 3
	var credentials *os.File
	if operation == "issue" || operation == "recover" || operation == "reissue-pending" {
		var info syscall.Stat_t
		flags, _, errno := syscall.Syscall(syscall.SYS_FCNTL, credentialFD, syscall.F_GETFL, 0)
		if errno != 0 || flags&syscall.O_ACCMODE != syscall.O_WRONLY ||
			syscall.Fstat(credentialFD, &info) != nil || info.Uid != 0 ||
			info.Nlink != 1 || info.Mode != syscall.S_IFREG|0o600 || info.Size != 0 {
			return errors.New("panel access requires a new private operator output file")
		}
		credentials = os.NewFile(credentialFD, "operator output")
		if credentials == nil {
			return errors.New("panel access operator output is unavailable")
		}
		defer credentials.Close()
	}

	store, err := openAccess(role)
	if err != nil {
		return err
	}
	defer store.Close()
	if operation == "active-revision" {
		revision, err := store.ActiveRevision(subject)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(stdout, revision)
		return err
	}
	if operation == "check-unused" {
		exists, err := store.HasAccount(subject)
		if err != nil {
			return err
		}
		if exists {
			return errSubjectReserved
		}
		return nil
	}
	if operation == "disable" {
		return store.Disable(subject)
	}
	if !enrolled(role, subject) {
		return errors.New("panel subject is not enrolled for this role")
	}
	var token, secret string
	if operation == "reissue-pending" {
		token, err = store.ReissuePendingTenant(subject)
	} else {
		token, secret, err = store.Issue(subject, operation == "recover")
	}
	if err != nil {
		return err
	}
	var content strings.Builder
	fmt.Fprintf(&content, "subject=%s\ntoken=%s\n", subject, token)
	if role == server.Admin {
		fmt.Fprintf(&content, "totp_secret=%s\n", secret)
	}
	if _, err := io.WriteString(credentials, content.String()); err != nil {
		return errors.New("could not write panel credentials")
	}
	if err := credentials.Sync(); err != nil {
		return errors.New("could not sync panel credentials")
	}
	return nil
}
