package auth

import (
	"path/filepath"
	"testing"
	"time"
)

func TestMigrationRevisionRequiresCurrentRedeemedTenant(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), "tenant", time.Now)
	checkDenied := func(subject string) {
		t.Helper()
		_, err := store.ActiveRevision(subject)
		requireDenied(t, err)
	}
	checkDenied(testSubject)
	token, _ := issue(t, store, false)
	checkDenied(testSubject)
	nextToken, err := store.ReissuePendingTenant(testSubject)
	requireOK(t, err)
	requireDenied(t, store.Redeem(testSubject, token, testPassword, ""))
	token = nextToken
	requireOK(t, store.Redeem(testSubject, token, testPassword, ""))
	initial, err := store.ActiveRevision(testSubject)
	requireOK(t, err)
	if _, err := store.ReissuePendingTenant(testSubject); err == nil {
		t.Fatal("interrupted handoff replaced redeemed credentials")
	}
	checkDenied("another-subject")

	token, _ = issue(t, store, true)
	checkDenied(testSubject)
	requireOK(t, store.Redeem(testSubject, token, newPassword, ""))
	next, err := store.ActiveRevision(testSubject)
	requireOK(t, err)
	if initial <= 0 || next <= initial {
		t.Fatalf("credential revision after recovery = %d, previously %d", next, initial)
	}
	requireOK(t, store.Disable(testSubject))
	checkDenied(testSubject)
	if _, err := store.ReissuePendingTenant(testSubject); err == nil {
		t.Fatal("interrupted handoff reactivated a disabled account")
	}
}
