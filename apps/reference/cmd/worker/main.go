// Command worker processes queued jobs.
package main

import (
	"context"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"kyrn.local/reference/internal/runtime"
	"kyrn.local/reference/internal/store"
	"kyrn.local/reference/internal/worker"
)

func main() {
	log := runtime.Logger("worker")
	if err := run(); err != nil {
		log.Error("exiting", "error", err.Error())
		os.Exit(1)
	}
}

func run() error {
	log := runtime.Logger("worker")
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	lease, err := runtime.Duration("KYRN_WORKER_LEASE", 15*time.Second, worker.MinLease, worker.MaxLease)
	if err != nil {
		return err
	}
	delay, err := runtime.Duration("KYRN_FAULT_PROCESS_DELAY", 0, 0, worker.MaxLease)
	if err != nil {
		return err
	}
	if delay > 0 {
		log.Warn("fault control active", "process_delay", delay.String())
	}
	pool, err := runtime.Pool(context.Background(), "kyrn-worker", 4)
	if err != nil {
		return err
	}
	defer pool.Close()
	host, _ := os.Hostname()
	w := &worker.Worker{Store: store.New(pool), Log: log, Name: host, Version: runtime.ID(), Lease: lease,
		Poll: 500 * time.Millisecond, ProcessDelay: delay}
	probes := &http.Server{Addr: runtime.Env("KYRN_LISTEN", ":8081"), Handler: w.Probes(), ReadHeaderTimeout: 5 * time.Second}
	failed := make(chan error, 1)
	go func() { failed <- probes.ListenAndServe() }()
	done := make(chan struct{})
	go func() { w.Run(ctx); close(done) }()
	log.Info("working", "lease", lease.String())
	select {
	case err := <-failed:
		return err
	case <-done:
	}
	log.Info("stopped")
	return probes.Close()
}
