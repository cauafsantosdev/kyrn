package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"regexp"
	"slices"
	"strconv"

	"github.com/jackc/pgx/v5"
)

// Serializes concurrent migration runs in one database.
const migrationLock = 0x6b79726e

var migrationName = regexp.MustCompile(`^([0-9]{4})_[a-z0-9_]+\.sql$`)

// Migrate applies pending files in order, each in its own transaction. Replay
// is a no-op. The run stops if an applied file was changed or if the recorded
// history has a gap. Versions beyond the known files are left alone: they were
// applied by a newer release, and rolling back to this one must stay possible.
func Migrate(ctx context.Context, conn *pgx.Conn, files fs.FS) (applied []string, err error) {
	names, err := fs.Glob(files, "*.sql")
	if err != nil {
		return nil, err
	}
	slices.Sort(names)
	if _, err := conn.Exec(ctx, `SELECT pg_advisory_lock($1)`, migrationLock); err != nil {
		return nil, err
	}
	defer conn.Exec(context.WithoutCancel(ctx), `SELECT pg_advisory_unlock($1)`, migrationLock) //nolint:errcheck // the session ends anyway
	if _, err := conn.Exec(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (
		version integer PRIMARY KEY, name text NOT NULL, checksum text NOT NULL, applied_at timestamptz NOT NULL DEFAULT now())`); err != nil {
		return nil, err
	}
	var count, highest int
	if err := conn.QueryRow(ctx, `SELECT count(*), coalesce(max(version), 0) FROM schema_migrations`).Scan(&count, &highest); err != nil {
		return nil, err
	}
	if count != highest {
		return nil, fmt.Errorf("migration history has a gap: %d entries up to version %d", count, highest)
	}
	for i, name := range names {
		m := migrationName.FindStringSubmatch(name)
		if m == nil {
			return applied, fmt.Errorf("invalid migration name %q", name)
		}
		version, _ := strconv.Atoi(m[1])
		if version != i+1 {
			return applied, fmt.Errorf("migration %q breaks the sequence, expected %04d", name, i+1)
		}
		sql, err := fs.ReadFile(files, name)
		if err != nil {
			return applied, err
		}
		digest := sha256.Sum256(sql)
		sum := hex.EncodeToString(digest[:])
		var known string
		switch err := conn.QueryRow(ctx, `SELECT checksum FROM schema_migrations WHERE version = $1`, version).Scan(&known); {
		case err == nil && known == sum:
			continue
		case err == nil:
			return applied, fmt.Errorf("migration %q changed after it was applied", name)
		case err != pgx.ErrNoRows:
			return applied, err
		}
		err = pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, string(sql)); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, `INSERT INTO schema_migrations (version, name, checksum) VALUES ($1, $2, $3)`, version, name, sum)
			return err
		})
		if err != nil {
			return applied, fmt.Errorf("migration %q: %w", name, err)
		}
		applied = append(applied, name)
	}
	return applied, nil
}
