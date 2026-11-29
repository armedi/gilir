package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/armedi/gilir/internal/cli"
	"github.com/armedi/gilir/internal/semver"
)

const (
	// defaultReleasesURL is the release origin install.sh uses. Self-update
	// mirrors install.sh's environment override so tests and mirrors work the
	// same way for both.
	defaultReleasesURL = "https://github.com/armedi/gilir/releases"
	releasesURLEnv     = "GILIR_RELEASES_URL"

	// npmLauncherEnv is set by npm/gilir.cjs for the cached binary it spawns.
	// The launcher owns that binary's updates, so seeing it is enough to
	// refuse self-update with an npm hint.
	npmLauncherEnv = "GILIR_NPM_LAUNCHER"

	releaseMetadataTimeout = 30 * time.Second
	releaseDownloadTimeout = 5 * time.Minute
	smokeTestTimeout       = 15 * time.Second
	maxChecksumBytes       = 1 << 20
	maxAssetBytes          = 128 << 20
)

// launchedByNPM is captured at package initialization and the marker is
// removed from the environment, so the managed service worker and the agents
// it starts never inherit it and misread their own standalone install.
var launchedByNPM = consumeNPMMarker()

func consumeNPMMarker() bool {
	if os.Getenv(npmLauncherEnv) == "" {
		return false
	}
	os.Unsetenv(npmLauncherEnv)
	return true
}

// selfUpdateEnv is every runtime fact the eligibility gate uses. Tests build it
// directly so no case depends on the machine running the test.
type selfUpdateEnv struct {
	GOOS       string
	GOARCH     string
	Display    string
	Stamped    string
	NPMMarker  bool
	Executable string
	CacheRoot  string
}

// installState is the outcome of the eligibility gate: whether this binary may
// replace itself, where the real file lives, and the asset GitHub publishes.
type installState struct {
	CanSelfUpdate bool
	Hint          string
	Path          string
	Asset         string
}

func (s installState) releaseAsset() string { return s.Asset }

// selfUpdateDeps holds the seams tests replace: the environment, the HTTP
// client and origin, the smoke test, and the managed-service probe.
type selfUpdateDeps struct {
	Env          selfUpdateEnv
	Origin       releaseOrigin
	Client       *http.Client
	SmokeTest    func(ctx context.Context, path string) (string, error)
	ProbeService func(ctx context.Context) bool
}

func newSelfUpdateDeps() selfUpdateDeps {
	display, stamped := cli.BuildVersion()
	origin := releaseOriginFromEnv(os.Getenv)
	return selfUpdateDeps{
		Env: selfUpdateEnv{
			GOOS:       runtime.GOOS,
			GOARCH:     runtime.GOARCH,
			Display:    display,
			Stamped:    stamped,
			NPMMarker:  launchedByNPM,
			Executable: executablePath(),
			CacheRoot:  cacheRoot(),
		},
		Origin:       origin,
		Client:       newReleaseClient(origin, nil),
		SmokeTest:    smokeTestVersion,
		ProbeService: managedServiceRunning,
	}
}

func executablePath() string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	return exe
}

