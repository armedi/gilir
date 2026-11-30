// Package opencode is a minimal client for the OpenCode V2 HTTP API of a
// local OpenCode server.
package opencode

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	requestTimeout   = 30 * time.Second
	maxResponseBytes = 8 << 20
	basicAuthUser    = "opencode"
)

// Client talks to one loopback OpenCode server.
type Client struct {
	base     *url.URL
	password string
	http     *http.Client
}

// Session is the subset of Session.Info the scheduler needs. Times are Unix
// milliseconds; zero means the server did not report the field.
type Session struct {
	ID        string
	ParentID  string
	Title     string
	Directory string
	Outcome   string
	CreatedAt int64
	UpdatedAt int64
	BusyAt    int64
	IdleAt    int64
}

// StatusError is a non-2xx response. Tag is the server's _tag when present.
type StatusError struct {
	Method     string
	Path       string
	StatusCode int
	Tag        string
	Message    string
}

func (e *StatusError) Error() string {
	s := fmt.Sprintf("opencode: %s %s: HTTP %d", e.Method, e.Path, e.StatusCode)
	if e.Tag != "" {
		s += " " + e.Tag
	}
	if e.Message != "" {
		s += ": " + e.Message
	}
	return s
}

// IsNotFound reports whether err is a 404 response from the server.
func IsNotFound(err error) bool {
	var se *StatusError
	return errors.As(err, &se) && se.StatusCode == http.StatusNotFound
}

// IsUnauthorized reports whether err is a 401 response, which means the
// password the client was built with is no longer accepted.
func IsUnauthorized(err error) bool {
	var se *StatusError
	return errors.As(err, &se) && se.StatusCode == http.StatusUnauthorized
}

// IsUnreachable reports whether err means no HTTP response was received:
// the server refused the connection, the name did not resolve, or the
// request timed out. The keep-alive client can recover from these by itself.
func IsUnreachable(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr)
}

// IsSessionNotFound reports whether err is OpenCode's tagged 404 for a
// missing session.
func IsSessionNotFound(err error) bool { return isTagged404(err, "SessionNotFoundError") }

// IsMessageNotFound reports whether err is OpenCode's tagged 404 for a
// missing (or not yet delivered) message.
func IsMessageNotFound(err error) bool { return isTagged404(err, "MessageNotFoundError") }

func isTagged404(err error, tag string) bool {
	var se *StatusError
	return errors.As(err, &se) && se.StatusCode == http.StatusNotFound && se.Tag == tag
}

