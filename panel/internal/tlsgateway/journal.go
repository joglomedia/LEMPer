package tlsgateway

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
	"golang.org/x/sys/unix"
	_ "modernc.org/sqlite"
)

const stateDir = "/var/lib/lemper-panel-jobs"
const maxQueued = 8

const schema = `
CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY,
    installation TEXT NOT NULL,
    actor TEXT NOT NULL,
    request_id TEXT NOT NULL,
    site TEXT NOT NULL,
    generation INTEGER NOT NULL,
    domain TEXT NOT NULL,
    baseline TEXT NOT NULL,
    baseline_expires TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('queued','running','renewed','not_due','failed','needs_review')),
    UNIQUE (installation, actor, request_id)
);
CREATE INDEX IF NOT EXISTS jobs_by_state ON jobs (state);
CREATE UNIQUE INDEX IF NOT EXISTS jobs_unfinished_domain ON jobs (domain)
    WHERE state IN ('queued','running','needs_review');
CREATE UNIQUE INDEX IF NOT EXISTS jobs_active_site ON jobs (site) WHERE state IN ('queued','running');
CREATE UNIQUE INDEX IF NOT EXISTS jobs_running ON jobs (state) WHERE state = 'running';
CREATE TABLE IF NOT EXISTS job_events (
    sequence INTEGER PRIMARY KEY,
    job_id TEXT NOT NULL REFERENCES jobs(id),
    recorded_at TEXT NOT NULL,
    state TEXT NOT NULL,
    reason TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    expires TEXT NOT NULL
);`

type journal struct {
	db           *sql.DB
	dir          *os.File
	installation string
}

type record struct {
	tlsjobs.Job
	actor, request, baseline, baselineExpires string
}

func (r record) submission() tlsjobs.Submission {
	return tlsjobs.Submission{Actor: r.actor, Site: r.Site, Generation: r.Generation, Baseline: r.baseline, RequestID: r.request}
}

