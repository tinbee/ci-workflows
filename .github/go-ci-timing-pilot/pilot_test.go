package pilot

import (
	"os"
	"testing"
	"time"
)

func TestSlow(t *testing.T) {
	time.Sleep(125 * time.Millisecond)
}

func TestIntentionalFailure(t *testing.T) {
	if os.Getenv("TIMING_PILOT_FAIL") == "1" {
		t.Fatal("intentional pilot failure reached Go CI logs")
	}
}