// New returns a client for a loopback OpenCode server at rawURL. The URL must
// be http or https, name localhost or a loopback IP, and carry no
// credentials, path, query or fragment. A non-empty password is sent as HTTP
// Basic auth with user "opencode".
func New(rawURL, password string) (*Client, error) {
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil, errors.New("opencode: invalid server URL")
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return nil, fmt.Errorf("opencode: server URL scheme must be http or https, got %q", u.Scheme)
	}
	if u.User != nil {
		return nil, errors.New("opencode: server URL must not contain credentials")
	}
	if u.Opaque != "" || (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || u.RawFragment != "" {
		return nil, errors.New("opencode: server URL must not contain a path, query or fragment")
	}
	host, err := canonicalHost(u)
	if err != nil {
		return nil, err
	}
	base := &url.URL{Scheme: u.Scheme, Host: host}

	dialer := &net.Dialer{Timeout: requestTimeout, Control: requireLoopbackDial}
	transport := &http.Transport{
		Proxy:                 nil,
		DialContext:           dialer.DialContext,
		TLSHandshakeTimeout:   requestTimeout,
		ResponseHeaderTimeout: requestTimeout,
		MaxIdleConns:          4,
		IdleConnTimeout:       90 * time.Second,
	}
	return &Client{
		base:     base,
		password: password,
		http: &http.Client{
			Transport: transport,
			Timeout:   requestTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}, nil
}

// canonicalHost returns u's host in the form a browser serializes it in an
// origin: lowercase localhost or a canonical loopback IP (IPv6 bracketed and
// compressed), with the port omitted when it is the scheme default. Web UI
// links depend on an exact origin match.
func canonicalHost(u *url.URL) (string, error) {
	name := strings.ToLower(u.Hostname())
	if name != "localhost" {
		ip := net.ParseIP(name)
		if ip == nil || !ip.IsLoopback() {
			return "", fmt.Errorf("opencode: server host %q is not loopback", u.Hostname())
		}
		if strings.Contains(name, ":") {
			if ip.To4() != nil {
				return "", fmt.Errorf("opencode: server host %q is an IPv4-mapped IPv6 address", u.Hostname())
			}
			name = "[" + ip.String() + "]"
		} else {
			name = ip.String()
		}
	}
	if strings.HasSuffix(u.Host, ":") {
		return "", errors.New("opencode: server URL has an empty port")
	}
	port := u.Port()
	if port == "" {
		return name, nil
	}
	n, err := strconv.Atoi(port)
	if err != nil || n < 1 || n > 65535 {
		return "", fmt.Errorf("opencode: server URL port %q is out of range", port)
	}
	if (u.Scheme == "http" && n == 80) || (u.Scheme == "https" && n == 443) {
		return name, nil
	}
	return name + ":" + strconv.Itoa(n), nil
}

// requireLoopbackDial rejects connections whose resolved address is not
// loopback, so a remapped "localhost" cannot reach another host.
func requireLoopbackDial(_, address string, _ syscall.RawConn) error {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("opencode: refusing non-loopback address %s", host)
	}
	return nil
}

// ServerURL returns the canonical origin this client talks to. It never
// contains credentials.
func (c *Client) ServerURL() string { return c.base.Scheme + "://" + c.base.Host }

// Link returns the web UI URL for a session. It never contains credentials.
func (c *Client) Link(sessionID string) string {
	origin := c.base.Scheme + "://" + c.base.Host
	return origin + "/server/" + base64.RawURLEncoding.EncodeToString([]byte(origin)) +
		"/session/" + url.PathEscape(sessionID)
}

// ServerPID returns the process ID reported by GET /api/info.
func (c *Client) ServerPID(ctx context.Context) (int64, error) {
	var body struct {
		PID *int64 `json:"pid"`
	}
	if err := c.do(ctx, http.MethodGet, "/api/info", nil, &body); err != nil {
		return 0, err
	}
	if body.PID == nil || *body.PID <= 0 {
		return 0, errors.New("opencode: GET /api/info: missing or invalid pid")
	}
	return *body.PID, nil
}

// ProjectID resolves the OpenCode project that owns directory, through
// GET /api/location. The directory must be absolute and should be a resolved
// Git root; errors from a missing or non-directory location surface here.
func (c *Client) ProjectID(ctx context.Context, directory string) (string, error) {
	if !filepath.IsAbs(directory) {
		return "", fmt.Errorf("opencode: location directory %q is not absolute", directory)
	}
	directory = filepath.Clean(directory)
	query := url.Values{}
	query.Set("location[directory]", directory)
	var body struct {
		Directory *string `json:"directory"`
		Project   *struct {
			ID string `json:"id"`
		} `json:"project"`
	}
	if err := c.do(ctx, http.MethodGet, "/api/location?"+query.Encode(), nil, &body); err != nil {
		return "", err
	}
	switch {
	case body.Project == nil || body.Project.ID == "":
		return "", fmt.Errorf("opencode: GET /api/location: missing project for %q", directory)
	case body.Directory == nil || filepath.Clean(*body.Directory) != directory:
		resolved := ""
		if body.Directory != nil {
			resolved = *body.Directory
		}
		return "", fmt.Errorf("opencode: GET /api/location: resolved %q, want %q", resolved, directory)
	}
	return body.Project.ID, nil
}

