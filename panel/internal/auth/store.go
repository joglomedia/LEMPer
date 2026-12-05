// Package auth stores panel credentials and sessions for one panel role.
// Callers must separately authorize the subject against the current inventory.
package auth

import (
	"database/sql"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"time"

	_ "modernc.org/sqlite"
)

const (
	inviteLifetime  = 24 * time.Hour
	sessionLifetime = 12 * time.Hour
	adminFreshness  = 10 * time.Minute
	attemptWindow   = 5 * time.Minute
	attemptLimit    = 10
)

var (
	subjectPattern = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	errDenied      = errors.New("credentials invalid or authentication unavailable")
	errStore       = errors.New("authentication store operation failed")
)

const schema = `
CREATE TABLE IF NOT EXISTS store_role (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    role TEXT NOT NULL CHECK (role IN ('tenant', 'admin'))
);
CREATE TABLE IF NOT EXISTS accounts (
    subject TEXT PRIMARY KEY,
    state TEXT NOT NULL CHECK (state IN ('pending', 'active', 'disabled')),
    revision INTEGER NOT NULL DEFAULT 1,
    invite_digest BLOB,
    invite_expires INTEGER NOT NULL DEFAULT 0,
    password_salt BLOB,
    password_hash BLOB,
    totp_secret BLOB,
    totp_step INTEGER NOT NULL DEFAULT -1,
    attempt_count INTEGER NOT NULL DEFAULT 0,
    attempt_until INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS sessions (
    digest BLOB PRIMARY KEY,
    subject TEXT NOT NULL REFERENCES accounts(subject),
    expires INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sessions_subject ON sessions(subject);
CREATE INDEX IF NOT EXISTS sessions_expiry ON sessions(expires);`

type Store struct {
	db   *sql.DB
	role string
	now  func() time.Time
}

// Open creates or opens a private SQLite database for role. The caller owns
// creation and permissions of the enclosing StateDirectory.
func Open(dbPath, role string) (*Store, error) {
	if role != "tenant" && role != "admin" {
		return nil, errors.New("invalid authentication store role")
	}
	if dbPath == "" {
		return nil, errors.New("invalid authentication database path")
	}
	path, err := filepath.Abs(dbPath)
	if err != nil {
		return nil, errors.New("invalid authentication database path")
	}
	if err := privateFile(path); err != nil {
		return nil, err
	}
	// Immediate transactions serialize short read/modify/write operations across
	// both the web service and the operator helper. Password work happens outside.
	dsn := url.URL{Scheme: "file", Path: path}
	options := url.Values{
		"_txlock": {"immediate"},
		"_pragma": {"busy_timeout(5000)", "foreign_keys(ON)", "secure_delete(ON)"},
	}
	dsn.RawQuery = options.Encode()
	db, err := sql.Open("sqlite", dsn.String())
	if err != nil {
		return nil, errStore
	}
	db.SetMaxOpenConns(1)
	s := &Store{db: db, role: role, now: time.Now}
	err = s.write(func(tx *sql.Tx) error {
		if _, err := tx.Exec(schema); err != nil {
			return errStore
		}
		if _, err := tx.Exec(`INSERT INTO store_role (id, role) VALUES (1, ?) ON CONFLICT DO NOTHING`, role); err != nil {
			return errStore
		}
		var dbRole string
		if err := tx.QueryRow(`SELECT role FROM store_role WHERE id = 1`).Scan(&dbRole); err != nil {
			return errStore
		}
		if dbRole != role {
			return errors.New("authentication database belongs to a different role")
		}
		return nil
	})
	if err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func privateFile(path string) error {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err == nil {
		if file.Close() != nil {
			return errStore
		}
		return nil
	}
	if !errors.Is(err, os.ErrExist) {
		return errStore
	}
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		return errors.New("authentication database must be a private regular file")
	}
	return nil
}

func (s *Store) Close() error {
	if err := s.db.Close(); err != nil {
		return errStore
	}
	return nil
}

func (s *Store) write(run func(*sql.Tx) error) error {
	tx, err := s.db.Begin()
	if err != nil {
		return errStore
	}
	defer tx.Rollback()
	if err := run(tx); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return errStore
	}
	return nil
}

func changeOne(result sql.Result, err error, ifMissing error) error {
	if err != nil {
		return errStore
	}
	n, err := result.RowsAffected()
	if err != nil {
		return errStore
	}
	if n != 1 {
		return ifMissing
	}
	return nil
}

