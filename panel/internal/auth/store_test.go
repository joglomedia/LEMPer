package auth

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	testSubject  = "example-account"
	testPassword = "first fixture passphrase"
	newPassword  = "second fixture passphrase"
)

func openStore(t *testing.T, path, role string, now func() time.Time) *Store {
	t.Helper()
	s, err := Open(path, role)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	s.now = now
	t.Cleanup(func() { requireOK(t, s.Close()) })
	return s
}

func requireOK(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func requireDenied(t *testing.T, err error) {
	t.Helper()
	if !errors.Is(err, errDenied) {
		t.Fatalf("expected authentication denial, got %v", err)
	}
}

func TestPreviouslyIssuedSubjectStaysReserved(t *testing.T) {
	s := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), "tenant", time.Now)
	check := func(want bool) {
		t.Helper()
		exists, err := s.HasAccount(testSubject)
		if err != nil || exists != want {
			t.Fatalf("subject exists = %v, want %v; error %v", exists, want, err)
		}
	}
	check(false)
	issue(t, s, false)
	check(true)
	requireOK(t, s.Disable(testSubject))
	check(true)
}

func issue(t *testing.T, s *Store, recover bool) (string, []byte) {
	t.Helper()
	token, secret, err := s.Issue(testSubject, recover)
	requireOK(t, err)
	if tokenDigest(token) == nil {
		t.Fatal("store returned a malformed invitation")
	}
	decoded, err := totpEncoding.DecodeString(secret)
	requireOK(t, err)
	if (s.role == "tenant" && len(decoded) != 0) || (s.role == "admin" && len(decoded) != totpSecretBytes) {
		t.Fatal("unexpected TOTP secret length")
	}
	return token, decoded
}

func login(t *testing.T, s *Store, password, otp string) string {
	t.Helper()
	session, err := s.Login(testSubject, password, otp)
	requireOK(t, err)
	subject, err := s.Session(session)
	requireOK(t, err)
	if subject != testSubject {
		t.Fatal("session resolved to a different subject")
	}
	return session
}

func noSession(t *testing.T, s *Store, token string) {
	t.Helper()
	subject, err := s.Session(token)
	requireDenied(t, err)
	if subject != "" {
		t.Fatal("invalid session resolved to a subject")
	}
}

func TestOpenRoleAndMode(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "access ?#.db")
	if s, err := Open(path, "hosting"); err == nil {
		_ = s.Close()
		t.Fatal("accepted an inventory role as a store role")
	}
	s := openStore(t, path, "tenant", time.Now)
	requireOK(t, s.Close())
	info, err := os.Stat(path)
	requireOK(t, err)
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("database mode = %v", info.Mode().Perm())
	}
	for _, tc := range []struct{ path, role string }{
		{path, "admin"},
		{filepath.Join(dir, "link.db"), "tenant"},
		{filepath.Join(dir, "readable.db"), "tenant"},
		{dir, "tenant"},
	} {
		switch filepath.Base(tc.path) {
		case "link.db":
			requireOK(t, os.Symlink(path, tc.path))
		case "readable.db":
			requireOK(t, os.WriteFile(tc.path, nil, 0o600))
			requireOK(t, os.Chmod(tc.path, 0o644))
		}
		if other, err := Open(tc.path, tc.role); err == nil {
			_ = other.Close()
			t.Fatal("opened a shared, nonregular or wrong-role database")
		}
	}
}

