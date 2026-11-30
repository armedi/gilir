package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestClassifyInstall(t *testing.T) {
	cacheRoot := t.TempDir()
	// npm caches one verified binary per version and checksum:
	// <cacheRoot>/gilir/<version>/<sha256>/<file>.
	npmDir := filepath.Join(cacheRoot, "gilir", "0.3.5", strings.Repeat("a", 64))
	if err := os.MkdirAll(npmDir, 0o755); err != nil {
		t.Fatal(err)
	}
	npmBinary := filepath.Join(npmDir, "gilir-"+runtime.GOOS+"-"+releaseArch(runtime.GOARCH))
	if err := os.WriteFile(npmBinary, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	standalone := filepath.Join(dir, "gilir")
	if err := os.WriteFile(standalone, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	release := func() selfUpdateEnv {
		return selfUpdateEnv{
			GOOS: runtime.GOOS, GOARCH: runtime.GOARCH,
			Display: "0.3.4", Stamped: "0.3.4",
			Executable: standalone, CacheRoot: cacheRoot,
		}
	}

	tests := []struct {
		name      string
		mutate    func(*selfUpdateEnv)
		wantOK    bool
		wantHint  string
		wantPath  string
		wantAsset string
	}{
		{
			name:      "release build is eligible",
			wantOK:    true,
			wantPath:  standalone,
			wantAsset: "gilir-" + runtime.GOOS + "-" + releaseArch(runtime.GOARCH),
		},
		{
			name:     "windows hint names npm and releases",
			mutate:   func(e *selfUpdateEnv) { e.GOOS = "windows" },
			wantHint: "npm install -g @armedi/gilir@latest",
		},
		{
			name:     "unknown os",
			mutate:   func(e *selfUpdateEnv) { e.GOOS = "freebsd" },
			wantHint: "not supported on freebsd",
		},
		{
			name:     "unknown architecture",
			mutate:   func(e *selfUpdateEnv) { e.GOARCH = "riscv64" },
			wantHint: "no prebuilt binary",
		},
		{
			name:     "unset stamped version",
			mutate:   func(e *selfUpdateEnv) { e.Stamped = ""; e.Display = "dev" },
			wantHint: `only applies to release binaries installed with install.sh`,
		},
		{
			name:     "go install module version is not a stamp",
			mutate:   func(e *selfUpdateEnv) { e.Stamped = ""; e.Display = "0.3.5" },
			wantHint: "install.sh",
		},
		{
			name:      "vendor build metadata still names a release",
			mutate:    func(e *selfUpdateEnv) { e.Stamped = "0.3.4+vendor" },
			wantOK:    true,
			wantPath:  standalone,
			wantAsset: "gilir-" + runtime.GOOS + "-" + releaseArch(runtime.GOARCH),
		},
		{
			name:     "dirty build",
			mutate:   func(e *selfUpdateEnv) { e.Stamped = "0.3.5+dirty"; e.Display = "0.3.5+dirty" },
			wantHint: "install.sh",
		},
		{
			name:     "pseudo-version",
			mutate:   func(e *selfUpdateEnv) { e.Stamped = "0.3.3-0.20261128120000-803e23255e1a" },
			wantHint: "install.sh",
		},
		{
			name:     "npm launcher marker",
			mutate:   func(e *selfUpdateEnv) { e.NPMMarker = true },
			wantHint: "managed by npm",
		},
		{
			name:     "npm cache path without a marker",
			mutate:   func(e *selfUpdateEnv) { e.Executable = npmBinary },
			wantHint: "managed by npm",
		},
		{
			name: "lookalike cache path with a non-checksum directory",
			mutate: func(e *selfUpdateEnv) {
				lookalike := filepath.Join(cacheRoot, "gilir", "0.3.5", "not-a-checksum")
				if err := os.MkdirAll(lookalike, 0o755); err != nil {
					t.Fatal(err)
				}
				standaloneLookalike := filepath.Join(lookalike, "gilir")
				if err := os.WriteFile(standaloneLookalike, []byte("#!/bin/sh\n"), 0o755); err != nil {
					t.Fatal(err)
				}
				e.Executable = standaloneLookalike
			},
			wantOK:    true,
			wantPath:  filepath.Join(cacheRoot, "gilir", "0.3.5", "not-a-checksum", "gilir"),
			wantAsset: "gilir-" + runtime.GOOS + "-" + releaseArch(runtime.GOARCH),
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			env := release()
			if test.mutate != nil {
				test.mutate(&env)
			}
			state := classifyInstall(env)
			if state.CanSelfUpdate != test.wantOK {
				t.Fatalf("CanSelfUpdate = %v, want %v (hint %q)", state.CanSelfUpdate, test.wantOK, state.Hint)
			}
			if !strings.Contains(state.Hint, test.wantHint) {
				t.Fatalf("hint = %q, want substring %q", state.Hint, test.wantHint)
			}
			if state.CanSelfUpdate {
				if want := resolvedPath(t, test.wantPath); state.Path != want {
					t.Fatalf("path = %q, want %q", state.Path, want)
				}
				if state.Asset != test.wantAsset {
					t.Fatalf("asset = %q, want %q", state.Asset, test.wantAsset)
				}
			}
		})
	}
}

// resolvedPath resolves a fixture path so the comparison does not depend on
// whether the temp root is itself a symlink.
func resolvedPath(t *testing.T, path string) string {
	t.Helper()
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		t.Fatal(err)
	}
	return resolved
}

