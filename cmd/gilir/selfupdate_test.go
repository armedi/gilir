package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/armedi/gilir/internal/cli"
)

// releaseFixture is a local stand-in for GitHub Releases: /latest redirects to
// a tag, SHA256SUMS lists one asset, and the asset itself is a shell script that
// answers --version, so the real smoke test runs without a build step.
type releaseFixture struct {
	version string
	asset   string
	body    string
	sums    string
	// assetStatus and sumsStatus override the response for the refusal tests.
	assetStatus int
	sumsStatus  int
	requests    atomic.Int64
	// paths records every request path, so a read-only --check can assert it
	// never asked for a binary.
	mu    sync.Mutex
	paths []string
}

func (f *releaseFixture) record(path string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.paths = append(f.paths, path)
}

func (f *releaseFixture) requested() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.paths...)
}

// requireReplacementSupport skips tests that install a shell-script asset:
// they exercise the real unix rename-and-exec path, which Windows does not
// have (self-update is ineligible there).
func requireReplacementSupport(t *testing.T) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("self-update replacement is unix-only")
	}
}

func newReleaseFixture(t *testing.T, version, scriptSuffix string) (*releaseFixture, *httptest.Server) {
	t.Helper()
	fixture := &releaseFixture{
		version: version,
		asset:   "gilir-" + runtime.GOOS + "-" + releaseArch(runtime.GOARCH),
		body:    fmt.Sprintf("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'gilir %s'; exit 0; fi\n%s", version, scriptSuffix),
	}
	fixture.sums = checksumLine(fixture.body, fixture.asset)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fixture.requests.Add(1)
		fixture.record(r.URL.Path)
		switch {
		case r.URL.Path == "/latest":
			http.Redirect(w, r, "/tag/v"+fixture.version, http.StatusFound)
		case r.URL.Path == "/tag/v"+fixture.version:
			w.WriteHeader(http.StatusOK)
		case r.URL.Path == "/download/v"+fixture.version+"/SHA256SUMS":
			if fixture.sumsStatus != 0 {
				w.WriteHeader(fixture.sumsStatus)
				return
			}
			io.WriteString(w, fixture.sums)
		case r.URL.Path == "/download/v"+fixture.version+"/"+fixture.asset:
			if fixture.assetStatus != 0 {
				w.WriteHeader(fixture.assetStatus)
				return
			}
			io.WriteString(w, fixture.body)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(server.Close)
	return fixture, server
}

func checksumLine(body, asset string) string {
	sum := sha256.Sum256([]byte(body))
	return hex.EncodeToString(sum[:]) + "  " + asset + "\n"
}

// installTarget creates a file that stands in for the installed binary and
// returns it with the directory that must stay clean of staging leftovers.
func installTarget(t *testing.T) (dir, path string) {
	t.Helper()
	dir = t.TempDir()
	path = filepath.Join(dir, "gilir")
	if err := os.WriteFile(path, []byte("#!/bin/sh\necho old\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return dir, path
}

func selfUpdateTestEnv(path string) selfUpdateEnv {
	return selfUpdateEnv{
		GOOS:       runtime.GOOS,
		GOARCH:     runtime.GOARCH,
		Display:    "0.3.4",
		Stamped:    "0.3.4",
		Executable: path,
		CacheRoot:  filepath.Dir(path) + "-cache",
	}
}

func selfUpdateTestDeps(t *testing.T, path string, server *httptest.Server) selfUpdateDeps {
	t.Helper()
	origin := releaseOrigin{Base: server.URL}
	env := selfUpdateTestEnv(path)
	if env.GOOS == "windows" {
		env.GOOS = "linux"
	}
	return selfUpdateDeps{
		Env:          env,
		Origin:       origin,
		Client:       newReleaseClient(origin, nil),
		SmokeTest:    smokeTestVersion,
		ProbeService: func(context.Context) bool { return false },
	}
}

func stagingLeftovers(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var leftovers []string
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), ".gilir-self-update-") {
			leftovers = append(leftovers, entry.Name())
		}
	}
	return leftovers
}

