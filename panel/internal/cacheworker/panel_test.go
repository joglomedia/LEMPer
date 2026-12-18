package cacheworker

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
)

type panelFixture struct {
	*fixtureBackend
	subject, revision string
}

func (f *panelFixture) authorizePanel(_ context.Context, claim panelClaim) (PanelStatus, error) {
	if claim.Subject != f.subject || claim.Generation != "3" ||
		(claim.Revision != "" && claim.Revision != f.revision) || claim.Operation == "purge_site" {
		return PanelStatus{}, errRevoked
	}
	return PanelStatus{Backend: "fastcgi", Revision: f.revision, PurgeURL: true}, nil
}

func (f *panelFixture) preparePanel(ctx context.Context, _ job) (string, error) {
	return f.prepare(ctx)
}

func TestPanelJobIsolationAndRevocation(t *testing.T) {
	f := &panelFixture{fixtureBackend: &fixtureBackend{valid: true}, subject: "customer-a", revision: strings.Repeat("a", 64)}
	w := fixtureWorker(t, f.fixtureBackend, t.TempDir())
	defer w.journal.close()
	w.panel = f
	h := panelHandler{worker: w, lifetime: t.Context()}
	send := func(input PanelRequest, code int) PanelResult {
		t.Helper()
		body, err := json.Marshal(input)
		if err != nil {
			t.Fatal(err)
		}
		r := httptest.NewRequest(http.MethodPost, panelPath, bytes.NewReader(body))
		r.Host = "localhost"
		r.Header.Set("Content-Type", "application/json")
		out := httptest.NewRecorder()
		h.ServeHTTP(out, r)
		if out.Code != code {
			t.Fatalf("status %d, want %d: %s", out.Code, code, out.Body)
		}
		var res PanelResult
		if code < 300 && (json.Unmarshal(out.Body.Bytes(), &res) != nil || !res.valid(input)) {
			t.Fatalf("invalid cache response: %s", out.Body)
		}
		return res
	}
	target := PanelTarget{Subject: f.subject, Site: w.site, Generation: 3}
	read := PanelRequest{PanelTarget: target, Operation: "read"}
	cfg := send(read, 200).Cache
	if !cfg.PurgeURL || cfg.PurgeSite {
		t.Fatalf("unexpected permissions: %+v", cfg)
	}
	full := PanelRequest{PanelTarget: target, Operation: "purge_site", Revision: cfg.Revision, RequestID: cachecontract.NewRequestID()}
	send(full, 403)
	url := PanelRequest{PanelTarget: target, Operation: "purge_url", Revision: cfg.Revision, RequestID: cachecontract.NewRequestID(), Path: "/article/"}
	id := send(url, 202).JobID
	if send(url, 202).JobID != id {
		t.Fatal("replay did not return the same receipt")
	}
	url.Path = "/other/"
	send(url, 409)
	read.JobID = id
	send(read, 200)
	read.Site = "site-b"
	send(read, 403)
	read.Site = w.site
	read.Subject = "customer-b"
	send(read, 403)
	f.subject = read.Subject
	send(read, 404)
	if worked, err := w.step(t.Context(), time.Now()); !worked || err != nil {
		t.Fatalf("stale job step: %v, %v", worked, err)
	}
	j, err := w.journal.panelStatus(t.Context(), w.binding, id)
	if err != nil || j.state != "revoked" || f.prepares != 0 || f.effects != 0 {
		t.Fatalf("withdrawn job was not revoked: %+v, %v", j, err)
	}
}
