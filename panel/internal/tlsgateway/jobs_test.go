package tlsgateway

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

type fixtureAdapter struct {
	mu        sync.Mutex
	target    tlsjobs.Target
	err       error
	inspectFn func(context.Context) error
	renewFn   func(context.Context, tlsjobs.Submission) (tlsjobs.Target, error)
	calls     atomic.Int32
}

func fixture() *fixtureAdapter {
	return &fixtureAdapter{target: tlsjobs.Target{
		Site: "site-one", Generation: 3, Domain: "example.test",
		Fingerprint: strings.Repeat("1", 64), Expires: "2099-09-25T01:02:03Z",
	}}
}

func (a *fixtureAdapter) observation(target tlsjobs.Target, err error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.target, a.err = target, err
}

func (a *fixtureAdapter) list(ctx context.Context, actor string) ([]tlsjobs.Target, error) {
	target, err := a.inspect(ctx, actor, "site-one", 3)
	if err != nil {
		return nil, err
	}
	return []tlsjobs.Target{target}, nil
}

func (a *fixtureAdapter) inspect(ctx context.Context, actor, site string, generation int32) (tlsjobs.Target, error) {
	if a.inspectFn != nil {
		if err := a.inspectFn(ctx); err != nil {
			return tlsjobs.Target{}, err
		}
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if (actor != "alice" && actor != "bob" && actor != "tenant:alice") || site != a.target.Site || generation != a.target.Generation {
		return tlsjobs.Target{}, tlsjobs.ErrDenied
	}
	return a.target, a.err
}

func (a *fixtureAdapter) renew(ctx context.Context, input tlsjobs.Submission) (tlsjobs.Target, error) {
	a.calls.Add(1)
	if a.renewFn != nil {
		return a.renewFn(ctx, input)
	}
	return a.inspect(ctx, input.Actor, input.Site, input.Generation)
}

func submission(target tlsjobs.Target, request int) tlsjobs.Submission {
	return tlsjobs.Submission{Actor: "alice", Site: target.Site, Generation: target.Generation,
		Baseline: target.Fingerprint, RequestID: fmt.Sprintf("%032x", request)}
}

func privateJournal(t *testing.T, dir string) *journal {
	t.Helper()
	return journalForInstallation(t, dir, strings.Repeat("1", 64))
}

func journalForInstallation(t *testing.T, dir, installation string) *journal {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Skip("journal ownership tests require root in disposable Linux")
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	j, err := openJournal(t.Context(), dir, installation)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(j.close)
	return j
}

func waitForState(t *testing.T, j *journal, id, state string) record {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	ticker := time.NewTicker(5 * time.Millisecond)
	defer ticker.Stop()
	for {
		r, err := findRecord(ctx, j.db, ` WHERE id = ?`, id)
		if err != nil {
			t.Fatal(err)
		}
		if r.State == state {
			return r
		}
		select {
		case <-ctx.Done():
			t.Fatalf("job state = %s, want %s", r.State, state)
		case <-ticker.C:
		}
	}
}

func startWork(t *testing.T, g *gateway) func() {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	ended := make(chan error, 1)
	go func() { ended <- g.work(ctx) }()
	var once sync.Once
	stop := func() {
		once.Do(func() {
			cancel()
			select {
			case err := <-ended:
				if err != nil && !errors.Is(err, context.Canceled) {
					t.Errorf("worker failed: %v", err)
				}
			case <-time.After(4 * time.Second):
				t.Error("worker did not stop on cancellation")
			}
		})
	}
	t.Cleanup(stop)
	return stop
}

func TestConcurrentSubmissionAndAuthorization(t *testing.T) {
	ctx := t.Context()
	a := fixture()
	baseline := a.target
	j := privateJournal(t, t.TempDir())
	g := newGateway(j, a)
	in := submission(baseline, 1)

	result := make(chan tlsjobs.Job, 12)
	for range cap(result) {
		go func() {
			job, err := g.submit(ctx, in)
			if err != nil {
				t.Errorf("duplicate submit failed: %v", err)
			}
			result <- job
		}()
	}
	original := <-result
	if !idPattern.MatchString(original.ID) || original.State != "queued" {
		t.Fatalf("invalid job: %+v", original)
	}
	for range cap(result) - 1 {
		if reply := <-result; reply != original {
			t.Fatalf("duplicate submitted different job: %+v", reply)
		}
	}
	other := in
	other.Actor = "bob"
	if _, err := g.submit(ctx, other); err != tlsjobs.ErrBusy {
		t.Fatalf("duplicate target from another actor: %v", err)
	}
	if _, err := g.status(ctx, "bob", original.ID); err != tlsjobs.ErrDenied {
		t.Fatalf("another actor accessed job: %v", err)
	}
	changed := in
	changed.Baseline = strings.Repeat("2", 64)
	if _, err := g.submit(ctx, changed); err != tlsjobs.ErrConflict {
		t.Fatalf("changed replay accepted: %v", err)
	}
	gate := make(chan struct{})
	a.renewFn = func(ctx context.Context, _ tlsjobs.Submission) (tlsjobs.Target, error) {
		select {
		case <-gate:
			return baseline, nil
		case <-ctx.Done():
			return tlsjobs.Target{}, ctx.Err()
		}
	}
	stopWork := startWork(t, g)
	waitForState(t, j, original.ID, "running")
	if _, err := g.status(ctx, "alice", original.ID); err != tlsjobs.ErrBusy {
		t.Fatalf("running status: %v", err)
	}
	if _, err := g.submit(ctx, submission(baseline, 2)); err != tlsjobs.ErrBusy {
		t.Fatalf("second request ID while running: %v", err)
	}
	close(gate)
	waitForState(t, j, original.ID, "not_due")
	stopWork()
	if got := a.calls.Load(); got != 1 {
		t.Fatalf("renew executed %d times, want once", got)
	}
	a.observation(baseline, tlsjobs.ErrDenied)
	if _, err := g.status(ctx, "alice", original.ID); err != tlsjobs.ErrDenied {
		t.Fatalf("revoked status access: %v", err)
	}
	if _, err := g.submit(ctx, in); err != tlsjobs.ErrDenied {
		t.Fatalf("revoked replay access: %v", err)
	}
}

func TestWorkerWaitsForInFlightStatus(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	a := fixture()
	baseline := a.target
	j := privateJournal(t, t.TempDir())
	g := newGateway(j, a)
	in := submission(baseline, 1)
	job, err := g.submit(ctx, in)
	if err != nil {
		t.Fatal(err)
	}
	statusStarted, releaseStatus := make(chan struct{}), make(chan struct{})
	renewStarted, releaseRenew := make(chan struct{}), make(chan struct{})
	var inspectCalls, overlaps atomic.Int32
	var coreLocked atomic.Bool
	a.inspectFn = func(ctx context.Context) error {
		// Simulate the adapter's nonblocking flock, including on list and inspect.
		if !coreLocked.CompareAndSwap(false, true) {
			overlaps.Add(1)
			return tlsjobs.ErrBusy
		}
		defer coreLocked.Store(false)
		if inspectCalls.Add(1) != 1 {
			return nil
		}
		close(statusStarted)
		select {
		case <-releaseStatus:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	a.renewFn = func(ctx context.Context, _ tlsjobs.Submission) (tlsjobs.Target, error) {
		close(renewStarted)
		select {
		case <-releaseRenew:
			return baseline, nil
		case <-ctx.Done():
			return tlsjobs.Target{}, ctx.Err()
		}
	}
	statusResult := make(chan error, 1)
	go func() {
		status, err := g.status(ctx, in.Actor, job.ID)
		if err == nil && status.State != "queued" {
			err = fmt.Errorf("status returned %q while the worker was waiting", status.State)
		}
		statusResult <- err
	}()
	select {
	case <-statusStarted:
	case <-ctx.Done():
		t.Fatal("status never entered the adapter")
	}
	readCtx, stopRead := context.WithTimeout(ctx, 50*time.Millisecond)
	_, readErr := g.list(readCtx, in.Actor)
	stopRead()
	if !errors.Is(readErr, context.DeadlineExceeded) {
		t.Fatalf("second read did not wait for the in-flight status: %v", readErr)
	}
	startWork(t, g)
	if _, err := g.list(ctx, in.Actor); err != tlsjobs.ErrBusy {
		t.Fatalf("list while the worker waits for status: %v", err)
	}
	if got := inspectCalls.Load(); got != 1 || overlaps.Load() != 0 {
		t.Fatalf("adapter entered before the in-flight status finished: attempts=%d overlaps=%d", got, overlaps.Load())
	}
	close(releaseStatus)
	select {
	case err := <-statusResult:
		if err != nil {
			t.Fatal(err)
		}
	case <-ctx.Done():
		t.Fatal("in-flight status never finished")
	}
	select {
	case <-renewStarted:
	case <-ctx.Done():
		t.Fatal("worker never entered renewal")
	}
	if _, err := g.status(ctx, in.Actor, job.ID); err != tlsjobs.ErrBusy {
		t.Fatalf("status while the worker owns the adapter: %v", err)
	}
	if _, err := g.submit(ctx, in); err != tlsjobs.ErrBusy {
		t.Fatalf("replay while the worker owns the adapter: %v", err)
	}
	close(releaseRenew)
	waitForState(t, j, job.ID, "not_due")
	if a.calls.Load() != 1 || overlaps.Load() != 0 {
		t.Fatalf("renewal count=%d, overlapping reads=%d", a.calls.Load(), overlaps.Load())
	}
}

func TestJournalRecoversStagedStates(t *testing.T) {
	for _, test := range []struct {
		name, staged, final string
		changed             bool
		inspectErr          error
		calls               int32
	}{
		{"queued_before_start", "queued", "not_due", false, nil, 1},
		{"running_before_exec", "running", "needs_review", false, nil, 0},
		{"replacement_served", "running", "renewed", true, nil, 0},
		{"disk_and_served_differ", "running", "needs_review", true, tlsjobs.ErrConflict, 0},
		{"older_child_still_holds_lock", "running", "needs_review", true, tlsjobs.ErrBusy, 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx := t.Context()
			a := fixture()
			baseline := a.target
			dir := t.TempDir()
			j := privateJournal(t, dir)
			g := newGateway(j, a)
			in := submission(baseline, 1)
			job, err := g.submit(ctx, in)
			if err != nil {
				t.Fatal(err)
			}
			if test.staged == "running" {
				r := record{Job: job}
				if err := j.setState(ctx, r, "running", "started", baseline); err != nil {
					t.Fatal(err)
				}
			}
			j.close()
			j = privateJournal(t, dir)
			g = newGateway(j, a)
			observed := baseline
			if test.changed {
				observed.Fingerprint = strings.Repeat("2", 64)
				observed.Expires = "2099-12-25T01:02:03Z"
			}
			a.observation(observed, test.inspectErr)
			stopWork := startWork(t, g)
			waitForState(t, j, job.ID, test.final)
			stopWork()
			if got := a.calls.Load(); got != test.calls {
				t.Fatalf("renew called %d times, want %d", got, test.calls)
			}
			if test.final != "needs_review" {
				return
			}
			if test.inspectErr == tlsjobs.ErrConflict {
				status, err := g.status(ctx, "alice", job.ID)
				if err != nil || status.State != "needs_review" {
					t.Fatalf("certificate conflict hid existing job: %+v, %v", status, err)
				}
			}
			a.observation(baseline, nil)
			if _, err := g.submit(ctx, submission(baseline, 2)); err != tlsjobs.ErrConflict {
				t.Fatalf("fresh request repeated an uncertain operation: %v", err)
			}
			replaced := baseline
			replaced.Fingerprint = strings.Repeat("2", 64)
			replaced.Expires = "2099-12-25T01:02:03Z"
			a.observation(replaced, nil)
			if next, err := g.submit(ctx, submission(replaced, 3)); err != nil || next.ID == job.ID {
				t.Fatalf("verified reviewed replacement not accepted: %+v, %v", next, err)
			}
			waitForState(t, j, job.ID, "renewed")
			var fingerprint, reason string
			err = j.db.QueryRowContext(ctx, `SELECT fingerprint, reason FROM job_events WHERE job_id = ? ORDER BY sequence DESC LIMIT 1`, job.ID).Scan(&fingerprint, &reason)
			if err != nil || fingerprint != replaced.Fingerprint || reason != "replacement_verified_on_review" {
				t.Fatalf("audit evidence missing: %q %q %v", fingerprint, reason, err)
			}
		})
	}
}

func TestExecutionContentionAndFailure(t *testing.T) {
	for _, test := range []struct {
		name, final, reason string
		preflight, renewErr error
		changed             bool
		calls               int32
	}{
		{"revocation", "failed", "revoked", tlsjobs.ErrDenied, nil, false, 0},
		{"busy_before_running", "failed", "core_lock_busy", tlsjobs.ErrBusy, nil, false, 0},
		{"busy_while_entering_renewal", "failed", "core_lock_busy", nil, tlsjobs.ErrBusy, false, 1},
		{"failure_before_exec", "failed", "adapter_start_failed", nil, errStart, false, 1},
		{"unconfirmed_failure", "needs_review", "adapter_outcome_indeterminate", nil, tlsjobs.ErrUnavailable, false, 1},
		{"verified_after_error", "renewed", "replacement_verified_on_recovery", nil, tlsjobs.ErrConflict, true, 1},
	} {
		t.Run(test.name, func(t *testing.T) {
			ctx := t.Context()
			a := fixture()
			baseline := a.target
			a.renewFn = func(_ context.Context, _ tlsjobs.Submission) (tlsjobs.Target, error) {
				if test.changed {
					changed := baseline
					changed.Fingerprint = strings.Repeat("2", 64)
					changed.Expires = "2099-12-25T01:02:03Z"
					a.observation(changed, nil)
				}
				return tlsjobs.Target{}, test.renewErr
			}
			j := privateJournal(t, t.TempDir())
			g := newGateway(j, a)
			job, err := g.submit(ctx, submission(baseline, 1))
			if err != nil {
				t.Fatal(err)
			}
			a.observation(baseline, test.preflight)
			startWork(t, g)
			waitForState(t, j, job.ID, test.final)
			var reason string
			err = j.db.QueryRowContext(ctx, `SELECT reason FROM job_events WHERE job_id = ? ORDER BY sequence DESC LIMIT 1`, job.ID).Scan(&reason)
			if err != nil || reason != test.reason || a.calls.Load() != test.calls {
				t.Fatalf("reason %q, calls %d, error %v", reason, a.calls.Load(), err)
			}
		})
	}
}

func TestFreshGenerationResolvesUnchangedInterruptedJob(t *testing.T) {
	ctx := t.Context()
	a := fixture()
	baseline := a.target
	j := privateJournal(t, t.TempDir())
	g := newGateway(j, a)
	job, err := g.submit(ctx, submission(baseline, 1))
	if err != nil {
		t.Fatal(err)
	}
	if err := j.setState(ctx, record{Job: job}, "needs_review", "interrupted", baseline); err != nil {
		t.Fatal(err)
	}
	if replay, err := g.submit(ctx, submission(baseline, 1)); err != nil || replay.ID != job.ID || replay.State != "needs_review" {
		t.Fatalf("replay of the interrupted job: %+v %v", replay, err)
	}
	for _, test := range []struct {
		site                 string
		generation           int32
		fingerprint, expires string
	}{
		{baseline.Site, baseline.Generation, baseline.Fingerprint, baseline.Expires},
		{baseline.Site, baseline.Generation - 1, baseline.Fingerprint, baseline.Expires},
		{"site-two", baseline.Generation + 1, baseline.Fingerprint, baseline.Expires},
		{"site-two", baseline.Generation, strings.Repeat("2", 64), "2099-12-25T01:02:03Z"},
		{baseline.Site, baseline.Generation - 1, strings.Repeat("2", 64), "2099-12-25T01:02:03Z"},
		{baseline.Site, baseline.Generation + 1, baseline.Fingerprint, "2099-12-25T01:02:03Z"},
	} {
		target := baseline
		target.Site, target.Generation = test.site, test.generation
		target.Fingerprint, target.Expires = test.fingerprint, test.expires
		a.observation(target, nil)
		if _, err := g.submit(ctx, submission(target, 2)); err != tlsjobs.ErrConflict {
			t.Fatalf("unapproved replacement review was accepted: %+v %v", target, err)
		}
	}
	higher := baseline
	higher.Generation++
	a.observation(higher, nil)
	next, err := g.submit(ctx, submission(higher, 2))
	if err != nil || next.ID == job.ID || next.State != "queued" || next.Generation != higher.Generation {
		t.Fatalf("higher generation was not queued: %+v %v", next, err)
	}
	waitForState(t, j, job.ID, "failed")
	assertAuditReason(t, j, job.ID, "superseded_by_reviewed_generation")
	startWork(t, g)
	waitForState(t, j, next.ID, "not_due")
	if a.calls.Load() != 1 {
		t.Fatalf("renewal invoked %d times", a.calls.Load())
	}
}

func TestReinstallArchivesPendingWorkAndScopesRequests(t *testing.T) {
	ctx := t.Context()
	a := fixture()
	baseline := a.target
	dir := t.TempDir()
	j := privateJournal(t, dir)
	g := newGateway(j, a)
	first, err := g.submit(ctx, submission(baseline, 1))
	if err != nil {
		t.Fatal(err)
	}
	if err := j.setState(ctx, record{Job: first}, "running", "started", baseline); err != nil {
		t.Fatal(err)
	}
	other := baseline
	other.Site, other.Domain = "site-two", "other.test"
	a.observation(other, nil)
	second, err := g.submit(ctx, submission(other, 2))
	if err != nil {
		t.Fatal(err)
	}
	j.close()
	j = journalForInstallation(t, dir, strings.Repeat("2", 64))
	g = newGateway(j, a)
	waitForState(t, j, first.ID, "needs_review")
	assertAuditReason(t, j, first.ID, "installation_ended_running")
	waitForState(t, j, second.ID, "failed")
	assertAuditReason(t, j, second.ID, "installation_ended_queued")
	if _, err := g.status(ctx, "alice", second.ID); err != tlsjobs.ErrDenied {
		t.Fatalf("previous installation job exposed: %v", err)
	}
	next, err := g.submit(ctx, submission(other, 2))
	if err != nil || next.ID == second.ID || next.State != "queued" {
		t.Fatalf("request ID reused a previous installation job: %+v %v", next, err)
	}
	a.observation(baseline, nil)
	if _, err := g.submit(ctx, submission(baseline, 1)); err != tlsjobs.ErrConflict {
		t.Fatalf("reinstall cleared an uncertain job's retry fence: %v", err)
	}
}

func assertAuditReason(t *testing.T, j *journal, id, expected string) {
	t.Helper()
	var reason string
	err := j.db.QueryRowContext(t.Context(), `SELECT reason FROM job_events WHERE job_id = ? ORDER BY sequence DESC LIMIT 1`, id).Scan(&reason)
	if err != nil || reason != expected {
		t.Fatalf("last audit reason = %q, want %q: %v", reason, expected, err)
	}
}
