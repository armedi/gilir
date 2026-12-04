package cli

import (
	"testing"

	"github.com/armedi/gilir/internal/store"
)

func TestStatusChangeRendersSessionResumed(t *testing.T) {
	label, body := statusChange(store.StatusInReview, store.StatusInProgressRunning, store.ReasonSessionResumed, "")
	if want := "OpenCode session resumed; moved to In progress (running)"; label != want {
		t.Fatalf("label = %q, want %q", label, want)
	}
	if body != "" {
		t.Fatalf("body = %q, want empty", body)
	}
}