func TestTenantLifecycle(t *testing.T) {
	path := filepath.Join(t.TempDir(), "access.db")
	s := openStore(t, path, "tenant", time.Now)
	if _, _, err := s.Issue(testSubject, true); err == nil {
		t.Fatal("recovered a missing account")
	}
	if _, _, err := s.Issue("../account", false); err == nil {
		t.Fatal("issued an invalid account")
	}
	token, _ := issue(t, s, false)
	if _, _, err := s.Issue(testSubject, false); err == nil {
		t.Fatal("reissued an existing account")
	}
	_, err := s.Login(testSubject, testPassword, "")
	requireDenied(t, err)
	otherToken, _ := newToken()
	requireDenied(t, s.Redeem(testSubject, otherToken, testPassword, ""))
	requireDenied(t, s.Redeem(testSubject, token, "short", ""))
	requireOK(t, s.Redeem(testSubject, token, testPassword, ""))
	requireDenied(t, s.Redeem(testSubject, token, newPassword, ""))
	first := login(t, s, testPassword, "")
	second := login(t, s, testPassword, "")
	requireOK(t, s.Close())
	s = openStore(t, path, "tenant", time.Now)
	subject, err := s.Session(first)
	requireOK(t, err)
	if subject != testSubject {
		t.Fatal("session did not persist")
	}
	requireDenied(t, s.ChangePassword(first, newPassword, newPassword))
	requireOK(t, s.ChangePassword(second, testPassword, newPassword))
	noSession(t, s, first)
	noSession(t, s, second)
	_, err = s.Login(testSubject, testPassword, "")
	requireDenied(t, err)
	first = login(t, s, newPassword, "")
	second = login(t, s, newPassword, "")
	requireOK(t, s.Logout(first))
	requireOK(t, s.Logout(first))
	noSession(t, s, first)
	_, err = s.Session(second)
	requireOK(t, err)
	requireOK(t, s.Disable(testSubject))
	requireOK(t, s.Disable(testSubject))
	noSession(t, s, second)
	_, err = s.Login(testSubject, newPassword, "")
	requireDenied(t, err)
	recovery, _ := issue(t, s, true)
	requireOK(t, s.Redeem(testSubject, recovery, testPassword, ""))
	login(t, s, testPassword, "")
}

func TestPersistenceStoresDigestsAndIndependentSalts(t *testing.T) {
	s := openStore(t, filepath.Join(t.TempDir(), "access.db"), "tenant", time.Now)
	token, _ := issue(t, s, false)
	var invite []byte
	requireOK(t, s.db.QueryRow(`SELECT invite_digest FROM accounts WHERE subject = ?`, testSubject).Scan(&invite))
	if !bytes.Equal(invite, tokenDigest(token)) {
		t.Fatal("invitation digest is missing")
	}
	requireOK(t, s.Redeem(testSubject, token, testPassword, ""))
	session := login(t, s, testPassword, "")
	other, _, err := s.Issue("second-account", false)
	requireOK(t, err)
	requireOK(t, s.Redeem("second-account", other, testPassword, ""))
	var salt, hash, otherSalt, otherHash, storedSession []byte
	requireOK(t, s.db.QueryRow(`SELECT invite_digest, password_salt, password_hash FROM accounts WHERE subject = ?`, testSubject).
		Scan(&invite, &salt, &hash))
	requireOK(t, s.db.QueryRow(`SELECT password_salt, password_hash FROM accounts WHERE subject = 'second-account'`).Scan(&otherSalt, &otherHash))
	requireOK(t, s.db.QueryRow(`SELECT digest FROM sessions WHERE subject = ?`, testSubject).Scan(&storedSession))
	if invite != nil || len(salt) != passwordSaltBytes || len(hash) != 32 || bytes.Equal(salt, otherSalt) || bytes.Equal(hash, otherHash) {
		t.Fatal("expected cleared invitation and distinct salted password hashes")
	}
	if !bytes.Equal(storedSession, tokenDigest(session)) {
		t.Fatal("session digest is missing")
	}
}

func TestPasswordUnicodeBoundaries(t *testing.T) {
	s := openStore(t, filepath.Join(t.TempDir(), "access.db"), "tenant", time.Now)
	token, _ := issue(t, s, false)
	requireDenied(t, s.Redeem(testSubject, token, strings.Repeat("é", 11), ""))
	requireDenied(t, s.Redeem(testSubject, token, "invalid-utf8-\xff", ""))
	password := strings.Repeat("é", 12)
	requireOK(t, s.Redeem(testSubject, token, password, ""))
	session := login(t, s, password, "")
	maximum := strings.Repeat("é", 512)
	requireDenied(t, s.ChangePassword(session, password, maximum+"a"))
	requireOK(t, s.ChangePassword(session, password, maximum))
	login(t, s, maximum, "")
}

