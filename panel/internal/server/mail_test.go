package server

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
)

type mailBackend struct {
	catalog func(string) (mailjobs.Catalog, error)
	rotate  func(mailjobs.Submission) (mailjobs.Result, error)
}

func (b mailBackend) Catalog(_ context.Context, subject string) (mailjobs.Catalog, error) {
	return b.catalog(subject)
}

func (b mailBackend) Rotate(_ context.Context, input mailjobs.Submission) (mailjobs.Result, error) {
	return b.rotate(input)
}

func mailboxCatalog() mailjobs.Catalog {
	return mailjobs.Catalog{Mailboxes: []mailjobs.Mailbox{
		{ID: "box-one", Generation: 1, Address: "first@shared.test", Aliases: []string{"sales@foreign.test"},
			CanRotate: true, Revision: strings.Repeat("a", 64)},
		{ID: "box-two", Generation: 2, Address: "second@shared.test", Aliases: []string{}},
	}}
}

const mailPassword = "  🔑&+<>fixture-secret  "
const mailPost = "/mail/password"

func reviewedMailbox(t *testing.T, h http.Handler, session *http.Cookie) (url.Values, *http.Cookie) {
	t.Helper()
	page := getAccess(h, "/mail", session)
	requireResponse(t, page, 200)
	form := url.Values{"password": {mailPassword}}
	for _, name := range []string{"mailbox", "csrf", "revision", "request_id", "generation"} {
		field := regexp.MustCompile(`name="` + name + `" value="([^"]+)"`).FindStringSubmatch(page.Body.String())
		if len(field) != 2 {
			t.Fatalf("form did not include %s", name)
		}
		form.Set(name, field[1])
	}
	return form, responseCookie(t, page, Tenant, "csrf")
}

