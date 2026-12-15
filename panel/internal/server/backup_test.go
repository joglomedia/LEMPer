package server

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

const sitesRoute = "/sites"

var backupFirst = strings.Repeat("a", 64)
var backupSecond = strings.Repeat("b", 64)

type testBackup struct {
	restore func(backupjobs.RestoreRequest) (backupjobs.RestoreResult, error)
}

func (b testBackup) BackupRestore(_ context.Context, input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
	return b.restore(input)
}

func backupHandler(t *testing.T, store *auth.Store, enrolled func(string) bool, hosting Hosting, backend backupjobs.Backend) http.Handler {
	t.Helper()
	h, err := NewHostingBackupHandler(store, enrolled, hosting, nil, nil, nil, nil, nil, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func backupSite() []Site {
	return []Site{{ID: "site-one", Name: "shared.test", Generation: 2, ReadBackup: true, RestoreBackup: true,
		Backup: &inventory.SiteBackup{BackedUpAt: time.Unix(1700000000, 0).UTC(),
			VerifiedAt: time.Unix(1700000010, 0).UTC(), Restorable: true,
			RecoveryPoints: []inventory.SiteRecoveryPoint{
				{Snapshot: backupFirst, BackedUpAt: time.Unix(1700000000, 0).UTC(),
					VerifiedAt: time.Unix(1700000010, 0).UTC()},
				{Snapshot: backupSecond, BackedUpAt: time.Unix(1690000000, 0).UTC(),
					VerifiedAt: time.Unix(1690000010, 0).UTC()},
			}}}}
}

func reviewedBackupRestore(t *testing.T, h http.Handler, session *http.Cookie) (url.Values, *http.Cookie) {
	return reviewedBackupRestoreAt(t, h, session, "")
}

func reviewedBackupRestoreAt(t *testing.T, h http.Handler, session *http.Cookie, snapshot string) (url.Values, *http.Cookie) {
	t.Helper()
	page := getAccess(h, sitesRoute, session)
	requireResponse(t, page, http.StatusOK, "Restore a verified backup", "shared.test", `action="/backup/restore"`)
	body := page.Body.String()
	start := strings.Index(body, `action="/backup/restore"`)
	if snapshot != "" {
		marker := `name="snapshot" value="` + snapshot + `"`
		at := strings.Index(body, marker)
		if at < 0 {
			t.Fatalf("restore page did not offer snapshot %s", snapshot)
		}
		start = strings.LastIndex(body[:at], `action="/backup/restore"`)
	}
	if start < 0 || start >= len(body) {
		t.Fatal("restore form was incomplete")
	}
	end := strings.Index(body[start:], "</form>")
	if end < 0 {
		t.Fatal("restore form was incomplete")
	}
	body = body[start : start+end]
	form := url.Values{}
	for _, name := range []string{"csrf", "site", "generation", "request_id", "snapshot"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(body)
		if len(field) != 2 {
			t.Fatalf("restore form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form, responseCookie(t, page, Tenant, "csrf")
}

func submitBackupRestore(h http.Handler, form url.Values, csrf *http.Cookie, session *http.Cookie) *httptest.ResponseRecorder {
	return sendAccess(h, formRequest("/backup/restore", form.Encode()), session, csrf)
}

func TestBackupRestoreStagesVerifiedFilesOnce(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var reviewed backupjobs.RestoreRequest
	calls := 0
	backend := testBackup{restore: func(input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
		calls++
		reviewed = input
		return backupjobs.RestoreResult{Site: input.Site, Domain: "shared.test", RequestID: input.RequestID,
			State: "applied", Snapshot: input.Snapshot, BackedUpAt: 1700000000, VerifiedAt: 1700000010,
			Files: 4, Bytes: 8192, Staging: strings.Repeat("c", 64) + "/" + input.RequestID}, nil
	}}
	hosting := &testHosting{sites: func(string) ([]Site, *Quota, error) { return backupSite(), nil, nil }}
	h := backupHandler(t, store, func(string) bool { return true }, hosting, backend)
	requireResponse(t, getAccess(h, sitesRoute, session), http.StatusOK,
		`name="snapshot" value="`+backupFirst+`"`, `name="snapshot" value="`+backupSecond+`"`)
	form, nonce := reviewedBackupRestore(t, h, session)
	w := submitBackupRestore(h, form, nonce, session)
	requireResponse(t, w, http.StatusOK, "Backup staged for review", "shared.test",
		"2023-11-14 22:13:20 UTC", "4 / 8192", reviewed.RequestID,
		"root-protected staging", "Live files were not changed")
	if reviewed.Subject != customerID || reviewed.Site != "site-one" || reviewed.Generation != 2 ||
		reviewed.RequestID == "" || reviewed.Snapshot != backupFirst {
		t.Fatalf("unexpected restore %+v", reviewed)
	}
	if calls != 1 {
		t.Fatalf("restore called %d times, want 1", calls)
	}
}

func TestBackupRestoreFailuresAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var failure error
	backend := testBackup{restore: func(input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
		return backupjobs.RestoreResult{Site: input.Site, Domain: "shared.test", RequestID: input.RequestID,
			State: "applied", Snapshot: input.Snapshot, BackedUpAt: 1700000000, VerifiedAt: 1700000010,
			Files: 1, Bytes: 10, Staging: strings.Repeat("c", 64) + "/" + input.RequestID}, failure
	}}
	hosting := &testHosting{sites: func(string) ([]Site, *Quota, error) { return backupSite(), nil, nil }}
	h := backupHandler(t, store, func(string) bool { return true }, hosting, backend)
	form, nonce := reviewedBackupRestore(t, h, session)
	failure = backupjobs.ErrUnavailable
	pending := submitBackupRestore(h, form, nonce, session)
	requireResponse(t, pending, http.StatusServiceUnavailable, "Retry this restore", "Retry backup restore")
	if regexp.MustCompile(`name="request_id" value="`+regexp.QuoteMeta(form.Get("request_id"))+`"`).FindString(pending.Body.String()) == "" {
		t.Fatal("restore retry did not retain the request ID")
	}
	if regexp.MustCompile(`name="snapshot" value="`+regexp.QuoteMeta(backupFirst)+`"`).FindString(pending.Body.String()) == "" {
		t.Fatal("restore retry did not retain the selected snapshot")
	}
	failure = nil
	requireResponse(t, submitBackupRestore(h, form, nonce, session), http.StatusOK, "Backup staged for review")
	for _, tc := range []struct {
		status  int
		failure error
		message string
	}{
		{http.StatusForbidden, backupjobs.ErrDenied, "not available to this site"},
		{http.StatusConflict, backupjobs.ErrConflict, "verified backup is no longer available"},
		{http.StatusUnprocessableEntity, backupjobs.ErrCapacity, "exceed the plan quota"},
		{http.StatusTooManyRequests, backupjobs.ErrBusy, "in progress"},
	} {
		failure = tc.failure
		requireResponse(t, submitBackupRestore(h, form, nonce, session), tc.status, tc.message)
	}
	failure = nil
	tampered := cloneValues(form)
	tampered.Set("snapshot", backupSecond)
	requireResponse(t, submitBackupRestore(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("site", "site-two")
	requireResponse(t, submitBackupRestore(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("generation", "02")
	requireResponse(t, submitBackupRestore(h, tampered, nonce, session), http.StatusForbidden)
	tampered = cloneValues(form)
	tampered.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, submitBackupRestore(h, tampered, nonce, session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/backup/restore", session), http.StatusMethodNotAllowed)
}

func TestBackupRestoreSelectsReviewedRecoveryPoint(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var reviewed backupjobs.RestoreRequest
	backend := testBackup{restore: func(input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
		reviewed = input
		return backupjobs.RestoreResult{Site: input.Site, Domain: "shared.test", RequestID: input.RequestID,
			State: "applied", Snapshot: input.Snapshot, BackedUpAt: 1690000000, VerifiedAt: 1690000010,
			Files: 2, Bytes: 4096, Staging: strings.Repeat("c", 64) + "/" + input.RequestID}, nil
	}}
	hosting := &testHosting{sites: func(string) ([]Site, *Quota, error) { return backupSite(), nil, nil }}
	h := backupHandler(t, store, func(string) bool { return true }, hosting, backend)
	form, nonce := reviewedBackupRestoreAt(t, h, session, backupSecond)
	requireResponse(t, submitBackupRestore(h, form, nonce, session), http.StatusOK, "Backup staged for review")
	if reviewed.Snapshot != backupSecond {
		t.Fatalf("restore selected snapshot %q", reviewed.Snapshot)
	}
}

func TestBackupRestoreRequiresCurrentRestorableEvidence(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	calls := 0
	backend := testBackup{restore: func(input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
		calls++
		return backupjobs.RestoreResult{}, nil
	}}
	for _, sites := range [][]Site{
		{{ID: "site-one", Name: "shared.test", Generation: 2, ReadBackup: true, RestoreBackup: true}},
		{{ID: "site-one", Name: "shared.test", Generation: 2, ReadBackup: true, RestoreBackup: true,
			Backup: &inventory.SiteBackup{BackedUpAt: time.Unix(1700000000, 0).UTC(),
				VerifiedAt: time.Unix(1700000010, 0).UTC()}}},
	} {
		hosting := &testHosting{sites: func(string) ([]Site, *Quota, error) { return sites, nil, nil }}
		h := backupHandler(t, store, func(string) bool { return true }, hosting, backend)
		page := getAccess(h, sitesRoute, session)
		requireResponse(t, page, http.StatusOK, "Last verified site backup")
		if strings.Contains(page.Body.String(), `action="/backup/restore"`) {
			t.Fatal("restore was offered without a restorable verified backup")
		}
	}
	if calls != 0 {
		t.Fatal("restore backend ran without a reviewed form")
	}
}