// Worktree is one sandbox worktree of a project.
type Worktree struct {
	Directory string `json:"directory"`
	Strategy  string `json:"strategy"`
}

// ListWorktrees returns the project's sandbox worktrees, including the main
// checkout. An empty projectID is rejected so a caller cannot enumerate every
// project's sandboxes.
func (c *Client) ListWorktrees(ctx context.Context, projectID string) ([]Worktree, error) {
	projectID = strings.TrimSpace(projectID)
	if projectID == "" {
		return nil, errors.New("opencode: worktree list requires a project ID")
	}
	query := url.Values{}
	query.Set("projectID", projectID)
	path := "/api/worktree?" + query.Encode()
	var body []struct {
		Directory *string `json:"directory"`
		Strategy  string  `json:"strategy"`
	}
	if err := c.do(ctx, http.MethodGet, path, nil, &body); err != nil {
		return nil, err
	}
	worktrees := make([]Worktree, 0, len(body))
	for _, item := range body {
		if item.Directory == nil || !filepath.IsAbs(*item.Directory) {
			return nil, fmt.Errorf("opencode: GET %s: invalid worktree directory %v", path, item.Directory)
		}
		worktrees = append(worktrees, Worktree{Directory: filepath.Clean(*item.Directory), Strategy: item.Strategy})
	}
	return worktrees, nil
}

// CreateWorktree creates a detached sandbox worktree for the project. name
// selects the directory slug and lets a retry recognize an earlier creation
// through ListWorktrees; OpenCode itself is not idempotent and suffixes a
// duplicate name. The call runs the project's setup script, so it may take
// much longer than a plain request.
func (c *Client) CreateWorktree(ctx context.Context, projectID, name string) (Worktree, error) {
	return c.createWorktree(ctx, projectID, name, "")
}

// CreateWorktreeFrom creates a worktree whose starting point is the checkout at
// from. OpenCode otherwise starts from the project's canonical checkout, which
// is wrong when the task's repository is a linked worktree of that project.
func (c *Client) CreateWorktreeFrom(ctx context.Context, projectID, from, name string) (Worktree, error) {
	if from == "" {
		return Worktree{}, errors.New("opencode: worktree creation requires a source checkout")
	}
	if !filepath.IsAbs(from) {
		return Worktree{}, fmt.Errorf("opencode: worktree source %q is not absolute", from)
	}
	return c.createWorktree(ctx, projectID, name, filepath.Clean(from))
}

func (c *Client) createWorktree(ctx context.Context, projectID, name, from string) (Worktree, error) {
	projectID = strings.TrimSpace(projectID)
	if projectID == "" {
		return Worktree{}, errors.New("opencode: worktree creation requires a project ID")
	}
	name = strings.TrimSpace(name)
	if name == "" {
		return Worktree{}, errors.New("opencode: worktree creation requires a name")
	}
	req := struct {
		ProjectID string `json:"projectID"`
		Name      string `json:"name"`
		From      string `json:"from,omitempty"`
	}{projectID, name, from}
	var body struct {
		Directory *string `json:"directory"`
		Strategy  string  `json:"strategy"`
	}
	if err := c.doLong(ctx, http.MethodPost, "/api/worktree", req, &body); err != nil {
		return Worktree{}, err
	}
	if body.Directory == nil || !filepath.IsAbs(*body.Directory) {
		return Worktree{}, fmt.Errorf("opencode: POST /api/worktree: invalid worktree directory %v", body.Directory)
	}
	return Worktree{Directory: filepath.Clean(*body.Directory), Strategy: body.Strategy}, nil
}

