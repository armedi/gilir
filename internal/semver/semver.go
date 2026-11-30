// Package semver parses and compares release version strings of the form
// MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD], as published on GitHub Releases.
//
// It is intentionally small and dependency-free: the CLI needs exact ordering
// to decide whether a release is newer than the running binary, and the
// self-update command validates user-supplied targets with it.
package semver

import (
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

// Parse reads a bare semantic version such as 0.3.5 or 1.0.0-rc.1+build.7.
//
// A leading "v" is deliberately rejected: release tags carry one and the
// linker stamp does not, so each caller strips its own tag prefix exactly once.
// Accepting it here as well would let "vv1.2.3" through, which then builds a
// URL for a tag that does not exist.
func Parse(value string) (Version, bool) {
	if value == "" {
		return Version{}, false
	}

	core := value
	var build string
	if index := strings.IndexByte(core, '+'); index >= 0 {
		core, build = core[:index], core[index+1:]
		if !validIdentifiers(build, false) {
			return Version{}, false
		}
	}

	var prerelease []string
	if index := strings.IndexByte(core, '-'); index >= 0 {
		core, prerelease = core[:index], strings.Split(core[index+1:], ".")
		for _, identifier := range prerelease {
			if identifier == "" || !validIdentifier(identifier) {
				return Version{}, false
			}
			// A numeric prerelease identifier must not contain leading zeroes,
			// so "1.1.0-01" is not a version rather than an alias for -1.
			if isDigits(identifier) && len(identifier) > 1 && identifier[0] == '0' {
				return Version{}, false
			}
		}
	}

	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return Version{}, false
	}
	var numbers [3]uint64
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

// validIdentifiers reports whether value is a dot-separated identifier list.
func validIdentifiers(value string, allowLeadingZeroes bool) bool {
	if value == "" {
		return false
	}
	for _, identifier := range strings.Split(value, ".") {
		if identifier == "" || !validIdentifier(identifier) {
			return false
		}
		if !allowLeadingZeroes && isDigits(identifier) && len(identifier) > 1 && identifier[0] == '0' {
			return false
		}
	}
	return true
}

// parseNumeric reads a numeric core identifier without leading zeros. The
// specification forbids "01", which would otherwise compare equal to "1" and
// make two distinct releases indistinguishable.
func parseNumeric(value string) (uint64, bool) {
	if !isDigits(value) {
		return 0, false
	}
	if len(value) > 1 && value[0] == '0' {
		return 0, false
	}
	var number uint64
	for _, r := range value {
		digit := uint64(r - '0')
		if number > (^uint64(0)-digit)/10 {
			// Digits beyond uint64 are not representable; refusing them keeps
			// two versions from comparing equal by saturation.
			return 0, false
		}
		number = number*10 + digit
	}
	return number, true
}

func isDigits(value string) bool {
	if value == "" {
		return false
	}
	for _, r := range value {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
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
	builder.WriteString(itoa(v.Major))
	builder.WriteByte('.')
	builder.WriteString(itoa(v.Minor))
	builder.WriteByte('.')
	builder.WriteString(itoa(v.Patch))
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

// itoa formats a uint64 without importing strconv for one call.
func itoa(value uint64) string {
	if value == 0 {
		return "0"
	}
	var digits [20]byte
	index := len(digits)
	for value > 0 {
		index--
		digits[index] = byte('0' + value%10)
		value /= 10
	}
	return string(digits[index:])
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
	switch {
	case len(a) < len(b):
		return -1
	case len(a) > len(b):
		return 1
	default:
		return 0
	}
}

// compareIdentifier orders two prerelease identifiers. Numeric identifiers sort
// below alphanumeric ones and compare by magnitude; comparing digit strings by
// length first keeps arbitrarily long numbers correct without overflow.
func compareIdentifier(a, b string) int {
	aNumeric, bNumeric := isDigits(a), isDigits(b)
	switch {
	case aNumeric && bNumeric:
		if c := compareDigitStrings(a, b); c != 0 {
			return c
		}
		return 0
	case aNumeric:
		return -1
	case bNumeric:
		return 1
	case a < b:
		return -1
	case a > b:
		return 1
	default:
		return 0
	}
}

// compareDigitStrings compares two digit-only strings by magnitude. Parsing
// rejects leading zeroes, so equal lengths compare lexically.
func compareDigitStrings(a, b string) int {
	if len(a) != len(b) {
		if len(a) < len(b) {
			return -1
		}
		return 1
	}
	switch {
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

// Equal reports whether two version strings have the same precedence, which
// treats build metadata as presentational.
func Equal(a, b string) bool {
	left, okA := Parse(a)
	right, okB := Parse(b)
	return okA && okB && Compare(left, right) == 0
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
	if !found || len(timestamp) != 14 || !isDigits(timestamp) {
		return false
	}
	if len(revision) < 12 {
		return false
	}
	return isLowerHex(revision)
}

// IsDirty reports whether build metadata marks a working tree as modified.
// Git's `go build` records it as the `dirty` identifier; other metadata such as
// `+vendor` names the same release and stays eligible.
func IsDirty(v Version) bool {
	for _, identifier := range strings.Split(v.Build, ".") {
		if strings.EqualFold(identifier, "dirty") {
			return true
		}
	}
	return false
}

func isLowerHex(value string) bool {
	for _, r := range value {
		if !(r >= '0' && r <= '9') && !(r >= 'a' && r <= 'f') {
			return false
		}
	}
	return true
}
