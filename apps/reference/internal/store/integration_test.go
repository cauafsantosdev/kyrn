//go:build integration

package store_test

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"sync"
	"testing"
	"testing/fstest"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"kyrn.local/reference/internal/job"
	"kyrn.local/reference/internal/store"
	"kyrn.local/reference/internal/worker"
	"kyrn.local/reference/migrations"
)

var (
	ctx                = context.Background()
	owner              *pgx.Conn
	apiPool, workPool  *pgxpool.Pool
	apiStore, workStor *store.Store
	connectOwner       func() *pgx.ConnConfig
)

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func TestMain(m *testing.M) {
	target, err := ownedTarget(ctx)
	if err != nil {
		fmt.Fprintln(os.Stderr, "refusing to run integration tests:", err)
		os.Exit(1)
	}
	owner = must(pgx.ConnectConfig(ctx, target.config("owner")))
	must(store.Migrate(ctx, owner, migrations.FS))
	apiPool, workPool = target.pool("api", 20), target.pool("worker", 16)
	apiStore, workStor = store.New(apiPool), store.New(workPool)
	connectOwner = func() *pgx.ConnConfig { return target.config("owner") }
	os.Exit(m.Run())
}

func reset(t *testing.T) {
	t.Helper()
	if _, err := owner.Exec(ctx, `TRUNCATE jobs, job_attempts, job_results`); err != nil {
		t.Fatal(err)
	}
}

func create(t *testing.T, key string, obs ...int64) job.Job {
	t.Helper()
	j, created, err := apiStore.Create(ctx, key, obs, "test")
	if err != nil || !created {
		t.Fatalf("create %s: created=%v err=%v", key, created, err)
	}
	return j
}

func claim(t *testing.T, lease time.Duration) store.Claim {
	t.Helper()
	c, err := workStor.ClaimNext(ctx, "w", "test", lease)
	if err != nil {
		t.Fatalf("claim: %v", err)
	}
	return c
}

func outcomes(t *testing.T, id string) string {
	t.Helper()
	var s string
	if err := owner.QueryRow(ctx, `SELECT coalesce(string_agg(coalesce(outcome, 'open'), ',' ORDER BY attempt), '') FROM job_attempts WHERE job_id = $1`, id).Scan(&s); err != nil {
		t.Fatal(err)
	}
	return s
}

func quiet() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func TestMigrationReplayIsANoOp(t *testing.T) {
	applied, err := store.Migrate(ctx, owner, migrations.FS)
	if err != nil || len(applied) != 0 {
		t.Fatalf("applied=%v err=%v", applied, err)
	}
}

func TestMigrationFailuresAndConcurrency(t *testing.T) {
	// A separate schema keeps these cases away from the application tables.
	connect := func() *pgx.Conn {
		cfg := connectOwner()
		cfg.RuntimeParams["search_path"] = "migration_test"
		return must(pgx.ConnectConfig(ctx, cfg))
	}
	if _, err := owner.Exec(ctx, `CREATE SCHEMA migration_test`); err != nil {
		t.Fatal(err)
	}
	defer owner.Exec(ctx, `DROP SCHEMA migration_test CASCADE`)
	files := fstest.MapFS{"0001_a.sql": {Data: []byte(`CREATE TABLE a (x int)`)}, "0002_b.sql": {Data: []byte(`ALTER TABLE a ADD COLUMN y int`)}}

	var wg sync.WaitGroup
	errs := make([]error, 6)
	total := make([]int, 6)
	for i := range errs {
		wg.Go(func() {
			c := connect()
			defer c.Close(ctx)
			applied, err := store.Migrate(ctx, c, files)
			errs[i], total[i] = err, len(applied)
		})
	}
	wg.Wait()
	sum := 0
	for i := range errs {
		if errs[i] != nil {
			t.Fatal(errs[i])
		}
		sum += total[i]
	}
	if sum != 2 {
		t.Fatalf("migrations applied %d times, want 2", sum)
	}

	conn := connect()
	defer conn.Close(ctx)
	broken := fstest.MapFS{"0001_a.sql": files["0001_a.sql"], "0002_b.sql": files["0002_b.sql"],
		"0003_c.sql": {Data: []byte(`CREATE TABLE c (x int); SELECT 1/0`)}}
	if _, err := store.Migrate(ctx, conn, broken); err == nil {
		t.Fatal("broken migration succeeded")
	}
	var leftover bool
	if err := conn.QueryRow(ctx, `SELECT to_regclass('c') IS NOT NULL OR EXISTS (SELECT FROM schema_migrations WHERE version = 3)`).Scan(&leftover); err != nil || leftover {
		t.Fatalf("failed migration left traces: %v %v", leftover, err)
	}
	edited := fstest.MapFS{"0001_a.sql": {Data: []byte(`CREATE TABLE a (x bigint)`)}}
	if _, err := store.Migrate(ctx, conn, edited); err == nil || !strings.Contains(err.Error(), "changed after it was applied") {
		t.Fatalf("edited migration: %v", err)
	}
	if _, err := conn.Exec(ctx, `DELETE FROM schema_migrations WHERE version = 1`); err != nil {
		t.Fatal(err)
	}
	if _, err := store.Migrate(ctx, conn, files); err == nil || !strings.Contains(err.Error(), "history has a gap") {
		t.Fatalf("incomplete history: %v", err)
	}
}