func revokeSessions(tx *sql.Tx, subject string) error {
	if _, err := tx.Exec(`DELETE FROM sessions WHERE subject = ?`, subject); err != nil {
		return errStore
	}
	return nil
}

// HasAccount includes unredeemed and disabled accounts. Their subject IDs
// remain reserved even while their hosting enrollment is unpublished.
func (s *Store) HasAccount(subject string) (bool, error) {
	if !subjectPattern.MatchString(subject) {
		return false, errors.New("invalid authentication subject")
	}
	var exists bool
	if err := s.db.QueryRow("SELECT EXISTS(SELECT 1 FROM accounts WHERE subject = ?)", subject).Scan(&exists); err != nil {
		return false, errStore
	}
	return exists, nil
}

// ActiveRevision binds an operator's inspection receipt to redeemed credentials.
// Recovery, disablement and password changes invalidate the recorded revision.
func (s *Store) ActiveRevision(subject string) (int64, error) {
	if s.role != "tenant" || !subjectPattern.MatchString(subject) {
		return 0, errDenied
	}
	var revision int64
	if err := s.db.QueryRow(`SELECT revision FROM accounts WHERE subject = ? AND state = 'active'`, subject).Scan(&revision); err != nil {
		return 0, authReadError(err)
	}
	return revision, nil
}

// Issue creates a pending account. Recovery replaces all credentials for an
// existing account and revokes its sessions, including for a disabled account.
func (s *Store) Issue(subject string, recovery bool) (token, totpSecret string, err error) {
	return s.issue(subject, recovery, false)
}

// ReissuePendingTenant resumes an interrupted migration handoff. A concurrent
// redemption or an operator's disablement must win over a retry.
func (s *Store) ReissuePendingTenant(subject string) (string, error) {
	if s.role != "tenant" {
		return "", errDenied
	}
	token, _, err := s.issue(subject, true, true)
	return token, err
}

func (s *Store) issue(subject string, recovery, pendingOnly bool) (token, totpSecret string, err error) {
	if !subjectPattern.MatchString(subject) {
		return "", "", errors.New("invalid authentication subject")
	}
	token, digest := newToken()
	var secret []byte
	if s.role == "admin" {
		secret = newTOTPSecret()
		totpSecret = totpEncoding.EncodeToString(secret)
	}
	err = s.write(func(tx *sql.Tx) error {
		expires := s.now().Add(inviteLifetime).Unix()
		if !recovery {
			result, err := tx.Exec(`INSERT INTO accounts (subject, state, invite_digest, invite_expires, totp_secret)
VALUES (?, 'pending', ?, ?, ?) ON CONFLICT DO NOTHING`, subject, digest, expires, secret)
			return changeOne(result, err, errors.New("authentication account already exists"))
		}
		result, err := tx.Exec(`UPDATE accounts SET state = 'pending', revision = revision + 1,
    invite_digest = ?, invite_expires = ?, password_salt = NULL, password_hash = NULL,
    totp_secret = ?, totp_step = -1, attempt_count = 0, attempt_until = 0
WHERE subject = ? AND (NOT ? OR state = 'pending')`, digest, expires, secret, subject, pendingOnly)
		if err := changeOne(result, err, errors.New("authentication account does not exist")); err != nil {
			return err
		}
		return revokeSessions(tx, subject)
	})
	if err != nil {
		return "", "", err
	}
	return token, totpSecret, nil
}

// Disable clears the account's current credentials and revokes its sessions.
func (s *Store) Disable(subject string) error {
	if !subjectPattern.MatchString(subject) {
		return errors.New("invalid authentication subject")
	}
	return s.write(func(tx *sql.Tx) error {
		result, err := tx.Exec(`UPDATE accounts SET state = 'disabled', revision = revision + 1,
    invite_digest = NULL, invite_expires = 0, password_salt = NULL, password_hash = NULL,
    totp_secret = NULL, totp_step = -1, attempt_count = 0, attempt_until = 0 WHERE subject = ?`, subject)
		if err := changeOne(result, err, errors.New("authentication account does not exist")); err != nil {
			return err
		}
		return revokeSessions(tx, subject)
	})
}

type credential struct {
	revision      int64
	inviteDigest  []byte
	inviteExpires int64
	salt          []byte
	passwordHash  []byte
	totpSecret    []byte
	totpStep      int64
}

