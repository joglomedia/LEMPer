// Package cacheworker processes durable jobs for one dedicated Nginx cache.
package cacheworker

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
)

type backend interface {
	current() bool
	authorizeWordPress(context.Context) error
	prepare(context.Context) (string, error)
	invalidate(context.Context, job) error
	verify(context.Context, cachecontract.Submission) error
}

type panelBackend interface {
	authorizePanel(context.Context, panelClaim) (PanelStatus, error)
	preparePanel(context.Context, job) (string, error)
}

type worker struct {
	journal   *journal
	target    backend
	panel     panelBackend
	binding   string
	wordpress string
	site      string
	gen       int32
	wake      chan struct{}
}

func (w *worker) notify() {
	select {
	case w.wake <- struct{}{}:
	default:
	}
}

func (w *worker) run(ctx context.Context) error {
	poll := time.NewTicker(time.Second)
	defer poll.Stop()
	for {
		if ctx.Err() != nil {
			return nil
		}
		worked, err := w.step(ctx, time.Now())
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		if !worked {
			select {
			case <-ctx.Done():
			case <-w.wake:
			case <-poll.C:
			}
		}
	}
}

func (w *worker) step(ctx context.Context, now time.Time) (bool, error) {
	binding, wordpress := w.binding, w.wordpress
	if !w.target.current() {
		binding, wordpress = "", ""
	}
	if err := w.journal.revokeOthers(ctx, binding, wordpress); err != nil {
		return false, err
	}
	r, err := w.journal.next(ctx)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && r.nextAt > now.Unix()) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	r.state = "running"
	if err := w.journal.update(ctx, r); err != nil {
		return false, err
	}
	wordpressJob := strings.HasSuffix(r.binding, wordpressSuffix)
	panel := claimFromJob(r)
	authorizePanel := func() error {
		if w.panel == nil {
			return errRevoked
		}
		_, err := w.panel.authorizePanel(ctx, *panel)
		return err
	}
	if panel != nil {
		if err := authorizePanel(); err != nil {
			return true, w.finish(ctx, r, now, "authorization_check_failed", err)
		}
	}
	if wordpressJob {
		if err := w.target.authorizeWordPress(ctx); err != nil {
			return true, w.finish(ctx, r, now, "authorization_check_failed", err)
		}
	}
	if !r.applied {
		if r.baseline == "" {
			if panel != nil {
				r.baseline, err = w.panel.preparePanel(ctx, r)
			} else {
				r.baseline, err = w.target.prepare(ctx)
			}
			if err != nil {
				return true, w.finish(ctx, r, now, "prepare_failed", err)
			}
			if err := w.journal.update(ctx, r); err != nil {
				return false, err
			}
		}
		if err := w.target.invalidate(ctx, r); err != nil {
			return true, w.finish(ctx, r, now, "invalidation_failed", err)
		}
		r.applied, r.attempts = true, 0
		if err := w.journal.update(ctx, r); err != nil {
			return false, err
		}
	}
	err = w.target.verify(ctx, r.input)
	if err == nil && panel != nil {
		if err := authorizePanel(); err != nil {
			return true, w.finish(ctx, r, now, "authorization_check_failed", err)
		}
	}
	if err == nil && wordpressJob {
		if err := w.target.authorizeWordPress(ctx); err != nil {
			return true, w.finish(ctx, r, now, "authorization_check_failed", err)
		}
	}
	return true, w.finish(ctx, r, now, "verification_failed", err)
}

func (w *worker) finish(ctx context.Context, r job, now time.Time, reason string, err error) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	switch {
	case errors.Is(err, errRevoked) || !w.target.current():
		r.state, r.reason = "revoked", "binding_changed"
	case errors.Is(err, errConflict):
		r.state, r.reason = "failed", "configuration_changed"
	case err == nil:
		r.state, r.reason = "verified", ""
	default:
		r.attempts++
		if r.attempts >= 4 {
			r.state, r.reason = "failed", reason
		} else {
			r.nextAt = retryAt(now, r.attempts)
		}
	}
	return w.journal.update(ctx, r)
}
