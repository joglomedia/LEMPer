package cacheworker

import (
	"context"
	"database/sql"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
	"golang.org/x/sys/unix"
	_ "modernc.org/sqlite"
)

const schema = `
CREATE TABLE IF NOT EXISTS cache_jobs (
    sequence INTEGER PRIMARY KEY,
    id TEXT UNIQUE NOT NULL,
    binding TEXT NOT NULL,
    request_id TEXT NOT NULL,
    operation TEXT NOT NULL,
    path TEXT NOT NULL,
    state TEXT NOT NULL CHECK(state IN ('queued','running','verified','failed','revoked')),
    reason TEXT NOT NULL DEFAULT '',
    baseline TEXT NOT NULL DEFAULT '',
    applied INTEGER NOT NULL DEFAULT 0,
    attempts INTEGER NOT NULL DEFAULT 0,
    next_at INTEGER NOT NULL DEFAULT 0,
    UNIQUE(binding, request_id)
);
CREATE INDEX IF NOT EXISTS cache_jobs_active ON cache_jobs(sequence) WHERE state IN ('queued','running');
`

var (
	errConflict = errors.New("request conflict")
	errFull     = errors.New("queue full")
	errRevoked  = errors.New("cache binding revoked")
)

type journal struct {
	db  *sql.DB
	dir *os.File
}

type job struct {
	id, binding, state, reason, baseline string
	input                                cachecontract.Submission
	applied                              bool
	attempts                             int
	nextAt                               int64
}

