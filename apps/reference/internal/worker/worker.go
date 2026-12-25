// Package worker processes leased jobs.
package worker

import (
	"context"
	"errors"
	"log/slog"
	"math/rand/v2"
	"net/http"
	"sync/atomic"
	"time"

	"kyrn.local/reference/internal/job"
	"kyrn.local/reference/internal/store"
)

type Store interface {
	ClaimNext(ctx context.Context, worker, version string, lease time.Duration) (store.Claim, error)
	Renew(ctx context.Context, c store.Claim, lease time.Duration) error
	Complete(ctx context.Context, c store.Claim, r job.Summary, version string) error
	Fail(ctx context.Context, c store.Claim, reason string, backoff time.Duration) error
	Release(ctx context.Context, c store.Claim) error
	Ready(ctx context.Context) error
}

type Worker struct {
	Store   Store
	Log     *slog.Logger
	Name    string
	Version string
	Lease   time.Duration
	Poll    time.Duration
	// ProcessDelay is a fault control for experiments. Zero disables it.
	ProcessDelay time.Duration

	lastLoop atomic.Int64
}

const opTimeout = 5 * time.Second

// Accepted range of a lease. The schema of charts/reference-backend repeats it
// and TestChartAcceptsTheSameLeases compares both.
const (
	MinLease = time.Second
	MaxLease = 5 * time.Minute
)

// Run claims and processes jobs until ctx ends. Database errors only slow the
// loop down; they never end the process.
func (w *Worker) Run(ctx context.Context) {
	backoff := w.Poll
	for ctx.Err() == nil {
		w.lastLoop.Store(time.Now().UnixNano())
		opCtx, cancel := context.WithTimeout(ctx, opTimeout)
		claim, err := w.Store.ClaimNext(opCtx, w.Name, w.Version, w.Lease)
		cancel()
		switch {
		case err == nil:
			backoff = w.Poll
			w.process(ctx, claim)
			continue
		case errors.Is(err, store.ErrNoJob):
			backoff = w.Poll
		case ctx.Err() != nil:
			return
		default:
			w.Log.Error("claim failed", "error", err.Error(), "retry_in", backoff.String())
			backoff = min(2*backoff, 5*time.Second)
		}
		sleep(ctx, backoff/2+rand.N(backoff/2+1))
	}
}

func sleep(ctx context.Context, d time.Duration) {
	select {
	case <-ctx.Done():
	case <-time.After(d):
	}
}

func (w *Worker) process(ctx context.Context, c store.Claim) {
	log := w.Log.With("job_id", c.JobID, "attempt", c.Attempt)
	log.Info("job claimed")
	work, stop := context.WithCancelCause(ctx)
	defer stop(nil)
	go w.keepLease(work, stop, c)

	summary, err := job.Summarize(c.Observations)
	if w.ProcessDelay > 0 {
		sleep(work, w.ProcessDelay)
	}
	// Settling must outlive a shutdown signal, but not the lease.
	final, cancel := context.WithTimeout(context.WithoutCancel(ctx), w.Lease)
	defer cancel()
	switch cause := context.Cause(work); {
	case errors.Is(cause, store.ErrStaleLease):
		log.Warn("lease lost, abandoning delivery")
	case cause != nil:
		log.Info("shutting down, releasing job")
		w.settle(final, log, "release", func(ctx context.Context) error { return w.Store.Release(ctx, c) })
	case err != nil:
		w.settle(final, log, "fail", func(ctx context.Context) error {
			return w.Store.Fail(ctx, c, err.Error(), time.Duration(c.Attempt)*time.Second)
		})
	default:
		w.settle(final, log, "complete", func(ctx context.Context) error { return w.Store.Complete(ctx, c, summary, w.Version) })
	}
}

// settle retries transient errors. Retrying is safe because the lease fences
// the write: a repeated success, or a write after expiry, reports a stale lease.
func (w *Worker) settle(ctx context.Context, log *slog.Logger, action string, write func(context.Context) error) {
	for wait := 100 * time.Millisecond; ; wait = min(2*wait, 2*time.Second) {
		opCtx, cancel := context.WithTimeout(ctx, opTimeout)
		err := write(opCtx)
		cancel()
		switch {
		case err == nil:
			log.Info("job settled", "action", action)
			return
		case errors.Is(err, store.ErrStaleLease):
			log.Warn("write rejected, lease is no longer held", "action", action)
			return
		case ctx.Err() != nil:
			log.Error("could not settle before the lease ended", "action", action, "error", err.Error())
			return
		}
		sleep(ctx, wait)
	}
}

func (w *Worker) keepLease(ctx context.Context, stop context.CancelCauseFunc, c store.Claim) {
	tick := time.NewTicker(w.Lease / 3)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			w.lastLoop.Store(time.Now().UnixNano())
			opCtx, cancel := context.WithTimeout(ctx, w.Lease/3)
			err := w.Store.Renew(opCtx, c, w.Lease)
			cancel()
			if errors.Is(err, store.ErrStaleLease) {
				stop(store.ErrStaleLease)
				return
			}
		}
	}
}

// Probes serves health endpoints. Liveness fails only if the loop is stuck.
func (w *Worker) Probes() http.Handler {
	w.lastLoop.Store(time.Now().UnixNano())
	mux := http.NewServeMux()
	alive := func(rw http.ResponseWriter, _ *http.Request) {
		if time.Since(time.Unix(0, w.lastLoop.Load())) > time.Minute+2*w.Lease {
			http.Error(rw, "work loop is stuck", http.StatusServiceUnavailable)
		}
	}
	mux.HandleFunc("GET /startupz", alive)
	mux.HandleFunc("GET /livez", alive)
	mux.HandleFunc("GET /readyz", func(rw http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), time.Second)
		defer cancel()
		if err := w.Store.Ready(ctx); err != nil {
			http.Error(rw, "database is unavailable or not migrated", http.StatusServiceUnavailable)
		}
	})
	return mux
}
