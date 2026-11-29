package cli

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
)

func TestRunSelfUpdateArguments(t *testing.T) {
	tests := []struct {
		name    string
		argv    []string
		want    map[string]any
		wantErr string
	}{
		{name: "no arguments", argv: []string{"self-update"}, want: map[string]any{"check": false}},
		{name: "check", argv: []string{"self-update", "--check"}, want: map[string]any{"check": true}},
		{name: "check before the command", argv: []string{"--check", "self-update"}, want: map[string]any{"check": true}},
		{name: "explicit version", argv: []string{"self-update", "1.2.3"}, want: map[string]any{"check": false, "version": "1.2.3"}},
		{name: "explicit version keeps prerelease", argv: []string{"self-update", "1.2.3-rc.1"}, want: map[string]any{"check": false, "version": "1.2.3-rc.1"}},
		{name: "leading v is stripped", argv: []string{"self-update", "v0.3.5"}, want: map[string]any{"check": false, "version": "0.3.5"}},
		{name: "json is accepted", argv: []string{"self-update", "--json", "--check"}, want: map[string]any{"check": true}},

		{name: "check with version", argv: []string{"self-update", "--check", "1.2.3"}, wantErr: "--check cannot be combined with a target version"},
		{name: "version before check", argv: []string{"self-update", "1.2.3", "--check"}, wantErr: "--check cannot be combined with a target version"},
		{name: "check takes no value", argv: []string{"self-update", "--check=true"}, wantErr: "flag --check does not take a value"},
		{name: "duplicate check", argv: []string{"self-update", "--check", "--check"}, wantErr: "duplicate flag --check"},
		{name: "extra positional", argv: []string{"self-update", "1.2.3", "2.0.0"}, wantErr: "unexpected argument"},
		{name: "bare v", argv: []string{"self-update", "v"}, wantErr: "invalid version"},
		{name: "double v", argv: []string{"self-update", "vv1.2.3"}, wantErr: "invalid version"},
		{name: "incomplete version", argv: []string{"self-update", "1.2"}, wantErr: "invalid version"},
		{name: "leading zero prerelease", argv: []string{"self-update", "1.1.0-01"}, wantErr: "invalid version"},
		{name: "invalid characters", argv: []string{"self-update", "1.2.3/../evil"}, wantErr: "invalid version"},
		{name: "check on another command", argv: []string{"list", "--check"}, wantErr: "flag --check is not valid"},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			executor := &recordingExecutor{}
			code, stdout, stderr := runCLI(test.argv, "", executor)

			if test.wantErr != "" {
				if code != 2 {
					t.Fatalf("exit code = %d, want 2 (stderr %q)", code, stderr)
				}
				if stdout != "" {
					t.Fatalf("stdout = %q, want empty", stdout)
				}
				if !strings.Contains(stderr, test.wantErr) {
					t.Fatalf("stderr = %q, want substring %q", stderr, test.wantErr)
				}
				if len(executor.calls) != 0 {
					t.Fatalf("execute calls = %d, want 0", len(executor.calls))
				}
				return
			}

			if code != 0 {
				t.Fatalf("exit code = %d, want 0 (stderr %q)", code, stderr)
			}
			if len(executor.calls) != 1 {
				t.Fatalf("execute calls = %d, want 1", len(executor.calls))
			}
			call := executor.calls[0]
			if call.command != "self.update" {
				t.Fatalf("command = %q, want self.update", call.command)
			}
			if actor := call.actor; actor != "user" {
				t.Fatalf("actor = %q, want user", actor)
			}
			if len(call.args) != len(test.want) {
				t.Fatalf("args = %#v, want %#v", call.args, test.want)
			}
			for key, value := range test.want {
				if call.args[key] != value {
					t.Fatalf("args[%q] = %#v, want %#v (args %#v)", key, call.args[key], value, call.args)
				}
			}
		})
	}
}

func TestRunSelfUpdateVersionFlagIsUntouched(t *testing.T) {
	// The global --version stays a version request, exactly as for every other
	// command, so `self-update --version` cannot be mistaken for a target.
	executor := &recordingExecutor{}
	code, stdout, stderr := runCLI([]string{"self-update", "--version"}, "", executor)
	if code != 2 {
		t.Fatalf("exit code = %d, want 2 (stderr %q)", code, stderr)
	}
	if !strings.Contains(stderr, `version: unexpected argument "self-update"`) {
		t.Fatalf("stderr = %q, want the version-command error", stderr)
	}
	if stdout != "" {
		t.Fatalf("stdout = %q, want empty", stdout)
	}
}

func TestRunSelfUpdateRefusalKeepsJSONResult(t *testing.T) {
	executor := refusalExecutor{}
	var stdout, stderr strings.Builder
	code := Run(context.Background(), []string{"self-update", "--json"}, &stdout, &stderr, "", executor.execute)
	if code != 1 {
		t.Fatalf("exit code = %d, want 1 (stderr %q)", code, stderr.String())
	}
	var payload struct {
		Current       string `json:"current"`
		CanSelfUpdate bool   `json:"can_self_update"`
		Hint          string `json:"hint"`
	}
	if err := json.Unmarshal([]byte(stdout.String()), &payload); err != nil {
		t.Fatalf("stdout is not JSON: %v (%q)", err, stdout.String())
	}
	if payload.CanSelfUpdate || payload.Hint == "" {
		t.Fatalf("payload = %+v, want a refusal with a hint", payload)
	}
	if !strings.Contains(stderr.String(), payload.Hint) {
		t.Fatalf("stderr = %q, want the hint", stderr.String())
	}
}

