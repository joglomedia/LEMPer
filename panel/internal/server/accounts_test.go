package server

import (
	"context"
	"database/sql"
	"fmt"
	"net/http"
	"net/url"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

const accountApplyPath = "/accounts/apply"

type testAccountBackend struct {
	catalog func(string) (accountjobs.Catalog, error)
	apply   func(accountjobs.Submission) (accountjobs.Result, error)
}

func (b testAccountBackend) Catalog(_ context.Context, actor string) (accountjobs.Catalog, error) {
	return b.catalog(actor)
}

func (b testAccountBackend) Apply(_ context.Context, input accountjobs.Submission) (accountjobs.Result, error) {
	return b.apply(input)
}

func accountsHandler(t *testing.T, store *auth.Store, enrolled func(string) bool, b testAccountBackend) http.Handler {
	t.Helper()
	h, err := NewAdminAccountsHandler(store, enrolled, func(string) (*inventory.AdminDashboard, error) {
		return nil, fmt.Errorf("health.read is denied")
	}, nil, b)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func accountCatalog() accountjobs.Catalog {
	return accountjobs.Catalog{
		Plans: []accountjobs.Plan{{Name: "basic", DiskHardKiB: 2048, InodeHard: 100}},
		Accounts: []accountjobs.Account{{Subject: customerID, Login: "customer", Domain: "customer.test",
			Plan: "basic", State: "active", Revision: strings.Repeat("b", 32)}},
	}
}

func accountForm(request string) url.Values {
	return url.Values{"request_id": {request}, "operation": {"onboard"}, "subject": {"new-customer"},
		"login": {"newcustomer"}, "domain": {"newcustomer.test"}, "plan": {"basic"}, "revision": {""}}
}

func TestAccountsAdminCatalogAndRevocation(t *testing.T) {
	dir := t.TempDir()
	adminStore := openStore(t, filepath.Join(dir, "admin.db"), Admin)
	session := stackSession(t, adminStore, Admin)
	tenantStore := openStore(t, filepath.Join(dir, "tenant.db"), Tenant)
	tenantSession := stackSession(t, tenantStore, Tenant)
	tenant := accessFor(t, Tenant, tenantStore, func(string) bool { return true })
	available := true
	var catalogErr error
	reads := 0
	h := accountsHandler(t, adminStore, func(actor string) bool { return available && actor == operatorID }, testAccountBackend{
		catalog: func(actor string) (accountjobs.Catalog, error) {
			if actor != operatorID {
				t.Fatalf("expected session actor, got %s", actor)
			}
			reads++
			return accountCatalog(), catalogErr
		},
	})
	requireResponse(t, getAccess(tenant, "/accounts", tenantSession), http.StatusNotFound)
	requireResponse(t, sendAccess(tenant, formRequest(accountApplyPath, ""), tenantSession), http.StatusNotFound)
	requireRedirect(t, getAccess(h, "/accounts"), "/login")
	requireRedirect(t, getAccess(h, "/accounts", tenantSession), "/login")
	requireResponse(t, getAccess(h, "/accounts?", session), http.StatusBadRequest)
	requireResponse(t, getAccess(h, accountApplyPath, session), http.StatusMethodNotAllowed)
	if reads != 0 {
		t.Fatal("invalid or unsigned catalog request reached the backend")
	}
	requireResponse(t, getAccess(h, "/", session), http.StatusOK, `href="/accounts">Manage hosting accounts`)
	requireResponse(t, getAccess(h, "/stack", session), http.StatusForbidden)
	page := getAccess(h, "/accounts", session)
	requireResponse(t, page, http.StatusOK, `data-account-operation="onboard"`, `data-account-operation="plan"`,
		`data-account-operation="offboard"`, `type="checkbox" name="operation" value="offboard" required`,
		"customer.test", "2048 KiB disk", "100 inodes", "It keeps the site, mail, files, and quota.")
	if page.Header().Get("Cache-Control") != "no-store" || page.Header().Get("Referrer-Policy") != "no-referrer" {
		t.Fatal("catalog response lacks privacy headers")
	}
	catalogErr = accountjobs.ErrDenied
	requireResponse(t, getAccess(h, "/accounts", session), http.StatusForbidden)
	available = false
	requireResponse(t, getAccess(h, "/accounts", session), http.StatusForbidden)
	if reads != 2 {
		t.Fatalf("revoked enrollment exercised the backend, catalog read count %d", reads)
	}
	if err := adminStore.Disable(operatorID); err != nil {
		t.Fatal(err)
	}
	requireRedirect(t, getAccess(h, "/accounts", session), "/login")
}

func TestAccountsPendingResumeAndInvitation(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	catalog := accountCatalog()
	token := strings.Repeat("A", 43)
	var received []accountjobs.Submission
	var applyErr error
	result := accountjobs.Result{Subject: "new-customer", State: "pending", Stage: "publish"}
	h := accountsHandler(t, store, func(string) bool { return true }, testAccountBackend{
		catalog: func(string) (accountjobs.Catalog, error) { return catalog, nil },
		apply: func(input accountjobs.Submission) (accountjobs.Result, error) {
			received = append(received, input)
			return result, applyErr
		},
	})
	page := getAccess(h, "/accounts", session)
	csrf := responseCookie(t, page, Admin, "csrf")
	match := tlsHiddenRequest.FindStringSubmatch(page.Body.String())
	if len(match) != 2 {
		t.Fatal("catalog omitted the onboarding request ID")
	}
	form := accountForm(match[1])
	w := postAccess(h, accountApplyPath, form, csrf, session)
	requireResponse(t, w, http.StatusAccepted, `id="account-result" data-state="pending" data-stage="publish"`,
		`data-account-retry`, `name="request_id" value="`+match[1]+`"`, `name="login" value="newcustomer"`, `name="revision" value=""`)
	if len(received) != 1 || received[0].Actor != operatorID || received[0].Subject != "new-customer" {
		t.Fatal("backend did not receive the session actor and requested subject")
	}
	input := received[0]
	catalog.Accounts = append(catalog.Accounts, accountjobs.Account{Subject: input.Subject, Login: input.Login, Domain: input.Domain,
		Plan: input.Plan, State: "pending", Revision: input.RequestID, Resume: &input})
	resumed := getAccess(h, "/accounts", session)
	newCSRF := responseCookie(t, resumed, Admin, "csrf")
	requireResponse(t, resumed, http.StatusOK, `data-account-operation="onboard" data-account-subject="new-customer" data-account-retry`,
		`name="request_id" value="`+match[1]+`"`, `name="csrf" value="`+newCSRF.Value+`"`)
	if newCSRF.Value == csrf.Value || len(received) != 1 || strings.Contains(resumed.Body.String(), token) {
		t.Fatal("GET did not rebuild a private, explicit retry")
	}
	applyErr = accountjobs.ErrBusy
	requireResponse(t, postAccess(h, accountApplyPath, form, newCSRF, session), http.StatusServiceUnavailable,
		`data-account-retry`, `name="request_id" value="`+match[1]+`"`)
	applyErr = nil
	result.State, result.Stage, result.Invitation = "complete", "complete", token
	done := postAccess(h, accountApplyPath, form, newCSRF, session)
	requireResponse(t, done, http.StatusOK, `id="account-invitation">`+token+`</code>`)
	if done.Header().Get("Cache-Control") != "no-store" || done.Header().Get("Referrer-Policy") != "no-referrer" ||
		strings.Contains(done.Body.String(), "data-account-retry") || strings.Contains(done.Header().Get("Location"), token) ||
		len(received) != 3 || received[1] != input || received[2] != input {
		t.Fatal("completion did not use the immutable submission and private response")
	}
	result.Invitation = ""
	requireResponse(t, postAccess(h, accountApplyPath, form, newCSRF, session), http.StatusOK, `data-state="complete"`)
	applyErr = fmt.Errorf("private diagnostic: %w", accountjobs.ErrConflict)
	stale := postAccess(h, accountApplyPath, form, newCSRF, session)
	requireResponse(t, stale, http.StatusConflict)
	if strings.Contains(stale.Body.String(), "data-account-retry") || strings.Contains(stale.Body.String(), "private diagnostic") || strings.Contains(stale.Body.String(), token) {
		t.Fatal("stale response contains backend diagnostics, a token, or a retry")
	}
	input.Actor = "another-operator"
	requireResponse(t, getAccess(h, "/accounts", session), http.StatusServiceUnavailable)
}

func TestAccountsApplyRequiresExactFormAndFreshMFASession(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "admin.db")
	store := openStore(t, dbPath, Admin)
	session := stackSession(t, store, Admin)
	catalog := accountCatalog()
	prior := catalog.Accounts[0]
	requestID := strings.Repeat("c", 32)
	input := accountjobs.Submission{Actor: operatorID, Subject: prior.Subject, Revision: prior.Revision, RequestID: requestID, Operation: "offboard"}
	catalog.Accounts[0].State, catalog.Accounts[0].Resume = "pending", &input
	h := accountsHandler(t, store, func(string) bool { return true }, testAccountBackend{
		catalog: func(string) (accountjobs.Catalog, error) { return catalog, nil },
		apply: func(got accountjobs.Submission) (accountjobs.Result, error) {
			if got != input {
				t.Fatalf("unexpected apply input: %+v", got)
			}
			// An adapter result with a token on offboard must never reach HTML.
			return accountjobs.Result{Subject: prior.Subject, State: "complete", Stage: "complete", Invitation: strings.Repeat("A", 43)}, nil
		},
	})
	page := getAccess(h, "/accounts", session)
	csrf := responseCookie(t, page, Admin, "csrf")
	requireResponse(t, page, http.StatusOK, `data-account-operation="offboard" data-account-subject="`+prior.Subject+`" data-account-retry`,
		`type="checkbox" name="operation" value="offboard" required`)
	form := url.Values{"csrf": {csrf.Value}, "request_id": {input.RequestID}, "subject": {input.Subject},
		"login": {""}, "domain": {""}, "plan": {""}, "revision": {input.Revision}}
	requireResponse(t, postAccess(h, accountApplyPath, form, csrf, session), http.StatusBadRequest)
	form.Set("operation", "offboard")
	raw := form.Encode()
	r := formRequest(accountApplyPath, raw)
	r.Header.Set("Origin", "https://wrong.test")
	requireResponse(t, sendAccess(h, r, session, csrf), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(accountApplyPath, raw), session), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(accountApplyPath, raw), csrf), http.StatusUnauthorized)
	requireResponse(t, sendAccess(h, formRequest(accountApplyPath, raw+"&actor=other"), session, csrf), http.StatusBadRequest)
	requireResponse(t, sendAccess(h, formRequest(accountApplyPath, raw+"&operation=plan"), session, csrf), http.StatusBadRequest)
	w := postAccess(h, accountApplyPath, form, csrf, session)
	requireResponse(t, w, http.StatusServiceUnavailable)
	if strings.Contains(w.Body.String(), "account-invitation") {
		t.Fatal("offboard response included a prohibited invitation")
	}
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`UPDATE sessions SET expires = ?`, time.Now().Add(11*time.Hour).Unix()); err != nil {
		t.Fatal(err)
	}
	old := getAccess(h, "/accounts", session, csrf)
	requireResponse(t, old, http.StatusOK, "Fresh authenticator code required", `action="/logout"`)
	if strings.Contains(old.Body.String(), `action="/accounts/apply"`) {
		t.Fatal("stale MFA enabled account mutations")
	}
	requireResponse(t, postAccess(h, accountApplyPath, form, csrf, session), http.StatusForbidden, "Fresh authenticator code required")
}
