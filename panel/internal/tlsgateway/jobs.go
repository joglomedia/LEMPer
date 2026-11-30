package tlsgateway

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

type gateway struct {
	journal *journal
	adapter adapter
	gate    adapterGate
	wake    chan struct{}
}

func newGateway(j *journal, a adapter) *gateway {
	return &gateway{journal: j, adapter: a, wake: make(chan struct{}, 1)}
}

func publicError(err error) error {
	switch err {
	case nil, tlsjobs.ErrDenied, tlsjobs.ErrBusy, tlsjobs.ErrConflict:
		return err
	default:
		return tlsjobs.ErrUnavailable
	}
}

func validActor(actor string) bool {
	return identifier.MatchString(strings.TrimPrefix(actor, "tenant:"))
}

func (g *gateway) list(ctx context.Context, actor string) ([]tlsjobs.Target, error) {
	if !validActor(actor) {
		return nil, tlsjobs.ErrDenied
	}
	if err := g.gate.acquire(ctx, false); err != nil {
		return nil, err
	}
	defer g.gate.release(false)
	targets, err := g.adapter.list(ctx, actor)
	if err != nil {
		return nil, publicError(err)
	}
	if targets == nil || len(targets) > maxTargets {
		return nil, tlsjobs.ErrUnavailable
	}
	sites := make(map[string]bool, len(targets))
	for _, target := range targets {
		if !validTarget(target) || sites[target.Site] {
			return nil, tlsjobs.ErrUnavailable
		}
		sites[target.Site] = true
	}
	return targets, nil
}

func (g *gateway) inspect(ctx context.Context, actor, site string, generation int32) (tlsjobs.Target, error) {
	target, err := g.adapter.inspect(ctx, actor, site, generation)
	if err != nil {
		return tlsjobs.Target{}, publicError(err)
	}
	if !validTarget(target) || target.Site != site || target.Generation != generation {
		return tlsjobs.Target{}, tlsjobs.ErrUnavailable
	}
	return target, nil
}

func (g *gateway) inspectRecord(ctx context.Context, r record) (tlsjobs.Target, error) {
	target, err := g.inspect(ctx, r.actor, r.Site, r.Generation)
	if err == nil && target.Domain != r.Domain {
		err = tlsjobs.ErrDenied
	}
	return target, err
}

func (g *gateway) current(ctx context.Context, r record, input *tlsjobs.Submission) (tlsjobs.Job, error) {
	target, err := g.inspectRecord(ctx, r)
	// Inspect reports revoked actors or target incarnations as denied. A certificate
	// conflict after those checks still lets the actor read their existing job.
	if err != nil && err != tlsjobs.ErrConflict {
		return tlsjobs.Job{}, err
	}
	if input != nil && r.submission() != *input {
		return tlsjobs.Job{}, tlsjobs.ErrConflict
	}
	if err == nil && r.State == "needs_review" && verifiedReplacement(r, target) {
		if err := g.journal.setState(ctx, r, "renewed", "replacement_verified_on_review", target); err != nil {
			return tlsjobs.Job{}, tlsjobs.ErrUnavailable
		}
	}
	current, err := findRecord(ctx, g.journal.db, byActorID, g.journal.installation, r.actor, r.ID)
	return current.Job, publicError(err)
}

func (g *gateway) status(ctx context.Context, actor, id string) (tlsjobs.Job, error) {
	if !validActor(actor) || !idPattern.MatchString(id) {
		return tlsjobs.Job{}, tlsjobs.ErrDenied
	}
	if err := g.gate.acquire(ctx, false); err != nil {
		return tlsjobs.Job{}, err
	}
	defer g.gate.release(false)
	r, err := findRecord(ctx, g.journal.db, byActorID, g.journal.installation, actor, id)
	if errors.Is(err, sql.ErrNoRows) {
		return tlsjobs.Job{}, tlsjobs.ErrDenied
	}
	if err != nil {
		return tlsjobs.Job{}, tlsjobs.ErrUnavailable
	}
	return g.current(ctx, r, nil)
}

func (g *gateway) submit(ctx context.Context, input tlsjobs.Submission) (tlsjobs.Job, error) {
	if !validActor(input.Actor) || !identifier.MatchString(input.Site) || input.Generation < 1 ||
		!fingerprint.MatchString(input.Baseline) || !idPattern.MatchString(input.RequestID) {
		return tlsjobs.Job{}, tlsjobs.ErrDenied
	}
	if err := g.gate.acquire(ctx, false); err != nil {
		return tlsjobs.Job{}, err
	}
	defer g.gate.release(false)
	r, err := findRecord(ctx, g.journal.db, byRequest, g.journal.installation, input.Actor, input.RequestID)
	if err == nil {
		return g.current(ctx, r, &input)
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return tlsjobs.Job{}, tlsjobs.ErrUnavailable
	}
	target, err := g.inspect(ctx, input.Actor, input.Site, input.Generation)
	if err != nil {
		return tlsjobs.Job{}, err
	}
	r, replay, err := g.journal.reserve(ctx, input, target)
	if err != nil {
		return tlsjobs.Job{}, publicError(err)
	}
	if replay {
		return g.current(ctx, r, &input)
	}
	select {
	case g.wake <- struct{}{}:
	default:
	}
	return r.Job, nil
}

