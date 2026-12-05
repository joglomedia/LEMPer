package auth

import "database/sql"

// SetInstallationID ends transient access from an earlier installation. A
// normal restart keeps the same identifier and leaves the current access intact.
func (s *Store) SetInstallationID(id string) error {
	if id == "" {
		return errStore
	}
	return s.write(func(tx *sql.Tx) error {
		if _, err := tx.Exec(`CREATE TABLE IF NOT EXISTS installation (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    id TEXT NOT NULL
)`); err != nil {
			return errStore
		}
		result, err := tx.Exec(`INSERT INTO installation (singleton, id) VALUES (1, ?)
ON CONFLICT(singleton) DO UPDATE SET id = excluded.id WHERE installation.id != excluded.id`, id)
		if err != nil {
			return errStore
		}
		changed, err := result.RowsAffected()
		if err != nil {
			return errStore
		}
		if changed == 0 {
			return nil
		}
		if _, err := tx.Exec(`DELETE FROM sessions`); err != nil {
			return errStore
		}
		if _, err := tx.Exec(`UPDATE accounts
SET state = 'disabled', revision = revision + 1, invite_digest = NULL, invite_expires = 0,
    totp_secret = NULL, attempt_count = 0, attempt_until = 0 WHERE state = 'pending'`); err != nil {
			return errStore
		}
		return nil
	})
}