func TestMailCatalogRolesAndLiveAliases(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	catalog := mailboxCatalog()
	calls := 0
	enrolled := true
	backend := mailBackend{catalog: func(subject string) (mailjobs.Catalog, error) {
		if subject != customerID {
			t.Fatal("catalog did not use signed-in subject")
		}
		calls++
		return catalog, nil
	}}
	h, err := NewHostingMailHandler(store, func(string) bool { return enrolled }, &testHosting{}, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	adminStore := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	admin := accessFor(t, Admin, adminStore, func(string) bool { return true })
	adminSession := stackSession(t, adminStore, Admin)
	requireResponse(t, getAccess(admin, "/mail", adminSession), 404)
	requireResponse(t, sendAccess(admin, formRequest(mailPost, ""), adminSession), 404)
	if strings.Contains(getAccess(admin, "/", adminSession).Body.String(), `href="/mail"`) {
		t.Fatal("admin account linked to tenant mail")
	}
	requireRedirect(t, getAccess(h, "/mail"), "/login")
	wrongRole := *adminSession
	wrongRole.Name = session.Name
	requireRedirect(t, getAccess(h, "/mail", &wrongRole), "/login")
	requireResponse(t, sendAccess(h, formRequest(mailPost, "")), 401)
	requireResponse(t, getAccess(h, mailPost, session), 405)
	requireResponse(t, getAccess(h, "/mail?subject=other", session), 400)
	requireResponse(t, sendAccess(h, httptest.NewRequest("GET", panelOrigin+"/mail", strings.NewReader("target=other")), session), 400)
	requireResponse(t, getAccess(h, "/", session), 200, `href="/mail">Manage mailboxes`)
	page := getAccess(h, "/mail", session)
	requireResponse(t, page, 200, "first@shared.test", "second@shared.test", "sales@foreign.test")
	if strings.Count(page.Body.String(), "<form") != 1 || strings.Contains(page.Body.String(), "box-two") ||
		page.Header().Get("Cache-Control") != "no-store" || page.Header().Get("Referrer-Policy") != "no-referrer" {
		t.Fatal("unexpected mailbox controls or privacy headers")
	}
	catalog.Mailboxes[0].Aliases = []string{}
	if strings.Contains(getAccess(h, "/mail", session).Body.String(), "sales@foreign.test") {
		t.Fatal("catalog retained an alias after reassignment")
	}
	enrolled = false
	requireResponse(t, getAccess(h, "/mail", session), 403)
	if calls != 2 {
		t.Fatal("invalid requests reached catalog")
	}
}

func TestMailPasswordFormAndRetry(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	var failure error
	calls := 0
	var expected mailjobs.Submission
	backend := mailBackend{
		catalog: func(string) (mailjobs.Catalog, error) { return mailboxCatalog(), nil },
		rotate: func(input mailjobs.Submission) (mailjobs.Result, error) {
			calls++
			if input != expected {
				t.Fatal("rotation changed reviewed fields, session subject, or password bytes")
			}
			return mailjobs.Result{Mailbox: input.Mailbox, Generation: input.Generation, RequestID: input.RequestID, State: "applied"}, failure
		},
	}
	h, err := NewHostingMailHandler(store, func(string) bool { return true }, &testHosting{}, nil, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	form, nonce := reviewedMailbox(t, h, session)
	expected = mailjobs.Submission{Subject: customerID, Mailbox: "box-one", Generation: 1, Revision: strings.Repeat("a", 64),
		RequestID: form.Get("request_id"), Password: mailPassword}
	body := form.Encode()
	if !expected.Valid() || form.Get("csrf") == nonce.Value {
		t.Fatal("invalid review token or request ID")
	}
	for _, extra := range []string{"&subject=other", "&address=box", "&target=other", "&password=duplicate", "&"} {
		requireResponse(t, sendAccess(h, formRequest(mailPost, body+extra), session, nonce), 400)
	}
	for _, generation := range []string{"0", "01", "-1", "2147483648"} {
		requireResponse(t, sendAccess(h, formRequest(mailPost, strings.Replace(body, "generation=1", "generation="+generation, 1)), session, nonce), 400)
	}
	for _, password := range []string{"short", mailPassword + "\x00", mailPassword + "\r", mailPassword + "\n", mailPassword + "\xff", strings.Repeat("💌", 257)} {
		form.Set("password", password)
		requireResponse(t, sendAccess(h, formRequest(mailPost, form.Encode()), session, nonce), 400)
	}
	form.Set("password", strings.Repeat("x", maxFormBytes))
	requireResponse(t, sendAccess(h, formRequest(mailPost, form.Encode()), session, nonce), 413)
	form.Set("password", mailPassword)
	requireResponse(t, sendAccess(h, formRequest(mailPost+"?", body), session, nonce), 400)
	requireResponse(t, sendAccess(h, formRequest(mailPost, body), session), 403)
	for _, origins := range [][]string{nil, {"https://foreign.test"}, {panelOrigin, panelOrigin}} {
		req := formRequest(mailPost, body)
		req.Header["Origin"] = origins
		requireResponse(t, sendAccess(h, req, session, nonce), 403)
	}
	rebound := *session
	rebound.Value, err = store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}
	requireResponse(t, sendAccess(h, formRequest(mailPost, body), &rebound, nonce), 403)
	if calls != 0 {
		t.Fatal("invalid POST reached rotation")
	}
	for _, tc := range []struct {
		err    error
		status int
		retry  bool
	}{
		{mailjobs.ErrDenied, 403, false}, {mailjobs.ErrConflict, 409, false},
		{mailjobs.ErrBusy, 503, true}, {errors.New("unknown"), 503, true}, {nil, 200, false},
	} {
		failure = tc.err
		if failure != nil {
			failure = fmt.Errorf("fixture-secret /private/path: %w", failure)
		}
		page := sendAccess(h, formRequest(mailPost, body), session, nonce)
		requireResponse(t, page, tc.status)
		s := page.Body.String()
		if strings.Contains(s, "fixture-secret") || strings.Contains(s, "/private/path") || strings.Contains(s, customerID) {
			t.Fatal("credential, subject or diagnostics reached browser")
		}
		if got := strings.Contains(s, `<form`); got != tc.retry {
			t.Fatal("unexpected retry form")
		}
		if tc.retry {
			requireResponse(t, page, tc.status, "same password again", `name="request_id" value="`+expected.RequestID+`"`, `name="revision" value="`+expected.Revision+`"`, `name="password" type="password"`)
		}
		if tc.err == nil {
			requireResponse(t, page, 200, expected.RequestID, "Mailbox password changed")
		}
	}
	if calls != 5 {
		t.Fatal("rotation was repeated without a POST")
	}
}

func TestMailRechecksSessionAroundBackend(t *testing.T) {
	for _, stage := range []string{"reading form", "rotating", "listing"} {
		t.Run(stage, func(t *testing.T) {
			store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
			session := appTenantSession(t, store)
			revoke := func() {
				if err := store.Logout(session.Value); err != nil {
					t.Fatal(err)
				}
			}
			calls := 0
			backend := mailBackend{
				catalog: func(string) (mailjobs.Catalog, error) {
					if stage == "listing" {
						revoke()
					}
					return mailboxCatalog(), nil
				},
				rotate: func(s mailjobs.Submission) (mailjobs.Result, error) {
					calls++
					if stage == "rotating" {
						revoke()
					}
					return mailjobs.Result{Mailbox: s.Mailbox, Generation: s.Generation, RequestID: s.RequestID, State: "applied"}, nil
				},
			}
			h, err := NewHostingMailHandler(store, func(string) bool { return true }, &testHosting{}, nil, nil, backend)
			if err != nil {
				t.Fatal(err)
			}
			if stage == "listing" {
				w := getAccess(h, "/mail", session)
				requireRedirect(t, w, "/login")
				if strings.Contains(w.Body.String(), "@shared.test") {
					t.Fatal("revoked session received mailboxes")
				}
				return
			}
			form, csrf := reviewedMailbox(t, h, session)
			r := formRequest(mailPost, form.Encode())
			if stage == "reading form" {
				r.Body = &revokingBody{r.Body, revoke}
			}
			w := sendAccess(h, r, session, csrf)
			requireResponse(t, w, 401)
			if strings.Contains(w.Body.String(), form.Get("request_id")) || (stage == "reading form" && calls != 0) {
				t.Fatal("revocation failed to prevent dispatch or result disclosure")
			}
		})
	}
}

type revokingBody struct {
	io.ReadCloser
	revoke func()
}

func (r *revokingBody) Read(buf []byte) (int, error) {
	if r.revoke != nil {
		r.revoke()
		r.revoke = nil
	}
	return r.ReadCloser.Read(buf)
}