func openJournal(ctx context.Context, path string) (*journal, error) {
	dirPath := filepath.Dir(path)
	if !gateway.TrustedDirectories(dirPath) || !privateMode(dirPath, os.ModeDir|0o700) {
		return nil, errors.New("unsafe cache journal directory")
	}
	dir, err := os.Open(dirPath)
	if err != nil {
		return nil, err
	}
	if err := unix.Flock(int(dir.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		dir.Close()
		return nil, err
	}
	db, err := openDB(ctx, path, dir)
	if err != nil {
		dir.Close()
		return nil, err
	}
	return &journal{db: db, dir: dir}, nil
}

func privateMode(path string, mode os.FileMode) bool {
	info, err := os.Lstat(path)
	return err == nil && privateInfo(info, mode)
}

func privateInfo(info os.FileInfo, mode os.FileMode) bool {
	return privateInfoOwnedBy(info, mode, 0, 0)
}

func privateInfoOwnedBy(info os.FileInfo, mode os.FileMode, uid, gid uint32) bool {
	if info.Mode() != mode {
		return false
	}
	owner := info.Sys().(*syscall.Stat_t)
	return owner.Uid == uid && owner.Gid == gid && (mode.IsDir() || owner.Nlink == 1)
}

func openDB(ctx context.Context, path string, dir *os.File) (*sql.DB, error) {
	// openJournal has already checked that the locked directory is root-owned.
	info, err := dir.Stat()
	if err != nil {
		return nil, err
	}
	owner := info.Sys().(*syscall.Stat_t)
	for _, suffix := range []string{"", "-journal", "-wal", "-shm"} {
		file, err := os.Lstat(path + suffix)
		if !errors.Is(err, os.ErrNotExist) && (err != nil || !privateInfoOwnedBy(file, 0o600, owner.Uid, owner.Gid)) {
			return nil, errors.New("unsafe cache journal file")
		}
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err == nil {
		if f.Close() != nil || dir.Sync() != nil {
			return nil, errors.New("unable to synchronize cache journal file")
		}
	} else if !errors.Is(err, os.ErrExist) {
		return nil, err
	}
	dsn := url.URL{Scheme: "file", Path: path}
	dsn.RawQuery = url.Values{
		"_txlock": {"immediate"},
		"_pragma": {"busy_timeout(1500)", "journal_mode(DELETE)", "synchronous(EXTRA)"},
	}.Encode()
	db, err := sql.Open("sqlite", dsn.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	if _, err := db.ExecContext(ctx, schema); err != nil {
		db.Close()
		return nil, err
	}
	return db, nil
}

func (j *journal) close() {
	j.db.Close()
	j.dir.Close()
}

const jobFields = "SELECT id,binding,request_id,operation,path,state,reason,baseline,applied,attempts,next_at FROM cache_jobs"

func scanJob(row *sql.Row) (job, error) {
	var j job
	err := row.Scan(&j.id, &j.binding, &j.input.RequestID, &j.input.Operation, &j.input.Path, &j.state,
		&j.reason, &j.baseline, &j.applied, &j.attempts, &j.nextAt)
	return j, err
}

func (j *journal) submit(ctx context.Context, binding string, input cachecontract.Submission) (string, error) {
	tx, err := j.db.BeginTx(ctx, nil)
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	old, err := scanJob(tx.QueryRowContext(ctx, jobFields+" WHERE binding = ? AND request_id = ?", binding, input.RequestID))
	if err == nil {
		if old.input != input {
			return "", errConflict
		}
		return old.id, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	var total, active int
	wordpress := strings.HasSuffix(binding, wordpressSuffix)
	panel := strings.Contains(binding, panelScope)
	pattern := "*"
	switch {
	case panel:
		pattern = "*" + panelScope + "*"
	case wordpress:
		pattern = "*" + wordpressSuffix
	}
	err = tx.QueryRowContext(ctx, `SELECT count(CASE WHEN binding GLOB ? AND (? OR binding NOT GLOB ?) THEN 1 END),
count(CASE WHEN state IN ('queued','running') THEN 1 END) FROM cache_jobs`,
		pattern, panel || wordpress, "*:*").Scan(&total, &active)
	if err != nil {
		return "", err
	}
	if total >= 4096 || active >= 16 {
		return "", errFull
	}
	if wordpress || panel {
		err = tx.QueryRowContext(ctx, `SELECT count(*) FROM cache_jobs WHERE binding GLOB ? AND state IN ('queued','running')`, pattern).Scan(&active)
		if err != nil {
			return "", err
		}
		if active >= 4 {
			return "", errFull
		}
	}
	id := cachecontract.NewRequestID()
	_, err = tx.ExecContext(ctx, `INSERT INTO cache_jobs(id,binding,request_id,operation,path,state) VALUES (?,?,?,?,?,'queued')`,
		id, binding, input.RequestID, input.Operation, input.Path)
	if err != nil {
		return "", err
	}
	return id, tx.Commit()
}

func (j *journal) status(ctx context.Context, binding, id string) (job, error) {
	return scanJob(j.db.QueryRowContext(ctx, jobFields+" WHERE binding = ? AND id = ?", binding, id))
}

func (j *journal) panelStatus(ctx context.Context, binding, id string) (job, error) {
	return scanJob(j.db.QueryRowContext(ctx, jobFields+" WHERE binding GLOB ? AND id = ?", binding+panelScope+"*", id))
}

func (j *journal) next(ctx context.Context) (job, error) {
	return scanJob(j.db.QueryRowContext(ctx, jobFields+" WHERE state IN ('queued','running') ORDER BY sequence LIMIT 1"))
}

func (j *journal) update(ctx context.Context, r job) error {
	_, err := j.db.ExecContext(ctx, `UPDATE cache_jobs SET state=?,reason=?,baseline=?,applied=?,attempts=?,next_at=? WHERE id=?`,
		r.state, r.reason, r.baseline, r.applied, r.attempts, r.nextAt, r.id)
	return err
}

func (j *journal) revokeOthers(ctx context.Context, binding, wordpress string) error {
	_, err := j.db.ExecContext(ctx, `UPDATE cache_jobs SET state='revoked', reason='binding_changed'
WHERE binding NOT IN (?,?) AND binding NOT GLOB ? AND state IN ('queued','running')`, binding, wordpress, binding+panelScope+"*")
	return err
}

func retryAt(now time.Time, attempts int) int64 {
	return now.Add(time.Duration(1<<attempts) * time.Second).Unix()
}