func TestRunSelfUpdateRefusalHumanStderr(t *testing.T) {
	// A human refusal explains itself on stderr and leaves stdout empty, so a
	// caller can tell success from failure without parsing prose.
	executor := refusalExecutor{}
	var stdout, stderr strings.Builder
	code := Run(context.Background(), []string{"self-update"}, &stdout, &stderr, "", executor.execute)
	if code != 1 {
		t.Fatalf("exit code = %d, want 1", code)
	}
	if stdout.String() != "" {
		t.Fatalf("stdout = %q, want empty", stdout.String())
	}
	if !strings.Contains(stderr.String(), "managed by npm") {
		t.Fatalf("stderr = %q, want the hint", stderr.String())
	}
}

type refusalExecutor struct{}

func (refusalExecutor) execute(_ context.Context, command, actor string, args map[string]any) (any, error) {
	result := SelfUpdateResult{
		Current:       "0.3.5",
		Target:        "0.3.5",
		CanSelfUpdate: false,
		Hint:          "this gilir is managed by npm",
	}
	return result, &ResultError{Result: result, Err: errors.New(result.Hint)}
}

func TestWriteSelfUpdateHuman(t *testing.T) {
	tests := []struct {
		name   string
		result SelfUpdateResult
		want   []string
		absent []string
	}{
		{
			name:   "updated",
			result: SelfUpdateResult{Current: "0.3.4", Target: "0.3.5", CanSelfUpdate: true, UpdateAvailable: true, Updated: true, Path: "/home/u/.local/bin/gilir"},
			want:   []string{"Updated gilir 0.3.4 -> 0.3.5 (/home/u/.local/bin/gilir)"},
			absent: []string{"service restart"},
		},
		{
			name:   "updated with a running service",
			result: SelfUpdateResult{Current: "0.3.4", Target: "0.3.5", CanSelfUpdate: true, Updated: true, Path: "/usr/local/bin/gilir", ServiceRunning: true},
			want:   []string{"Updated gilir 0.3.4 -> 0.3.5 (/usr/local/bin/gilir)", `run "gilir service restart"`},
		},
		{
			name:   "already up to date",
			result: SelfUpdateResult{Current: "0.3.5", Target: "0.3.5", CanSelfUpdate: true},
			want:   []string{"gilir 0.3.5 is up to date."},
		},
		{
			name:   "check finds a newer release",
			result: SelfUpdateResult{Current: "0.3.4", Target: "0.3.5", CanSelfUpdate: true, UpdateAvailable: true},
			want:   []string{"gilir 0.3.4 -> 0.3.5 is available", "gilir self-update"},
		},
		{
			name:   "npm refusal",
			result: SelfUpdateResult{Current: "0.3.5", CanSelfUpdate: false, Hint: "this gilir is managed by npm"},
			want:   []string{"this gilir is managed by npm"},
		},
		{
			name:   "refusal with a newer release",
			result: SelfUpdateResult{Current: "0.3.4", Target: "0.3.5", CanSelfUpdate: false, UpdateAvailable: true, Hint: "use install.sh"},
			want:   []string{"gilir 0.3.5 is available", "this install cannot update itself", "use install.sh"},
		},
		{
			name:   "refusal without a resolved target",
			result: SelfUpdateResult{Current: "dev", CanSelfUpdate: false, Hint: "self-update only applies to release binaries"},
			want:   []string{"gilir dev cannot update itself.", "only applies to release binaries"},
			absent: []string{"gilir  is"},
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			var out strings.Builder
			if err := writeSelfUpdate(&out, test.result); err != nil {
				t.Fatal(err)
			}
			for _, want := range test.want {
				if !strings.Contains(out.String(), want) {
					t.Fatalf("output missing %q:\n%s", want, out.String())
				}
			}
			for _, absent := range test.absent {
				if strings.Contains(out.String(), absent) {
					t.Fatalf("output contains %q:\n%s", absent, out.String())
				}
			}
		})
	}
}

func TestRunHelpListsSelfUpdate(t *testing.T) {
	executor := &recordingExecutor{}
	code, stdout, stderr := runCLI([]string{"--help"}, "", executor)
	if code != 0 {
		t.Fatalf("exit code = %d, want 0 (stderr %q)", code, stderr)
	}
	local := stdout[strings.Index(stdout, "Local commands:"):]
	if !strings.Contains(local, "self-update [<version>] [--check]") {
		t.Fatalf("local commands missing self-update:\n%s", local)
	}

	code, stdout, stderr = runCLI([]string{"self-update", "--help"}, "", executor)
	if code != 0 {
		t.Fatalf("help exit code = %d, want 0 (stderr %q)", code, stderr)
	}
	for _, want := range []string{
		"gilir self-update [<version>] [--check]",
		"--check                     Only report whether a newer release exists",
	} {
		if !strings.Contains(stdout, want) {
			t.Fatalf("self-update help missing %q:\n%s", want, stdout)
		}
	}
	if len(executor.calls) != 0 {
		t.Fatalf("execute calls = %d, want 0", len(executor.calls))
	}
}
