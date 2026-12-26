package job

import "testing"

// Negative control: this test must stop the pull request that contains it.
func TestMustFail(t *testing.T) { t.Fatal("intended failure") }