func TestReleaseArch(t *testing.T) {
	tests := map[string]string{"amd64": "x64", "arm64": "arm64", "386": "", "arm": ""}
	for goarch, want := range tests {
		if got := releaseArch(goarch); got != want {
			t.Errorf("releaseArch(%q) = %q, want %q", goarch, got, want)
		}
	}
}

func TestReleaseVersion(t *testing.T) {
	tests := []struct {
		stamped string
		want    bool
	}{
		{stamped: "0.3.5", want: true},
		{stamped: "v0.3.5", want: true},
		{stamped: "0.3.5-rc.1", want: true},
		{stamped: "", want: false},
		{stamped: "dev", want: false},
		{stamped: "0.3.5+dirty", want: false},
		{stamped: "0.3.3-0.20261128120000-803e23255e1a", want: false},
	}
	for _, test := range tests {
		if _, ok := releaseVersion(test.stamped); ok != test.want {
			t.Errorf("releaseVersion(%q) = %v, want %v", test.stamped, ok, test.want)
		}
	}
}

func TestReleaseOriginFromEnv(t *testing.T) {
	tests := []struct {
		name      string
		value     string
		wantBase  string
		httpsOnly bool
	}{
		{name: "unset uses the default origin", wantBase: defaultReleasesURL, httpsOnly: true},
		{name: "default origin with a trailing slash", value: defaultReleasesURL + "/", wantBase: defaultReleasesURL, httpsOnly: true},
		{name: "plain http spelling of the default origin is canonicalized", value: "http://github.com/armedi/gilir/releases", wantBase: defaultReleasesURL, httpsOnly: true},
		{name: "host case does not defeat canonicalization", value: "https://GitHub.com/armedi/gilir/releases", wantBase: defaultReleasesURL, httpsOnly: true},
		{name: "explicit default port is canonicalized", value: "https://github.com:443/armedi/gilir/releases", wantBase: defaultReleasesURL, httpsOnly: true},
		{name: "a lookalike path is still a mirror", value: "https://github.com/armedi/gilir/releases-copy", wantBase: "https://github.com/armedi/gilir/releases-copy"},
		{name: "mirror is not forced to https", value: "http://mirror.internal/gilir", wantBase: "http://mirror.internal/gilir"},
		{name: "mirror trailing slashes are trimmed", value: "http://127.0.0.1:1/releases//", wantBase: "http://127.0.0.1:1/releases"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			origin := releaseOriginFromEnv(func(string) string { return test.value })
			if origin.Base != test.wantBase {
				t.Fatalf("base = %q, want %q", origin.Base, test.wantBase)
			}
			if origin.HTTPSOnly != test.httpsOnly {
				t.Fatalf("httpsOnly = %v, want %v", origin.HTTPSOnly, test.httpsOnly)
			}
		})
	}
}

func TestReleaseClientRefusesPlainHTTPRedirectOnTheDefaultOrigin(t *testing.T) {
	plain := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/latest" {
			http.Redirect(w, r, "/tag/v0.3.5", http.StatusFound)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer plain.Close()

	// A default-origin client dialing a TLS origin must refuse the downgrade
	// to plain HTTP instead of following it.
	redirector := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, plain.URL+"/tag/v0.3.5", http.StatusFound)
	}))
	defer redirector.Close()

	client := newReleaseClient(releaseOrigin{Base: redirector.URL, HTTPSOnly: true}, redirector.Client().Transport)
	_, err := resolveLatest(t.Context(), client, redirector.URL)
	if err == nil {
		t.Fatal("followed a redirect to plain HTTP on the default origin")
	}
	if !strings.Contains(err.Error(), "refusing") {
		t.Fatalf("error = %v, want an HTTPS refusal", err)
	}

	// A mirror may be plain HTTP, so its own redirects are followed.
	mirror := newReleaseClient(releaseOrigin{Base: plain.URL}, plain.Client().Transport)
	if _, err := resolveLatest(t.Context(), mirror, plain.URL); err != nil {
		t.Fatalf("mirror redirect failed: %v", err)
	}
}