// ActiveParents returns the IDs of running root sessions (no parentID). Any
// malformed entry or failed lookup fails the whole call.
func (c *Client) ActiveParents(ctx context.Context) (map[string]struct{}, error) {
	var body struct {
		Data *map[string]struct {
			Type string `json:"type"`
		} `json:"data"`
	}
	if err := c.do(ctx, http.MethodGet, "/api/session/active", nil, &body); err != nil {
		return nil, err
	}
	if body.Data == nil {
		return nil, errors.New("opencode: GET /api/session/active: missing data")
	}
	parents := make(map[string]struct{})
	for id, state := range *body.Data {
		if !strings.HasPrefix(id, "ses") {
			return nil, fmt.Errorf("opencode: active session has invalid id %q", id)
		}
		if state.Type != "running" {
			return nil, fmt.Errorf("opencode: active session %s has unknown state %q", id, state.Type)
		}
		s, err := c.Get(ctx, id)
		if err != nil {
			return nil, err
		}
		if s.ParentID == "" {
			parents[id] = struct{}{}
		}
	}
	return parents, nil
}

// ActiveTrees groups the running sessions reported by GET /api/session/active
// by the root of their session tree, walking parentID upward. A subagent
// session keeps its root's tree active even while the root itself paused its
// turn to wait for it. It returns root -> active session IDs (sorted) and the
// session info fetched along the way, keyed by ID, so callers can reuse it in
// the same tick. Any malformed entry, failed lookup, missing ancestor or
// parent cycle fails the whole call.
func (c *Client) ActiveTrees(ctx context.Context) (map[string][]string, map[string]Session, error) {
	var body struct {
		Data *map[string]struct {
			Type string `json:"type"`
		} `json:"data"`
	}
	if err := c.do(ctx, http.MethodGet, "/api/session/active", nil, &body); err != nil {
		return nil, nil, err
	}
	if body.Data == nil {
		return nil, nil, errors.New("opencode: GET /api/session/active: missing data")
	}
	ids := make([]string, 0, len(*body.Data))
	for id, state := range *body.Data {
		if !strings.HasPrefix(id, "ses") {
			return nil, nil, fmt.Errorf("opencode: active session has invalid id %q", id)
		}
		if state.Type != "running" {
			return nil, nil, fmt.Errorf("opencode: active session %s has unknown state %q", id, state.Type)
		}
		ids = append(ids, id)
	}
	sort.Strings(ids)
	sessions := map[string]Session{}
	trees := map[string][]string{}
	for _, id := range ids {
		root, err := c.SessionRoot(ctx, id, sessions)
		if err != nil {
			return nil, nil, err
		}
		trees[root] = append(trees[root], id)
	}
	return trees, sessions, nil
}

// maxSessionDepth bounds a parentID walk so malformed data cannot loop.
const maxSessionDepth = 64

// SessionRoot returns the root session of sessionID's tree by walking
// parentID upward. cache memoizes session lookups across calls and may be nil.
// A parent cycle, an over-deep chain or a missing ancestor is an error.
func (c *Client) SessionRoot(ctx context.Context, sessionID string, cache map[string]Session) (string, error) {
	if cache == nil {
		cache = map[string]Session{}
	}
	seen := map[string]bool{}
	current := sessionID
	for depth := 0; depth < maxSessionDepth; depth++ {
		if seen[current] {
			return "", fmt.Errorf("opencode: session %s has a parent cycle through %s", sessionID, current)
		}
		seen[current] = true
		s, ok := cache[current]
		if !ok {
			var err error
			if s, err = c.Get(ctx, current); err != nil {
				return "", err
			}
			cache[current] = s
		}
		if s.ParentID == "" {
			return current, nil
		}
		current = s.ParentID
	}
	return "", fmt.Errorf("opencode: session %s is nested more than %d levels deep", sessionID, maxSessionDepth)
}

// PendingForm is a question OpenCode is waiting for a person to answer.
type PendingForm struct {
	ID        string
	SessionID string
	Title     string
}

// PendingPermission is a permission request OpenCode is waiting for a person
// to approve or reject.
type PendingPermission struct {
	ID        string
	SessionID string
	Action    string
	Resources []string
	Message   string
}

// RunningShell is a background shell command still running in a location.
type RunningShell struct {
	ID      string
	Command string
	Status  string
	Cwd     string
}

