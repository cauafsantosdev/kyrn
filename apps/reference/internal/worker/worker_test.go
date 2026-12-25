package worker

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"os"
	"regexp"
	"slices"
	"sync"
	"testing"
	"time"

	"kyrn.local/reference/internal/job"
	"kyrn.local/reference/internal/runtime"
	"kyrn.local/reference/internal/store"
)

type fakeStore struct {
	mu    sync.Mutex
	calls []string
	renew error
}

func (f *fakeStore) note(call string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, call)
}
func (f *fakeStore) ClaimNext(context.Context, string, string, time.Duration) (store.Claim, error) {
	return store.Claim{}, store.ErrNoJob
}
func (f *fakeStore) Renew(context.Context, store.Claim, time.Duration) error {
	f.note("renew")
	return f.renew
}
func (f *fakeStore) Complete(context.Context, store.Claim, job.Summary, string) error {
	f.note("complete")
	return nil
}
func (f *fakeStore) Fail(context.Context, store.Claim, string, time.Duration) error {
	f.note("fail")
	return nil
}
func (f *fakeStore) Release(context.Context, store.Claim) error { f.note("release"); return nil }
func (f *fakeStore) Ready(context.Context) error                { return nil }

func TestRejectedRenewalAbandonsTheDelivery(t *testing.T) {
	for name, c := range map[string]struct {
		renew error
		want  string
	}{"lease lost": {store.ErrStaleLease, "renew"}, "control: lease kept": {nil, "complete"}} {
		t.Run(name, func(t *testing.T) {
			f := &fakeStore{renew: c.renew}
			w := &Worker{Store: f, Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Lease: 60 * time.Millisecond, ProcessDelay: 150 * time.Millisecond}
			w.process(context.Background(), store.Claim{JobID: "j", Observations: []int64{1}})
			f.mu.Lock()
			defer f.mu.Unlock()
			if last := f.calls[len(f.calls)-1]; last != c.want || (c.renew != nil && slices.Contains(f.calls, "complete")) {
				t.Fatalf("calls: %v", f.calls)
			}
		})
	}
}

// The chart must reject exactly the leases that make the worker exit.
func TestChartAcceptsTheSameLeases(t *testing.T) {
	raw, err := os.ReadFile("../../../../charts/reference-backend/values.schema.json")
	if err != nil {
		t.Fatal(err)
	}
	var schema struct {
		Properties struct {
			Worker struct {
				Properties struct{ Lease, FaultProcessDelay struct{ Pattern string } }
			}
		}
	}
	if err := json.Unmarshal(raw, &schema); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		name, pattern string
		lowest        time.Duration
	}{{"lease", schema.Properties.Worker.Properties.Lease.Pattern, MinLease}, {"faultProcessDelay", schema.Properties.Worker.Properties.FaultProcessDelay.Pattern, 0}} {
		if c.pattern == "" {
			t.Fatalf("%s: no pattern in the chart schema", c.name)
		}
		pattern := regexp.MustCompile(c.pattern)
		for n := range 1000 {
			value := fmt.Sprintf("%ds", n)
			t.Setenv("KYRN_TEST_DURATION", value)
			_, err := runtime.Duration("KYRN_TEST_DURATION", time.Minute, c.lowest, MaxLease)
			if pattern.MatchString(value) != (err == nil) {
				t.Errorf("%s %s: chart accepts=%v, worker error=%v", c.name, value, pattern.MatchString(value), err)
			}
		}
	}
}
