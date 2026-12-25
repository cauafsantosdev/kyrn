// Package httpapi exposes the asynchronous job API.
package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"math"
	"mime"
	"net/http"
	"regexp"
	"strconv"
	"sync/atomic"
	"time"

	"kyrn.local/reference/internal/job"
	"kyrn.local/reference/internal/store"
)

const (
	maxBody      = 64 << 10
	queryTimeout = 3 * time.Second
	readyTimeout = time.Second
)

type Store interface {
	Create(ctx context.Context, key string, observations []int64, version string) (job.Job, bool, error)
	Get(ctx context.Context, id string) (job.Job, error)
	List(ctx context.Context, before int64, limit int) ([]job.Job, error)
	Result(ctx context.Context, id string) (job.Result, error)
	Ready(ctx context.Context) error
}

type API struct {
	Store    Store
	Log      *slog.Logger
	Version  string
	Source   string
	Instance string
	draining atomic.Bool
}

// Drain makes readiness fail while in-flight requests finish.
func (a *API) Drain() { a.draining.Store(true) }

func (a *API) release() string { return a.Version + "+" + a.Source }

func (a *API) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/jobs", a.create)
	mux.HandleFunc("GET /v1/jobs", a.list)
	mux.HandleFunc("GET /v1/jobs/{id}", a.get)
	mux.HandleFunc("GET /v1/jobs/{id}/result", a.result)
	mux.HandleFunc("GET /version", func(w http.ResponseWriter, _ *http.Request) {
		reply(w, http.StatusOK, map[string]string{"version": a.Version, "source": a.Source, "instance": a.Instance})
	})
	// Startup and liveness describe only this process. Readiness includes the
	// database, so an outage stops traffic without restarting containers.
	alive := func(w http.ResponseWriter, _ *http.Request) {
		reply(w, http.StatusOK, map[string]string{"status": "ok"})
	}
	mux.HandleFunc("GET /startupz", alive)
	mux.HandleFunc("GET /livez", alive)
	mux.HandleFunc("GET /readyz", a.ready)
	mux.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) {
		fail(w, http.StatusNotFound, "not_found", "no such resource")
	})
	return a.instrument(mux)
}

type recorder struct {
	http.ResponseWriter
	status int
}

func (r *recorder) WriteHeader(s int) { r.status = s; r.ResponseWriter.WriteHeader(s) }

func (a *API) instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		w.Header().Set("X-Kyrn-Version", a.release())
		rec := &recorder{w, http.StatusOK}
		next.ServeHTTP(rec, r)
		switch r.URL.Path {
		case "/livez", "/readyz", "/startupz":
			return
		}
		a.Log.Info("request", "method", r.Method, "path", r.URL.Path, "status", rec.status,
			"duration_ms", time.Since(start).Milliseconds())
	})
}

func reply(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func fail(w http.ResponseWriter, status int, code, message string) {
	reply(w, status, map[string]any{"error": map[string]string{"code": code, "message": message}})
}

// storeError hides internal details and marks dependency loss as retryable.
func (a *API) storeError(w http.ResponseWriter, r *http.Request, err error) {
	switch {
	case errors.Is(err, store.ErrNotFound):
		fail(w, http.StatusNotFound, "not_found", "job not found")
	case errors.Is(err, store.ErrKeyConflict):
		fail(w, http.StatusConflict, "idempotency_conflict", err.Error())
	default:
		a.Log.Error("database operation failed", "path", r.URL.Path, "error", err.Error())
		w.Header().Set("Retry-After", "2")
		fail(w, http.StatusServiceUnavailable, "unavailable", "storage is temporarily unavailable, retry with the same Idempotency-Key")
	}
}

func (a *API) create(w http.ResponseWriter, r *http.Request) {
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != "application/json" {
		fail(w, http.StatusUnsupportedMediaType, "unsupported_media_type", "Content-Type must be application/json")
		return
	}
	key := r.Header.Get("Idempotency-Key")
	if err := job.ValidateKey(key); err != nil {
		fail(w, http.StatusBadRequest, "invalid_idempotency_key", err.Error())
		return
	}
	observations, err := job.ParsePayload(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		var tooLarge *http.MaxBytesError
		var invalid job.InvalidError
		switch {
		case errors.As(err, &tooLarge):
			fail(w, http.StatusRequestEntityTooLarge, "too_large", "body exceeds 64 KiB")
		case errors.As(err, &invalid):
			fail(w, http.StatusBadRequest, "invalid_payload", invalid.Error())
		default:
			fail(w, http.StatusBadRequest, "unreadable_body", "request body could not be read")
		}
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), queryTimeout)
	defer cancel()
	j, created, err := a.Store.Create(ctx, key, observations, a.release())
	if err != nil {
		a.storeError(w, r, err)
		return
	}
	w.Header().Set("Location", "/v1/jobs/"+j.ID)
	status := http.StatusOK
	if created {
		status = http.StatusCreated
	} else {
		w.Header().Set("Idempotent-Replay", "true")
	}
	a.Log.Info("job accepted", "job_id", j.ID, "created", created)
	reply(w, status, j)
}

