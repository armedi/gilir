package semver

import "testing"

func TestParseAcceptsReleaseVersions(t *testing.T) {
	tests := []struct {
		input string
		want  string
		major uint64
		minor uint64
		patch uint64
		pre   []string
		build string
	}{
		{input: "0.3.5", want: "0.3.5", major: 0, minor: 3, patch: 5},
		{input: "1.0.0-alpha", want: "1.0.0-alpha", major: 1, pre: []string{"alpha"}},
		{input: "1.0.0-alpha.1", want: "1.0.0-alpha.1", major: 1, pre: []string{"alpha", "1"}},
		{input: "1.0.0-0.3.7", want: "1.0.0-0.3.7", major: 1, pre: []string{"0", "3", "7"}},
		{input: "1.0.0-x.7.z.92", want: "1.0.0-x.7.z.92", major: 1, pre: []string{"x", "7", "z", "92"}},
		{input: "1.0.0+20130313144700", want: "1.0.0+20130313144700", major: 1, build: "20130313144700"},
		{input: "1.0.0-beta+exp.sha.5114f85", want: "1.0.0-beta+exp.sha.5114f85", major: 1, pre: []string{"beta"}, build: "exp.sha.5114f85"},
		{input: "18446744073709551615.0.0", want: "18446744073709551615.0.0", major: 18446744073709551615},
		{input: "0.3.3-0.20261128120000-803e23255e1a+dirty", want: "0.3.3-0.20261128120000-803e23255e1a+dirty", major: 0, minor: 3, patch: 3, pre: []string{"0", "20261128120000-803e23255e1a"}, build: "dirty"},
		{input: "1.2.3+vendor", want: "1.2.3+vendor", major: 1, minor: 2, patch: 3, build: "vendor"},
	}
	for _, test := range tests {
		t.Run(test.input, func(t *testing.T) {
			version, ok := Parse(test.input)
			if !ok {
				t.Fatalf("Parse(%q) failed", test.input)
			}
			if got := version.String(); got != test.want {
				t.Fatalf("Parse(%q).String() = %q, want %q", test.input, got, test.want)
			}
			if version.Major != test.major || version.Minor != test.minor || version.Patch != test.patch {
				t.Fatalf("Parse(%q) core = %d.%d.%d, want %d.%d.%d", test.input,
					version.Major, version.Minor, version.Patch, test.major, test.minor, test.patch)
			}
			if len(version.Prerelease) != len(test.pre) {
				t.Fatalf("Parse(%q) prerelease = %v, want %v", test.input, version.Prerelease, test.pre)
			}
			for i := range test.pre {
				if version.Prerelease[i] != test.pre[i] {
					t.Fatalf("Parse(%q) prerelease = %v, want %v", test.input, version.Prerelease, test.pre)
				}
			}
			if version.Build != test.build {
				t.Fatalf("Parse(%q) build = %q, want %q", test.input, version.Build, test.build)
			}
		})
	}
}

func TestParseRejectsInvalidVersions(t *testing.T) {
	for _, input := range []string{
		"",
		"v",
		"1",
		"1.2",
		"1.2.3.4",
		"1.2.x",
		"1.2.-3",
		"01.2.3",
		"1.02.3",
		"1.2.03",
		"1.2.3-",
		"1.2.3-alpha..1",
		"1.2.3-alpha_1",
		"1.2.3+",
		"1.2.3+build+extra",
		"1.2.3+build_extra",
		"1.1.0-01",
		"vv1.2.3",
		"dev",
		"99999999999999999999.0.0",
	} {
		if _, ok := Parse(input); ok {
			t.Errorf("Parse(%q) succeeded, want failure", input)
		}
	}
}

func TestCompareOrdersVersions(t *testing.T) {
	// Cases from the SemVer 2.0.0 specification, in ascending order.
	ordered := []string{
		"1.0.0-alpha",
		"1.0.0-alpha.1",
		"1.0.0-alpha.beta",
		"1.0.0-beta",
		"1.0.0-beta.2",
		"1.0.0-beta.11",
		"1.0.0-rc.1",
		"1.0.0",
		"1.0.1",
		"1.1.0",
		"2.0.0",
	}
	for i := 1; i < len(ordered); i++ {
		previous, ok := Parse(ordered[i-1])
		if !ok {
			t.Fatalf("Parse(%q) failed", ordered[i-1])
		}
		current, ok := Parse(ordered[i])
		if !ok {
			t.Fatalf("Parse(%q) failed", ordered[i])
		}
		if got := Compare(previous, current); got != -1 {
			t.Fatalf("Compare(%q, %q) = %d, want -1", ordered[i-1], ordered[i], got)
		}
		if got := Compare(current, previous); got != 1 {
			t.Fatalf("Compare(%q, %q) = %d, want 1", ordered[i], ordered[i-1], got)
		}
	}
}

func TestCompareIgnoresBuildMetadata(t *testing.T) {
	a, _ := Parse("1.2.3+exp.sha.5114f85")
	b, _ := Parse("1.2.3+20130313144700")
	if got := Compare(a, b); got != 0 {
		t.Fatalf("Compare with differing build metadata = %d, want 0", got)
	}
	c, _ := Parse("1.2.3")
	if got := Compare(a, c); got != 0 {
		t.Fatalf("Compare with and without build metadata = %d, want 0", got)
	}
}

func TestIsPseudo(t *testing.T) {
	tests := []struct {
		version string
		want    bool
	}{
		{version: "0.3.3-0.20261128120000-803e23255e1a", want: true},
		{version: "0.3.3-0.20261128120000-803e23255e1a+dirty", want: true},
		{version: "0.3.3-rc.1", want: false},
		{version: "0.3.3", want: false},
		{version: "0.3.3-20261128120000", want: false},
		{version: "0.3.3-0.2026112812000-803e23255e1a", want: false},
	}
	for _, test := range tests {
		version, ok := Parse(test.version)
		if !ok {
			t.Fatalf("Parse(%q) failed", test.version)
		}
		if got := IsPseudo(version); got != test.want {
			t.Errorf("IsPseudo(%q) = %v, want %v", test.version, got, test.want)
		}
	}
}

func TestNewer(t *testing.T) {
	tests := []struct {
		candidate string
		current   string
		want      bool
	}{
		{candidate: "0.3.6", current: "0.3.5", want: true},
		{candidate: "0.3.5", current: "0.3.5", want: false},
		{candidate: "0.3.4", current: "0.3.5", want: false},
		// Callers strip a release tag's "v" exactly once; a version that still
		// carries one is not parsed, so it never looks newer than anything.
		{candidate: "v0.4.0", current: "0.3.5", want: false},
		{candidate: "1.0.0", current: "1.0.0-rc.1", want: true},
		{candidate: "dev", current: "0.3.5", want: false},
		{candidate: "0.3.6", current: "dev", want: false},
		{candidate: "0.3.3-0.20261128120000-803e23255e1a+dirty", current: "0.3.3", want: false},
	}
	for _, test := range tests {
		if got := Newer(test.candidate, test.current); got != test.want {
			t.Errorf("Newer(%q, %q) = %v, want %v", test.candidate, test.current, got, test.want)
		}
	}
}
