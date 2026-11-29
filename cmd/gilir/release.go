package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/armedi/gilir/internal/semver"
)

// releaseOrigin is the release host self-update talks to. Only the default
// GitHub origin is forced to HTTPS: a mirror or a test server may legitimately
// use http:// or a private certificate, and install.sh draws the same line.
type releaseOrigin struct {
	Base      string
	HTTPSOnly bool
}

func releaseOriginFromEnv(getenv func(string) string) releaseOrigin {
	base := strings.TrimRight(getenv(releasesURLEnv), "/")
	if base == "" || isDefaultOrigin(base) {
		// Any spelling of GitHub's own release origin — http, a different
		// host-name case, a trailing slash — is canonicalized to the https
		// form. Asking GitHub over http is never intended, and treating such a
		// spelling as a mirror would skip the redirect downgrade check.
		return releaseOrigin{Base: defaultReleasesURL, HTTPSOnly: true}
	}
	return releaseOrigin{Base: base}
}

// isDefaultOrigin recognizes github.com/armedi/gilir/releases regardless of
// scheme, host case, trailing slash, or a default port.
func isDefaultOrigin(value string) bool {
	trimmed := strings.TrimRight(value, "/")
	for _, scheme := range []string{"https://", "http://"} {
		if len(trimmed) <= len(scheme) || !strings.EqualFold(trimmed[:len(scheme)], scheme) {
			continue
		}
		rest := trimmed[len(scheme):]
		// Drop a default port spelled out explicitly.
		for _, port := range []string{":443", ":80"} {
			if host, path, found := strings.Cut(rest, "/"); found && strings.HasSuffix(host, port) {
				rest = strings.TrimSuffix(host, port) + "/" + path
				break
			}
		}
		return strings.EqualFold(rest, "github.com/armedi/gilir/releases")
	}
	return false
}

func newReleaseClient(origin releaseOrigin, transport http.RoundTripper) *http.Client {
	if transport == nil {
		transport = &http.Transport{
			Proxy:                 http.ProxyFromEnvironment,
			TLSHandshakeTimeout:   10 * time.Second,
			ResponseHeaderTimeout: 30 * time.Second,
			IdleConnTimeout:       30 * time.Second,
		}
	}
	return &http.Client{
		Transport: transport,
		// Setting CheckRedirect replaces Go's built-in limit, so the cap is
		// re-added. HTTPS enforcement mirrors `curl --proto-redir =https`.
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return errors.New("stopped after 10 redirects")
			}
			if origin.HTTPSOnly && req.URL.Scheme != "https" {
				return fmt.Errorf("refusing to follow non-HTTPS redirect to %s", req.URL.Redacted())
			}
			return nil
		},
	}
}

func (o releaseOrigin) latestURL() string { return o.Base + "/latest" }

// resolveLatest follows `<releases>/latest` to its `.../tag/v<version>`
// destination. Reading the redirect avoids the GitHub API and its rate limits.
func resolveLatest(ctx context.Context, client *http.Client, base string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, releaseMetadataTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(base, "/")+"/latest", nil)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("query the latest release: %w", err)
	}
	// The status and the final URL are all that is needed. Close immediately
	// rather than draining a body the server may withhold.
	resp.Body.Close()

	final := resp.Request.URL
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", fmt.Errorf("query the latest release: %s returned HTTP %d", final.Redacted(), resp.StatusCode)
	}
	version, ok := releaseFromTagURL(final, base)
	if !ok {
		return "", fmt.Errorf("could not determine the latest release from %s", final.Redacted())
	}
	return version, nil
}