var uuidPattern = regexp.MustCompile(`^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)

func jobID(w http.ResponseWriter, r *http.Request) (string, bool) {
	id := r.PathValue("id")
	if !uuidPattern.MatchString(id) {
		fail(w, http.StatusBadRequest, "invalid_id", "job ID must be a lowercase UUID")
		return "", false
	}
	return id, true
}

func (a *API) get(w http.ResponseWriter, r *http.Request) {
	id, ok := jobID(w, r)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), queryTimeout)
	defer cancel()
	j, err := a.Store.Get(ctx, id)
	if err != nil {
		a.storeError(w, r, err)
		return
	}
	reply(w, http.StatusOK, j)
}

func (a *API) result(w http.ResponseWriter, r *http.Request) {
	id, ok := jobID(w, r)
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), queryTimeout)
	defer cancel()
	j, err := a.Store.Get(ctx, id)
	if err != nil {
		a.storeError(w, r, err)
		return
	}
	switch j.Status {
	case job.Succeeded:
	case job.Failed:
		fail(w, http.StatusConflict, "job_failed", j.LastError)
		return
	default:
		w.Header().Set("Retry-After", "1")
		fail(w, http.StatusConflict, "not_ready", "job is "+string(j.Status))
		return
	}
	res, err := a.Store.Result(ctx, id)
	if err != nil {
		a.storeError(w, r, err)
		return
	}
	reply(w, http.StatusOK, res)
}

func (a *API) list(w http.ResponseWriter, r *http.Request) {
	limit, before := 50, int64(math.MaxInt64)
	q := r.URL.Query()
	if v := q.Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 200 {
			fail(w, http.StatusBadRequest, "invalid_limit", "limit must be 1-200")
			return
		}
		limit = n
	}
	if v := q.Get("cursor"); v != "" {
		n, err := strconv.ParseInt(v, 10, 64)
		if err != nil || n < 1 {
			fail(w, http.StatusBadRequest, "invalid_cursor", "cursor must come from next_cursor")
			return
		}
		before = n
	}
	ctx, cancel := context.WithTimeout(r.Context(), queryTimeout)
	defer cancel()
	jobs, err := a.Store.List(ctx, before, limit)
	if err != nil {
		a.storeError(w, r, err)
		return
	}
	body := map[string]any{"jobs": jobs}
	if len(jobs) == limit {
		body["next_cursor"] = strconv.FormatInt(jobs[len(jobs)-1].Seq, 10)
	}
	reply(w, http.StatusOK, body)
}

func (a *API) ready(w http.ResponseWriter, r *http.Request) {
	if a.draining.Load() {
		fail(w, http.StatusServiceUnavailable, "draining", "shutting down")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), readyTimeout)
	defer cancel()
	if err := a.Store.Ready(ctx); err != nil {
		a.Log.Warn("not ready", "error", err.Error())
		fail(w, http.StatusServiceUnavailable, "not_ready", "database is unavailable or not migrated")
		return
	}
	reply(w, http.StatusOK, map[string]string{"status": "ok"})
}