// A rollback, or a rolling update in progress, runs this build against the
// schema of its successor. The successor here is synthetic but additive, as the
// migration rules require.
func TestThisReleaseRunsOnANewerSchema(t *testing.T) {
	reset(t)
	first := must(migrations.FS.ReadFile("0001_jobs.sql"))
	newer := fstest.MapFS{"0001_jobs.sql": {Data: first}, "0002_later.sql": {Data: []byte(`
		ALTER TABLE jobs ADD COLUMN priority integer NOT NULL DEFAULT 0;
		CREATE TABLE later (x int)`)}}
	if applied, err := store.Migrate(ctx, owner, newer); err != nil || len(applied) != 1 {
		t.Fatalf("applied=%v err=%v", applied, err)
	}
	t.Cleanup(func() {
		if _, err := owner.Exec(ctx, `DROP TABLE later; ALTER TABLE jobs DROP COLUMN priority; DELETE FROM schema_migrations WHERE version = 2`); err != nil {
			t.Error(err)
		}
	})
	if applied, err := store.Migrate(ctx, owner, migrations.FS); err != nil || len(applied) != 0 {
		t.Fatalf("this release's migration on the newer schema: applied=%v err=%v", applied, err)
	}
	if err := errors.Join(apiStore.Ready(ctx), workStor.Ready(ctx)); err != nil {
		t.Fatal(err)
	}
	j := create(t, "older", 4, 5)
	if err := workStor.Complete(ctx, claim(t, time.Minute), job.Summary{Count: 2, Min: 4, Max: 5, Sum: 9}, "older"); err != nil {
		t.Fatal(err)
	}
	if r := must(apiStore.Result(ctx, j.ID)); r.Sum != 9 {
		t.Fatalf("%+v", r)
	}
}

func TestConcurrentDuplicateSubmissions(t *testing.T) {
	reset(t)
	const n = 64
	ids, created := make([]string, n), make([]bool, n)
	var wg sync.WaitGroup
	for i := range n {
		wg.Go(func() {
			j, c, err := apiStore.Create(ctx, "same", []int64{1, 2, 3}, "test")
			if err != nil {
				t.Error(err)
			}
			ids[i], created[i] = j.ID, c
		})
	}
	wg.Wait()
	winners := 0
	for i := range n {
		if created[i] {
			winners++
		}
		if ids[i] != ids[0] {
			t.Fatalf("different jobs for one key: %s and %s", ids[i], ids[0])
		}
	}
	var rows int
	_ = owner.QueryRow(ctx, `SELECT count(*) FROM jobs`).Scan(&rows)
	if winners != 1 || rows != 1 {
		t.Fatalf("winners=%d rows=%d", winners, rows)
	}
}

func TestConflictingPayload(t *testing.T) {
	reset(t)
	first := create(t, "k", 1, 2)
	if _, _, err := apiStore.Create(ctx, "k", []int64{2, 1}, "test"); !errors.Is(err, store.ErrKeyConflict) {
		t.Fatalf("got %v", err)
	}
	replay, created, err := apiStore.Create(ctx, "k", []int64{1, 2}, "test")
	if err != nil || created || replay.ID != first.ID {
		t.Fatalf("replay: %+v %v %v", replay, created, err)
	}
}