func TestFixedInvitationAndSessionExpiry(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	path := filepath.Join(t.TempDir(), "access.db")
	s := openStore(t, path, "tenant", func() time.Time { return now })
	token, _ := issue(t, s, false)
	now = now.Add(inviteLifetime)
	requireDenied(t, s.Redeem(testSubject, token, testPassword, ""))
	next, _ := issue(t, s, true)
	requireDenied(t, s.Redeem(testSubject, token, testPassword, ""))
	requireOK(t, s.Redeem(testSubject, next, testPassword, ""))
	session := login(t, s, testPassword, "")
	now = now.Add(sessionLifetime - time.Second)
	_, err := s.Session(session)
	requireOK(t, err)
	now = now.Add(time.Second)
	noSession(t, s, session)
	requireDenied(t, s.ChangePassword(session, testPassword, newPassword))
	login(t, s, testPassword, "")
	var count int
	requireOK(t, s.db.QueryRow(`SELECT count(*) FROM sessions`).Scan(&count))
	if count != 1 {
		t.Fatal("new login did not prune expired sessions")
	}
}

func TestAttemptBudgetPersistsAndHasFixedWindow(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	clock := func() time.Time { return now }
	path := filepath.Join(t.TempDir(), "access.db")
	s := openStore(t, path, "tenant", clock)
	token, _ := issue(t, s, false)
	wrong, _ := newToken()
	for range attemptLimit {
		requireDenied(t, s.Redeem(testSubject, wrong, testPassword, ""))
		requireDenied(t, s.Redeem("unknown-account", wrong, testPassword, ""))
	}
	requireOK(t, s.Close())
	s = openStore(t, path, "tenant", clock)
	now = now.Add(attemptWindow - time.Second)
	requireDenied(t, s.Redeem(testSubject, token, testPassword, ""))
	now = now.Add(time.Second)
	requireOK(t, s.Redeem(testSubject, token, testPassword, ""))
	var count int
	requireOK(t, s.db.QueryRow(`SELECT count(*) FROM accounts`).Scan(&count))
	if count != 1 {
		t.Fatal("attempts for unknown subjects created database records")
	}
}

func codeAt(secret []byte, now time.Time) string {
	code := totp(secret, now.Unix()/totpPeriod)
	return string(code[:])
}

func TestAdminSessionFreshness(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	clock := func() time.Time { return now }
	dir := t.TempDir()
	admin := openStore(t, filepath.Join(dir, "admin.db"), "admin", clock)
	invite, secret := issue(t, admin, false)
	redeemCode := codeAt(secret, now)
	requireOK(t, admin.Redeem(testSubject, invite, testPassword, redeemCode))
	for {
		now = now.Add(2 * totpPeriod * time.Second)
		if codeAt(secret, now) != redeemCode {
			break
		}
	}
	token := login(t, admin, testPassword, codeAt(secret, now))
	loggedIn := now
	for _, tc := range []struct {
		age   time.Duration
		fresh bool
	}{
		{-time.Second, false},
		{0, true},
		{10 * time.Minute, true},
		{10*time.Minute + time.Nanosecond, false},
		{sessionLifetime - time.Second, false},
	} {
		now = loggedIn.Add(tc.age)
		subject, fresh, err := admin.AdminSession(token)
		requireOK(t, err)
		if subject != testSubject || fresh != tc.fresh {
			t.Errorf("at age %v: subject = %q, fresh = %v", tc.age, subject, fresh)
		}
	}
	now = loggedIn.Add(sessionLifetime)
	_, _, err := admin.AdminSession(token)
	requireDenied(t, err)
	now = loggedIn
	requireOK(t, admin.Disable(testSubject))
	_, _, err = admin.AdminSession(token)
	requireDenied(t, err)

	tenant := openStore(t, filepath.Join(dir, "tenant.db"), "tenant", clock)
	invite, _ = issue(t, tenant, false)
	requireOK(t, tenant.Redeem(testSubject, invite, testPassword, ""))
	token = login(t, tenant, testPassword, "")
	_, _, err = tenant.AdminSession(token)
	requireDenied(t, err)
}