func openJournal(ctx context.Context, path, installation string) (*journal, error) {
	info, err := os.Lstat(path)
	if err != nil || info.Mode() != os.ModeDir|0o700 || stat(info).Uid != 0 || stat(info).Gid != 0 {
		return nil, tlsjobs.ErrUnavailable
	}
	dir, err := os.Open(path)
	if err != nil {
		return nil, tlsjobs.ErrUnavailable
	}
	// Hold a gateway lifetime lock, independent of the LEMPer operation lock.
	if err := unix.Flock(int(dir.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		dir.Close()
		return nil, tlsjobs.ErrUnavailable
	}
	dbPath := filepath.Join(path, "jobs.db")
	db, err := openDB(ctx, dbPath, dir)
	if err != nil {
		dir.Close()
		return nil, tlsjobs.ErrUnavailable
	}
	j := &journal{db: db, dir: dir, installation: installation}
	if err := j.archivePrevious(ctx); err != nil {
		j.close()
		return nil, tlsjobs.ErrUnavailable
	}
	return j, nil
}

func openDB(ctx context.Context, path string, dir *os.File) (*sql.DB, error) {
	for _, suffix := range []string{"", "-journal", "-wal", "-shm"} {
		info, err := os.Lstat(path + suffix)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil || info.Mode() != 0o600 || stat(info).Uid != 0 || stat(info).Gid != 0 || stat(info).Nlink != 1 {
			return nil, tlsjobs.ErrUnavailable
		}
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err == nil {
		if file.Close() != nil || dir.Sync() != nil {
			return nil, tlsjobs.ErrUnavailable
		}
	} else if !errors.Is(err, os.ErrExist) {
		return nil, tlsjobs.ErrUnavailable
	}
	dsn := url.URL{Scheme: "file", Path: path}
	dsn.RawQuery = url.Values{
		"_txlock": {"immediate"},
		"_pragma": {"busy_timeout(1500)", "journal_mode(DELETE)", "synchronous(EXTRA)", "foreign_keys(ON)"},
	}.Encode()
	db, err := sql.Open("sqlite", dsn.String())
	if err != nil {
		return nil, tlsjobs.ErrUnavailable
	}
	db.SetMaxOpenConns(1)
	if _, err := db.ExecContext(ctx, schema); err != nil {
		db.Close()
		return nil, tlsjobs.ErrUnavailable
	}
	return db, nil
}

func (j *journal) close() {
	j.db.Close()
	j.dir.Close()
}

func (j *journal) archivePrevious(ctx context.Context) error {
	tx, err := j.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	const previousWork = ` WHERE installation != ? AND state IN ('queued','running')`
	const terminal = `CASE state WHEN 'queued' THEN 'failed' ELSE 'needs_review' END`
	_, err = tx.ExecContext(ctx, `INSERT INTO job_events (job_id, recorded_at, state, reason, fingerprint, expires)
SELECT id, ?, `+terminal+`, CASE state WHEN 'queued' THEN 'installation_ended_queued' ELSE 'installation_ended_running' END, '', ''
FROM jobs`+previousWork, time.Now().UTC().Format(time.RFC3339Nano), j.installation)
	if err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `UPDATE jobs SET state = `+terminal+previousWork, j.installation); err != nil {
		return err
	}
	return tx.Commit()
}

const recordColumns = `SELECT id, site, generation, domain, state, actor, request_id, baseline, baseline_expires FROM jobs`
const byRequest = ` WHERE installation = ? AND actor = ? AND request_id = ?`
const byActorID = ` WHERE installation = ? AND actor = ? AND id = ?`

type lookup interface {
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

func findRecord(ctx context.Context, q lookup, where string, args ...any) (record, error) {
	var r record
	err := q.QueryRowContext(ctx, recordColumns+where, args...).Scan(
		&r.ID, &r.Site, &r.Generation, &r.Domain, &r.State, &r.actor, &r.request, &r.baseline, &r.baselineExpires)
	return r, err
}

func event(ctx context.Context, tx *sql.Tx, id, state, reason string, observed tlsjobs.Target) error {
	_, err := tx.ExecContext(ctx, `INSERT INTO job_events (job_id, recorded_at, state, reason, fingerprint, expires)
VALUES (?, ?, ?, ?, ?, ?)`, id, time.Now().UTC().Format(time.RFC3339Nano), state, reason, observed.Fingerprint, observed.Expires)
	return err
}

func transition(ctx context.Context, tx *sql.Tx, r record, state, reason string, observed tlsjobs.Target) error {
	res, err := tx.ExecContext(ctx, `UPDATE jobs SET state = ? WHERE id = ? AND state = ?`, state, r.ID, r.State)
	if err != nil {
		return err
	}
	changed, err := res.RowsAffected()
	if err != nil || changed == 0 {
		return err
	}
	return event(ctx, tx, r.ID, state, reason, observed)
}

func (j *journal) setState(ctx context.Context, r record, state, reason string, observed tlsjobs.Target) error {
	tx, err := j.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := transition(ctx, tx, r, state, reason, observed); err != nil {
		return err
	}
	return tx.Commit()
}

func (j *journal) reserve(ctx context.Context, input tlsjobs.Submission, target tlsjobs.Target) (record, bool, error) {
	tx, err := j.db.BeginTx(ctx, nil)
	if err != nil {
		return record{}, false, err
	}
	defer tx.Rollback()
	if r, err := findRecord(ctx, tx, byRequest, j.installation, input.Actor, input.RequestID); !errors.Is(err, sql.ErrNoRows) {
		return r, true, err
	}
	if target.Fingerprint != input.Baseline {
		return record{}, false, tlsjobs.ErrConflict
	}
	var active, queued int
	if err := tx.QueryRowContext(ctx, `SELECT
    (SELECT count(*) FROM jobs WHERE state IN ('queued','running') AND (site = ? OR domain = ?)),
    (SELECT count(*) FROM jobs WHERE state = 'queued')`, input.Site, target.Domain).Scan(&active, &queued); err != nil {
		return record{}, false, err
	}
	if active != 0 || queued >= maxQueued {
		return record{}, false, tlsjobs.ErrBusy
	}
	old, err := findRecord(ctx, tx, ` WHERE domain = ? AND state = 'needs_review'`, target.Domain)
	switch {
	case err == nil:
		if err := closePreviousReview(ctx, tx, old, target); err != nil {
			return record{}, false, err
		}
	case !errors.Is(err, sql.ErrNoRows):
		return record{}, false, err
	}
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return record{}, false, err
	}
	r := record{
		Job:   tlsjobs.Job{ID: hex.EncodeToString(random[:]), Site: input.Site, Generation: input.Generation, Domain: target.Domain, State: "queued"},
		actor: input.Actor, request: input.RequestID, baseline: input.Baseline, baselineExpires: target.Expires,
	}
	_, err = tx.ExecContext(ctx, `INSERT INTO jobs (id, installation, actor, request_id, site, generation, domain, baseline, baseline_expires, state)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued')`, r.ID, j.installation, r.actor, r.request, r.Site, r.Generation, r.Domain, r.baseline, target.Expires)
	if err != nil {
		return record{}, false, err
	}
	if err := event(ctx, tx, r.ID, "queued", "accepted", target); err != nil {
		return record{}, false, err
	}
	return r, false, tx.Commit()
}

func closePreviousReview(ctx context.Context, tx *sql.Tx, old record, target tlsjobs.Target) error {
	if old.Site != target.Site || old.Domain != target.Domain {
		return tlsjobs.ErrConflict
	}
	if old.Generation == target.Generation && verifiedReplacement(old, target) {
		return transition(ctx, tx, old, "renewed", "replacement_verified_on_review", target)
	}
	if old.Generation < target.Generation && old.baseline == target.Fingerprint && old.baselineExpires == target.Expires {
		return transition(ctx, tx, old, "failed", "superseded_by_reviewed_generation", target)
	}
	return tlsjobs.ErrConflict
}
