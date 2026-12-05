package server

import (
	"context"
	"database/sql"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/auth"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

const (
	tlsReviewPath = "/tls/review?site=site-one&generation=17"
	tlsJobID      = "1234567890abcdef1234567890abcdef"
	tlsJobPath    = "/tls/job?id=" + tlsJobID
)

var tlsHiddenRequest = regexp.MustCompile(`name="request_id" value="([0-9a-f]{32})"`)

func tlsTarget() tlsjobs.Target {
	return tlsjobs.Target{Site: "site-one", Generation: 17, Domain: "example.test",
		Fingerprint: strings.Repeat("ab", 32), Expires: "2026-12-31T13:14:15Z"}
}

type testTLSBackend struct {
	list   func(string) ([]tlsjobs.Target, error)
	submit func(tlsjobs.Submission) (tlsjobs.Job, error)
	status func(string, string) (tlsjobs.Job, error)
}

func (b testTLSBackend) List(_ context.Context, actor string) ([]tlsjobs.Target, error) {
	return b.list(actor)
}

func (b testTLSBackend) Submit(_ context.Context, submission tlsjobs.Submission) (tlsjobs.Job, error) {
	return b.submit(submission)
}

func (b testTLSBackend) Status(_ context.Context, actor, id string) (tlsjobs.Job, error) {
	return b.status(actor, id)
}

func tlsOverview(subject string) (*inventory.AdminDashboard, error) {
	return &inventory.AdminDashboard{Subject: subject, Stack: "stack-local", Generation: 1, ObservedAt: observedAt}, nil
}

func tlsHandler(t *testing.T, store *auth.Store, enrolled func(string) bool, backend tlsjobs.Backend) http.Handler {
	t.Helper()
	h, err := NewAdminTLSHandler(store, enrolled, tlsOverview, backend)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func tlsForm(t *testing.T, review *httptest.ResponseRecorder, target tlsjobs.Target) url.Values {
	t.Helper()
	match := tlsHiddenRequest.FindStringSubmatch(review.Body.String())
	if len(match) != 2 {
		t.Fatal("review is missing a 32-hex request ID")
	}
	return url.Values{"site": {target.Site}, "generation": {fmt.Sprint(target.Generation)}, "baseline": {target.Fingerprint}, "request_id": {match[1]}}
}

func TestTLSRouteAuthorizationAndAvailability(t *testing.T) {
	dir := t.TempDir()
	adminStore := openStore(t, filepath.Join(dir, "admin.db"), Admin)
	adminCookie := stackSession(t, adminStore, Admin)
	tenantStore := openStore(t, filepath.Join(dir, "tenant.db"), Tenant)
	tenantCookie := stackSession(t, tenantStore, Tenant)
	tenant := accessFor(t, Tenant, tenantStore, func(string) bool { return true })
	legacy := adminAccessFor(t, adminStore, func(string) bool { return true }, tlsOverview)
	enrolled := true
	reads := 0
	var listErr error
	admin := tlsHandler(t, adminStore, func(actor string) bool { return enrolled && actor == operatorID }, testTLSBackend{
		list: func(actor string) ([]tlsjobs.Target, error) {
			reads++
			if actor != operatorID {
				t.Fatal("TLS backend received an unexpected actor")
			}
			return nil, listErr
		},
	})
	for _, path := range []string{"/tls", tlsReviewPath, "/tls/renew", tlsJobPath} {
		requireResponse(t, getAccess(tenant, path, tenantCookie), http.StatusNotFound)
		requireResponse(t, getAccess(legacy, path, adminCookie), http.StatusNotFound)
	}
	if strings.Contains(getAccess(tenant, "/", tenantCookie).Body.String(), `href="/tls"`) ||
		strings.Contains(getAccess(legacy, "/", adminCookie).Body.String(), `href="/tls"`) {
		t.Fatal("an account without TLS routes links to TLS certificates")
	}
	for _, cookies := range [][]*http.Cookie{
		nil, {tenantCookie}, {{Name: adminCookie.Name, Value: tenantCookie.Value}}, {adminCookie, adminCookie},
	} {
		requireRedirect(t, getAccess(admin, "/tls", cookies...), "/login")
	}
	if reads != 0 {
		t.Fatal("an unsigned request reached the TLS backend")
	}
	requireResponse(t, getAccess(admin, "/", adminCookie), http.StatusOK, `href="/tls">Manage TLS certificates`)
	requireResponse(t, getAccess(admin, "/tls", adminCookie), http.StatusOK, "No managed sites are available")
	requireResponse(t, getAccess(admin, tlsReviewPath, adminCookie), http.StatusForbidden)
	listErr = fmt.Errorf("private diagnostic: %w", tlsjobs.ErrDenied)
	denied := getAccess(admin, "/tls", adminCookie)
	requireResponse(t, denied, http.StatusForbidden, "unavailable to your account")
	if strings.Contains(denied.Body.String(), "private diagnostic") {
		t.Fatal("grant failure leaked backend diagnostics")
	}
	listErr = tlsjobs.ErrUnavailable
	requireResponse(t, getAccess(admin, "/tls", adminCookie), http.StatusServiceUnavailable)
	requireResponse(t, getAccess(admin, "/stack", adminCookie), http.StatusOK, "Stack overview")
	requireResponse(t, getAccess(admin, "/", adminCookie), http.StatusOK, "Your account")
	enrolled = false
	requireResponse(t, getAccess(admin, "/tls", adminCookie), http.StatusForbidden, "Certificate access is unavailable")
	if reads != 4 {
		t.Errorf("backend list called %d times, want 4", reads)
	}
	if err := adminStore.Disable(operatorID); err != nil {
		t.Fatal(err)
	}
	requireRedirect(t, getAccess(admin, tlsJobPath, adminCookie), "/login")
}

func TestHostingTLSBindsReviewToSession(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "tenant.db"), Tenant)
	session := appTenantSession(t, store)
	target := tlsTarget()
	calls := 0
	var revoke bool
	backend := testTLSBackend{
		list: func(subject string) ([]tlsjobs.Target, error) {
			if subject != customerID {
				t.Fatalf("unexpected subject %q", subject)
			}
			if revoke {
				if err := store.Logout(session.Value); err != nil {
					t.Fatal(err)
				}
			}
			return []tlsjobs.Target{target}, nil
		},
		submit: func(in tlsjobs.Submission) (tlsjobs.Job, error) {
			calls++
			if in.Actor != customerID {
				t.Fatalf("unexpected actor %q", in.Actor)
			}
			return tlsjobs.Job{ID: tlsJobID, Domain: target.Domain, Site: in.Site, Generation: in.Generation, State: "queued"}, nil
		},
	}
	h, err := NewHostingTLSHandler(store, func(string) bool { return true }, &testHosting{}, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	page := getAccess(h, tlsReviewPath, session)
	requireResponse(t, page, http.StatusOK, "Covered hostname", target.Domain)
	nonce := responseCookie(t, page, Tenant, "csrf")
	token := regexp.MustCompile(`name="csrf" value="([^"]+)"`).FindStringSubmatch(page.Body.String())
	if len(token) != 2 || token[1] == nonce.Value {
		t.Fatal("missing bound token")
	}
	form := tlsForm(t, page, target)
	form.Set("csrf", token[1])
	other := *session
	other.Value, err = store.Login(customerID, firstPassword, "")
	if err != nil {
		t.Fatal(err)
	}
	requireResponse(t, sendAccess(h, formRequest("/tls/renew", form.Encode()), &other, nonce), http.StatusForbidden)
	requireRedirect(t, sendAccess(h, formRequest("/tls/renew", form.Encode()), session, nonce), tlsJobPath)
	if calls != 1 {
		t.Fatalf("submitted %d jobs", calls)
	}
	revoke = true
	requireRedirect(t, getAccess(h, tlsReviewPath, session), "/login")
}

func TestTLSReviewSubmissionAndStatus(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	target := tlsTarget()
	job := tlsjobs.Job{ID: tlsJobID, Site: target.Site, Generation: target.Generation, Domain: target.Domain, State: "queued"}
	var submissions []tlsjobs.Submission
	var submitErr, statusErr error
	h := tlsHandler(t, store, func(actor string) bool { return actor == operatorID }, testTLSBackend{
		list: func(string) ([]tlsjobs.Target, error) { return []tlsjobs.Target{target}, nil },
		submit: func(submission tlsjobs.Submission) (tlsjobs.Job, error) {
			submissions = append(submissions, submission)
			return job, submitErr
		},
		status: func(actor, id string) (tlsjobs.Job, error) {
			if actor != operatorID || id != tlsJobID {
				t.Fatal("status request did not use the session actor and requested ID")
			}
			return job, statusErr
		},
	})
	requireResponse(t, getAccess(h, "/tls", session), http.StatusOK,
		`href="/tls/review?site=site-one&amp;generation=17" aria-label="Review example.test">Review</a>`)
	review := getAccess(h, tlsReviewPath, session)
	requireResponse(t, review, http.StatusOK, `action="/tls/renew"`, "example.test", operatorID, target.Fingerprint,
		`<time datetime="2026-12-31T13:14:15Z">2026-12-31 13:14:15 UTC</time>`)
	csrf := responseCookie(t, review, Admin, "csrf")
	form := tlsForm(t, review, target)
	if form.Get("request_id") == tlsForm(t, getAccess(h, tlsReviewPath, session, csrf), target).Get("request_id") {
		t.Fatal("separate reviews reused the request ID")
	}
	requireMatchingHead(t, h, tlsReviewPath, review, session, csrf)
	for range 2 {
		requireRedirect(t, postAccess(h, "/tls/renew", form, csrf, session), tlsJobPath)
	}
	want := tlsjobs.Submission{Actor: operatorID, Site: target.Site, Generation: target.Generation, Baseline: target.Fingerprint, RequestID: form.Get("request_id")}
	if len(submissions) != 2 || submissions[0] != want || submissions[1] != want {
		t.Fatal("replayed form did not send the original submission for gateway deduplication")
	}
	for _, tc := range []struct{ state, text string }{
		{"queued", "waiting to run"}, {"running", "checking or renewing"}, {"renewed", "serving the renewed certificate"},
		{"not_due", "renewal is not due"}, {"failed", "Check the server audit"}, {"needs_review", "verify the certificate and audit using the job ID"},
	} {
		job.State = tc.state
		page := getAccess(h, tlsJobPath, session)
		requireResponse(t, page, http.StatusOK, tc.text, tlsJobID, target.Domain)
		if strings.Contains(page.Body.String(), "<script") || strings.Contains(page.Body.String(), `http-equiv="refresh"`) ||
			strings.Contains(page.Body.String(), `action="/tls/renew"`) {
			t.Fatal("job status enables auto-refresh or accidental resubmission")
		}
	}
	for _, tc := range []struct {
		err  error
		code int
		text string
	}{
		{tlsjobs.ErrDenied, http.StatusForbidden, "unavailable to your account"},
		{tlsjobs.ErrConflict, http.StatusConflict, "review the current certificate"},
		{tlsjobs.ErrBusy, http.StatusServiceUnavailable, "Wait for it to finish"},
		{tlsjobs.ErrUnavailable, http.StatusServiceUnavailable, "could not confirm the submission"},
	} {
		submitErr = fmt.Errorf("private diagnostic: %w", tc.err)
		result := postAccess(h, "/tls/renew", form, csrf, session)
		requireResponse(t, result, tc.code, tc.text)
		retry := tlsHiddenRequest.FindStringSubmatch(result.Body.String())
		if tc.code == http.StatusServiceUnavailable {
			if len(retry) != 2 || retry[1] != want.RequestID {
				t.Fatal("retry did not preserve the original request ID")
			}
		} else if retry != nil {
			t.Fatal("a stale or unauthorized request was offered a retry")
		}
		if strings.Contains(result.Body.String(), "private diagnostic") {
			t.Fatal("submission failure leaked backend diagnostics")
		}
	}
	statusErr = tlsjobs.ErrDenied
	requireResponse(t, getAccess(h, tlsJobPath, session), http.StatusForbidden, "unavailable to your account")
	statusErr = tlsjobs.ErrUnavailable
	requireResponse(t, getAccess(h, tlsJobPath, session), http.StatusServiceUnavailable, `href="`+tlsJobPath+`">Refresh job status`)
	statusErr = nil
	job.ID = strings.Repeat("a", 32)
	requireResponse(t, getAccess(h, tlsJobPath, session), http.StatusServiceUnavailable)
}

func TestTLSRequestValidationAndStaleSession(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "admin.db")
	store := openStore(t, dbPath, Admin)
	session := stackSession(t, store, Admin)
	target := tlsTarget()
	statusReads := 0
	h := tlsHandler(t, store, func(string) bool { return true }, testTLSBackend{
		list: func(string) ([]tlsjobs.Target, error) { return []tlsjobs.Target{target}, nil },
		submit: func(tlsjobs.Submission) (tlsjobs.Job, error) {
			t.Fatal("invalid or stale request reached the TLS submission backend")
			return tlsjobs.Job{}, nil
		},
		status: func(actor, id string) (tlsjobs.Job, error) {
			statusReads++
			return tlsjobs.Job{ID: id, Site: target.Site, Generation: target.Generation, Domain: target.Domain, State: "running"}, nil
		},
	})
	for _, route := range []string{
		"/tls?", "/tls?actor=other", "/tls/review", tlsReviewPath + "&", tlsReviewPath + "&actor=other",
		"/tls/review?site=site-one&generation=017", "/tls/review?site=site-one&generation=2147483648",
		"/tls/review?site=site-one&site=site-two", "/tls/job?id=" + strings.ToUpper(tlsJobID), tlsJobPath + "&id=" + tlsJobID,
	} {
		requireResponse(t, getAccess(h, route, session), http.StatusBadRequest)
	}
	if statusReads != 0 {
		t.Fatal("a malformed status request reached the backend")
	}
	requireResponse(t, getAccess(h, "/tls/review?site=site-one&generation=16", session), http.StatusForbidden)
	requireResponse(t, getAccess(h, "/tls/renew", session), http.StatusMethodNotAllowed)
	for _, route := range []string{"/tls/", "/tls/%72enew", "/%74ls"} {
		requireResponse(t, getAccess(h, route, session), http.StatusNotFound)
	}
	review := getAccess(h, tlsReviewPath, session)
	csrf := responseCookie(t, review, Admin, "csrf")
	form := tlsForm(t, review, target)
	form.Set("csrf", csrf.Value)
	raw := form.Encode()
	for _, origin := range []string{"", "http://panel.test", "https://other.test"} {
		r := formRequest("/tls/renew", raw)
		r.Header.Set("Origin", origin)
		requireResponse(t, sendAccess(h, r, session, csrf), http.StatusForbidden)
	}
	requireResponse(t, sendAccess(h, formRequest("/tls/renew", raw), session), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest("/tls/renew", raw), session, csrf, csrf), http.StatusForbidden)
	form.Set("csrf", strings.Repeat("A", 43))
	requireResponse(t, sendAccess(h, formRequest("/tls/renew", form.Encode()), session, csrf), http.StatusForbidden)
	requireResponse(t, sendAccess(h, formRequest("/tls/renew", raw), csrf), http.StatusUnauthorized)
	requireResponse(t, sendAccess(h, formRequest("/tls/renew?actor=other", raw), session, csrf), http.StatusBadRequest)
	for _, suffix := range []string{"&actor=other", "&site=site-two", "&", "&request_id=" + tlsJobID} {
		requireResponse(t, sendAccess(h, formRequest("/tls/renew", raw+suffix), session, csrf), http.StatusBadRequest)
	}
	r := formRequest("/tls/renew", raw)
	r.Header.Set("Content-Type", "application/json")
	requireResponse(t, sendAccess(h, r, session, csrf), http.StatusUnsupportedMediaType)
	r = formRequest("/tls/renew", strings.Repeat("x", maxFormBytes+1))
	requireResponse(t, sendAccess(h, r, session, csrf), http.StatusRequestEntityTooLarge)
	for _, field := range []string{"generation", "baseline", "request_id"} {
		old := form.Get(field)
		form.Set(field, "-1")
		requireResponse(t, postAccess(h, "/tls/renew", form, csrf, session), http.StatusBadRequest)
		form.Set(field, old)
	}

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(`UPDATE sessions SET expires = ?`, time.Now().Add(11*time.Hour).Unix()); err != nil {
		t.Fatal(err)
	}
	oldReview := getAccess(h, tlsReviewPath, session, csrf)
	requireResponse(t, oldReview, http.StatusOK, `action="/logout"`, "sign in with a fresh authenticator code")
	if strings.Contains(oldReview.Body.String(), `action="/tls/renew"`) {
		t.Fatal("the stale review offered a renewal form")
	}
	requireResponse(t, postAccess(h, "/tls/renew", form, csrf, session), http.StatusForbidden, `action="/logout"`)
	requireResponse(t, getAccess(h, tlsJobPath, session), http.StatusOK, "Refresh job status")
}