func TestAdminMFAAndRecovery(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	clock := func() time.Time { return now }
	path := filepath.Join(t.TempDir(), "access.db")
	s := openStore(t, path, "admin", clock)
	token, secret := issue(t, s, false)
	requireDenied(t, s.Redeem(testSubject, token, testPassword, ""))
	redeemCode := codeAt(secret, now)
	requireOK(t, s.Redeem(testSubject, token, testPassword, redeemCode))
	requireOK(t, s.Close())
	s = openStore(t, path, "admin", clock)
	_, err := s.Login(testSubject, testPassword, redeemCode)
	requireDenied(t, err)
	now = now.Add(2 * totpPeriod * time.Second)
	_, err = s.Login(testSubject, testPassword, "")
	requireDenied(t, err)
	// Choose a later code that differs from the consumed redemption code.
	for codeAt(secret, now) == redeemCode {
		now = now.Add(totpPeriod * time.Second)
	}
	first := login(t, s, testPassword, codeAt(secret, now))
	_, err = s.Login(testSubject, testPassword, codeAt(secret, now))
	requireDenied(t, err)
	recovery, replacement := issue(t, s, true)
	if recovery == token || bytes.Equal(secret, replacement) {
		t.Fatal("recovery reused authentication material")
	}
	noSession(t, s, first)
	for codeAt(secret, now) == codeAt(replacement, now.Add(-totpPeriod*time.Second)) ||
		codeAt(secret, now) == codeAt(replacement, now) ||
		codeAt(secret, now) == codeAt(replacement, now.Add(totpPeriod*time.Second)) {
		now = now.Add(totpPeriod * time.Second)
	}
	requireDenied(t, s.Redeem(testSubject, recovery, newPassword, codeAt(secret, now)))
	requireOK(t, s.Redeem(testSubject, recovery, newPassword, codeAt(replacement, now)))
	now = now.Add(2 * totpPeriod * time.Second)
	_, err = s.Login(testSubject, testPassword, codeAt(replacement, now))
	requireDenied(t, err)
	login(t, s, newPassword, codeAt(replacement, now))
}

func raceOperations(left, right func() error) (error, error) {
	start := make(chan struct{})
	results := make(chan error, 2)
	for _, operation := range []func() error{left, right} {
		go func() {
			<-start
			results <- operation()
		}()
	}
	close(start)
	return <-results, <-results
}

func requireOneSuccess(t *testing.T, first, second error) {
	t.Helper()
	if first != nil && second != nil || first == nil && second == nil {
		t.Fatalf("expected exactly one success, got %v and %v", first, second)
	}
	if first == nil {
		requireDenied(t, second)
	} else {
		requireDenied(t, first)
	}
}

func TestConcurrentRedeemAndAdminLogin(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	clock := func() time.Time { return now }
	path := filepath.Join(t.TempDir(), "access.db")
	s, peer := openStore(t, path, "admin", clock), openStore(t, path, "admin", clock)
	token, secret := issue(t, s, false)
	first, second := raceOperations(
		func() error { return s.Redeem(testSubject, token, testPassword, codeAt(secret, now)) },
		func() error { return peer.Redeem(testSubject, token, testPassword, codeAt(secret, now)) },
	)
	requireOneSuccess(t, first, second)
	now = now.Add(2 * totpPeriod * time.Second)
	first, second = raceOperations(
		func() error { _, err := s.Login(testSubject, testPassword, codeAt(secret, now)); return err },
		func() error { _, err := peer.Login(testSubject, testPassword, codeAt(secret, now)); return err },
	)
	requireOneSuccess(t, first, second)
	var count int
	requireOK(t, s.db.QueryRow(`SELECT count(*) FROM sessions`).Scan(&count))
	if count != 1 {
		t.Fatal("concurrent replay persisted more than one session")
	}
}

func TestConcurrentPasswordChanges(t *testing.T) {
	path := filepath.Join(t.TempDir(), "access.db")
	s, peer := openStore(t, path, "tenant", time.Now), openStore(t, path, "tenant", time.Now)
	token, _ := issue(t, s, false)
	requireOK(t, s.Redeem(testSubject, token, testPassword, ""))
	a, b := login(t, s, testPassword, ""), login(t, peer, testPassword, "")
	first, second := raceOperations(
		func() error { return s.ChangePassword(a, testPassword, newPassword) },
		func() error { return peer.ChangePassword(b, testPassword, newPassword) },
	)
	requireOneSuccess(t, first, second)
	noSession(t, s, a)
	noSession(t, peer, b)
	login(t, s, newPassword, "")
}

