// Package store persists jobs in PostgreSQL. All time comparisons use the
// database clock, so worker clock skew cannot shorten or extend a lease.
package store

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"kyrn.local/reference/internal/job"
)

// SchemaVersion is the oldest schema this build can run on. A newer schema is
// accepted: migrations only add to what the previous release uses, so this
// build keeps working while, and after, its successor migrates the database.
const SchemaVersion = 1

var (
	ErrNotFound    = errors.New("job not found")
	ErrKeyConflict = errors.New("idempotency key was used with a different payload")
	ErrNoJob       = errors.New("no claimable job")
	ErrStaleLease  = errors.New("lease is no longer held")
)

type Store struct{ pool *pgxpool.Pool }

func New(pool *pgxpool.Pool) *Store { return &Store{pool} }

const jobColumns = `id, idempotency_key, status, attempts, max_attempts, coalesce(last_error, ''), accepted_by, created_at, updated_at, seq`

func scanJob(row pgx.Row) (job.Job, error) {
	var j job.Job
	err := row.Scan(&j.ID, &j.Key, &j.Status, &j.Attempts, &j.MaxAttempts, &j.LastError, &j.AcceptedBy, &j.CreatedAt, &j.UpdatedAt, &j.Seq)
	if errors.Is(err, pgx.ErrNoRows) {
		return j, ErrNotFound
	}
	return j, err
}

// Ready checks connectivity and that the required schema is installed.
func (s *Store) Ready(ctx context.Context) error {
	var v int
	if err := s.pool.QueryRow(ctx, `SELECT coalesce(max(version), 0) FROM schema_migrations`).Scan(&v); err != nil {
		return err
	}
	if v < SchemaVersion {
		return fmt.Errorf("schema version %d is older than required %d", v, SchemaVersion)
	}
	return nil
}

// Create inserts a job once per key. The boolean is false for a replay.
func (s *Store) Create(ctx context.Context, key string, observations []int64, version string) (job.Job, bool, error) {
	hash := job.PayloadHash(observations)
	j, err := scanJob(s.pool.QueryRow(ctx, `INSERT INTO jobs (idempotency_key, payload_hash, observations, accepted_by)
		VALUES ($1, $2, $3, $4) ON CONFLICT (idempotency_key) DO NOTHING RETURNING `+jobColumns, key, hash, observations, version))
	if err == nil {
		return j, true, nil
	}
	if !errors.Is(err, ErrNotFound) {
		return j, false, err
	}
	// The conflicting insert has committed: ON CONFLICT waited for it.
	var stored []byte
	if err := s.pool.QueryRow(ctx, `SELECT payload_hash FROM jobs WHERE idempotency_key = $1`, key).Scan(&stored); err != nil {
		return j, false, err
	}
	if !bytes.Equal(stored, hash) {
		return j, false, ErrKeyConflict
	}
	j, err = scanJob(s.pool.QueryRow(ctx, `SELECT `+jobColumns+` FROM jobs WHERE idempotency_key = $1`, key))
	return j, false, err
}

func (s *Store) Get(ctx context.Context, id string) (job.Job, error) {
	return scanJob(s.pool.QueryRow(ctx, `SELECT `+jobColumns+` FROM jobs WHERE id = $1`, id))
}

// List returns the newest jobs first, older than the given sequence number.
func (s *Store) List(ctx context.Context, before int64, limit int) ([]job.Job, error) {
	rows, err := s.pool.Query(ctx, `SELECT `+jobColumns+` FROM jobs WHERE seq < $1 ORDER BY seq DESC LIMIT $2`, before, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(r pgx.CollectableRow) (job.Job, error) { return scanJob(r) })
}

func (s *Store) Result(ctx context.Context, id string) (job.Result, error) {
	var r job.Result
	err := s.pool.QueryRow(ctx, `SELECT job_id, count, min, max, sum, attempt, computed_by, completed_at FROM job_results WHERE job_id = $1`, id).
		Scan(&r.JobID, &r.Count, &r.Min, &r.Max, &r.Sum, &r.Attempt, &r.ComputedBy, &r.CompletedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return r, ErrNotFound
	}
	return r, err
}

// Claim is one delivery of a job. Token and deadline fence every later write.
type Claim struct {
	JobID        string
	Token        string
	Attempt      int
	Observations []int64
}