// cacheRoot mirrors npm/download.cjs so an older npm wrapper, which has no
// environment marker, is still recognized by the location of its cache.
func cacheRoot() string {
	if runtime.GOOS == "windows" {
		if dir := os.Getenv("LOCALAPPDATA"); dir != "" {
			return dir
		}
		home, err := os.UserHomeDir()
		if err != nil {
			return ""
		}
		return filepath.Join(home, "AppData", "Local")
	}
	if dir := os.Getenv("XDG_CACHE_HOME"); dir != "" {
		return dir
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	return filepath.Join(home, ".cache")
}

// classifyInstall decides whether `env` may self-update. The checks run from
// the most fundamental (platform, build kind) to the most specific (npm, then
// filesystem permissions) so the hint names the reason that actually applies.
func classifyInstall(env selfUpdateEnv) installState {
	if env.GOOS != "darwin" && env.GOOS != "linux" {
		if env.GOOS == "windows" {
			return installState{Hint: "self-update is not available on Windows; update with \"npm install -g @armedi/gilir@latest\", or download the latest release from " + defaultReleasesURL + "."}
		}
		return installState{Hint: fmt.Sprintf("self-update is not supported on %s; use \"npm install -g @armedi/gilir@latest\", or download the latest release from %s.", env.GOOS, defaultReleasesURL)}
	}

	arch := releaseArch(env.GOARCH)
	if arch == "" {
		return installState{Hint: fmt.Sprintf("self-update has no prebuilt binary for %s/%s; use \"npm install -g @armedi/gilir@latest\".", env.GOOS, env.GOARCH)}
	}

	if _, ok := releaseVersion(env.Stamped); !ok {
		return installState{Hint: fmt.Sprintf("self-update only applies to release binaries installed with install.sh; this binary reports %q. Reinstall with install.sh, or run \"npm install -g @armedi/gilir@latest\".", env.Display)}
	}

	if env.NPMMarker || isNPMManagedPath(env.Executable, env.CacheRoot) {
		return installState{Hint: "this gilir is managed by npm; update it with \"npm install -g @armedi/gilir@latest\"."}
	}

	path, err := resolveInstallPath(env.Executable)
	if err != nil {
		return installState{Hint: "self-update cannot replace this binary: " + err.Error()}
	}

	return installState{
		CanSelfUpdate: true,
		Path:          path,
		Asset:         "gilir-" + env.GOOS + "-" + arch,
	}
}

// releaseArch maps Go's architecture names to the release asset names used by
// install.sh and npm/build.mjs.
func releaseArch(goarch string) string {
	switch goarch {
	case "amd64":
		return "x64"
	case "arm64":
		return "arm64"
	default:
		return ""
	}
}

// releaseVersion returns the version of a linker-stamped release build. A
// stamped pseudo-version, or one whose build metadata marks a dirty working
// tree, is still a local build: publishing it would make the release wheels
// turn backwards. Other build metadata, such as +vendor, still names a release.
func releaseVersion(stamped string) (semver.Version, bool) {
	if stamped == "" {
		return semver.Version{}, false
	}
	version, ok := semver.Parse(strings.TrimPrefix(stamped, "v"))
	if !ok || semver.IsDirty(version) || semver.IsPseudo(version) {
		return semver.Version{}, false
	}
	return version, true
}

// installPathWritable is the writability probe resolveInstallPath uses. Tests
// replace it to exercise the refusal path on machines where root bypasses
// directory permissions; production always reads directoryWritable.
var installPathWritable = directoryWritable

// resolveInstallPath follows symlinks to the file that would be replaced and
// confirms it is a regular file in a writable directory. A binary reached
// through a package manager's symlink is refused here rather than half-written.
func resolveInstallPath(executable string) (string, error) {
	if executable == "" {
		return "", errors.New("cannot locate the running gilir executable")
	}
	resolved, err := filepath.EvalSymlinks(executable)
	if err != nil {
		return "", fmt.Errorf("resolve %s: %w", executable, err)
	}
	info, err := os.Stat(resolved)
	if err != nil {
		return "", fmt.Errorf("stat %s: %w", resolved, err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%s is not a regular file", resolved)
	}
	dir := filepath.Dir(resolved)
	if !installPathWritable(dir) {
		return "", fmt.Errorf("cannot write to %s; reinstall with install.sh --dir using a writable directory", dir)
	}
	return resolved, nil
}

// isNPMManagedPath recognizes npm's cache layout
// <cacheRoot>/gilir/<version>/<sha256>/<binary>, which older launchers use
// without setting npmLauncherEnv.
func isNPMManagedPath(executable, root string) bool {
	if executable == "" || root == "" {
		return false
	}
	cacheDir, err := filepath.EvalSymlinks(filepath.Join(root, "gilir"))
	if err != nil {
		return false
	}
	resolved, err := filepath.EvalSymlinks(executable)
	if err != nil {
		return false
	}
	rel, err := filepath.Rel(cacheDir, resolved)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") {
		return false
	}
	parts := strings.Split(rel, string(filepath.Separator))
	return len(parts) == 3 && isLowerHex(parts[1], 64)
}

func isLowerHex(value string, length int) bool {
	if len(value) != length {
		return false
	}
	for _, r := range value {
		switch {
		case r >= '0' && r <= '9':
		case r >= 'a' && r <= 'f':
		default:
			return false
		}
	}
	return true
}

// runSelfUpdate is the `self-update` command. `--check` is read-only and
// permissive; a real update enforces the eligibility gate before any network
// access and reports refusals as a ResultError so the result shape survives.
func runSelfUpdate(ctx context.Context, deps selfUpdateDeps, args map[string]any) (any, error) {
	check, _ := args["check"].(bool)
	requested, _ := args["version"].(string)
	requested = strings.TrimPrefix(requested, "v")
	if requested != "" {
		// Defense in depth: the CLI validates the target before it reaches the
		// executor, and the executor validates it again because it builds URLs
		// from it.
		if _, ok := semver.Parse(requested); !ok {
			return nil, fmt.Errorf("invalid version %q", requested)
		}
	}

	state := classifyInstall(deps.Env)
	result := cli.SelfUpdateResult{
		Current:       deps.Env.Display,
		CanSelfUpdate: state.CanSelfUpdate,
		Hint:          state.Hint,
	}

	if check {
		latest, err := resolveLatest(ctx, deps.Client, deps.Origin.Base)
		if err != nil {
			return nil, err
		}
		result.Target = latest
		if current, ok := releaseVersion(deps.Env.Stamped); ok {
			// Compare only when both sides are real releases; a local build has
			// no place in the ordering, so its hint explains the answer instead.
			result.UpdateAvailable = semver.Compare(versionOf(latest), current) > 0
		} else {
			// The hint explains why this build cannot be ordered against a
			// release, so --check never guesses.
			result.CanSelfUpdate = false
			if result.Hint == "" {
				result.Hint = fmt.Sprintf("this build reports %q, which is not a release version; --check cannot tell whether %s is newer. Reinstall with install.sh.", result.Current, latest)
			}
		}
		return result, nil
	}

	if !state.CanSelfUpdate {
		// No target is chosen: resolving the latest release would need the
		// network, and the gate runs before any request. The hint says why.
		result.Target = requested
		return result, &cli.ResultError{Result: result, Err: errors.New(state.Hint)}
	}

	target := requested
	if target == "" {
		latest, err := resolveLatest(ctx, deps.Client, deps.Origin.Base)
		if err != nil {
			return nil, err
		}
		target = latest
	}
	result.Target = target
	if semver.Equal(target, result.Current) {
		// Same precedence, so there is nothing to do. Comparing precedence
		// rather than strings treats a rebuild that only changes build metadata
		// as the same release.
		return result, nil
	}
	result.UpdateAvailable = semver.Newer(target, result.Current)
	if requested == "" && !result.UpdateAvailable {
		// The latest release is not newer than this binary: never downgrade
		// implicitly, for example when a local build runs ahead of Releases.
		return result, nil
	}

	// Serialize updates of this binary. Without it, two overlapping runs can
	// each decide from their own startup version and the slower one silently
	// reinstalls an older release. The lock lives in the temp directory so the
	// install directory keeps only the binary.
	lock, err := lockFile(selfUpdateLockPath(state.Path))
	if errors.Is(err, errLocked) {
		return nil, errors.New("another gilir self-update is already running")
	}
	if err != nil {
		return nil, fmt.Errorf("lock self-update: %w", err)
	}
	defer lock.Close()

	// Re-read the installed version under the lock. If another run replaced the
	// binary while this one was choosing a target, the decision must be made
	// against what is on disk now, not against this process's startup version.
	if installed, ok := installedVersion(ctx, deps, state.Path); ok {
		result.Current = installed
		if requested == "" && !semver.Newer(target, installed) {
			return result, nil
		}
		if semver.Equal(target, installed) {
			return result, nil
		}
	}

	checksum, err := fetchChecksum(ctx, deps.Client, deps.Origin.Base, target, state.Asset)
	if err != nil {
		return nil, err
	}
	stagedDir, staged, err := stageBinary(ctx, deps.Client, deps.Origin.Base, target, state.Asset, state.Path, checksum)
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(stagedDir)

	reported, err := deps.SmokeTest(ctx, staged)
	if err != nil {
		return nil, fmt.Errorf("the downloaded %s binary does not run on this system: %w", state.Asset, err)
	}
	if want := "gilir " + target; reported != want {
		return nil, fmt.Errorf("the downloaded %s binary reports %q, want %q", state.Asset, reported, want)
	}

	if err := os.Rename(staged, state.Path); err != nil {
		return nil, fmt.Errorf("replace %s: %w", state.Path, err)
	}

	result.Updated = true
	result.Path = state.Path
	result.ServiceRunning = deps.ProbeService != nil && deps.ProbeService(ctx)
	return result, nil
}

// boundedBuffer collects at most limit bytes and silently drops the rest, so a
// smoke test cannot be made to allocate without bound.
type boundedBuffer struct {
	buffer strings.Builder
	limit  int
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	if b.limit == 0 {
		b.limit = 4 << 10
	}
	if remaining := b.limit - b.buffer.Len(); remaining > 0 {
		if len(p) > remaining {
			p = p[:remaining]
		}
		b.buffer.Write(p)
	}
	// Report the full length so the child never blocks on a short write.
	return len(p), nil
}

func (b *boundedBuffer) String() string { return b.buffer.String() }

// selfUpdateLockPath names the lock file that serializes updates of one
// installed binary. It lives in the temp directory because the install
// directory may be shared and should keep only the binary.
func selfUpdateLockPath(target string) string {
	sum := sha256.Sum256([]byte(target))
	return filepath.Join(os.TempDir(), "gilir-self-update-"+hex.EncodeToString(sum[:8])+".lock")
}

// installedVersion asks the binary on disk which version it reports, so a
// decision made under the update lock reflects the file that would actually be
// replaced. A binary that does not answer is treated as unknown.
func installedVersion(ctx context.Context, deps selfUpdateDeps, path string) (string, bool) {
	reported, err := deps.SmokeTest(ctx, path)
	if err != nil {
		return "", false
	}
	version, found := strings.CutPrefix(reported, "gilir ")
	if !found {
		return "", false
	}
	if _, ok := semver.Parse(strings.TrimPrefix(version, "v")); !ok {
		return "", false
	}
	return strings.TrimPrefix(version, "v"), true
}

// versionOf parses a resolved release version, ignoring build metadata. The
// caller has already validated it, so an unparsable value sorts as zero.
func versionOf(value string) semver.Version {
	version, _ := semver.Parse(strings.TrimPrefix(value, "v"))
	return version
}

// managedServiceRunning reports whether the managed service is running. Probe
// errors are ignored: a completed binary update must never look failed because
// stale service state could not be read.
func managedServiceRunning(ctx context.Context) bool {
	value, err := queryServiceStatus(ctx)
	if err != nil {
		return false
	}
	status, ok := value.(serviceStatus)
	return ok && status.Running
}

func smokeTestVersion(ctx context.Context, path string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, smokeTestTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "--version")
	// Bound both the captured output and the wait: a staged binary that never
	// exits, or that leaves a child holding the pipe open, must not hang the
	// update. WaitDelay closes the pipes and then kills the process.
	var stdout boundedBuffer
	cmd.Stdout = &stdout
	cmd.Stderr = io.Discard
	cmd.WaitDelay = 2 * time.Second
	if err := cmd.Run(); err != nil {
		return "", err
	}
	return strings.TrimSpace(stdout.String()), nil
}

