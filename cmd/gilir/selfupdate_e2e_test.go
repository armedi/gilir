package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// TestSelfUpdateSubprocessEndToEnd builds a stamped binary, serves a fake
// release from a local server, and lets the binary replace itself. This is the
// only test that proves rename(2) over a running executable works and that the
// CLI, the release client, and the smoke test line up outside the process the
// tests already run in.
func TestSelfUpdateSubprocessEndToEnd(t *testing.T) {
	if testing.Short() {
		t.Skip("builds the gilir binary")
	}
	if runtime.GOOS == "windows" {
		t.Skip("self-update is unavailable on Windows")
	}
	goTool, err := exec.LookPath("go")
	if err != nil {
		t.Skip("go tool not on PATH")
	}

	dir := t.TempDir()

	// Build the CLI the release would have shipped: stamped 0.4.0 so the
	// installed binary's smoke test reports the target version. It is built
	// before the server starts, so the handler reads immutable data.
	asset := "gilir-" + runtime.GOOS + "-" + releaseArch(runtime.GOARCH)
	releaseBinary := filepath.Join(dir, "release-gilir")
	build := exec.Command(goTool, "build", "-trimpath",
		"-ldflags=-X github.com/armedi/gilir/internal/cli.version=0.4.0",
		"-o", releaseBinary, "./cmd/gilir")
	build.Dir = repoRoot(t)
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build stamped binary: %v\n%s", err, output)
	}
	newBody, err := os.ReadFile(releaseBinary)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(newBody)
	sums := hex.EncodeToString(sum[:]) + "  " + asset + "\n"

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest":
			http.Redirect(w, r, "/tag/v0.4.0", http.StatusFound)
		case "/tag/v0.4.0":
			w.WriteHeader(http.StatusOK)
		case "/download/v0.4.0/SHA256SUMS":
			io.WriteString(w, sums)
		case "/download/v0.4.0/" + asset:
			w.Write(newBody)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	env := []string{
		"GILIR_RELEASES_URL=" + server.URL,
		"GILIR_URL=http://127.0.0.1:1",
		"XDG_DATA_HOME=" + filepath.Join(dir, "data"),
		"LOCALAPPDATA=" + filepath.Join(dir, "data"),
		"XDG_CACHE_HOME=" + filepath.Join(dir, "cache"),
		"GILIR_DB=" + filepath.Join(dir, "gilir.sqlite"),
	}

	// A stamped 0.3.9 binary is a release build, so it may replace itself
	// with the published 0.4.0 asset.
	installed := filepath.Join(dir, "installed-gilir")
	build = exec.Command(goTool, "build", "-trimpath",
		"-ldflags=-X github.com/armedi/gilir/internal/cli.version=0.3.9",
		"-o", installed, "./cmd/gilir")
	build.Dir = repoRoot(t)
	if output, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build installed binary: %v\n%s", err, output)
	}

	// An npm-launched binary must refuse before downloading, and the refusal
	// still carries the documented result shape on stdout.
	npmEnv := append(append([]string{}, env...), "GILIR_NPM_LAUNCHER=1")
	stdout, stderr, code := runBinary(t, installed, npmEnv, "self-update", "--json")
	if code != 1 {
		t.Fatalf("npm refusal exit = %d, want 1 (stdout %q stderr %q)", code, stdout, stderr)
	}
	var refusal struct {
		CanSelfUpdate bool   `json:"can_self_update"`
		Hint          string `json:"hint"`
	}
	if err := json.Unmarshal([]byte(stdout), &refusal); err != nil {
		t.Fatalf("refusal stdout is not JSON: %v (%q)", err, stdout)
	}
	if refusal.CanSelfUpdate || !strings.Contains(refusal.Hint, "managed by npm") {
		t.Fatalf("refusal = %+v, want an npm hint", refusal)
	}
	if _, err := os.Stat(filepath.Join(dir, "gilir.sqlite")); !os.IsNotExist(err) {
		t.Fatalf("self-update created the database: %v", err)
	}

	stdout, stderr, code = runBinary(t, installed, env, "self-update", "--json")
	if code != 0 {
		t.Fatalf("self-update exit = %d, want 0 (stdout %q stderr %q)", code, stdout, stderr)
	}
	var result struct {
		Current       string `json:"current"`
		Target        string `json:"target"`
		Updated       bool   `json:"updated"`
		CanSelfUpdate bool   `json:"can_self_update"`
		Path          string `json:"path"`
	}
	if err := json.Unmarshal([]byte(stdout), &result); err != nil {
		t.Fatalf("stdout is not the result JSON: %v (%q)", err, stdout)
	}
	if !result.Updated || result.Target != "0.4.0" || result.Current != "0.3.9" {
		t.Fatalf("result = %+v, want an update to 0.4.0", result)
	}
	if want := resolvedPath(t, installed); result.Path != want {
		t.Fatalf("path = %q, want %q", result.Path, want)
	}
	if entries := stagingLeftovers(t, filepath.Dir(installed)); len(entries) != 0 {
		t.Fatalf("staging leftovers = %v, want none", entries)
	}
	if _, err := os.Stat(filepath.Join(dir, "gilir.sqlite")); !os.IsNotExist(err) {
		t.Fatalf("self-update opened the database: %v", err)
	}

	// The replaced file runs and reports the new version.
	stdout, stderr, code = runBinary(t, installed, env, "--version")
	if code != 0 || strings.TrimSpace(stdout) != "gilir 0.4.0" {
		t.Fatalf("replaced binary: exit %d stdout %q stderr %q", code, stdout, stderr)
	}

	// A second run is a no-op: the binary now matches the latest release.
	stdout, stderr, code = runBinary(t, installed, env, "self-update", "--json")
	if code != 0 {
		t.Fatalf("repeat self-update exit = %d (stdout %q stderr %q)", code, stdout, stderr)
	}
	if err := json.Unmarshal([]byte(stdout), &result); err != nil {
		t.Fatal(err)
	}
	if result.Updated {
		t.Fatalf("repeat result = %+v, want no update", result)
	}
}

// runBinary runs path with the given environment and arguments, returning both
// streams and the exit code.
func runBinary(t *testing.T, path string, env []string, args ...string) (string, string, int) {
	t.Helper()
	cmd := exec.Command(path, args...)
	cmd.Env = append(os.Environ(), env...)
	var stdout, stderr strings.Builder
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	if err == nil {
		return stdout.String(), stderr.String(), 0
	}
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		t.Fatalf("run %s %v: %v", path, args, err)
	}
	return stdout.String(), stderr.String(), exit.ExitCode()
}

func repoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "go.mod")); err == nil {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Fatal("go.mod not found above the test directory")
		}
		dir = parent
	}
}
