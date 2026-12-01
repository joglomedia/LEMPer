package cacheworker

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
)

type fixtureBackend struct {
	valid          bool
	ownerChanged   bool
	prepares       int
	effects        int
	verifies       int
	applied        map[string]bool
	invalidateFail error
	verifyFail     error
}

func (b *fixtureBackend) current() bool { return b.valid }

func (b *fixtureBackend) authorizeWordPress(context.Context) error {
	if b.ownerChanged {
		return errRevoked
	}
	return nil
}

func (b *fixtureBackend) prepare(context.Context) (string, error) {
	b.prepares++
	return strings.Repeat("a", 64), nil
}

func (b *fixtureBackend) invalidate(_ context.Context, j job) error {
	if !b.applied[j.id] {
		b.applied[j.id] = true
		b.effects++
	}
	return b.invalidateFail
}

func (b *fixtureBackend) verify(context.Context, cachecontract.Submission) error {
	b.verifies++
	return b.verifyFail
}

func fixtureJournal(t *testing.T, dirPath string) *journal {
	t.Helper()
	dir, err := os.Open(dirPath)
	if err != nil {
		t.Fatal(err)
	}
	db, err := openDB(t.Context(), filepath.Join(dirPath, "jobs.sqlite"), dir)
	if err != nil {
		dir.Close()
		t.Fatal(err)
	}
	return &journal{db: db, dir: dir}
}

func fixtureWorker(t *testing.T, b *fixtureBackend, path string) *worker {
	return &worker{journal: fixtureJournal(t, path), target: b, binding: "first", site: "site-a", gen: 2, wake: make(chan struct{}, 1)}
}

const urlRequest = `{"operation":"purge_url","request_id":"a26915e6-a179-4d23-8654-2f74ab5b4bc2","path":"/caf%C3%A9/"}`

func TestWorkerRecoversCheckpointAndRetriesVerificationSeparately(t *testing.T) {
	path := t.TempDir()
	b := &fixtureBackend{valid: true, applied: map[string]bool{}, invalidateFail: errors.New("lost adapter result")}
	w := fixtureWorker(t, b, path)
	ctx, now := t.Context(), time.Now()
	input, _ := cachecontract.ParseSubmission([]byte(urlRequest))
	id, err := w.journal.submit(ctx, w.binding, input)
	if err != nil {
		t.Fatal(err)
	}
	if worked, err := w.step(ctx, now); !worked || err != nil {
		t.Fatalf("first step: %v, %v", worked, err)
	}
	w.journal.close()
	w = fixtureWorker(t, b, path)
	b.invalidateFail, b.verifyFail = nil, errors.New("origin unavailable")
	if worked, err := w.step(ctx, now.Add(10*time.Second)); !worked || err != nil {
		t.Fatalf("interrupted step: %v, %v", worked, err)
	}
	w.journal.close()
	w = fixtureWorker(t, b, path)
	defer w.journal.close()
	b.verifyFail = nil
	if worked, err := w.step(ctx, now.Add(20*time.Second)); !worked || err != nil {
		t.Fatalf("verification retry: %v, %v", worked, err)
	}
	row, err := w.journal.status(ctx, w.binding, id)
	if err != nil || row.state != "verified" || !row.applied || b.prepares != 1 || b.effects != 1 || b.verifies != 2 {
		t.Fatalf("unexpected result %+v, effects %d, prepares %d, verifies %d, error %v", row, b.effects, b.prepares, b.verifies, err)
	}
}

func TestWorkerAcceptsDurablyAndConcealsPreviousBinding(t *testing.T) {
	w := fixtureWorker(t, &fixtureBackend{valid: true}, t.TempDir())
	defer w.journal.close()
	h := handler{worker: w, lifetime: t.Context()}
	send := func(method, path, body string, status int) *httptest.ResponseRecorder {
		t.Helper()
		r := httptest.NewRequest(method, path, strings.NewReader(body))
		r.Host = "localhost"
		r.Header.Set("Content-Type", "application/json")
		out := httptest.NewRecorder()
		h.ServeHTTP(out, r)
		if out.Code != status {
			t.Fatalf("status %d, want %d: %s", out.Code, status, out.Body)
		}
		return out
	}
	first := send(http.MethodPost, jobsPath, urlRequest, 202)
	second := send(http.MethodPost, jobsPath, urlRequest, 202)
	if first.Body.String() != second.Body.String() {
		t.Fatal("request replay returned a different receipt")
	}
	send(http.MethodPost, jobsPath, strings.Replace(urlRequest, "/caf%C3%A9/", "/elsewhere", 1), 409)
	send(http.MethodPost, jobsPath, strings.Replace(urlRequest, "/caf%C3%A9/", "/?foo", 1), 400)
	send(http.MethodPost, jobsPath, strings.Replace(urlRequest, `"path":`, `"site":"peer","path":`, 1), 400)
	var receipt cachecontract.Accepted
	if err := json.Unmarshal(first.Body.Bytes(), &receipt); err != nil || !jobID.MatchString(receipt.JobID) {
		t.Fatalf("invalid receipt: %+v, %v", receipt, err)
	}
	statusPath := jobsPath + "/" + receipt.JobID
	send(http.MethodGet, statusPath, "", 200)
	old := w.binding
	w.binding = "second"
	if _, err := w.step(t.Context(), time.Now()); err != nil {
		t.Fatal(err)
	}
	send(http.MethodGet, statusPath, "", 404)
	row, err := w.journal.status(t.Context(), old, receipt.JobID)
	if err != nil || row.state != "revoked" {
		t.Fatalf("stale job not revoked: %+v %v", row, err)
	}
	w.target.(*fixtureBackend).valid = false
	send(http.MethodGet, statusPath, "", 403)
}

func TestWorkerRevokesQueuedWordPressJobAfterOwnershipChange(t *testing.T) {
	b := &fixtureBackend{valid: true, ownerChanged: true}
	w := fixtureWorker(t, b, t.TempDir())
	defer w.journal.close()
	w.wordpress = w.binding + wordpressSuffix
	ctx := t.Context()
	input, _ := cachecontract.ParseSubmission([]byte(urlRequest))
	id, err := w.journal.submit(ctx, w.wordpress, input)
	if err != nil {
		t.Fatal(err)
	}
	if worked, err := w.step(ctx, time.Now()); !worked || err != nil {
		t.Fatalf("step: %v, %v", worked, err)
	}
	row, err := w.journal.status(ctx, w.wordpress, id)
	if err != nil || row.state != "revoked" || b.prepares != 0 || b.effects != 0 || b.verifies != 0 {
		t.Fatalf("revoked job did work: %+v, backend %+v, error %v", row, b, err)
	}
}
