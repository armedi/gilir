package cli

import (
	"encoding/json"
	"fmt"
	"io"
	"strings"

	"github.com/armedi/gilir/internal/semver"
)

// SelfUpdateResult is the outcome of `gilir self-update`, shared with the
// executor in cmd/gilir so both the JSON contract and the human formatter read
// one shape. ServiceRunning is omitted unless an update happened, because only
// then can the running service be holding the old binary.
type SelfUpdateResult struct {
	Current         string `json:"current"`
	Target          string `json:"target"`
	UpdateAvailable bool   `json:"update_available"`
	Updated         bool   `json:"updated"`
	CanSelfUpdate   bool   `json:"can_self_update"`
	Hint            string `json:"hint,omitempty"`
	Path            string `json:"path,omitempty"`
	ServiceRunning  bool   `json:"service_running,omitempty"`
}

// buildSelfUpdate validates the optional target and the --check switch. Every
// rejection here is a usage error, which Run reports with exit code 2 before
// any network access.
func buildSelfUpdate(positionals []string, flags map[string]string) (map[string]any, error) {
	check := flags["check"] == "true"
	target := ""
	hasTarget := len(positionals) > 0
	if hasTarget {
		// Strip the release tag's optional "v" exactly once, before validation,
		// so "vv1.2.3" fails rather than becoming a tag that does not exist.
		target = strings.TrimPrefix(positionals[0], "v")
	}
	if check && hasTarget {
		return nil, fmt.Errorf("--check cannot be combined with a target version")
	}
	args := map[string]any{"check": check}
	if hasTarget {
		if err := validateVersion(positionals[0], target); err != nil {
			return nil, err
		}
		args["version"] = target
	}
	return args, nil
}

// validateVersion accepts a release version: non-empty, printable in the same
// character set install.sh allows, and a valid semantic version once the single
// leading "v" is removed.
func validateVersion(input, value string) error {
	if value == "" {
		return fmt.Errorf("invalid version %q: must not be empty", input)
	}
	for _, r := range value {
		switch {
		case r >= '0' && r <= '9':
		case r >= 'A' && r <= 'Z':
		case r >= 'a' && r <= 'z':
		case r == '.', r == '+', r == '-':
		default:
			return fmt.Errorf("invalid version %q: only letters, digits, '.', '+' and '-' are allowed", input)
		}
	}
	if _, ok := semver.Parse(value); !ok {
		return fmt.Errorf("invalid version %q: expected a release such as 0.3.5", input)
	}
	return nil
}

// writeSelfUpdate renders the human summary. It reads the typed value when the
// executor passed one and falls back to decoding the JSON shape otherwise.
func writeSelfUpdate(w io.Writer, value any) error {
	result, ok := value.(SelfUpdateResult)
	if !ok {
		data, err := json.Marshal(value)
		if err != nil {
			return writeHumanErr(w, value)
		}
		if err := json.Unmarshal(data, &result); err != nil || result.Current == "" {
			return writeHumanErr(w, value)
		}
	}

	var out strings.Builder
	switch {
	case result.Updated:
		writeText(&out, fmt.Sprintf("Updated gilir %s -> %s (%s)", result.Current, result.Target, result.Path))
		if result.ServiceRunning {
			writeText(&out, `The gilir service is still running the old binary; run "gilir service restart" to use the new one.`)
		}
	case !result.CanSelfUpdate:
		switch {
		case result.UpdateAvailable && result.Target != "":
			writeText(&out, fmt.Sprintf("gilir %s is available; this install cannot update itself.", result.Target))
		case result.Target != "" && result.Target == result.Current:
			writeText(&out, fmt.Sprintf("gilir %s is the latest release.", result.Current))
		default:
			writeText(&out, fmt.Sprintf("gilir %s cannot update itself.", result.Current))
		}
		if result.Hint != "" {
			writeText(&out, result.Hint)
		}
	case result.UpdateAvailable:
		writeText(&out, fmt.Sprintf("gilir %s -> %s is available; run \"gilir self-update\" to install it.", result.Current, result.Target))
	default:
		writeText(&out, fmt.Sprintf("gilir %s is up to date.", result.Current))
	}
	_, err := io.WriteString(w, out.String())
	return err
}
