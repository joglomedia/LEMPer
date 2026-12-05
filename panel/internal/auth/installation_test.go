package auth

import (
	"path/filepath"
	"testing"
)

func TestInstallationChangePreservesAccountsAndRevokesTransientAccess(t *testing.T) {
	path := filepath.Join(t.TempDir(), "access.db")
	const pass = "fixture_password_for_existing_account"
	first, err := Open(path, "tenant")
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	if err := first.SetInstallationID("first"); err != nil {
		t.Fatal(err)
	}
	activationToken, _, err := first.Issue("active", false)
	if err != nil {
		t.Fatal(err)
	}
	if err := first.Redeem("active", activationToken, pass, ""); err != nil {
		t.Fatal(err)
	}
	session, err := first.Login("active", pass, "")
	if err != nil {
		t.Fatal(err)
	}
	pending, _, err := first.Issue("waiting", false)
	if err != nil {
		t.Fatal(err)
	}
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}

	reopened, err := Open(path, "tenant")
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if err := reopened.SetInstallationID("first"); err != nil {
		t.Fatal(err)
	}
	if _, err := reopened.Session(session); err != nil {
		t.Fatal("ordinary restart invalidated a current session")
	}
	if err := reopened.SetInstallationID("second"); err != nil {
		t.Fatal(err)
	}
	if _, err := reopened.Session(session); err == nil {
		t.Fatal("previous installation session was still valid")
	}
	if err := reopened.Redeem("waiting", pending, pass, ""); err == nil {
		t.Fatal("previous installation invitation could still be redeemed")
	}
	if _, err := reopened.Login("active", pass, ""); err != nil {
		t.Fatal("reinstall invalidated a persistent account password")
	}
	if _, _, err := reopened.Issue("waiting", true); err != nil {
		t.Fatal("reinstall lost the recoverable account")
	}
}