// reserveAttempt charges a fixed window before checking credentials. Only
// enrolled accounts get a counter, and rejected traffic cannot extend a window.
// If a session is supplied, it must be live before the attempt is charged.
func (s *Store) reserveAttempt(subject, state string, session []byte) (credential, error) {
	var c credential
	err := s.write(func(tx *sql.Tx) error {
		now := s.now()
		if session != nil {
			if err := tx.QueryRow(`SELECT subject FROM sessions WHERE digest = ? AND expires > ?`,
				session, now.Unix()).Scan(&subject); err != nil {
				return authReadError(err)
			}
		}
		var count int
		var until int64
		if err := tx.QueryRow(`SELECT revision, invite_digest, invite_expires, password_salt, password_hash,
    totp_secret, totp_step, attempt_count, attempt_until FROM accounts WHERE subject = ? AND state = ?`, subject, state).
			Scan(&c.revision, &c.inviteDigest, &c.inviteExpires, &c.salt, &c.passwordHash, &c.totpSecret, &c.totpStep, &count, &until); err != nil {
			return authReadError(err)
		}
		if until <= now.Unix() {
			count = 0
			until = now.Add(attemptWindow).Unix()
		}
		if count >= attemptLimit {
			return errDenied
		}
		if _, err := tx.Exec(`UPDATE accounts SET attempt_count = ?, attempt_until = ? WHERE subject = ?`,
			count+1, until, subject); err != nil {
			return errStore
		}
		return nil
	})
	return c, err
}

func authReadError(err error) error {
	if errors.Is(err, sql.ErrNoRows) {
		return errDenied
	}
	return errStore
}

// Redeem consumes a pending invitation and enrolls a password. An admin must
// also demonstrate possession of the new TOTP secret.
func (s *Store) Redeem(subject, token, password, otp string) error {
	digest := tokenDigest(token)
	if !subjectPattern.MatchString(subject) || digest == nil || !validNewPassword(password) {
		return errDenied
	}
	if !startPasswordWork() {
		return errDenied
	}
	defer finishPasswordWork()
	c, err := s.reserveAttempt(subject, "pending", nil)
	if err != nil {
		return err
	}
	now := s.now()
	if c.inviteExpires <= now.Unix() || !secretEqual(digest, c.inviteDigest) {
		return errDenied
	}
	step, ok := s.matchOTP(c, otp, now)
	if !ok {
		return errDenied
	}
	salt, hash, err := newPasswordHash(password)
	if err != nil {
		return err
	}
	return s.write(func(tx *sql.Tx) error {
		now := s.now()
		if !s.validStep(step, now) {
			return errDenied
		}
		result, err := tx.Exec(`UPDATE accounts SET state = 'active', revision = revision + 1,
    invite_digest = NULL, invite_expires = 0, password_salt = ?, password_hash = ?, totp_step = ?,
    attempt_count = 0, attempt_until = 0
WHERE subject = ? AND revision = ? AND state = 'pending' AND invite_expires > ?`,
			salt, hash, step, subject, c.revision, now.Unix())
		return changeOne(result, err, errDenied)
	})
}