func TestAdminConfirmationSharesReplayCounterAndAttemptBudget(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	clock := func() time.Time { return now }
	path := filepath.Join(t.TempDir(), "access.db")
	s, peer := openStore(t, path, "admin", clock), openStore(t, path, "admin", clock)
	invite, secret := issue(t, s, false)
	requireOK(t, s.Redeem(testSubject, invite, testPassword, codeAt(secret, now)))
	now = now.Add(time.Minute)
	token := login(t, s, testPassword, codeAt(secret, now))
	now = now.Add(time.Minute)
	code := codeAt(secret, now)
	first, second := raceOperations(
		func() error { return s.ConfirmAdminTOTP(token, code) },
		func() error { return peer.ConfirmAdminTOTP(token, code) },
	)
	requireOneSuccess(t, first, second)
	_, err := s.Login(testSubject, testPassword, code)
	requireDenied(t, err)
	now = now.Add(attemptWindow)
	for range attemptLimit {
		requireDenied(t, s.ConfirmAdminTOTP(token, "wrong!"))
	}
	requireDenied(t, peer.ConfirmAdminTOTP(token, codeAt(secret, now)))
	now = now.Add(attemptWindow)
	requireOK(t, s.ConfirmAdminTOTP(token, codeAt(secret, now)))
	requireOK(t, s.Logout(token))
	now = now.Add(time.Minute)
	requireDenied(t, s.ConfirmAdminTOTP(token, codeAt(secret, now)))
}

// pauseAttempt stops the next attempt after it reads the account and commits
// its throttle reservation, so the operator can update the account first.
func pauseAttempt(t *testing.T, s *Store, operation func() error) (resume chan struct{}, done chan error) {
	t.Helper()
	read, resume := make(chan struct{}), make(chan struct{})
	calls := 0
	s.now = func() time.Time {
		calls++
		if calls == 2 {
			close(read)
			<-resume
		}
		return time.Now()
	}
	done = make(chan error, 1)
	go func() { done <- operation() }()
	select {
	case <-read:
	case err := <-done:
		t.Fatalf("attempt exited before synchronization: %v", err)
	case <-time.After(10 * time.Second):
		close(resume)
		t.Fatal("attempt failed to reach synchronization point")
	}
	return resume, done
}

func TestDisableDuringLogin(t *testing.T) {
	path := filepath.Join(t.TempDir(), "access.db")
	s, operator := openStore(t, path, "tenant", time.Now), openStore(t, path, "tenant", time.Now)
	token, _ := issue(t, s, false)
	requireOK(t, s.Redeem(testSubject, token, testPassword, ""))
	initial := login(t, s, testPassword, "")
	resume, done := pauseAttempt(t, s, func() error {
		_, err := s.Login(testSubject, testPassword, "")
		return err
	})
	err := operator.Disable(testSubject)
	close(resume)
	requireOK(t, err)
	requireDenied(t, <-done)
	noSession(t, s, initial)
}

func TestRecoveryDuringRedemption(t *testing.T) {
	path := filepath.Join(t.TempDir(), "access.db")
	s, operator := openStore(t, path, "tenant", time.Now), openStore(t, path, "tenant", time.Now)
	token, _ := issue(t, s, false)
	resume, done := pauseAttempt(t, s, func() error {
		return s.Redeem(testSubject, token, testPassword, "")
	})
	recovery, _, err := operator.Issue(testSubject, true)
	close(resume)
	requireOK(t, err)
	requireDenied(t, <-done)
	requireOK(t, s.Redeem(testSubject, recovery, newPassword, ""))
	login(t, s, newPassword, "")
}

func TestTOTPVectors(t *testing.T) {
	// RFC 6238 Appendix B, SHA-1. The six-digit profile retains the last six
	// decimal digits of the published eight-digit vectors.
	secret := []byte("12345678901234567890")
	for _, v := range []struct {
		unix int64
		code string
	}{
		{59, "287082"},
		{1111111109, "081804"},
		{1111111111, "050471"},
		{1234567890, "005924"},
		{2000000000, "279037"},
		{20000000000, "353130"},
	} {
		if codeAt(secret, time.Unix(v.unix, 0)) != v.code {
			t.Errorf("TOTP failed RFC 6238 vector at Unix time %d", v.unix)
		}
	}
}