// releaseFromTagURL extracts the version from a `.../tag/v<version>` URL. It
// compares the parsed path rather than raw strings so host case, an explicit
// default port, or a query string cannot smuggle in a different tag, and it
// decodes the path before validating the version.
func releaseFromTagURL(final *url.URL, base string) (string, bool) {
	origin, err := url.Parse(strings.TrimRight(base, "/"))
	if err != nil || !strings.EqualFold(origin.Host, final.Host) {
		return "", false
	}
	// The query and fragment are ignored: a redirect may legitimately add a
	// tracking parameter, which is not part of the tag.
	path, err := url.PathUnescape(final.EscapedPath())
	if err != nil {
		return "", false
	}
	prefix := strings.TrimRight(origin.Path, "/") + "/tag/v"
	if !strings.HasPrefix(path, prefix) {
		return "", false
	}
	version := strings.TrimSuffix(strings.TrimPrefix(path, prefix), "/")
	if _, ok := semver.Parse(version); !ok {
		return "", false
	}
	return version, true
}

// fetchChecksum reads SHA256SUMS for one release and returns the lowercase
// SHA-256 recorded for asset.
func fetchChecksum(ctx context.Context, client *http.Client, base, version, asset string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, releaseMetadataTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, checksumURL(base, version), nil)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("download SHA256SUMS for v%s: %w", version, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return "", fmt.Errorf("release v%s has no SHA256SUMS; self-update needs one to verify %s", version, asset)
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("download SHA256SUMS for v%s: HTTP %d", version, resp.StatusCode)
	}
	checksum, err := parseSHA256SUMS(io.LimitReader(resp.Body, maxChecksumBytes+1), asset)
	if err != nil {
		return "", fmt.Errorf("release v%s: %w", version, err)
	}
	return checksum, nil
}

// parseSHA256SUMS reads `<sha256>  <file>` lines, the format install.sh and
// sha256sum use. The binary marker (`*file`) is accepted, CRLF line endings are
// tolerated, the first line that names asset wins, and a line cut short by the
// size limit cannot match because it lacks a second field.
func parseSHA256SUMS(r io.Reader, asset string) (string, error) {
	data, err := io.ReadAll(r)
	if err != nil {
		return "", fmt.Errorf("read SHA256SUMS: %w", err)
	}
	if len(data) > maxChecksumBytes {
		return "", errors.New("SHA256SUMS is larger than expected")
	}
	scanner := bufio.NewScanner(strings.NewReader(string(data)))
	scanner.Buffer(make([]byte, 0, 64<<10), maxChecksumBytes)
	for scanner.Scan() {
		fields := strings.Fields(strings.TrimSuffix(scanner.Text(), "\r"))
		if len(fields) != 2 {
			continue
		}
		name := strings.TrimPrefix(fields[1], "*")
		if name != asset {
			continue
		}
		checksum := strings.ToLower(fields[0])
		if !isLowerHex(checksum, 64) {
			return "", fmt.Errorf("SHA256SUMS has an invalid checksum for %s", asset)
		}
		return checksum, nil
	}
	if err := scanner.Err(); err != nil {
		return "", fmt.Errorf("read SHA256SUMS: %w", err)
	}
	return "", fmt.Errorf("SHA256SUMS has no checksum for %s", asset)
}

// fetchReleaseFile opens one release file for streaming and closes it with a
// context cancel, so a stalled download cannot outlive the command. It never
// buffers the body; the caller bounds it.
func fetchReleaseFile(ctx context.Context, client *http.Client, url string) (io.ReadCloser, error) {
	ctx, cancel := context.WithTimeout(ctx, releaseDownloadTimeout)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		cancel()
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		cancel()
		return nil, fmt.Errorf("download %s: %w", url, err)
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		cancel()
		return nil, fmt.Errorf("download %s: HTTP %d", url, resp.StatusCode)
	}
	return &cancelOnClose{ReadCloser: resp.Body, cancel: cancel}, nil
}

// cancelOnClose releases the request context when the caller finishes reading.
type cancelOnClose struct {
	io.ReadCloser
	cancel context.CancelFunc
}

func (c *cancelOnClose) Close() error {
	err := c.ReadCloser.Close()
	c.cancel()
	return err
}
