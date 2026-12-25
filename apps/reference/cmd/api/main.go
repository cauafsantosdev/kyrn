// Command api serves the job API.
package main

import (
	"context"
	"errors"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"kyrn.local/reference/internal/httpapi"
	"kyrn.local/reference/internal/runtime"
	"kyrn.local/reference/internal/store"
)

func main() {
	log := runtime.Logger("api")
	if err := run(); err != nil {
		log.Error("exiting", "error", err.Error())
		os.Exit(1)
	}
}

func run() error {
	log := runtime.Logger("api")
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	pool, err := runtime.Pool(context.Background(), "kyrn-api", 10)
	if err != nil {
		return err
	}
	defer pool.Close()
	host, _ := os.Hostname()
	api := &httpapi.API{Store: store.New(pool), Log: log, Version: runtime.Version, Source: runtime.Source, Instance: host}
	srv := &http.Server{
		Addr:              runtime.Env("KYRN_LISTEN", ":8080"),
		Handler:           api.Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      15 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    16 << 10,
	}
	failed := make(chan error, 1)
	go func() { failed <- srv.ListenAndServe() }()
	log.Info("listening", "address", srv.Addr)
	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	log.Info("shutting down")
	api.Drain()
	final, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if err := srv.Shutdown(final); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
