package job

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

func TestParsePayload(t *testing.T) {
	big := "[" + strings.TrimSuffix(strings.Repeat("1,", MaxObservations+1), ",") + "]"
	cases := []struct {
		name, body string
		ok         bool
	}{
		{"valid", `{"observations":[3,-1,2]}`, true},
		{"limits", `{"observations":[9007199254740,-9007199254740]}`, true},
		{"empty list", `{"observations":[]}`, false},
		{"missing field", `{}`, false},
		{"null", `{"observations":null}`, false},
		{"unknown field", `{"observations":[1],"x":1}`, false},
		{"fraction", `{"observations":[1.5]}`, false},
		{"exponent", `{"observations":[1e3]}`, false},
		{"string", `{"observations":["1"]}`, false},
		{"above range", `{"observations":[9007199254741]}`, false},
		{"beyond int64", `{"observations":[99999999999999999999]}`, false},
		{"too many", `{"observations":` + big + `}`, false},
		{"trailing data", `{"observations":[1]} {}`, false},
		{"not json", `hello`, false},
		{"empty body", ``, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, err := ParsePayload(strings.NewReader(c.body))
			var inv InvalidError
			if c.ok != (err == nil) || (!c.ok && !errors.As(err, &inv)) {
				t.Fatalf("ok=%v err=%v", c.ok, err)
			}
		})
	}
}

func TestPayloadHashIsByValueAndOrder(t *testing.T) {
	a, _ := ParsePayload(strings.NewReader(`{"observations":[1,23]}`))
	b, _ := ParsePayload(strings.NewReader("{ \"observations\" : [ 1 ,\n 23 ] }"))
	if !bytes.Equal(PayloadHash(a), PayloadHash(b)) {
		t.Fatal("formatting changed the hash")
	}
	for _, other := range [][]int64{{12, 3}, {23, 1}, {1, 2, 3}, {123}} {
		if bytes.Equal(PayloadHash(a), PayloadHash(other)) {
			t.Fatalf("collision with %v", other)
		}
	}
}

func TestSummarize(t *testing.T) {
	got, err := Summarize([]int64{4, -7, 10, 0})
	if err != nil || got != (Summary{Count: 4, Min: -7, Max: 10, Sum: 7}) {
		t.Fatalf("got %+v, %v", got, err)
	}
	extreme := make([]int64, MaxObservations)
	for i := range extreme {
		extreme[i] = MaxMagnitude
	}
	if got, _ := Summarize(extreme); got.Sum > 1<<53 || got.Sum != MaxObservations*MaxMagnitude {
		t.Fatalf("sum not exactly representable: %d", got.Sum)
	}
	if _, err := Summarize(nil); err == nil {
		t.Fatal("empty input accepted")
	}
}

func TestValidateKey(t *testing.T) {
	for key, ok := range map[string]bool{"a": true, "run-1:job.2_x": true, "": false, "has space": false, "é": false, strings.Repeat("k", 128): true, strings.Repeat("k", 129): false} {
		if (ValidateKey(key) == nil) != ok {
			t.Errorf("key %q: want ok=%v", key, ok)
		}
	}
}
