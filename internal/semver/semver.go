// Package semver parses and compares release version strings of the form
// MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD], as published on GitHub Releases.
//
// It is intentionally small and dependency-free: the CLI needs exact ordering
// to decide whether a release is newer than the running binary, and the
// self-update command validates user-supplied targets with it.
package semver

import (
	"strconv"
	"strings"
)

// Version is a parsed semantic version. Build metadata is kept for printing
// but takes no part in ordering, as the specification requires.
type Version struct {
	Major      uint64
	Minor      uint64
	Patch      uint64
	Prerelease []string
	Build      string
}

// Parse reads a version string. A single leading "v" is accepted because
// GitHub tags and `gilir version` may either include it or not.
func Parse(value string) (Version, bool) {
	value = strings.TrimPrefix(value, "v")
	if value == "" {
		return Version{}, false
	}

	core := value
	var build string
	if index := strings.IndexByte(core, '+'); index >= 0 {
		core, build = core[:index], core[index+1:]
		if build == "" {
			return Version{}, false
		}
		for _, identifier := range strings.Split(build, ".") {
			if identifier == "" || !validIdentifier(identifier) {
				return Version{}, false
			}
		}
	}

	var prerelease []string
	if index := strings.IndexByte(core, '-'); index >= 0 {
		core, prerelease = core[:index], strings.Split(core[index+1:], ".")
		for _, identifier := range prerelease {
			if identifier == "" || !validIdentifier(identifier) {
				return Version{}, false
			}
		}
	}

	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return Version{}, false
	}
	numbers := make([]uint64, 3)
	for i, part := range parts {
		number, ok := parseNumeric(part)
		if !ok {
			return Version{}, false
		}
		numbers[i] = number
	}

	return Version{
		Major:      numbers[0],
		Minor:      numbers[1],
		Patch:      numbers[2],
		Prerelease: prerelease,
		Build:      build,
	}, true
}

// parseNumeric reads a numeric identifier without leading zeros. The
// specification forbids "01", which would otherwise compare equal to "1" and
// make two distinct releases indistinguishable.
func parseNumeric(value string) (uint64, bool) {
	if value == "" || (len(value) > 1 && value[0] == '0') {
		return 0, false
	}
	number, err := strconv.ParseUint(value, 10, 64)
	if err != nil {
		return 0, false
	}
	return number, true
}

func validIdentifier(value string) bool {
	for _, r := range value {
		switch {
		case r >= '0' && r <= '9':
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r == '-':
		default:
			return false
		}
	}
	return true
}

// String renders the version without a leading "v".
func (v Version) String() string {
	var builder strings.Builder
	builder.WriteString(strconv.FormatUint(v.Major, 10))
	builder.WriteByte('.')
	builder.WriteString(strconv.FormatUint(v.Minor, 10))
	builder.WriteByte('.')
	builder.WriteString(strconv.FormatUint(v.Patch, 10))
	if len(v.Prerelease) > 0 {
		builder.WriteByte('-')
		builder.WriteString(strings.Join(v.Prerelease, "."))
	}
	if v.Build != "" {
		builder.WriteByte('+')
		builder.WriteString(v.Build)
	}
	return builder.String()
}

// Compare orders two versions: -1 when a sorts before b, 0 when they have the
// same precedence, and 1 when a sorts after b. Build metadata is ignored.
func Compare(a, b Version) int {
	if c := compareNumbers(a.Major, b.Major); c != 0 {
		return c
	}
	if c := compareNumbers(a.Minor, b.Minor); c != 0 {
		return c
	}
	if c := compareNumbers(a.Patch, b.Patch); c != 0 {
		return c
	}
	return comparePrerelease(a.Prerelease, b.Prerelease)
}

func compareNumbers(a, b uint64) int {
	switch {
	case a < b:
		return -1
	case a > b:
		return 1
	default:
		return 0
	}
}

// comparePrerelease implements the specification's precedence rules: a version
// without a prerelease outranks one with it, numeric identifiers compare
// numerically, and alphanumeric identifiers compare lexically in ASCII order.
func comparePrerelease(a, b []string) int {
	switch {
	case len(a) == 0 && len(b) == 0:
		return 0
	case len(a) == 0:
		return 1
	case len(b) == 0:
		return -1
	}
	for i := 0; i < len(a) && i < len(b); i++ {
		if c := compareIdentifier(a[i], b[i]); c != 0 {
			return c
		}
	}
	return compareNumbers(uint64(len(a)), uint64(len(b)))
}

func compareIdentifier(a, b string) int {
	aNumber, aErr := strconv.ParseUint(a, 10, 64)
	bNumber, bErr := strconv.ParseUint(b, 10, 64)
	switch {
	case aErr == nil && bErr == nil:
		return compareNumbers(aNumber, bNumber)
	case aErr == nil:
		return -1
	case bErr == nil:
		return 1
	case a < b:
		return -1
	case a > b:
		return 1
	default:
		return 0
	}
}

// Newer reports whether candidate has strictly higher precedence than current.
func Newer(candidate, current string) bool {
	a, okA := Parse(candidate)
	b, okB := Parse(current)
	return okA && okB && Compare(a, b) > 0
}

// IsPseudo reports whether v looks like a Go pseudo-version. Its last
// prerelease identifier is `<14-digit UTC timestamp>-<revision>`, which names a
// commit rather than a published release.
func IsPseudo(v Version) bool {
	if len(v.Prerelease) == 0 {
		return false
	}
	last := v.Prerelease[len(v.Prerelease)-1]
	timestamp, revision, found := strings.Cut(last, "-")
	if !found || len(timestamp) != 14 || !allDigits(timestamp) {
		return false
	}
	if len(revision) < 12 {
		return false
	}
	return isLowerHex(revision)
}

func isLowerHex(value string) bool {
	for _, r := range value {
		if !(r >= '0' && r <= '9') && !(r >= 'a' && r <= 'f') {
			return false
		}
	}
	return true
}

func allDigits(value string) bool {
	for _, r := range value {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}