// IsLocationNotFound reports whether err is OpenCode's tagged 404 for a
// directory it does not know, such as a removed worktree.
func IsLocationNotFound(err error) bool { return isTagged404(err, "LocationNotFoundError") }

// locationGet reads a location-scoped list endpoint whose response is
// {"location": ..., "data": [...]}. A location OpenCode does not know has no
// pending items, so its tagged 404 is an empty result; every other error is
// returned.
func (c *Client) locationGet(ctx context.Context, endpoint, directory string, data any) (bool, string, error) {
	if !filepath.IsAbs(directory) {
		return false, "", fmt.Errorf("opencode: location directory %q is not absolute", directory)
	}
	query := url.Values{}
	query.Set("location[directory]", filepath.Clean(directory))
	path := endpoint + "?" + query.Encode()
	var body struct {
		Data json.RawMessage `json:"data"`
	}
	if err := c.do(ctx, http.MethodGet, path, nil, &body); err != nil {
		if IsLocationNotFound(err) {
			return false, path, nil
		}
		return false, path, err
	}
	if len(body.Data) == 0 || string(body.Data) == "null" {
		return false, path, fmt.Errorf("opencode: GET %s: missing data", path)
	}
	if err := json.Unmarshal(body.Data, data); err != nil {
		return false, path, fmt.Errorf("opencode: GET %s: malformed data: %w", path, err)
	}
	return true, path, nil
}

// LocationForms returns the pending forms in directory through
// GET /api/form. Forms not owned by a session (MCP elicitations use the
// "global" owner) are skipped because no session tree waits on them.
func (c *Client) LocationForms(ctx context.Context, directory string) ([]PendingForm, error) {
	var items []struct {
		ID        string `json:"id"`
		SessionID string `json:"sessionID"`
		Title     string `json:"title"`
	}
	found, path, err := c.locationGet(ctx, "/api/form", directory, &items)
	if err != nil || !found {
		return []PendingForm{}, err
	}
	forms := make([]PendingForm, 0, len(items))
	for _, item := range items {
		if !strings.HasPrefix(item.ID, "frm_") {
			return nil, fmt.Errorf("opencode: GET %s: invalid form id %q", path, item.ID)
		}
		if !strings.HasPrefix(item.SessionID, "ses") {
			continue
		}
		forms = append(forms, PendingForm{ID: item.ID, SessionID: item.SessionID, Title: item.Title})
	}
	return forms, nil
}

// LocationPermissions returns the pending permission requests in directory
// through GET /api/permission/request.
func (c *Client) LocationPermissions(ctx context.Context, directory string) ([]PendingPermission, error) {
	var items []struct {
		ID        string   `json:"id"`
		SessionID string   `json:"sessionID"`
		Action    string   `json:"action"`
		Resources []string `json:"resources"`
		Message   string   `json:"message"`
	}
	found, path, err := c.locationGet(ctx, "/api/permission/request", directory, &items)
	if err != nil || !found {
		return []PendingPermission{}, err
	}
	permissions := make([]PendingPermission, 0, len(items))
	for _, item := range items {
		switch {
		case !strings.HasPrefix(item.ID, "per"):
			return nil, fmt.Errorf("opencode: GET %s: invalid permission id %q", path, item.ID)
		case !strings.HasPrefix(item.SessionID, "ses"):
			return nil, fmt.Errorf("opencode: GET %s: permission %s has invalid session id %q", path, item.ID, item.SessionID)
		case item.Action == "":
			return nil, fmt.Errorf("opencode: GET %s: permission %s has no action", path, item.ID)
		}
		permissions = append(permissions, PendingPermission{
			ID: item.ID, SessionID: item.SessionID, Action: item.Action,
			Resources: item.Resources, Message: item.Message,
		})
	}
	return permissions, nil
}