// ClaimNext leases the oldest claimable job: pending, or running with an
// expired lease. Jobs that exhausted their attempts are marked failed.
func (s *Store) ClaimNext(ctx context.Context, worker, version string, lease time.Duration) (Claim, error) {
	var c Claim
	err := pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `WITH dead AS (
				UPDATE jobs SET status = 'failed', lease_token = NULL, lease_expires_at = NULL,
					last_error = 'lease expired on the final attempt', updated_at = now()
				WHERE id IN (SELECT id FROM jobs WHERE status = 'running' AND lease_expires_at <= clock_timestamp()
					AND attempts >= max_attempts FOR UPDATE SKIP LOCKED)
				RETURNING id, attempts)
			UPDATE job_attempts a SET finished_at = now(), outcome = 'expired'
			FROM dead WHERE a.job_id = dead.id AND a.attempt = dead.attempts`); err != nil {
			return err
		}
		var previous job.Status
		err := tx.QueryRow(ctx, `WITH next AS (
				SELECT id, status FROM jobs
				WHERE (status = 'pending' AND available_at <= now())
				   OR (status = 'running' AND lease_expires_at <= clock_timestamp() AND attempts < max_attempts)
				ORDER BY seq FOR UPDATE SKIP LOCKED LIMIT 1)
			UPDATE jobs j SET status = 'running', attempts = attempts + 1, lease_token = gen_random_uuid(),
				lease_expires_at = clock_timestamp() + $1::interval, updated_at = now()
			FROM next WHERE j.id = next.id
			RETURNING j.id, j.lease_token, j.attempts, j.observations, next.status`, lease).
			Scan(&c.JobID, &c.Token, &c.Attempt, &c.Observations, &previous)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if previous == job.Running {
			if err := finishAttempt(ctx, tx, c.JobID, c.Attempt-1, "expired"); err != nil {
				return err
			}
		}
		_, err = tx.Exec(ctx, `INSERT INTO job_attempts (job_id, attempt, worker, version) VALUES ($1, $2, $3, $4)`,
			c.JobID, c.Attempt, worker, version)
		return err
	})
	if err == nil && c.JobID == "" {
		err = ErrNoJob
	}
	return c, err
}

func finishAttempt(ctx context.Context, tx pgx.Tx, id string, attempt int, outcome string) error {
	_, err := tx.Exec(ctx, `UPDATE job_attempts SET finished_at = clock_timestamp(), outcome = $3 WHERE job_id = $1 AND attempt = $2`, id, attempt, outcome)
	return err
}

// held runs write only while the claim still has authority over its job: the
// job is running, the token is current and the deadline lies in the future.
//
// The row lock and the check are separate statements on purpose. A statement
// that waits for the lock may have read the clock before it started to wait, and
// now() is even older: it is fixed when the transaction begins. The second
// statement starts after the lock was granted, so clock_timestamp() is current.
// Nobody else can claim the job until this transaction ends.
func (s *Store) held(ctx context.Context, c Claim, write func(tx pgx.Tx) error) error {
	return pgx.BeginFunc(ctx, s.pool, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT FROM jobs WHERE id = $1 FOR UPDATE`, c.JobID); err != nil {
			return err
		}
		var valid bool
		err := tx.QueryRow(ctx, `SELECT status = 'running' AND lease_token = $2 AND lease_expires_at > clock_timestamp()
			FROM jobs WHERE id = $1`, c.JobID, c.Token).Scan(&valid)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && !valid) {
			return ErrStaleLease
		}
		if err != nil {
			return err
		}
		return write(tx)
	})
}

// Renew extends a lease that is still held. An expired lease cannot be revived,
// even if no other worker has claimed the job yet.
func (s *Store) Renew(ctx context.Context, c Claim, lease time.Duration) error {
	return s.held(ctx, c, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE jobs SET lease_expires_at = clock_timestamp() + $2::interval, updated_at = clock_timestamp()
			WHERE id = $1`, c.JobID, lease)
		return err
	})
}

// settle ends a delivery. Without a valid lease nothing is written.
func (s *Store) settle(ctx context.Context, c Claim, outcome, update string, args ...any) error {
	return s.held(ctx, c, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE jobs SET lease_token = NULL, lease_expires_at = NULL, updated_at = clock_timestamp(), `+update+
			` WHERE id = $1`, append([]any{c.JobID}, args...)...); err != nil {
			return err
		}
		return finishAttempt(ctx, tx, c.JobID, c.Attempt, outcome)
	})
}

// Complete stores the single authoritative result together with the final
// state. A worker that lost its lease gets ErrStaleLease and changes nothing.
func (s *Store) Complete(ctx context.Context, c Claim, r job.Summary, version string) error {
	return s.held(ctx, c, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE jobs SET status = 'succeeded', lease_token = NULL, lease_expires_at = NULL,
			last_error = NULL, updated_at = clock_timestamp() WHERE id = $1`, c.JobID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO job_results (job_id, attempt, count, min, max, sum, computed_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7)`, c.JobID, c.Attempt, r.Count, r.Min, r.Max, r.Sum, version); err != nil {
			return err
		}
		return finishAttempt(ctx, tx, c.JobID, c.Attempt, "succeeded")
	})
}

// Fail schedules a retry after the backoff, or ends the job on its last attempt.
func (s *Store) Fail(ctx context.Context, c Claim, reason string, backoff time.Duration) error {
	return s.settle(ctx, c, "failed", `status = CASE WHEN attempts >= max_attempts THEN 'failed' ELSE 'pending' END,
		available_at = clock_timestamp() + $3::interval, last_error = $2`, reason, backoff)
}

// Release returns an interrupted job to the queue without waiting for expiry.
func (s *Store) Release(ctx context.Context, c Claim) error {
	return s.settle(ctx, c, "released", `status = CASE WHEN attempts >= max_attempts THEN 'failed' ELSE 'pending' END,
		last_error = 'worker shut down during processing'`)
}