func (g *gateway) work(ctx context.Context) error {
	// At most one job can have crossed the durable side-effect boundary.
	r, err := findRecord(ctx, g.journal.db, ` WHERE state = 'running' AND installation = ?`, g.journal.installation)
	if err == nil {
		if err := g.execute(ctx, r); err != nil {
			return err
		}
	} else if !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	for ctx.Err() == nil {
		r, err := findRecord(ctx, g.journal.db, ` WHERE state = 'queued' AND installation = ? ORDER BY rowid LIMIT 1`, g.journal.installation)
		if errors.Is(err, sql.ErrNoRows) {
			select {
			case <-g.wake:
				continue
			case <-ctx.Done():
				return nil
			}
		}
		if err != nil {
			return err
		}
		if err := g.execute(ctx, r); err != nil {
			return err
		}
	}
	return nil
}

func (g *gateway) execute(ctx context.Context, r record) error {
	if err := g.gate.acquire(ctx, true); err != nil {
		return err
	}
	defer g.gate.release(true)
	if r.State == "running" {
		return g.reconcile(ctx, r, "interrupted")
	}
	before, err := g.inspectRecord(ctx, r)
	if ctx.Err() != nil {
		return nil // queued work can be resumed safely after shutdown
	}
	if err != nil || before.Fingerprint != r.baseline || before.Expires != r.baselineExpires {
		reason := "preflight_failed"
		switch err {
		case tlsjobs.ErrDenied:
			reason = "revoked"
		case tlsjobs.ErrBusy:
			reason = "core_lock_busy"
		case nil, tlsjobs.ErrConflict:
			reason = "review_changed"
		}
		return g.journal.setState(ctx, r, "failed", reason, before)
	}
	if err := g.journal.setState(ctx, r, "running", "started", before); err != nil {
		return err
	}
	r.State = "running"
	after, err := g.adapter.renew(ctx, r.submission())
	if ctx.Err() != nil {
		return nil // the next service instance reconciles running work via inspection
	}
	switch err {
	case errStart, tlsjobs.ErrDenied, tlsjobs.ErrBusy:
		// These exits describe a failure before invoking renewal in the adapter contract.
		reason := "adapter_start_failed"
		if err == tlsjobs.ErrDenied {
			reason = "revoked"
		} else if err == tlsjobs.ErrBusy {
			reason = "core_lock_busy"
		}
		return g.journal.setState(ctx, r, "failed", reason, tlsjobs.Target{})
	case nil:
		if validTarget(after) && after.Site == r.Site && after.Generation == r.Generation && after.Domain == r.Domain {
			if after.Fingerprint == r.baseline && after.Expires == r.baselineExpires && unexpired(after) {
				return g.journal.setState(ctx, r, "not_due", "unchanged_verified", after)
			}
			if verifiedReplacement(r, after) {
				return g.journal.setState(ctx, r, "renewed", "replacement_verified", after)
			}
		}
	}
	// Conflict or a command/verification failure can occur after Certbot changed disk state.
	return g.reconcile(ctx, r, "adapter_outcome_indeterminate")
}

func (g *gateway) reconcile(ctx context.Context, r record, reason string) error {
	observed, err := g.inspectRecord(ctx, r)
	if ctx.Err() != nil {
		return nil
	}
	if err == nil && verifiedReplacement(r, observed) {
		return g.journal.setState(ctx, r, "renewed", "replacement_verified_on_recovery", observed)
	}
	// An unchanged certificate does not establish whether renewal was attempted or was not due.
	if err != nil {
		observed = tlsjobs.Target{}
	}
	return g.journal.setState(ctx, r, "needs_review", reason, observed)
}

func verifiedReplacement(r record, observed tlsjobs.Target) bool {
	// Target expiry is canonical UTC RFC3339, so lexical order is chronological.
	return observed.Fingerprint != r.baseline && observed.Expires > r.baselineExpires && unexpired(observed)
}

func unexpired(target tlsjobs.Target) bool {
	expires, err := time.Parse(time.RFC3339, target.Expires)
	return err == nil && expires.After(time.Now())
}