// RunningShells returns the shell commands still running in directory through
// GET /api/shell. Exited commands are never returned.
func (c *Client) RunningShells(ctx context.Context, directory string) ([]RunningShell, error) {
	var items []struct {
		ID      string `json:"id"`
		Status  string `json:"status"`
		Command string `json:"command"`
		Cwd     string `json:"cwd"`
	}
	found, path, err := c.locationGet(ctx, "/api/shell", directory, &items)
	if err != nil || !found {
		return []RunningShell{}, err
	}
	shells := make([]RunningShell, 0, len(items))
	for _, item := range items {
		if !strings.HasPrefix(item.ID, "sh_") {
			return nil, fmt.Errorf("opencode: GET %s: invalid shell id %q", path, item.ID)
		}
		switch item.Status {
		case "running":
			shells = append(shells, RunningShell{ID: item.ID, Command: item.Command, Status: item.Status, Cwd: item.Cwd})
		case "exited", "timeout", "killed":
		default:
			return nil, fmt.Errorf("opencode: GET %s: shell %s has unknown status %q", path, item.ID, item.Status)
		}
	}
	return shells, nil
}

// Get returns the session with the given ID.
func (c *Client) Get(ctx context.Context, id string) (Session, error) {
	if err := checkID("session", id, "ses"); err != nil {
		return Session{}, err
	}
	var body struct {
		Data *sessionInfo `json:"data"`
	}
	path := "/api/session/" + url.PathEscape(id)
	if err := c.do(ctx, http.MethodGet, path, nil, &body); err != nil {
		return Session{}, err
	}
	s, err := body.Data.session()
	if err != nil {
		return Session{}, fmt.Errorf("opencode: GET %s: %w", path, err)
	}
	if s.ID != id {
		return Session{}, fmt.Errorf("opencode: GET %s: returned session %q", path, s.ID)
	}
	return s, nil
}

// SessionDirectoryMismatch reports the directory a POST /api/session response
// reported when it did not match the requested one, or "" for other errors.
// OpenCode returns an existing session with a caller-chosen ID unchanged, so a
// reused ID from another directory fails this way rather than by status.
func SessionDirectoryMismatch(err error) string {
	var mismatch *sessionDirectoryError
	if errors.As(err, &mismatch) {
		return mismatch.got
	}
	return ""
}

type sessionDirectoryError struct {
	got  string
	want string
}

func (e *sessionDirectoryError) Error() string {
	return fmt.Sprintf("opencode: POST /api/session: session is in %q, want %q", e.got, e.want)
}

// Create creates a root session with a caller-chosen ID in directory. The
// server returns an existing session with the same ID unchanged, so retries
// are safe; the result must match the request.
func (c *Client) Create(ctx context.Context, id, title, directory string) (Session, error) {
	if err := checkID("session", id, "ses"); err != nil {
		return Session{}, err
	}
	if !filepath.IsAbs(directory) {
		return Session{}, fmt.Errorf("opencode: session directory %q is not absolute", directory)
	}
	directory = filepath.Clean(directory)
	req := struct {
		ID       string      `json:"id"`
		Title    string      `json:"title"`
		Location locationRef `json:"location"`
	}{id, title, locationRef{Directory: directory}}
	var body struct {
		Data *sessionInfo `json:"data"`
	}
	if err := c.do(ctx, http.MethodPost, "/api/session", req, &body); err != nil {
		return Session{}, err
	}
	s, err := body.Data.session()
	if err != nil {
		return Session{}, fmt.Errorf("opencode: POST /api/session: %w", err)
	}
	switch {
	case s.ID != id:
		return Session{}, fmt.Errorf("opencode: POST /api/session: returned session %q, want %q", s.ID, id)
	case s.ParentID != "":
		return Session{}, fmt.Errorf("opencode: POST /api/session: session %s is a child of %s", id, s.ParentID)
	case filepath.Clean(s.Directory) != directory:
		return Session{}, &sessionDirectoryError{got: s.Directory, want: directory}
	}
	return s, nil
}