func TestParallelWorkersProduceOneResultPerJob(t *testing.T) {
	reset(t)
	const jobs = 200
	want := map[string]job.Summary{}
	for i := range int64(jobs) {
		j := create(t, fmt.Sprintf("p%d", i), i, -i, 2*i)
		want[j.ID] = job.Summary{Count: 3, Min: -i, Max: 2 * i, Sum: 2 * i}
	}
	run, stop := context.WithCancel(ctx)
	var wg sync.WaitGroup
	for i := range 8 {
		w := &worker.Worker{Store: workStor, Log: quiet(), Name: fmt.Sprint("w", i), Version: "test", Lease: 10 * time.Second, Poll: 10 * time.Millisecond}
		wg.Go(func() { w.Run(run) })
	}
	deadline := time.Now().Add(30 * time.Second)
	for done := 0; done < jobs && time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		_ = owner.QueryRow(ctx, `SELECT count(*) FROM job_results`).Scan(&done)
	}
	stop()
	wg.Wait()
	for id, w := range want {
		r, err := apiStore.Result(ctx, id)
		if err != nil || r.Summary != w || r.Attempt != 1 {
			t.Fatalf("job %s: %+v %v, want %+v", id, r, err, w)
		}
	}
}

func TestExpiredLeaseIsRecoveredAndStaleCompletionRejected(t *testing.T) {
	reset(t)
	j := create(t, "lease", 5, 6)
	stale := claim(t, 300*time.Millisecond)
	if _, err := workStor.ClaimNext(ctx, "w2", "test", time.Second); !errors.Is(err, store.ErrNoJob) {
		t.Fatalf("a leased job was claimed twice: %v", err)
	}
	time.Sleep(400 * time.Millisecond)
	current := claim(t, 10*time.Second)
	if current.JobID != j.ID || current.Attempt != 2 || current.Token == stale.Token {
		t.Fatalf("unexpected reclaim: %+v", current)
	}
	wrong := job.Summary{Count: 1, Min: 999, Max: 999, Sum: 999}
	for name, err := range map[string]error{
		"complete": workStor.Complete(ctx, stale, wrong, "stale"),
		"renew":    workStor.Renew(ctx, stale, time.Minute),
		"fail":     workStor.Fail(ctx, stale, "x", 0),
		"release":  workStor.Release(ctx, stale),
	} {
		if !errors.Is(err, store.ErrStaleLease) {
			t.Fatalf("stale %s: %v", name, err)
		}
	}
	if err := workStor.Complete(ctx, current, job.Summary{Count: 2, Min: 5, Max: 6, Sum: 11}, "current"); err != nil {
		t.Fatal(err)
	}
	if err := workStor.Complete(ctx, stale, wrong, "stale"); !errors.Is(err, store.ErrStaleLease) {
		t.Fatalf("stale completion after success: %v", err)
	}
	r := must(apiStore.Result(ctx, j.ID))
	if r.Sum != 11 || r.Attempt != 2 || r.ComputedBy != "current" || outcomes(t, j.ID) != "expired,succeeded" {
		t.Fatalf("result %+v, attempts %s", r, outcomes(t, j.ID))
	}
}

// leaseWrites are all operations that need authority over a job.
var leaseWrites = map[string]func(store.Claim) error{
	"renew": func(c store.Claim) error { return workStor.Renew(ctx, c, time.Minute) },
	"complete": func(c store.Claim) error {
		return workStor.Complete(ctx, c, job.Summary{Count: 1, Min: 999, Max: 999, Sum: 999}, "stale")
	},
	"fail":    func(c store.Claim) error { return workStor.Fail(ctx, c, "stale", 0) },
	"release": func(c store.Claim) error { return workStor.Release(ctx, c) },
}

type querier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}

// contents returns every column of every job, attempt and result.
func contents(t *testing.T, q querier) string {
	t.Helper()
	var s string
	if err := q.QueryRow(ctx, `SELECT concat_ws(E'\n--\n', (SELECT string_agg(j::text, E'\n' ORDER BY seq) FROM jobs j),
		(SELECT string_agg(a::text, E'\n' ORDER BY job_id, attempt) FROM job_attempts a),
		(SELECT string_agg(r::text, E'\n' ORDER BY job_id) FROM job_results r))`).Scan(&s); err != nil {
		t.Fatal(err)
	}
	return s
}

