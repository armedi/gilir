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
		// A plain-http spelling of GitHub's own release origin is canonicalized
		// to the https form: asking GitHub over http is never intended, and
		// treating it as a mirror would skip the redirect downgrade check.
		return releaseOrigin{Base: defaultReleasesURL, HTTPSOnly: true}
	}
	return releaseOrigin{Base: base}
}

func isDefaultOrigin(value string) bool {
	rest := value
	for _, scheme := range []string{"https://", "http://"} {
		if strings.HasPrefix(rest, scheme) {
			rest = strings.TrimPrefix(rest, scheme)
			break
		}
	}
	return rest == "github.com/armedi/gilir/releases"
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
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<16))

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

// releaseFromTagURL extracts the version from a `.../tag/v<version>` URL,
// dropping query and fragment first so a tracking parameter cannot leak into
// the version.
func releaseFromTagURL(final *url.URL, base string) (string, bool) {
	clean := *final
	clean.RawQuery = ""
	clean.Fragment = ""
	prefix := strings.TrimRight(base, "/") + "/tag/v"
	tag := clean.String()
	if !strings.HasPrefix(tag, prefix) {
		return "", false
	}
	version := strings.TrimSuffix(strings.TrimPrefix(tag, prefix), "/")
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
	checksum, err := parseSHA256SUMS(io.LimitReader(resp.Body, maxChecksumBytes), asset)
	if err != nil {
		return "", fmt.Errorf("release v%s: %w", version, err)
	}
	return checksum, nil
}

// parseSHA256SUMS reads `<sha256>  <file>` lines, the format install.sh and
// sha256sum use. The binary marker (`*file`) is accepted, CRLF line endings are
// tolerated, and the first line that names asset wins.
func parseSHA256SUMS(r io.Reader, asset string) (string, error) {
	scanner := bufio.NewScanner(r)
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
// context cancel, so a stalled download cannot outlive the command.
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