func TestReleaseClientStopsRunawayRedirects(t *testing.T) {
	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, server.URL+"/again", http.StatusFound)
	}))
	defer server.Close()

	client := newReleaseClient(releaseOrigin{Base: "http://mirror"}, nil)
	if _, err := resolveLatest(t.Context(), client, server.URL); err == nil {
		t.Fatal("followed an unbounded redirect chain")
	} else if !strings.Contains(err.Error(), "redirects") {
		t.Fatalf("error = %v, want a redirect-limit message", err)
	}
}

func TestResolveLatestRejectsForeignRedirect(t *testing.T) {
	// A redirect that lands outside `<releases>/tag/v<version>` is not a
	// release, even when it answers 200.
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/latest" {
			http.Redirect(w, r, "/download/v0.3.5/gilir-linux-x64", http.StatusFound)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()

	_, err := resolveLatest(t.Context(), newReleaseClient(releaseOrigin{Base: server.URL}, nil), server.URL)
	if err == nil || !strings.Contains(err.Error(), "could not determine the latest release") {
		t.Fatalf("error = %v, want a latest-resolution failure", err)
	}
}

func TestLimitedReaderRejectsOversizedBodies(t *testing.T) {
	source := strings.NewReader(strings.Repeat("x", 100))
	reader := &limitedReader{ReadCloser: readCloser{source}, remaining: 10}

	buf := make([]byte, 64)
	n, err := reader.Read(buf)
	if err != nil || n != 10 {
		t.Fatalf("first read = (%d, %v), want (10, nil)", n, err)
	}
	if _, err := reader.Read(buf); err == nil {
		t.Fatal("read past the cap succeeded")
	}
}

// readCloser adapts a reader for the limit test.
type readCloser struct{ io.Reader }

func (readCloser) Close() error { return nil }

func TestParseSHA256SUMSRejectsOversizedManifests(t *testing.T) {
	// A manifest larger than the cap must be refused, not truncated into a
	// matching prefix line.
	body := strings.Repeat("# filler\n", maxChecksumBytes/8)
	if _, err := parseSHA256SUMS(strings.NewReader(body+strings.Repeat("a", 64)+"  gilir-linux-x64\n"), "gilir-linux-x64"); err == nil {
		t.Fatal("oversized SHA256SUMS was accepted")
	}
}

func TestParseSHA256SUMS(t *testing.T) {
	sum := strings.Repeat("ab", 32)
	tests := []struct {
		name  string
		body  string
		asset string
		want  string
		err   string
	}{
		{name: "two spaces", body: sum + "  gilir-linux-x64\n", asset: "gilir-linux-x64", want: sum},
		{name: "binary marker", body: sum + " *gilir-linux-x64\n", asset: "gilir-linux-x64", want: sum},
		{name: "crlf", body: sum + "  gilir-linux-x64\r\n", asset: "gilir-linux-x64", want: sum},
		{name: "uppercase is normalized", body: strings.ToUpper(sum) + "  gilir-linux-x64\n", asset: "gilir-linux-x64", want: sum},
		{name: "other assets are skipped", body: strings.Repeat("c", 64) + "  gilir-darwin-arm64\n" + sum + "  gilir-linux-x64\n", asset: "gilir-linux-x64", want: sum},
		{name: "exact name only", body: sum + "  not-gilir-linux-x64\n", asset: "gilir-linux-x64", err: "no checksum"},
		{name: "short checksum", body: "abc  gilir-linux-x64\n", asset: "gilir-linux-x64", err: "invalid checksum"},
		{name: "non-hex checksum", body: strings.Repeat("z", 64) + "  gilir-linux-x64\n", asset: "gilir-linux-x64", err: "invalid checksum"},
		{name: "empty file", body: "", asset: "gilir-linux-x64", err: "no checksum"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			got, err := parseSHA256SUMS(strings.NewReader(test.body), test.asset)
			if test.err != "" {
				if err == nil || !strings.Contains(err.Error(), test.err) {
					t.Fatalf("error = %v, want substring %q", err, test.err)
				}
				return
			}
			if err != nil {
				t.Fatalf("parse: %v", err)
			}
			if got != test.want {
				t.Fatalf("checksum = %q, want %q", got, test.want)
			}
		})
	}
}
