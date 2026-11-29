package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// TestNPMLauncherSetsSelfUpdateMarker runs the real npm launcher against a stub
// downloader to prove the child process carries GILIR_NPM_LAUNCHER, which is
// how `gilir self-update` recognizes an npm-managed binary.
//
// The test is unix-only: it spawns a shell-script stand-in for the cached
// binary, and on Windows the launcher would need a .cmd plus a shell, which
// tests a different code path than the one that matters here.
func TestNPMLauncherSetsSelfUpdateMarker(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("npm launcher fixture uses a shell script")
	}
	node, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not on PATH")
	}
	root := repoRoot(t)
	source, err := os.ReadFile(filepath.Join(root, "npm", "gilir.cjs"))
	if err != nil {
		t.Fatal(err)
	}

	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "gilir.cjs"), source, 0o755); err != nil {
		t.Fatal(err)
	}
	// The stub downloader returns a script that prints the marker it received.
	stub := `const { writeFileSync, chmodSync } = require('node:fs');
const { join } = require('node:path');
const binary = join(__dirname, 'stub-binary.sh');
writeFileSync(binary, '#!/bin/sh\necho "marker=${GILIR_NPM_LAUNCHER:-unset}"\n');
chmodSync(binary, 0o755);
module.exports = { getBinary: async () => binary };
`
	if err := os.WriteFile(filepath.Join(dir, "download.cjs"), []byte(stub), 0o644); err != nil {
		t.Fatal(err)
	}

	cmd := exec.Command(node, filepath.Join(dir, "gilir.cjs"))
	cmd.Env = append(os.Environ(), "GILIR_NPM_LAUNCHER=")
	output, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("npm launcher: %v\n%s", err, output)
	}
	if got := strings.TrimSpace(string(output)); got != "marker=1" {
		t.Fatalf("launcher output = %q, want the marker set for the child", got)
	}
}
