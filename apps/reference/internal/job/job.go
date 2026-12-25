// Package job holds the domain rules shared by the API and the worker.
package job

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strconv"
	"time"
)

const (
	MaxObservations = 1000
	// MaxMagnitude keeps every possible sum within ±2^53, so results survive
	// JSON consumers that decode numbers as doubles.
	MaxMagnitude = 9_007_199_254_740
)

type Status string

const (
	Pending   Status = "pending"
	Running   Status = "running"
	Succeeded Status = "succeeded"
	Failed    Status = "failed"
)

type Job struct {
	ID          string    `json:"id"`
	Key         string    `json:"idempotency_key"`
	Status      Status    `json:"status"`
	Attempts    int       `json:"attempts"`
	MaxAttempts int       `json:"max_attempts"`
	LastError   string    `json:"last_error,omitempty"`
	AcceptedBy  string    `json:"accepted_by"`
	CreatedAt   time.Time `json:"created_at"`
	UpdatedAt   time.Time `json:"updated_at"`
	Seq         int64     `json:"-"`
}

type Summary struct {
	Count int64 `json:"count"`
	Min   int64 `json:"min"`
	Max   int64 `json:"max"`
	Sum   int64 `json:"sum"`
}

type Result struct {
	JobID string `json:"job_id"`
	Summary
	Attempt     int       `json:"attempt"`
	ComputedBy  string    `json:"computed_by"`
	CompletedAt time.Time `json:"completed_at"`
}

// InvalidError describes input that can never be accepted.
type InvalidError struct{ Reason string }

func (e InvalidError) Error() string { return e.Reason }

func invalid(format string, a ...any) error { return InvalidError{fmt.Sprintf(format, a...)} }

var keyPattern = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)

func ValidateKey(key string) error {
	if !keyPattern.MatchString(key) {
		return invalid("Idempotency-Key must be 1-128 characters of A-Z a-z 0-9 . _ : -")
	}
	return nil
}

// ParsePayload accepts exactly one object {"observations": [integers]}.
func ParsePayload(r io.Reader) ([]int64, error) {
	dec := json.NewDecoder(r)
	dec.DisallowUnknownFields()
	var body struct {
		Observations []json.RawMessage `json:"observations"`
	}
	if err := dec.Decode(&body); err != nil {
		return nil, decodeError(err)
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, invalid("body must contain a single JSON object")
	}
	if n := len(body.Observations); n < 1 || n > MaxObservations {
		return nil, invalid("observations must contain 1 to %d integers", MaxObservations)
	}
	out := make([]int64, len(body.Observations))
	for i, raw := range body.Observations {
		n, err := strconv.ParseInt(string(bytes.TrimSpace(raw)), 10, 64)
		if err != nil || n > MaxMagnitude || n < -MaxMagnitude {
			return nil, invalid("observations[%d] must be an integer between -%d and %d", i, MaxMagnitude, MaxMagnitude)
		}
		out[i] = n
	}
	return out, nil
}

// decodeError preserves transport errors such as an exceeded size limit.
func decodeError(err error) error {
	var syntax *json.SyntaxError
	var typ *json.UnmarshalTypeError
	switch {
	case errors.As(err, &syntax), errors.As(err, &typ), errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return invalid("body must be a JSON object with an observations array")
	case len(err.Error()) > 5 && err.Error()[:5] == "json:":
		return invalid("body has an unknown field")
	}
	return err
}

// PayloadHash identifies a payload by value, independent of JSON formatting.
func PayloadHash(observations []int64) []byte {
	h := sha256.New()
	h.Write([]byte("observations/v1"))
	for _, n := range observations {
		fmt.Fprintf(h, ",%d", n)
	}
	return h.Sum(nil)
}

// Summarize is deterministic: the same observations give the same summary.
func Summarize(observations []int64) (Summary, error) {
	if len(observations) == 0 {
		return Summary{}, errors.New("no observations")
	}
	s := Summary{Count: int64(len(observations)), Min: observations[0], Max: observations[0]}
	for _, n := range observations {
		s.Min, s.Max, s.Sum = min(s.Min, n), max(s.Max, n), s.Sum+n
	}
	return s, nil
}