// expired asks the database clock, the only one that counts.
func expired(t *testing.T, q querier, id string) bool {
	t.Helper()
	var past bool
	if err := q.QueryRow(ctx, `SELECT lease_expires_at <= clock_timestamp() FROM jobs WHERE id = $1`, id).Scan(&past); err != nil {
		t.Fatal(err)
	}
	return past
}

func waitExpired(t *testing.T, q querier, id string) {
	t.Helper()
	for !expired(t, q, id) {
		time.Sleep(10 * time.Millisecond)
	}
}

// recovers proves that another worker takes the job over and that exactly one
// result exists afterwards.
func recovers(t *testing.T, id string) {
	t.Helper()
	c := claim(t, time.Minute)
	if c.JobID != id || c.Attempt != 2 {
		t.Fatalf("unexpected reclaim: %+v", c)
	}
	if err := workStor.Complete(ctx, c, job.Summary{Count: 2, Min: 5, Max: 6, Sum: 11}, "current"); err != nil {
		t.Fatal(err)
	}
	var results int
	if err := owner.QueryRow(ctx, `SELECT count(*) FROM job_results`).Scan(&results); err != nil {
		t.Fatal(err)
	}
	if r := must(apiStore.Result(ctx, id)); results != 1 || r.Sum != 11 || r.ComputedBy != "current" || outcomes(t, id) != "expired,succeeded" {
		t.Fatalf("results=%d %+v attempts=%s", results, r, outcomes(t, id))
	}
}

func TestExpiredLeaseHasNoAuthorityBeforeReclaim(t *testing.T) {
	for name, write := range leaseWrites {
		t.Run(name, func(t *testing.T) {
			reset(t)
			j := create(t, "expired-"+name, 5, 6)
			stale := claim(t, 100*time.Millisecond)
			waitExpired(t, owner, j.ID)
			before := contents(t, owner)
			if err := write(stale); !errors.Is(err, store.ErrStaleLease) {
				t.Fatalf("expired lease: got %v", err)
			}
			if after := contents(t, owner); after != before {
				t.Fatalf("a rejected write changed data:\n%s\nwas\n%s", after, before)
			}
			recovers(t, j.ID)
		})
	}
}

// A write that starts in time but waits for the row lock until after the
// deadline must be judged by the time at which it gets the lock.
func TestLeaseIsCheckedAfterTheLockWait(t *testing.T) {
	for name, write := range leaseWrites {
		for _, c := range []struct {
			name  string
			lease time.Duration
			want  error
		}{{"deadline passes", 800 * time.Millisecond, store.ErrStaleLease}, {"control: still valid", time.Minute, nil}} {
			t.Run(name+"/"+c.name, func(t *testing.T) {
				reset(t)
				j := create(t, "blocked", 5, 6)
				held := claim(t, c.lease)
				tx := must(owner.Begin(ctx))
				defer tx.Rollback(ctx) //nolint:errcheck // no-op after the commit
				if _, err := tx.Exec(ctx, `SELECT FROM jobs WHERE id = $1 FOR UPDATE`, j.ID); err != nil {
					t.Fatal(err)
				}
				done := make(chan error, 1)
				go func() { done <- write(held) }()
				for waiting := 0; waiting == 0; time.Sleep(5 * time.Millisecond) {
					if err := tx.QueryRow(ctx, `SELECT count(*) FROM pg_locks WHERE NOT granted`).Scan(&waiting); err != nil {
						t.Fatal(err)
					}
				}
				if expired(t, tx, j.ID) {
					t.Fatal("inconclusive: the lease ended before the write was blocked")
				}
				if c.want != nil {
					waitExpired(t, tx, j.ID)
				}
				before := contents(t, tx)
				if err := tx.Commit(ctx); err != nil {
					t.Fatal(err)
				}
				if err := <-done; !errors.Is(err, c.want) {
					t.Fatalf("got %v, want %v", err, c.want)
				}
				if changed := contents(t, owner) != before; changed != (c.want == nil) {
					t.Fatalf("data changed: %v", changed)
				}
				if c.want != nil {
					recovers(t, j.ID)
				}
			})
		}
	}
}

