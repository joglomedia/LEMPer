package server

import (
	"context"
	"database/sql"
	"net/http"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

type contactBackendFixture struct {
	testAccountBackend
	contact func(accountjobs.ContactRequest) (accountjobs.Contact, error)
}

func (f contactBackendFixture) Contact(_ context.Context, input accountjobs.ContactRequest) (accountjobs.Contact, error) {
	return f.contact(input)
}

func TestEditAccountContactRequiresFreshAdminAndMatchingReview(t *testing.T) {
	const path = "/accounts/contact/" + customerID
	dbPath := filepath.Join(t.TempDir(), "admin.db")
	store := openStore(t, dbPath, Admin)
	session := stackSession(t, store, Admin)
	current := accountjobs.Contact{Subject: customerID, Revision: strings.Repeat("a", 32)}
	var calls int
	backend := contactBackendFixture{
		testAccountBackend: testAccountBackend{catalog: func(string) (accountjobs.Catalog, error) {
			return accountCatalog(), nil
		}},
		contact: func(input accountjobs.ContactRequest) (accountjobs.Contact, error) {
			calls++
			if input.Actor != operatorID || input.Subject != customerID {
				t.Fatalf("unexpected contact actor or subject: %+v", input)
			}
			if input.Action == "save" {
				if input.Revision != current.Revision {
					return accountjobs.Contact{}, accountjobs.ErrConflict
				}
				current.DisplayName, current.Email, current.Revision = input.DisplayName, input.Email, strings.Repeat("b", 32)
			}
			return current, nil
		},
	}
	h, err := NewAdminAccountsHandler(store, func(actor string) bool { return actor == operatorID }, func(string) (*inventory.AdminDashboard, error) {
		return nil, nil
	}, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	tenant := accessFor(t, Tenant, openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant), func(string) bool { return true })
	requireResponse(t, getAccess(tenant, path), http.StatusNotFound)
	requireRedirect(t, getAccess(h, path), "/login")
	requireResponse(t, getAccess(h, path+"?email=other", session), http.StatusBadRequest)
	requireResponse(t, getAccess(h, "/accounts", session), http.StatusOK, `href="`+path+`"`)
	page := getAccess(h, path, session)
	requireResponse(t, page, http.StatusOK, `name="display_name" value=""`, `name="email" value=""`)
	if page.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("contact page is cacheable")
	}
	nonce := responseCookie(t, page, Admin, "csrf")
	token := regexp.MustCompile(`name="csrf" value="([^"]+)"`).FindStringSubmatch(page.Body.String())
	if len(token) != 2 {
		t.Fatal("missing contact form token")
	}
	form := url.Values{"csrf": {token[1]}, "revision": {current.Revision}, "display_name": {" Ana <Studio> "},
		"email": {"owner@studio.test"}}
	raw := form.Encode()
	wrongOrigin := formRequest(path, raw)
	wrongOrigin.Header.Set("Origin", "https://other.test")
	requireResponse(t, sendAccess(h, wrongOrigin, session, nonce), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(path, raw), session), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest("/accounts/contact/other-tenant", raw), session, nonce), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest(path, raw+"&email="), session, nonce), http.StatusBadRequest)
	form.Set("email", "invalid")
	requireResponse(t, sendAccess(h, formRequest(path, form.Encode()), session, nonce), http.StatusUnprocessableEntity, "valid email address")
	if calls != 1 {
		t.Fatalf("invalid request reached the backend (%d calls)", calls)
	}
	requireResponse(t, sendAccess(h, formRequest(path, raw), session, nonce), http.StatusOK,
		"Contact details saved.", `value="Ana &lt;Studio&gt;"`, `value="owner@studio.test"`)
	requireResponse(t, sendAccess(h, formRequest(path, raw), session, nonce), http.StatusConflict, "Reload contact details")

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`UPDATE sessions SET expires = ?`, time.Now().Add(11*time.Hour).Unix()); err != nil {
		t.Fatal(err)
	}
	for _, w := range []struct {
		method string
		post   bool
	}{{"GET", false}, {"POST", true}} {
		response := getAccess(h, path, session, nonce)
		if w.post {
			response = sendAccess(h, formRequest(path, raw), session, nonce)
		}
		requireResponse(t, response, http.StatusForbidden, "Fresh authenticator code required")
		if strings.Contains(response.Body.String(), "owner@studio.test") {
			t.Errorf("%s with stale MFA exposed contact details", w.method)
		}
	}
	if calls != 3 {
		t.Fatalf("stale MFA reached the backend (%d calls)", calls)
	}
}
