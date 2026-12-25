package httpapi

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"kyrn.local/reference/internal/job"
	"kyrn.local/reference/internal/store"
)

type fake struct {
	job     job.Job
	created bool
	err     error
	calls   int
}

func (f *fake) Create(context.Context, string, []int64, string) (job.Job, bool, error) {
	f.calls++
	return f.job, f.created, f.err
}
func (f *fake) Get(context.Context, string) (job.Job, error) { return f.job, f.err }
func (f *fake) List(context.Context, int64, int) ([]job.Job, error) {
	return []job.Job{f.job}, f.err
}
func (f *fake) Result(context.Context, string) (job.Result, error) {
	return job.Result{JobID: f.job.ID}, f.err
}
func (f *fake) Ready(context.Context) error { return f.err }

const id = "0b0e7a0e-3f7e-4b52-9d5e-0a51f3a0c001"

func do(t *testing.T, f *fake, method, path, body string, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	api := &API{Store: f, Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Version: "1", Source: "abc"}
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	api.Handler().ServeHTTP(rec, req)
	return rec
}

func TestCreateStatusCodes(t *testing.T) {
	good := map[string]string{"Content-Type": "application/json; charset=utf-8", "Idempotency-Key": "k1"}
	body := `{"observations":[1,2]}`
	cases := []struct {
		name    string
		fake    fake
		body    string
		headers map[string]string
		want    int
		calls   int
	}{
		{"created", fake{created: true}, body, good, 201, 1},
		{"replay", fake{}, body, good, 200, 1},
		{"conflict", fake{err: store.ErrKeyConflict}, body, good, 409, 1},
		{"database down", fake{err: errors.New("dial tcp: refused")}, body, good, 503, 1},
		{"no key", fake{}, body, map[string]string{"Content-Type": "application/json"}, 400, 0},
		{"wrong type", fake{}, body, map[string]string{"Content-Type": "text/plain", "Idempotency-Key": "k"}, 415, 0},
		{"invalid payload", fake{}, `{"observations":[]}`, good, 400, 0},
		{"too large", fake{}, `{"observations":[` + strings.Repeat(" ", maxBody) + `1]}`, good, 413, 0},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			rec := do(t, &c.fake, "POST", "/v1/jobs", c.body, c.headers)
			if rec.Code != c.want || c.fake.calls != c.calls {
				t.Fatalf("status %d calls %d: %s", rec.Code, c.fake.calls, rec.Body)
			}
			if strings.Contains(rec.Body.String(), "dial tcp") {
				t.Fatal("internal error leaked to the client")
			}
		})
	}
}

func TestReadStatusCodes(t *testing.T) {
	cases := []struct {
		name, path string
		fake       fake
		want       int
	}{
		{"status", "/v1/jobs/" + id, fake{}, 200},
		{"missing", "/v1/jobs/" + id, fake{err: store.ErrNotFound}, 404},
		{"bad id", "/v1/jobs/1;drop", fake{}, 400},
		{"result", "/v1/jobs/" + id + "/result", fake{job: job.Job{Status: job.Succeeded}}, 200},
		{"result pending", "/v1/jobs/" + id + "/result", fake{job: job.Job{Status: job.Running}}, 409},
		{"result failed", "/v1/jobs/" + id + "/result", fake{job: job.Job{Status: job.Failed}}, 409},
		{"list", "/v1/jobs?limit=1", fake{}, 200},
		{"bad limit", "/v1/jobs?limit=0", fake{}, 400},
		{"bad cursor", "/v1/jobs?cursor=x", fake{}, 400},
		{"unknown", "/admin", fake{}, 404},
		{"version", "/version", fake{}, 200},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			rec := do(t, &c.fake, "GET", c.path, "", nil)
			if rec.Code != c.want {
				t.Fatalf("status %d: %s", rec.Code, rec.Body)
			}
			if rec.Header().Get("X-Kyrn-Version") != "1+abc" {
				t.Fatal("release identity missing")
			}
		})
	}
}

func TestDependencyLossAffectsReadinessOnly(t *testing.T) {
	down := &fake{err: errors.New("down")}
	for path, want := range map[string]int{"/readyz": 503, "/livez": 200, "/startupz": 200} {
		if rec := do(t, down, "GET", path, "", nil); rec.Code != want {
			t.Errorf("%s: got %d, want %d", path, rec.Code, want)
		}
	}
	api := &API{Store: &fake{}, Log: slog.New(slog.NewTextHandler(io.Discard, nil))}
	api.Drain()
	rec := httptest.NewRecorder()
	api.Handler().ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/readyz", nil))
	if rec.Code != 503 {
		t.Errorf("draining instance reports ready: %d", rec.Code)
	}
}