// Prompt sends text as a user message with a caller-chosen ID. Resending the
// same ID returns the original message, so retries are safe.
func (c *Client) Prompt(ctx context.Context, sessionID, messageID, text string) error {
	if err := checkID("session", sessionID, "ses"); err != nil {
		return err
	}
	if err := checkID("message", messageID, "msg_"); err != nil {
		return err
	}
	req := struct {
		ID   string `json:"id"`
		Text string `json:"text"`
	}{messageID, text}
	var body struct {
		Data *struct {
			ID        string `json:"id"`
			SessionID string `json:"sessionID"`
			Type      string `json:"type"`
		} `json:"data"`
	}
	path := "/api/session/" + url.PathEscape(sessionID) + "/prompt"
	if err := c.do(ctx, http.MethodPost, path, req, &body); err != nil {
		return err
	}
	if d := body.Data; d == nil || d.ID != messageID || d.SessionID != sessionID || d.Type != "user" {
		return fmt.Errorf("opencode: POST %s: response does not confirm user message %s", path, messageID)
	}
	return nil
}

// Inbox returns the IDs of items queued for the session and not yet delivered.
func (c *Client) Inbox(ctx context.Context, sessionID string) ([]string, error) {
	if err := checkID("session", sessionID, "ses"); err != nil {
		return nil, err
	}
	var body struct {
		Data *[]struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	path := "/api/session/" + url.PathEscape(sessionID) + "/inbox"
	if err := c.do(ctx, http.MethodGet, path, nil, &body); err != nil {
		return nil, err
	}
	if body.Data == nil {
		return nil, fmt.Errorf("opencode: GET %s: missing data", path)
	}
	ids := make([]string, 0, len(*body.Data))
	for _, item := range *body.Data {
		if !strings.HasPrefix(item.ID, "msg_") {
			return nil, fmt.Errorf("opencode: GET %s: invalid inbox id %q", path, item.ID)
		}
		ids = append(ids, item.ID)
	}
	return ids, nil
}

// MessageCreatedAt returns the creation time (Unix ms) of a delivered user
// message. A message still queued in the inbox is a 404; check IsNotFound.
func (c *Client) MessageCreatedAt(ctx context.Context, sessionID, messageID string) (int64, error) {
	if err := checkID("session", sessionID, "ses"); err != nil {
		return 0, err
	}
	if err := checkID("message", messageID, "msg_"); err != nil {
		return 0, err
	}
	var body struct {
		Data *struct {
			ID   string `json:"id"`
			Type string `json:"type"`
			Time *struct {
				Created *millis `json:"created"`
			} `json:"time"`
		} `json:"data"`
	}
	path := "/api/session/" + url.PathEscape(sessionID) + "/message/" + url.PathEscape(messageID)
	if err := c.do(ctx, http.MethodGet, path, nil, &body); err != nil {
		return 0, err
	}
	d := body.Data
	if d == nil || d.ID != messageID || d.Type != "user" || d.Time == nil || d.Time.Created == nil {
		return 0, fmt.Errorf("opencode: GET %s: response is not user message %s", path, messageID)
	}
	return int64(*d.Time.Created), nil
}

type locationRef struct {
	Directory string `json:"directory"`
}

type sessionInfo struct {
	ID       string `json:"id"`
	ParentID string `json:"parentID"`
	Title    string `json:"title"`
	Outcome  string `json:"outcome"`
	Time     *struct {
		Created *millis `json:"created"`
		Updated *millis `json:"updated"`
		Busy    millis  `json:"busy"`
		Idle    millis  `json:"idle"`
	} `json:"time"`
	Location *locationRef `json:"location"`
}

func (s *sessionInfo) session() (Session, error) {
	switch {
	case s == nil:
		return Session{}, errors.New("missing data")
	case !strings.HasPrefix(s.ID, "ses"):
		return Session{}, fmt.Errorf("invalid session id %q", s.ID)
	case s.ParentID != "" && !strings.HasPrefix(s.ParentID, "ses"):
		return Session{}, fmt.Errorf("invalid parent id %q", s.ParentID)
	case s.Time == nil || s.Time.Created == nil || s.Time.Updated == nil:
		return Session{}, errors.New("missing session time")
	case s.Location == nil || s.Location.Directory == "":
		return Session{}, errors.New("missing session location")
	}
	switch s.Outcome {
	case "", "succeeded", "failed", "interrupted":
	default:
		return Session{}, fmt.Errorf("unknown session outcome %q", s.Outcome)
	}
	return Session{
		ID:        s.ID,
		ParentID:  s.ParentID,
		Title:     s.Title,
		Directory: s.Location.Directory,
		Outcome:   s.Outcome,
		CreatedAt: int64(*s.Time.Created),
		UpdatedAt: int64(*s.Time.Updated),
		BusyAt:    int64(s.Time.Busy),
		IdleAt:    int64(s.Time.Idle),
	}, nil
}

// millis decodes a JSON number of Unix milliseconds, truncating fractions.
type millis int64

func (m *millis) UnmarshalJSON(b []byte) error {
	var f float64
	if err := json.Unmarshal(b, &f); err != nil {
		return err
	}
	if f < 0 || f > 1<<53 {
		return fmt.Errorf("timestamp %v out of range", f)
	}
	*m = millis(f)
	return nil
}

func checkID(kind, id, prefix string) error {
	if !strings.HasPrefix(id, prefix) {
		return fmt.Errorf("opencode: %s id %q must start with %q", kind, id, prefix)
	}
	return nil
}

// createWorktreeTimeout bounds POST /api/worktree, which runs the project's
// setup script after creating the checkout.
const createWorktreeTimeout = 5 * time.Minute

// do sends one request with the client's standard timeout.
func (c *Client) do(ctx context.Context, method, path string, in, out any) error {
	return c.doWith(ctx, c.http, method, path, in, out)
}

// doLong sends one request with a longer timeout, for calls that run project
// scripts. The standard client also bounds response headers at 30s, so this
// builds a transport with the long budget for both phases. It keeps the same
// dial guard and redirect policy, and the caller's context still applies.
func (c *Client) doLong(ctx context.Context, method, path string, in, out any) error {
	transport := c.http.Transport.(*http.Transport).Clone()
	transport.TLSHandshakeTimeout = createWorktreeTimeout
	transport.ResponseHeaderTimeout = createWorktreeTimeout
	client := &http.Client{
		Transport:     transport,
		Timeout:       createWorktreeTimeout,
		CheckRedirect: c.http.CheckRedirect,
	}
	return c.doWith(ctx, client, method, path, in, out)
}

func (c *Client) doWith(ctx context.Context, client *http.Client, method, path string, in, out any) error {
	var reqBody io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return err
		}
		reqBody = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base.String()+path, reqBody)
	if err != nil {
		return err
	}
	req.Header.Set("Accept", "application/json")
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c.password != "" {
		req.SetBasicAuth(basicAuthUser, c.password)
	}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("opencode: %s %s: %w", method, path, err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
	if err != nil {
		return fmt.Errorf("opencode: %s %s: reading response: %w", method, path, err)
	}
	if len(data) > maxResponseBytes {
		return fmt.Errorf("opencode: %s %s: response exceeds %d bytes", method, path, maxResponseBytes)
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		se := &StatusError{Method: method, Path: path, StatusCode: resp.StatusCode}
		var e struct {
			Tag     string `json:"_tag"`
			Message string `json:"message"`
		}
		if json.Unmarshal(data, &e) == nil {
			se.Tag, se.Message = truncate(e.Tag, 100), truncate(e.Message, 300)
		}
		return se
	}
	if err := json.Unmarshal(data, out); err != nil {
		return fmt.Errorf("opencode: %s %s: malformed response: %w", method, path, err)
	}
	return nil
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "..."
}