// stageBinary downloads the release asset into a private directory beside the
// target, verifies its SHA-256, and returns the staging directory and file.
// Renaming out of that directory into the target is atomic.
func stageBinary(ctx context.Context, client *http.Client, base, version, asset, targetPath, want string) (string, string, error) {
	body, err := fetchReleaseFile(ctx, client, releaseAssetURL(base, version, asset))
	if err != nil {
		return "", "", err
	}
	defer body.Close()
	// Read one byte beyond the cap so an oversized body is detected rather
	// than silently truncated: exactly maxAssetBytes is allowed.
	source := &limitedReader{ReadCloser: body, remaining: maxAssetBytes + 1}

	dir, err := os.MkdirTemp(filepath.Dir(targetPath), ".gilir-self-update-*")
	if err != nil {
		return "", "", fmt.Errorf("create staging directory beside %s: %w", targetPath, err)
	}
	staged := filepath.Join(dir, asset)
	file, err := os.OpenFile(staged, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o755)
	if err != nil {
		os.RemoveAll(dir)
		return "", "", fmt.Errorf("create staged binary: %w", err)
	}

	hasher := sha256.New()
	written, copyErr := io.Copy(io.MultiWriter(file, hasher), source)
	syncErr := file.Sync()
	closeErr := file.Close()
	switch {
	case copyErr != nil:
		os.RemoveAll(dir)
		return "", "", fmt.Errorf("download %s: %w", asset, copyErr)
	case written > maxAssetBytes:
		os.RemoveAll(dir)
		return "", "", fmt.Errorf("download %s: release asset is larger than %d bytes", asset, int64(maxAssetBytes))
	case syncErr != nil:
		os.RemoveAll(dir)
		return "", "", fmt.Errorf("write staged binary: %w", syncErr)
	case closeErr != nil:
		os.RemoveAll(dir)
		return "", "", fmt.Errorf("write staged binary: %w", closeErr)
	}

	// Set the mode explicitly: the process umask can strip bits from the
	// create mode, and the binary must stay executable after the rename.
	if err := os.Chmod(staged, 0o755); err != nil {
		os.RemoveAll(dir)
		return "", "", fmt.Errorf("set permissions on %s: %w", staged, err)
	}

	if actual := hex.EncodeToString(hasher.Sum(nil)); actual != want {
		os.RemoveAll(dir)
		return "", "", fmt.Errorf("checksum mismatch for %s: expected %s, got %s", asset, want, actual)
	}
	return dir, staged, nil
}

func releaseAssetURL(base, version, asset string) string {
	return base + "/download/v" + version + "/" + asset
}

func checksumURL(base, version string) string {
	return base + "/download/v" + version + "/SHA256SUMS"
}

// limitedReader fails once max bytes have been read, so an oversized or
// infinite response is rejected instead of filling the disk.
type limitedReader struct {
	io.ReadCloser
	remaining int64
}

func (l *limitedReader) Read(p []byte) (int, error) {
	if l.remaining <= 0 {
		return 0, errors.New("release asset is larger than expected")
	}
	if int64(len(p)) > l.remaining {
		p = p[:l.remaining]
	}
	n, err := l.ReadCloser.Read(p)
	l.remaining -= int64(n)
	return n, err
}