// canonicalPath resolves a temp path the way the installer does, so an
// assertion still holds when the temp root is a symlink (macOS /var).
func canonicalPath(t *testing.T, path string) string {
	t.Helper()
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		t.Fatal(err)
	}
	return resolved
}

func writeTarget(t *testing.T, path, body string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
}

func readTarget(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestSelfUpdateReplacesBinaryAtomically(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	fixture, server := newReleaseFixture(t, "0.3.5", "")
	deps := selfUpdateTestDeps(t, path, server)

	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err != nil {
		t.Fatalf("self-update: %v", err)
	}
	result := value.(cli.SelfUpdateResult)
	if !result.Updated || !result.UpdateAvailable || !result.CanSelfUpdate {
		t.Fatalf("result = %+v, want an update", result)
	}
	if want := canonicalPath(t, path); result.Path != want {
		t.Fatalf("path = %q, want %q", result.Path, want)
	}
	if result.Target != fixture.version {
		t.Fatalf("target = %q, want %q", result.Target, fixture.version)
	}
	if got := readTarget(t, path); !strings.Contains(got, "gilir 0.3.5") {
		t.Fatalf("installed binary = %q, want the 0.3.5 asset", got)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o755 {
		t.Fatalf("mode = %v, want 0755", info.Mode().Perm())
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateUpToDateIsANoOp(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	before := readTarget(t, path)
	_, server := newReleaseFixture(t, "0.3.4", "")
	deps := selfUpdateTestDeps(t, path, server)

	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err != nil {
		t.Fatalf("self-update: %v", err)
	}
	result := value.(cli.SelfUpdateResult)
	if result.Updated || result.UpdateAvailable {
		t.Fatalf("result = %+v, want no update", result)
	}
	if got := readTarget(t, path); got != before {
		t.Fatalf("binary changed: %q", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateNeverDowngradesImplicitly(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	before := readTarget(t, path)
	_, server := newReleaseFixture(t, "0.3.4", "")
	deps := selfUpdateTestDeps(t, path, server)
	// A local binary ahead of the latest release: the latest is not newer, so
	// an unpinned self-update must not move it backwards.
	deps.Env.Display = "0.4.0"
	deps.Env.Stamped = "0.4.0"

	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err != nil {
		t.Fatalf("self-update: %v", err)
	}
	result := value.(cli.SelfUpdateResult)
	if result.Updated {
		t.Fatalf("result = %+v, want the newer local binary kept", result)
	}
	if got := readTarget(t, path); got != before {
		t.Fatalf("binary changed: %q", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateRechecksTheInstalledBinaryUnderTheLock(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	// The running process still thinks it is 0.3.4, but the file on disk has
	// already been replaced with a newer release by an earlier run. The second
	// run must read the file, not its own startup version, and not downgrade.
	writeTarget(t, path, "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'gilir 0.3.6'; fi\n")
	before := readTarget(t, path)
	_, server := newReleaseFixture(t, "0.3.5", "")
	deps := selfUpdateTestDeps(t, path, server)

	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err != nil {
		t.Fatalf("self-update: %v", err)
	}
	result := value.(cli.SelfUpdateResult)
	if result.Updated {
		t.Fatalf("result = %+v, want the already-newer file kept", result)
	}
	if result.Current != "0.3.6" {
		t.Fatalf("current = %q, want the version read from disk", result.Current)
	}
	if got := readTarget(t, path); got != before {
		t.Fatalf("binary was downgraded to: %q", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateExplicitVersionAllowsRollback(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	fixture, server := newReleaseFixture(t, "0.3.3", "")
	deps := selfUpdateTestDeps(t, path, server)

	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false, "version": fixture.version})
	if err != nil {
		t.Fatalf("self-update: %v", err)
	}
	result := value.(cli.SelfUpdateResult)
	if !result.Updated {
		t.Fatalf("result = %+v, want a rollback", result)
	}
	if result.UpdateAvailable {
		t.Fatalf("result = %+v, want update_available false for a rollback", result)
	}
	if got := readTarget(t, path); !strings.Contains(got, "gilir 0.3.3") {
		t.Fatalf("installed binary = %q, want the 0.3.3 asset", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateExplicitSameVersionIsANoOp(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	before := readTarget(t, path)
	_, server := newReleaseFixture(t, "0.3.4", "")
	deps := selfUpdateTestDeps(t, path, server)

	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false, "version": "0.3.4"})
	if err != nil {
		t.Fatalf("self-update: %v", err)
	}
	if value.(cli.SelfUpdateResult).Updated {
		t.Fatalf("result = %+v, want no update", value)
	}
	if got := readTarget(t, path); got != before {
		t.Fatalf("binary changed: %q", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateRequiresSHA256SUMS(t *testing.T) {
	dir, path := installTarget(t)
	before := readTarget(t, path)
	fixture, server := newReleaseFixture(t, "0.3.5", "")
	fixture.sumsStatus = http.StatusNotFound
	deps := selfUpdateTestDeps(t, path, server)

	if _, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false}); err == nil {
		t.Fatal("self-update succeeded without SHA256SUMS")
	} else if !strings.Contains(err.Error(), "SHA256SUMS") {
		t.Fatalf("error = %v, want a SHA256SUMS message", err)
	}
	if got := readTarget(t, path); got != before {
		t.Fatalf("binary changed: %q", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateRejectsChecksumMismatch(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	before := readTarget(t, path)
	fixture, server := newReleaseFixture(t, "0.3.5", "")
	fixture.sums = strings.Repeat("0", 64) + "  " + fixture.asset + "\n"
	deps := selfUpdateTestDeps(t, path, server)

	_, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err == nil || !strings.Contains(err.Error(), "checksum mismatch") {
		t.Fatalf("error = %v, want a checksum mismatch", err)
	}
	if got := readTarget(t, path); got != before {
		t.Fatalf("binary changed: %q", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateRejectsMissingChecksumEntry(t *testing.T) {
	requireReplacementSupport(t)
	_, path := installTarget(t)
	fixture, server := newReleaseFixture(t, "0.3.5", "")
	fixture.sums = strings.Repeat("a", 64) + "  some-other-asset\n"
	deps := selfUpdateTestDeps(t, path, server)

	_, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err == nil || !strings.Contains(err.Error(), "no checksum") {
		t.Fatalf("error = %v, want a missing checksum entry", err)
	}
}

func TestSelfUpdateRejectsSmokeTestFailure(t *testing.T) {
	requireReplacementSupport(t)
	tests := []struct {
		name    string
		body    string
		wantErr string
	}{
		{
			name:    "wrong version reported",
			body:    "#!/bin/sh\necho 'gilir 0.0.1'\n",
			wantErr: "reports",
		},
		{
			name:    "does not run",
			body:    "#!/bin/sh\nexit 1\n",
			wantErr: "does not run",
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			dir, path := installTarget(t)
			before := readTarget(t, path)
			fixture, server := newReleaseFixture(t, "0.3.5", "")
			fixture.body = test.body
			fixture.sums = checksumLine(test.body, fixture.asset)
			deps := selfUpdateTestDeps(t, path, server)

			_, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
			if err == nil || !strings.Contains(err.Error(), test.wantErr) {
				t.Fatalf("error = %v, want substring %q", err, test.wantErr)
			}
			if got := readTarget(t, path); got != before {
				t.Fatalf("binary changed: %q", got)
			}
			if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
				t.Fatalf("staging leftovers = %v, want none", leftovers)
			}
		})
	}
}

func TestSelfUpdateSerializesConcurrentRuns(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	before := readTarget(t, path)
	_, server := newReleaseFixture(t, "0.3.5", "")
	deps := selfUpdateTestDeps(t, path, server)

	// Hold the same lock a second process would take, then prove a run refuses
	// instead of deciding from its own startup version and racing the rename.
	lock, err := lockFile(selfUpdateLockPath(canonicalPath(t, path)))
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()

	_, err = runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err == nil || !strings.Contains(err.Error(), "already running") {
		t.Fatalf("error = %v, want a concurrency refusal", err)
	}
	if got := readTarget(t, path); got != before {
		t.Fatalf("binary changed: %q", got)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}
}

func TestSelfUpdateRefusesIneligibleInstallBeforeDownload(t *testing.T) {
	tests := []struct {
		name   string
		mutate func(*selfUpdateDeps)
		hint   string
	}{
		{
			name:   "windows",
			mutate: func(d *selfUpdateDeps) { d.Env.GOOS = "windows" },
			hint:   "not available on Windows",
		},
		{
			name:   "unsupported architecture",
			mutate: func(d *selfUpdateDeps) { d.Env.GOARCH = "386" },
			hint:   "no prebuilt binary",
		},
		{
			name:   "dev build",
			mutate: func(d *selfUpdateDeps) { d.Env.Stamped = ""; d.Env.Display = "dev" },
			hint:   "install.sh",
		},
		{
			name:   "dirty build",
			mutate: func(d *selfUpdateDeps) { d.Env.Stamped = "0.3.5+dirty"; d.Env.Display = "0.3.5+dirty" },
			hint:   "install.sh",
		},
		{
			name:   "pseudo-version build",
			mutate: func(d *selfUpdateDeps) { d.Env.Stamped = "0.3.3-0.20261128120000-803e23255e1a" },
			hint:   "install.sh",
		},
		{
			name:   "npm launcher marker",
			mutate: func(d *selfUpdateDeps) { d.Env.NPMMarker = true },
			hint:   "npm install -g @armedi/gilir@latest",
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			dir, path := installTarget(t)
			before := readTarget(t, path)
			fixture, server := newReleaseFixture(t, "0.3.5", "")
			deps := selfUpdateTestDeps(t, path, server)
			test.mutate(&deps)

			value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
			var refused *cli.ResultError
			if !errors.As(err, &refused) {
				t.Fatalf("error = %v, want a ResultError", err)
			}
			result := value.(cli.SelfUpdateResult)
			if result.CanSelfUpdate || result.Updated {
				t.Fatalf("result = %+v, want an ineligible install", result)
			}
			if !strings.Contains(result.Hint, test.hint) {
				t.Fatalf("hint = %q, want substring %q", result.Hint, test.hint)
			}
			if fixture.requests.Load() != 0 {
				t.Fatalf("release server saw %d requests, want 0 before the gate", fixture.requests.Load())
			}
			if got := readTarget(t, path); got != before {
				t.Fatalf("binary changed: %q", got)
			}
			if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
				t.Fatalf("staging leftovers = %v, want none", leftovers)
			}
		})
	}
}

func TestSelfUpdateRefusesReadOnlyAndSymlinkedTargets(t *testing.T) {
	// A symlink into a read-only directory: the resolved target cannot be
	// replaced, so the gate must refuse rather than download and fail later.
	readOnly := t.TempDir()
	target := filepath.Join(readOnly, "gilir")
	if err := os.WriteFile(target, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	linkDir := t.TempDir()
	link := filepath.Join(linkDir, "gilir")
	if err := os.Symlink(target, link); err != nil {
		t.Skipf("symlinks unavailable: %v", err)
	}
	_, server := newReleaseFixture(t, "0.3.5", "")

	// The symlink resolves to the target, not the link path.
	deps := selfUpdateTestDeps(t, link, server)
	state := classifyInstall(deps.Env)
	if !state.CanSelfUpdate {
		t.Fatalf("state = %+v, want the writable target accepted through its symlink", state)
	}
	if state.Path != canonicalPath(t, target) {
		t.Fatalf("path = %q, want the resolved %q", state.Path, canonicalPath(t, target))
	}

	if os.Geteuid() == 0 {
		// root ignores directory permissions, so chmod cannot make the check
		// fail; swap the probe to prove the refusal path still reports cleanly.
		installPathWritable = func(string) bool { return false }
		t.Cleanup(func() { installPathWritable = directoryWritable })
	} else if err := os.Chmod(readOnly, 0o555); err != nil {
		t.Fatal(err)
	} else {
		t.Cleanup(func() { _ = os.Chmod(readOnly, 0o755) })
	}

	state = classifyInstall(deps.Env)
	if state.CanSelfUpdate {
		t.Fatalf("state = %+v, want a read-only target refused", state)
	}
	if !strings.Contains(state.Hint, "writable") {
		t.Fatalf("hint = %q, want a writable-directory message", state.Hint)
	}
	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	var refused *cli.ResultError
	if !errors.As(err, &refused) {
		t.Fatalf("error = %v, want a ResultError", err)
	}
	if value.(cli.SelfUpdateResult).CanSelfUpdate {
		t.Fatalf("result = %+v, want a refusal", value)
	}
}

func TestClassifyInstallRejectsNonRegularTarget(t *testing.T) {
	dir := t.TempDir()
	state := classifyInstall(selfUpdateEnv{
		GOOS: runtime.GOOS, GOARCH: runtime.GOARCH, Display: "0.3.5", Stamped: "0.3.5",
		Executable: dir,
	})
	if state.CanSelfUpdate {
		t.Fatalf("state = %+v, want a directory refused", state)
	}
	if !strings.Contains(state.Hint, "regular file") {
		t.Fatalf("hint = %q, want a regular-file message", state.Hint)
	}
}

func TestCheckIsPermissiveAndReadOnly(t *testing.T) {
	tests := []struct {
		name   string
		mutate func(*selfUpdateDeps)
		want   bool
	}{
		{name: "release build behind the latest", want: true},
		{name: "release build up to date", want: false, mutate: func(d *selfUpdateDeps) { d.Env.Display = "0.3.5"; d.Env.Stamped = "0.3.5" }},
		{name: "dev build", want: false, mutate: func(d *selfUpdateDeps) { d.Env.Stamped = ""; d.Env.Display = "dev" }},
		{name: "pseudo-version", want: false, mutate: func(d *selfUpdateDeps) { d.Env.Stamped = "0.3.3-0.20261128120000-803e23255e1a" }},
		{name: "dirty", want: false, mutate: func(d *selfUpdateDeps) { d.Env.Stamped = "0.3.5+dirty" }},
		{name: "windows", want: true, mutate: func(d *selfUpdateDeps) { d.Env.GOOS = "windows" }},
		{name: "npm", want: true, mutate: func(d *selfUpdateDeps) { d.Env.NPMMarker = true }},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			dir, path := installTarget(t)
			before := readTarget(t, path)
			beforeEntries, err := os.ReadDir(dir)
			if err != nil {
				t.Fatal(err)
			}
			fixture, server := newReleaseFixture(t, "0.3.5", "")
			deps := selfUpdateTestDeps(t, path, server)
			if test.mutate != nil {
				test.mutate(&deps)
			}

			value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": true})
			if err != nil {
				t.Fatalf("self-update --check: %v", err)
			}
			result := value.(cli.SelfUpdateResult)
			if result.Target != "0.3.5" {
				t.Fatalf("target = %q, want the latest release", result.Target)
			}
			if result.UpdateAvailable != test.want {
				t.Fatalf("update_available = %v, want %v", result.UpdateAvailable, test.want)
			}
			if result.Updated {
				t.Fatal("--check replaced the binary")
			}
			// A non-release build may be newer or older than any release, so
			// the answer comes with an explanation instead of a guess.
			if !result.CanSelfUpdate && result.Hint == "" {
				t.Fatalf("result = %+v, want a hint", result)
			}
			if got := readTarget(t, path); got != before {
				t.Fatalf("binary changed: %q", got)
			}
			// A read-only check resolves metadata only: it must never fetch the
			// asset or SHA256SUMS.
			for _, path := range fixture.requested() {
				if strings.Contains(path, "/download/") {
					t.Fatalf("--check requested %q, want metadata only", path)
				}
			}
			afterEntries, err := os.ReadDir(dir)
			if err != nil {
				t.Fatal(err)
			}
			if len(afterEntries) != len(beforeEntries) {
				t.Fatalf("--check wrote to disk: %v -> %v", beforeEntries, afterEntries)
			}
		})
	}
}

func TestSelfUpdateServiceRunningHint(t *testing.T) {
	requireReplacementSupport(t)
	dir, path := installTarget(t)
	_, server := newReleaseFixture(t, "0.3.5", "")
	deps := selfUpdateTestDeps(t, path, server)
	deps.ProbeService = func(context.Context) bool { return true }

	value, err := runSelfUpdate(context.Background(), deps, map[string]any{"check": false})
	if err != nil {
		t.Fatalf("self-update: %v", err)
	}
	if !value.(cli.SelfUpdateResult).ServiceRunning {
		t.Fatalf("result = %+v, want service_running", value)
	}
	if leftovers := stagingLeftovers(t, dir); len(leftovers) != 0 {
		t.Fatalf("staging leftovers = %v, want none", leftovers)
	}

	// A probe error is ignored: the binary update still succeeded.
	deps2 := selfUpdateTestDeps(t, path, server)
	value, err = runSelfUpdate(context.Background(), deps2, map[string]any{"check": false})
	if err != nil {
		t.Fatalf("self-update with a quiet service: %v", err)
	}
	if value.(cli.SelfUpdateResult).ServiceRunning {
		t.Fatalf("result = %+v, want service_running false", value)
	}
}

func TestManagedServiceRunningReadsLocalState(t *testing.T) {
	isolateDataDir(t)
	topLevel := t.TempDir()
	dbPath := filepath.Join(topLevel, "gilir.sqlite")

	var payload atomic.Value
	payload.Store(`{"data":{"paused":false,"max_concurrency":2,"active_parents":0,"watcher_error":"","instance":"inst-1"}}`)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/command" || r.Method != http.MethodPost {
			http.NotFound(w, r)
			return
		}
		io.WriteString(w, payload.Load().(string))
	}))
	defer server.Close()

	paths := dataServicePaths(t)
	if managedServiceRunning(context.Background()) {
		t.Fatal("managed service reported running without state")
	}
	// A stale record must not look like a running service.
	if err := writeServiceState(paths, serviceState{
		Version: serviceVersion, Instance: "stale", PID: 1,
		Host: "127.0.0.1", Port: 1, URL: "http://127.0.0.1:1",
		ControlPort: 1, Token: "t", DBPath: dbPath,
	}); err != nil {
		t.Fatal(err)
	}
	if managedServiceRunning(context.Background()) {
		t.Fatal("managed service reported running from a stale record")
	}

	// A live instance with matching state is running.
	if err := writeServiceState(paths, serviceState{
		Version: serviceVersion, Instance: "inst-1", PID: os.Getpid(),
		RequestedHost: "127.0.0.1", RequestedPort: 44547,
		Host: "127.0.0.1", Port: 44547, URL: server.URL,
		ControlPort: 1, Token: "t", DBPath: dbPath,
	}); err != nil {
		t.Fatal(err)
	}
	if !managedServiceRunning(context.Background()) {
		t.Fatal("managed service reported stopped while its instance answered")
	}
}