func TestRenewKeepsTheLease(t *testing.T) {
	reset(t)
	create(t, "renew", 1)
	c := claim(t, 400*time.Millisecond)
	for range 4 {
		time.Sleep(200 * time.Millisecond)
		if err := workStor.Renew(ctx, c, 400*time.Millisecond); err != nil {
			t.Fatal(err)
		}
		if _, err := workStor.ClaimNext(ctx, "w2", "test", time.Second); !errors.Is(err, store.ErrNoJob) {
			t.Fatalf("renewed lease was taken over: %v", err)
		}
	}
}

func TestRetriesAreBounded(t *testing.T) {
	reset(t)
	failing, crashing := create(t, "failing", 1), create(t, "crashing", 1)
	for range failing.MaxAttempts {
		c := claim(t, time.Minute)
		if c.JobID != failing.ID {
			t.Fatal("unexpected order")
		}
		if err := workStor.Fail(ctx, c, "synthetic", 0); err != nil {
			t.Fatal(err)
		}
	}
	for range crashing.MaxAttempts {
		if c := claim(t, 20*time.Millisecond); c.JobID != crashing.ID {
			t.Fatal("a failed job was delivered again")
		}
		time.Sleep(40 * time.Millisecond)
	}
	if _, err := workStor.ClaimNext(ctx, "w", "test", time.Second); !errors.Is(err, store.ErrNoJob) {
		t.Fatalf("exhausted job still claimable: %v", err)
	}
	for _, id := range []string{failing.ID, crashing.ID} {
		if j := must(apiStore.Get(ctx, id)); j.Status != job.Failed || j.Attempts != j.MaxAttempts || j.LastError == "" {
			t.Fatalf("%+v", j)
		}
	}
}

func TestInterruptedWorkerReleasesItsJob(t *testing.T) {
	reset(t)
	j := create(t, "interrupted", 2, 3)
	run, stop := context.WithCancel(ctx)
	slow := &worker.Worker{Store: workStor, Log: quiet(), Name: "slow", Version: "test", Lease: 30 * time.Second, Poll: 10 * time.Millisecond, ProcessDelay: time.Minute}
	finished := make(chan struct{})
	go func() { slow.Run(run); close(finished) }()
	for i := 0; must(apiStore.Get(ctx, j.ID)).Status != job.Running; i++ {
		if i > 200 {
			t.Fatal("job was never claimed")
		}
		time.Sleep(10 * time.Millisecond)
	}
	stop()
	select {
	case <-finished:
	case <-time.After(5 * time.Second):
		t.Fatal("worker did not stop")
	}
	// The 30 s lease has not expired, so only the release explains this claim.
	c := claim(t, time.Second)
	if c.JobID != j.ID || c.Attempt != 2 || outcomes(t, j.ID) != "released,open" {
		t.Fatalf("%+v %s", c, outcomes(t, j.ID))
	}
}

func TestRuntimeRolesAreLeastPrivileged(t *testing.T) {
	reset(t)
	create(t, "priv", 1)
	denied := func(role string, pool *pgxpool.Pool, statements ...string) {
		for _, sql := range statements {
			_, err := pool.Exec(ctx, sql)
			var pg *pgconn.PgError
			if !errors.As(err, &pg) || pg.Code != "42501" {
				t.Errorf("%s: %q was not denied by privilege: %v", role, sql, err)
			}
		}
	}
	denied("api", apiPool, `UPDATE jobs SET status = 'failed'`, `DELETE FROM jobs`, `CREATE TABLE x (y int)`,
		`INSERT INTO job_results (job_id, attempt, count, min, max, sum, computed_by) SELECT id, 1, 1, 1, 1, 1, 'x' FROM jobs`,
		`UPDATE schema_migrations SET checksum = ''`)
	denied("worker", workPool, `INSERT INTO jobs (idempotency_key, payload_hash, observations, accepted_by) VALUES ('x', sha256('x'), '{1}', 'x')`,
		`UPDATE jobs SET observations = '{1}'`, `DELETE FROM jobs`, `UPDATE job_results SET sum = 0`, `DROP TABLE jobs`)
}

func TestListPagination(t *testing.T) {
	reset(t)
	for i := range 5 {
		create(t, fmt.Sprint("l", i), 1)
	}
	first := must(apiStore.List(ctx, 1<<62, 3))
	rest := must(apiStore.List(ctx, first[2].Seq, 3))
	got := ""
	for _, j := range append(first, rest...) {
		got += j.Key + " "
	}
	if got != "l4 l3 l2 l1 l0 " {
		t.Fatal(got)
	}
}