// Login establishes a session with a fixed absolute expiry. Its transaction
// checks the credential revision again and atomically consumes the admin OTP.
func (s *Store) Login(subject, password, otp string) (string, error) {
	if !subjectPattern.MatchString(subject) || len(password) == 0 || len(password) > maxPasswordBytes {
		return "", errDenied
	}
	if !startPasswordWork() {
		return "", errDenied
	}
	defer finishPasswordWork()
	c, err := s.reserveAttempt(subject, "active", nil)
	if err != nil {
		return "", err
	}
	if err := c.checkPassword(password); err != nil {
		return "", err
	}
	step, ok := s.matchOTP(c, otp, s.now())
	if !ok {
		return "", errDenied
	}
	session, digest := newToken()
	err = s.write(func(tx *sql.Tx) error {
		now := s.now()
		if !s.validStep(step, now) {
			return errDenied
		}
		if s.role == "admin" {
			result, err := tx.Exec(`UPDATE accounts SET totp_step = ?
WHERE subject = ? AND revision = ? AND state = 'active' AND totp_step < ?`, step, subject, c.revision, step)
			if err := changeOne(result, err, errDenied); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(`DELETE FROM sessions WHERE expires <= ?`, now.Unix()); err != nil {
			return errStore
		}
		result, err := tx.Exec(`INSERT INTO sessions (digest, subject, expires)
SELECT ?, subject, ? FROM accounts WHERE subject = ? AND revision = ? AND state = 'active'`,
			digest, now.Add(sessionLifetime).Unix(), subject, c.revision)
		return changeOne(result, err, errDenied)
	})
	if err != nil {
		return "", err
	}
	return session, nil
}

// Session resolves a live session to its enrolled subject.
func (s *Store) Session(session string) (string, error) {
	subject, _, err := s.liveSession(session)
	return subject, err
}

// AdminSession also reports whether the administrator authenticated with MFA
// within the last ten minutes. Admin sessions are issued only by Login after
// TOTP verification, and their absolute expiry is never extended.
func (s *Store) AdminSession(session string) (subject string, fresh bool, err error) {
	if s.role != "admin" {
		return "", false, errDenied
	}
	subject, remaining, err := s.liveSession(session)
	if err != nil {
		return "", false, err
	}
	age := sessionLifetime - remaining
	return subject, age >= 0 && age <= adminFreshness, nil
}

// ConfirmAdminTOTP consumes an unused authenticator code for this live admin
// session. Login and operation confirmations share the account's replay counter.
func (s *Store) ConfirmAdminTOTP(session, otp string) error {
	digest := tokenDigest(session)
	if s.role != "admin" || digest == nil {
		return errDenied
	}
	c, err := s.reserveAttempt("", "active", digest)
	if err != nil {
		return err
	}
	step, ok := s.matchOTP(c, otp, s.now())
	if !ok {
		return errDenied
	}
	return s.write(func(tx *sql.Tx) error {
		now := s.now()
		if !s.validStep(step, now) {
			return errDenied
		}
		result, err := tx.Exec(`UPDATE accounts SET totp_step = ?
WHERE subject = (SELECT subject FROM sessions WHERE digest = ? AND expires > ?)
AND state = 'active' AND revision = ? AND totp_step < ?`, step, digest, now.Unix(), c.revision, step)
		return changeOne(result, err, errDenied)
	})
}

func (s *Store) liveSession(session string) (subject string, remaining time.Duration, err error) {
	digest := tokenDigest(session)
	if digest == nil {
		return "", 0, errDenied
	}
	var expires int64
	if err := s.db.QueryRow(`SELECT s.subject, s.expires FROM sessions AS s JOIN accounts AS a ON a.subject = s.subject
WHERE s.digest = ? AND a.state = 'active'`, digest).Scan(&subject, &expires); err != nil {
		return "", 0, authReadError(err)
	}
	remaining = time.Unix(expires, 0).Sub(s.now())
	if remaining <= 0 {
		return "", 0, errDenied
	}
	return subject, remaining, nil
}

// ChangePassword requires a live session and the current password. It revokes
// every session after changing the password, including the current one.
func (s *Store) ChangePassword(session, currentPassword, newPassword string) error {
	digest := tokenDigest(session)
	if digest == nil || len(currentPassword) == 0 || len(currentPassword) > maxPasswordBytes || !validNewPassword(newPassword) {
		return errDenied
	}
	if !startPasswordWork() {
		return errDenied
	}
	defer finishPasswordWork()
	c, err := s.reserveAttempt("", "active", digest)
	if err != nil {
		return err
	}
	if err := c.checkPassword(currentPassword); err != nil {
		return err
	}
	salt, hash, err := newPasswordHash(newPassword)
	if err != nil {
		return err
	}
	return s.write(func(tx *sql.Tx) error {
		var subject string
		if err := tx.QueryRow(`SELECT subject FROM sessions WHERE digest = ? AND expires > ?`,
			digest, s.now().Unix()).Scan(&subject); err != nil {
			return authReadError(err)
		}
		result, err := tx.Exec(`UPDATE accounts SET revision = revision + 1, password_salt = ?, password_hash = ?
WHERE subject = ? AND revision = ? AND state = 'active'`, salt, hash, subject, c.revision)
		if err := changeOne(result, err, errDenied); err != nil {
			return err
		}
		return revokeSessions(tx, subject)
	})
}

// Logout is idempotent. It removes only the supplied session.
func (s *Store) Logout(session string) error {
	if digest := tokenDigest(session); digest != nil {
		if _, err := s.db.Exec(`DELETE FROM sessions WHERE digest = ?`, digest); err != nil {
			return errStore
		}
	}
	return nil
}
