package watcher

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/armedi/gilir/internal/opencode"
	"github.com/armedi/gilir/internal/store"
)

// fakeOC is a stateful stand-in for the OpenCode V2 endpoints the watcher
// uses, speaking the same JSON shapes as the 2.4.1 contract.
type fakeOC struct {
	mu       sync.Mutex
	pid      int64
	clock    int64
	sessions map[string]*fakeSession
	active   map[string]bool
	badState bool // report an unknown active state

	// worktreeRoot holds the directories POST /api/worktree creates, and
	// inventory is what the server lists; like OpenCode, a directory can exist
	// on disk before it is inventoried.
	worktreeRoot string
	projectRoot  string
	inventory    []string
	// hideCreated keeps a created worktree off the inventory, simulating an
	// interruption between creation and inventorying.
	hideCreated bool
	// fault, when set, is consumed by the next worktree creation: "503" and
	// "400" refuse it, "503-after" creates it and then answers with 503.
	worktreeFault string
	creates       []map[string]any // POST /api/session bodies
	worktrees     []map[string]any // POST /api/worktree bodies
	prompts       []map[string]any // every POST .../prompt body, retries included
	// promptFault, when set, is consumed by the next prompt: "drop" accepts
	// the message then hangs up, "503" and "400" refuse it.
	promptFault string
	onCreate    func(id string)
	onPrompt    func(sid string)

	// Location-scoped state keyed by directory: running background shells,
	// pending forms and pending permission requests.
	shells      map[string][]map[string]any
	forms       map[string][]map[string]any
	permissions map[string][]map[string]any
	// writes records every non-GET request, so tests can prove the watcher
	// never steers a running session.
	writes []string
}

// worktreeDirectories lists the directory strings the fake returns for the
// project, in OpenCode's order: inventoried worktrees, then the main checkout.
func (f *fakeOC) worktreeDirectories() []string {
	return append(slices.Clone(f.inventory), f.projectRoot)
}

// revealed inventories a directory that exists on disk but was never listed,
// as OpenCode would after finishing an interrupted creation.
func (f *fakeOC) reveal(directory string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.inventory = append(f.inventory, directory)
}

type fakeSession struct {
	id, parent, title, dir, outcome string
	idle                            int64
	inbox                           []string
	delivered                       map[string]int64
}

func newFakeOC() *fakeOC {
	return &fakeOC{
		pid: 100, clock: 1_700_000_000_000, sessions: map[string]*fakeSession{}, active: map[string]bool{},
		shells: map[string][]map[string]any{}, forms: map[string][]map[string]any{}, permissions: map[string][]map[string]any{},
	}
}

func (f *fakeOC) tick() int64 { f.clock += 10; return f.clock }

func (f *fakeOC) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	var body map[string]any
	_ = json.NewDecoder(r.Body).Decode(&body)
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/"), "/")
	reply := func(status int, v any) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(v)
	}
	var after func()
	defer func() {
		f.mu.Unlock()
		if after != nil {
			after()
		}
	}()

	if r.Method != "GET" {
		f.writes = append(f.writes, r.Method+" "+r.URL.Path)
	}
	locationList := func(items map[string][]map[string]any) {
		directory := r.URL.Query().Get("location[directory]")
		list := []any{}
		for _, item := range items[directory] {
			list = append(list, item)
		}
		reply(200, map[string]any{"location": map[string]any{"directory": directory}, "data": list})
	}

	switch {
	case r.Method == "GET" && r.URL.Path == "/api/shell":
		locationList(f.shells)
	case r.Method == "GET" && r.URL.Path == "/api/form":
		locationList(f.forms)
	case r.Method == "GET" && r.URL.Path == "/api/permission/request":
		locationList(f.permissions)
	case r.Method == "GET" && r.URL.Path == "/api/info":
		reply(200, map[string]any{"pid": f.pid})
	case r.Method == "GET" && r.URL.Path == "/api/location":
		directory := r.URL.Query().Get("location[directory]")
		if directory != f.projectRoot {
			reply(404, map[string]any{"_tag": "LocationNotFoundError", "message": "no such location"})
			return
		}
		reply(200, map[string]any{
			"directory": directory,
			"project":   map[string]any{"id": "prj_gilir", "directory": directory, "canonical": directory},
		})
	case r.Method == "GET" && r.URL.Path == "/api/worktree":
		if r.URL.Query().Get("projectID") != "prj_gilir" {
			reply(404, map[string]any{"_tag": "ProjectNotFoundError", "message": "no such project"})
			return
		}
		list := []any{}
		for _, directory := range f.worktreeDirectories() {
			list = append(list, map[string]any{"directory": directory, "strategy": "git"})
		}
		reply(200, list)
	case r.Method == "POST" && r.URL.Path == "/api/worktree":
		f.worktrees = append(f.worktrees, body)
		fault := f.worktreeFault
		f.worktreeFault = ""
		switch fault {
		case "503":
			reply(503, map[string]any{"_tag": "Unavailable", "message": "busy"})
			return
		case "400":
			reply(400, map[string]any{"_tag": "WorktreeError", "data": map[string]any{"message": "not a git repository"}})
			return
		}
		name, _ := body["name"].(string)
		if name == "" {
			reply(400, map[string]any{"_tag": "InvalidRequestError", "message": "name required"})
			return
		}
		// Like OpenCode, honor from as the checkout the worktree starts at and
		// reject a source the project does not own.
		if from, _ := body["from"].(string); from != "" && from != f.projectRoot {
			reply(400, map[string]any{"_tag": "WorktreeError", "data": map[string]any{"message": "not a checkout of this project"}})
			return
		}
		directory := filepath.Join(f.worktreeRoot, name)
		for suffix := 2; ; suffix++ {
			if _, err := os.Stat(directory); errors.Is(err, os.ErrNotExist) {
				break
			}
			directory = filepath.Join(f.worktreeRoot, fmt.Sprintf("%s-%d", name, suffix))
		}
		if err := os.MkdirAll(filepath.Join(directory, ".git"), 0o755); err != nil {
			reply(500, map[string]any{"message": err.Error()})
			return
		}
		if !f.hideCreated {
			f.inventory = append(f.inventory, directory)
		}
		if fault == "503-after" {
			reply(503, map[string]any{"_tag": "Unavailable", "message": "connection lost"})
			return
		}
		reply(200, map[string]any{"directory": directory, "strategy": "git"})
	case r.Method == "GET" && r.URL.Path == "/api/session/active":
		data := map[string]any{}
		for id := range f.active {
			state := "running"
			if f.badState {
				state = "paused"
			}
			data[id] = map[string]any{"type": state}
		}
		reply(200, map[string]any{"data": data})
	case r.Method == "POST" && r.URL.Path == "/api/session":
		f.creates = append(f.creates, body)
		id := body["id"].(string)
		s := f.sessions[id]
		if s == nil {
			loc := body["location"].(map[string]any)
			s = &fakeSession{id: id, title: body["title"].(string), dir: loc["directory"].(string), delivered: map[string]int64{}}
			f.sessions[id] = s
		}
		reply(200, map[string]any{"data": f.info(s)})
		if f.onCreate != nil {
			after = func() { f.onCreate(id) }
		}
	case len(parts) >= 2 && parts[0] == "session":
		s := f.sessions[parts[1]]
		if s == nil {
			reply(404, map[string]any{"_tag": "SessionNotFoundError", "sessionID": parts[1], "message": "session not found"})
			return
		}
		switch {
		case r.Method == "GET" && len(parts) == 2:
			reply(200, map[string]any{"data": f.info(s)})
		case r.Method == "GET" && len(parts) == 3 && parts[2] == "inbox":
			items := []any{}
			for _, id := range s.inbox {
				items = append(items, map[string]any{"id": id, "type": "user"})
			}
			reply(200, map[string]any{"data": items})
		case r.Method == "GET" && len(parts) == 4 && parts[2] == "message":
			at, ok := s.delivered[parts[3]]
			if !ok {
				reply(404, map[string]any{"_tag": "MessageNotFoundError", "sessionID": s.id, "messageID": parts[3], "message": "message not found"})
				return
			}
			reply(200, map[string]any{"data": map[string]any{"id": parts[3], "type": "user", "time": map[string]any{"created": at}}})
		case r.Method == "POST" && len(parts) == 3 && parts[2] == "prompt":
			f.prompts = append(f.prompts, body)
			if f.onPrompt != nil {
				f.onPrompt(s.id)
			}
			fault := f.promptFault
			f.promptFault = ""
			switch fault {
			case "503":
				reply(503, map[string]any{"_tag": "Unavailable", "message": "busy"})
				return
			case "400":
				reply(400, map[string]any{"_tag": "InvalidRequestError", "message": "invalid"})
				return
			}
			mid := body["id"].(string)
			if _, done := s.delivered[mid]; !done && !slices.Contains(s.inbox, mid) {
				s.inbox = append(s.inbox, mid)
			}
			if fault == "drop" {
				conn, _, _ := w.(http.Hijacker).Hijack()
				conn.Close()
				return
			}
			reply(200, map[string]any{"data": map[string]any{"id": mid, "sessionID": s.id, "type": "user"}})
		default:
			reply(404, map[string]any{"_tag": "RouteNotFound"})
		}
	default:
		reply(404, map[string]any{"_tag": "RouteNotFound"})
	}
}

func (f *fakeOC) info(s *fakeSession) map[string]any {
	info := map[string]any{
		"id": s.id, "projectID": "prj_1", "title": s.title, "cost": 0, "tokens": map[string]any{},
		"time":     map[string]any{"created": 1, "updated": f.clock, "idle": s.idle},
		"location": map[string]any{"directory": s.dir},
	}
	if s.parent != "" {
		info["parentID"] = s.parent
	}
	if s.outcome != "" {
		info["outcome"] = s.outcome
	}
	return info
}

// external adds a session Gilir did not create.
func (f *fakeOC) external(id, parent string, running bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sessions[id] = &fakeSession{id: id, parent: parent, dir: "/elsewhere", delivered: map[string]int64{}}
	f.active[id] = running
	if !running {
		delete(f.active, id)
	}
}

// deliver moves queued messages into the transcript and starts the run.
func (f *fakeOC) deliver(sid string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	s := f.sessions[sid]
	for _, id := range s.inbox {
		s.delivered[id] = f.tick()
	}
	s.inbox = nil
	f.active[sid] = true
}

// settle ends the run with a durable outcome.
func (f *fakeOC) settle(sid, outcome string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	s := f.sessions[sid]
	delete(f.active, sid)
	s.outcome, s.idle = outcome, f.tick()
}

// child adds a subagent session under parent in the parent's directory.
func (f *fakeOC) child(parent, id string, running bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sessions[id] = &fakeSession{id: id, parent: parent, dir: f.sessions[parent].dir, delivered: map[string]int64{}}
	f.active[id] = running
	if !running {
		delete(f.active, id)
	}
}

// wake starts another turn in an existing session.
func (f *fakeOC) wake(sid string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.active[sid] = true
}

// dirOf returns the directory a session runs in.
func (f *fakeOC) dirOf(sid string) string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.sessions[sid].dir
}

func (f *fakeOC) addShell(directory, id, command string) {
	f.set(func(f *fakeOC) {
		f.shells[directory] = append(f.shells[directory], map[string]any{
			"id": id, "status": "running", "command": command, "cwd": directory, "shell": "bash",
			"file": "/tmp/out", "metadata": map[string]any{}, "time": map[string]any{"started": f.clock},
		})
	})
}

func (f *fakeOC) addForm(directory, id, sid, title string) {
	f.set(func(f *fakeOC) {
		f.forms[directory] = append(f.forms[directory], map[string]any{
			"id": id, "sessionID": sid, "title": title, "fields": []any{map[string]any{"key": "answer", "type": "string"}},
		})
	})
}

func (f *fakeOC) addPermission(directory, id, sid, action string, resources ...string) {
	f.set(func(f *fakeOC) {
		f.permissions[directory] = append(f.permissions[directory], map[string]any{
			"id": id, "sessionID": sid, "action": action, "resources": resources,
		})
	})
}

// clearLocation drops every shell, form and permission in directory.
func (f *fakeOC) clearLocation(directory string) {
	f.set(func(f *fakeOC) {
		delete(f.shells, directory)
		delete(f.forms, directory)
		delete(f.permissions, directory)
	})
}

// sessionWrites lists the non-GET requests that targeted existing sessions
// other than the creation and first prompt of an attempt.
func (f *fakeOC) steering() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	var steering []string
	for _, write := range f.writes {
		switch {
		case write == "POST /api/session", write == "POST /api/worktree",
			strings.HasPrefix(write, "POST /api/session/") && strings.HasSuffix(write, "/prompt"):
		default:
			steering = append(steering, write)
		}
	}
	return steering
}

func (f *fakeOC) set(fn func(f *fakeOC)) {
	f.mu.Lock()
	defer f.mu.Unlock()
	fn(f)
}

func (f *fakeOC) promptBodies() []map[string]any {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.prompts)
}

func (f *fakeOC) createCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.creates)
}

type env struct {
	ctx    context.Context
	st     *store.Store
	oc     *fakeOC
	client *opencode.Client
	url    string
	repo   string
	tasks  []string
	// offset moves the watcher clock ahead of the wall clock the store stamps
	// state changes with, so timer tests need not sleep.
	offset time.Duration
}

func setup(t *testing.T, tasks, maxConcurrency int) *env {
	t.Helper()
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "gilir.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	repoDir := filepath.Join(t.TempDir(), "repo")
	if out, err := exec.Command("git", "init", "-q", repoDir).CombinedOutput(); err != nil {
		t.Fatalf("git init: %v: %s", err, out)
	}
	project, err := st.CreateProject(ctx, "alice", "p")
	if err != nil {
		t.Fatal(err)
	}
	repo, err := st.AddRepo(ctx, "alice", project.ID, repoDir)
	if err != nil {
		t.Fatal(err)
	}
	e := &env{ctx: ctx, st: st, oc: newFakeOC(), repo: repo.Path}
	// The fake creates real directories so the watcher can stat a recorded
	// worktree; the main checkout is the task's repository.
	e.oc.worktreeRoot = filepath.Join(t.TempDir(), "worktrees")
	e.oc.projectRoot = repo.Path
	if err := os.MkdirAll(e.oc.worktreeRoot, 0o755); err != nil {
		t.Fatal(err)
	}
	for i := range tasks {
		task, err := st.CreateTask(ctx, "alice", store.CreateTaskParams{
			ProjectID: project.ID, RepoID: repo.ID, Title: fmt.Sprintf("secret title %d", i),
			Body: "secret body", Status: store.StatusTodo, Priority: store.PriorityMedium,
		})
		if err != nil {
			t.Fatal(err)
		}
		e.tasks = append(e.tasks, task.ID)
	}
	if _, err := st.UpdateQueueSettings(ctx, "alice", store.QueueSettingsPatch{MaxConcurrency: &maxConcurrency}); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(e.oc)
	t.Cleanup(srv.Close)
	e.url = srv.URL
	if e.client, err = opencode.New(srv.URL, "pw"); err != nil {
		t.Fatal(err)
	}
	return e
}

func (e *env) watcher() *Watcher {
	w := New(e.st, e.client, e.url)
	w.now = func() time.Time { return time.Now().Add(e.offset) }
	return w
}

// advance moves the watcher clock forward.
func (e *env) advance(d time.Duration) { e.offset += d }

func (e *env) tick(t *testing.T, w *Watcher) {
	t.Helper()
	if err := w.Tick(e.ctx); err != nil {
		t.Fatalf("Tick: %v", err)
	}
}

func (e *env) task(t *testing.T, i int) store.TaskDetail {
	t.Helper()
	d, err := e.st.Show(e.ctx, e.tasks[i])
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func (e *env) status(t *testing.T, i int) store.Status { t.Helper(); return e.task(t, i).Task.Status }

// agentReviews plays the agent's explicit hand-off: it moves task i to review
// with its own session actor.
func (e *env) agentReviews(t *testing.T, i int, sid string) {
	t.Helper()
	if _, err := e.st.UpdateTask(e.ctx, "agent:"+sid, e.tasks[i], store.TaskPatch{Status: statusPointer(store.StatusInReview)}); err != nil {
		t.Fatalf("agent moves %s to review: %v", e.tasks[i], err)
	}
}

// sessionOf returns the deterministic session ID linked to task i.
func (e *env) sessionOf(t *testing.T, i int) string {
	t.Helper()
	d := e.task(t, i)
	if len(d.Sessions) != 1 {
		t.Fatalf("task %s sessions = %+v, want one", e.tasks[i], d.Sessions)
	}
	return d.Sessions[0].ID
}

func (e *env) setPaused(t *testing.T, paused bool) {
	t.Helper()
	if _, err := e.st.UpdateQueueSettings(e.ctx, "alice", store.QueueSettingsPatch{Paused: &paused}); err != nil {
		t.Fatal(err)
	}
}

// wantOccupied asserts the last tick succeeded and counted want slots.
func wantOccupied(t *testing.T, w *Watcher, want int) {
	t.Helper()
	s := w.Snapshot()
	if s.Error != "" || s.Occupied == nil || *s.Occupied != want {
		t.Fatalf("snapshot = %+v (occupied %v), want %d occupied slots", s, s.Occupied, want)
	}
}

func TestExternalTreesNeverFillTheCapAndBootstrapLinksBeforePrompt(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	// A session tree Gilir did not start runs on the server, with a subagent.
	e.oc.external("ses_ext", "", true)
	e.oc.external("ses_ext_child", "ses_ext", true)

	// An unreadable active list still fails closed, whoever's sessions it holds.
	e.oc.set(func(f *fakeOC) { f.badState = true })
	if err := w.Tick(e.ctx); err == nil {
		t.Fatal("Tick with unknown active state succeeded, want fail closed")
	}
	if s := w.Snapshot(); s.Occupied != nil || s.Error == "" {
		t.Fatalf("snapshot after unknown state = %+v, want nil count and error", s)
	}
	if n := e.oc.createCount(); n != 0 {
		t.Fatalf("creates after a fail-closed tick = %d, want none", n)
	}
	e.oc.set(func(f *fakeOC) { f.badState = false })

	// The external tree holds no slot: the only slot goes to task 0.
	var linkedAtPrompt []store.Session
	e.oc.onPrompt = func(string) { linkedAtPrompt = e.task(t, 0).Sessions }
	e.tick(t, w)
	wantOccupied(t, w, 0) // the bootstrap is counted from the next tick

	sid := e.sessionOf(t, 0)
	prompts := e.oc.promptBodies()
	if len(prompts) != 1 {
		t.Fatalf("prompts = %v, want one", prompts)
	}
	attemptID := strings.TrimPrefix(sid, "ses_gilir_")
	wantText := fmt.Sprintf("Work on %s. Run `gilir skill` before starting.\n\n<task id=%q>\n<title>secret title 0</title>\n<body>\nsecret body\n</body>\n</task>"+
		"\n\nWhen the work is ready for review, you must run `gilir update %s --status in-review --actor \"agent:%s\"`; Gilir does not move the task for you. "+
		"If you cannot continue without a person, run `gilir block %s --message \"<why>\" --actor \"agent:%s\"` instead.",
		e.tasks[0], e.tasks[0], e.tasks[0], sid, e.tasks[0], sid)
	if want := map[string]any{"id": "msg_gilir_" + attemptID, "text": wantText}; fmt.Sprint(prompts[0]) != fmt.Sprint(want) {
		t.Fatalf("prompt = %v, want %v", prompts[0], want)
	}
	var create map[string]any
	e.oc.set(func(f *fakeOC) { create = f.creates[0] })
	if create["title"] != fmt.Sprintf("Gilir task %s", e.tasks[0]) {
		t.Fatalf("create = %v", create)
	}
	// The session runs in the task's worktree, never the main checkout, and the
	// worktree was persisted before the session was requested.
	worktree := create["location"].(map[string]any)["directory"].(string)
	if worktree == e.repo || filepath.Dir(worktree) != e.oc.worktreeRoot {
		t.Fatalf("session directory = %q, want a worktree under %q", worktree, e.oc.worktreeRoot)
	}
	if detail := e.task(t, 0); detail.Task.Worktree == nil || *detail.Task.Worktree != worktree {
		t.Fatalf("task worktree = %v, want %q recorded before the session", detail.Task.Worktree, worktree)
	}
	if sessions := e.task(t, 0).Sessions; len(sessions) != 1 || sessions[0].Worktree == nil || *sessions[0].Worktree != worktree {
		t.Fatalf("session worktree = %+v, want %q", sessions, worktree)
	}
	if len(linkedAtPrompt) != 1 || linkedAtPrompt[0].ID != sid || linkedAtPrompt[0].URL != e.client.Link(sid) {
		t.Fatalf("sessions linked when prompt arrived = %+v, want %s at %s", linkedAtPrompt, sid, e.client.Link(sid))
	}

	// The bootstrap is queued but not running: it fills the cap on its own,
	// and the external tree still adds nothing.
	e.tick(t, w)
	wantOccupied(t, w, 1)
	if got := e.status(t, 0); got != store.StatusInProgressRunning {
		t.Fatalf("bootstrapped task status = %s, want in-progress.running", got)
	}
	if got := e.status(t, 1); got != store.StatusTodoQueued {
		t.Fatalf("second task dispatched while bootstrap queued: status %s", got)
	}
	if n := len(e.oc.promptBodies()); n != 1 {
		t.Fatalf("prompts = %d, want 1", n)
	}
	wantNoSteering(t, e)
}

func TestPrePromptActiveTreeHoldsTheStartingAttemptsSlot(t *testing.T) {
	e := setup(t, 2, 1)
	stranded, err := e.st.Reserve(e.ctx, e.url, 100)
	if err != nil || stranded == nil {
		t.Fatalf("Reserve = %+v, %v", stranded, err)
	}
	// The session started before the attempt was linked; only its subagent
	// is still running. The attempt has no prompt to observe, but the tree
	// belongs to it and must keep the only slot.
	sid := SessionID(stranded.ID)
	e.oc.external(sid, "", false)
	e.oc.external("ses_started_child", sid, true)

	w := e.watcher()
	e.tick(t, w)
	wantOccupied(t, w, 1)
	if got := e.status(t, 1); got != store.StatusTodoQueued {
		t.Fatalf("task 1 dispatched past the starting tree: status %s", got)
	}
	if n := e.oc.createCount(); n != 0 {
		t.Fatalf("creates = %d, want none while the starting tree runs", n)
	}
}

func TestRecoveryWaitsForCapacityBehindRunningAndQueuedWork(t *testing.T) {
	e := setup(t, 3, 2)
	w := e.watcher()
	e.tick(t, w) // task 0 bootstrapped; its prompt stays queued
	e.tick(t, w) // task 1 bootstrapped into the second slot
	running := e.sessionOf(t, 1)
	e.oc.deliver(running)

	// Simulate a crash right after reserving task 2.
	stranded, err := e.st.Reserve(e.ctx, e.url, 100)
	if err != nil || stranded == nil || stranded.TaskID != e.tasks[2] {
		t.Fatalf("Reserve = %+v, %v", stranded, err)
	}

	w = e.watcher()
	e.tick(t, w)
	wantOccupied(t, w, 2) // task 0 queued and task 1 running; the reservation is a candidate
	if n := e.oc.createCount(); n != 2 {
		t.Fatalf("creates = %d, want stranded attempt held back by full cap", n)
	}

	// Task 1 hands off for review and goes quiet, freeing its slot.
	e.agentReviews(t, 1, running)
	e.oc.settle(running, "succeeded")
	e.tick(t, w)
	if sid := e.sessionOf(t, 2); sid != SessionID(stranded.ID) {
		t.Fatalf("recovered session = %s, want %s", sid, SessionID(stranded.ID))
	}
	if n := len(e.oc.promptBodies()); n != 3 {
		t.Fatalf("prompts = %d, want 3", n)
	}
}

func TestRecreatedWatcherRestoresRunAndSettlesWhilePaused(t *testing.T) {
	e := setup(t, 2, 1)
	e.tick(t, e.watcher())
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)

	w := e.watcher()
	e.setPaused(t, true)
	e.tick(t, w)
	wantOccupied(t, w, 1)
	if got := e.status(t, 0); got != store.StatusInProgressRunning {
		t.Fatalf("running task status = %s", got)
	}

	// The agent reports the work ready, then its session goes idle.
	if _, err := e.st.UpdateTask(e.ctx, "agent:"+sid, e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusInReview)}); err != nil {
		t.Fatal(err)
	}
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	wantOccupied(t, w, 0)
	if got, next := e.status(t, 0), e.status(t, 1); got != store.StatusInReview || next != store.StatusTodoQueued {
		t.Fatalf("after success while paused: task 0 %s, task 1 %s; want in-review, todo.queued", got, next)
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
		t.Fatalf("open attempts = %v, %v; want the finished run closed", open, err)
	}

	e.setPaused(t, false)
	e.tick(t, w)
	if got := e.status(t, 1); !got.In(store.StatusInProgress) {
		t.Fatalf("freed slot not reused: task 1 %s", got)
	}
}

func statusPointer(status store.Status) *store.Status { return &status }

func TestTerminalFailuresFailTaskAndFreeSlot(t *testing.T) {
	for _, tc := range []struct {
		name  string
		after func(f *fakeOC, sid string)
	}{
		{"failed after delivery", func(f *fakeOC, sid string) { f.deliver(sid); f.settle(sid, "failed") }},
		{"interrupted before delivery", func(f *fakeOC, sid string) {
			f.set(func(f *fakeOC) { f.sessions[sid].inbox = nil })
			f.settle(sid, "interrupted")
		}},
		{"linked session missing", func(f *fakeOC, sid string) { f.set(func(f *fakeOC) { delete(f.sessions, sid) }) }},
		{"server restarted with prompt queued", func(f *fakeOC, sid string) { f.set(func(f *fakeOC) { f.pid = 200 }) }},
		{"prompt rejected", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := setup(t, 2, 1)
			w := e.watcher()
			if tc.after == nil {
				e.oc.set(func(f *fakeOC) { f.promptFault = "400" })
			}
			e.tick(t, w)
			if tc.after != nil {
				tc.after(e.oc, e.sessionOf(t, 0))
				e.tick(t, w)
			}
			d := e.task(t, 0)
			if d.Task.Status != store.StatusFailed || d.Task.StatusDetail == "" {
				t.Fatalf("task 0 = %s %q, want failed with a detail", d.Task.Status, d.Task.StatusDetail)
			}
			e.tick(t, w)
			if got := e.status(t, 1); !got.In(store.StatusInProgress) {
				t.Fatalf("slot not freed: task 1 %s", got)
			}
		})
	}
}

func TestManualStatusChangeBeforePromptAbandons(t *testing.T) {
	e := setup(t, 1, 1)
	e.oc.onCreate = func(string) {
		backlog := store.StatusBacklog
		if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: &backlog}); err != nil {
			t.Error(err)
		}
	}
	e.tick(t, e.watcher())
	if n := len(e.oc.promptBodies()); n != 0 {
		t.Fatalf("prompts = %d, want none for a task moved away", n)
	}
	d := e.task(t, 0)
	if d.Task.Status != store.StatusBacklog {
		t.Fatalf("task = %s, want untouched backlog", d.Task.Status)
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
		t.Fatalf("open attempts = %v, %v; want abandoned", open, err)
	}
}

func TestUncertainPromptRetryReusesMessageID(t *testing.T) {
	for _, tc := range []struct {
		name, fault string
		otherRun    bool // an unrelated run settles before the retry
		wantPrompts int
	}{
		{"accepted then hung up", "drop", false, 1}, // found in the inbox, not resent
		{"refused", "503", false, 2},                // resent with the same ID
		// A succeeded session whose bootstrap was never delivered is not
		// a task success.
		{"refused then other run succeeded", "503", true, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := setup(t, 2, 1)
			w := e.watcher()
			e.oc.set(func(f *fakeOC) { f.promptFault = tc.fault })
			if err := w.Tick(e.ctx); err == nil {
				t.Fatal("Tick after failed prompt succeeded, want error")
			}
			if tc.otherRun {
				e.oc.settle(e.sessionOf(t, 0), "succeeded")
			}
			e.tick(t, w)
			e.tick(t, w)

			prompts := e.oc.promptBodies()
			if len(prompts) != tc.wantPrompts || prompts[len(prompts)-1]["id"] != prompts[0]["id"] {
				t.Fatalf("prompts = %v, want %d with one ID", prompts, tc.wantPrompts)
			}
			sid := e.sessionOf(t, 0)
			e.oc.set(func(f *fakeOC) {
				if got := f.sessions[sid].inbox; len(got) != 1 {
					t.Errorf("inbox = %v, want exactly one message", got)
				}
			})
			if first, second := e.status(t, 0), e.status(t, 1); first != store.StatusInProgressRunning || second != store.StatusTodoQueued {
				t.Fatalf("tasks = %s, %s; want in-progress.running, todo.queued", first, second)
			}
		})
	}
}

func TestServerRestartSettlesUnpromptedReservationWhilePaused(t *testing.T) {
	for _, tc := range []struct {
		name  string
		moved bool
		want  store.Status
	}{
		{"still in progress", false, store.StatusFailed},
		{"moved before prompt", true, store.StatusBacklog},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := setup(t, 1, 1)
			if a, err := e.st.Reserve(e.ctx, e.url, 99); err != nil || a == nil {
				t.Fatalf("Reserve = %+v, %v", a, err)
			}
			if tc.moved {
				backlog := store.StatusBacklog
				if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: &backlog}); err != nil {
					t.Fatal(err)
				}
			}
			e.setPaused(t, true)
			e.tick(t, e.watcher()) // the fake server reports pid 100

			if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
				t.Fatalf("open attempts = %v, %v; want settled while paused", open, err)
			}
			if d := e.task(t, 0); d.Task.Status != tc.want {
				t.Fatalf("task = %s, want %s", d.Task.Status, tc.want)
			}
			if n := e.oc.createCount(); n != 0 {
				t.Fatalf("creates = %d, want none", n)
			}
		})
	}
}

func TestUncertainCandidateRetriesBehindCapacityBlockedOlderOne(t *testing.T) {
	e := setup(t, 3, 3)
	w := e.watcher()
	e.tick(t, w) // task 0 prompted and queued
	e.tick(t, w) // task 1 prompted and queued
	e.oc.deliver(e.sessionOf(t, 1))
	e.oc.set(func(f *fakeOC) { f.promptFault = "503" })
	if err := w.Tick(e.ctx); err == nil {
		t.Fatal("Tick with refused prompt succeeded, want error")
	}
	older, newer := e.sessionOf(t, 0), e.sessionOf(t, 2)

	// A person lowers the cap to 2, and the server drops task 0's queued
	// prompt, so the older attempt is unprompted again. Task 1's running
	// attempt and task 2's uncertain one now fill both slots.
	limit := 2
	if _, err := e.st.UpdateQueueSettings(e.ctx, "alice", store.QueueSettingsPatch{MaxConcurrency: &limit}); err != nil {
		t.Fatal(err)
	}
	e.oc.set(func(f *fakeOC) { f.sessions[older].inbox = nil })
	// The refused send released its claim; without that release, ClaimPrompt
	// alone would stop a wrongly admitted retry and hide a slot-count bug.
	if err := e.st.ReleasePrompt(e.ctx, strings.TrimPrefix(older, "ses_gilir_")); err != nil {
		t.Fatal(err)
	}
	e.tick(t, w)
	// The retry kept the slot task 2 already held; it does not drop out of the
	// published count on the tick that succeeds.
	wantOccupied(t, w, 2)

	var olderPrompts, newerPrompts []any
	for _, p := range e.oc.promptBodies() {
		switch p["id"] {
		case MessageID(strings.TrimPrefix(older, "ses_gilir_")):
			olderPrompts = append(olderPrompts, p)
		case MessageID(strings.TrimPrefix(newer, "ses_gilir_")):
			newerPrompts = append(newerPrompts, p)
		}
	}
	if len(olderPrompts) != 1 || len(newerPrompts) != 2 {
		t.Fatalf("prompts older=%d newer=%d, want 1 and a same-ID retry (2)", len(olderPrompts), len(newerPrompts))
	}
}

// External session activity never moves the slot count, so it neither bumps
// the snapshot revision nor wakes status listeners.
func TestExternalActivityLeavesTheSnapshotUntouched(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	wantOccupied(t, w, 1)
	before := w.Snapshot()

	for _, step := range []func(){
		func() { e.oc.external("ses_ext", "", true) },
		func() { e.oc.external("ses_ext_child", "ses_ext", true) },
		func() { e.oc.external("ses_ext_two", "", true) },
		func() { e.oc.external("ses_ext", "", false); e.oc.external("ses_ext_child", "ses_ext", false) },
		func() { e.oc.external("ses_ext_two", "", false) },
	} {
		step()
		e.tick(t, w)
		wantOccupied(t, w, 1)
		if got := w.Snapshot().Revision; got != before.Revision {
			t.Fatalf("revision = %d, want %d: external activity is not a status change", got, before.Revision)
		}
		select {
		case <-before.Changed:
			t.Fatal("status listeners woken by external session activity")
		default:
		}
	}
	wantHeld(t, e, store.StatusInProgressRunning)
	wantNoSteering(t, e)

	// Positive control: the captured channel does close on a real slot change,
	// so the quiet checks above are not passing on a nil channel.
	e.agentReviews(t, 0, sid)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	wantOccupied(t, w, 0)
	select {
	case <-before.Changed:
	default:
		t.Fatal("captured channel did not close on a real occupancy change")
	}
}

// closedInReview drives task 0 through a dispatch and a clean review hand-off,
// leaving its attempt closed and the task in-review. It returns the historical
// session ID.
func (e *env) closedInReview(t *testing.T, w *Watcher) string {
	t.Helper()
	e.tick(t, w)
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)
	e.tick(t, w)
	e.agentReviews(t, 0, sid)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	if d := e.task(t, 0); d.Task.Status != store.StatusInReview || d.Attempt != nil {
		t.Fatalf("closed session task = %s attempt %+v, want in-review and closed", d.Task.Status, d.Attempt)
	}
	return sid
}

// closedSessionInStatus leaves task 0 with a closed attempt and a linked
// session in status. It returns the session ID.
func (e *env) closedSessionInStatus(t *testing.T, w *Watcher, status store.Status) string {
	t.Helper()
	if status == store.StatusFailed {
		e.tick(t, w)
		sid := e.sessionOf(t, 0)
		e.oc.deliver(sid)
		e.tick(t, w)
		e.oc.settle(sid, "failed")
		e.tick(t, w)
		if d := e.task(t, 0); d.Task.Status != store.StatusFailed || d.Attempt != nil {
			t.Fatalf("failed session task = %s attempt %+v, want failed and closed", d.Task.Status, d.Attempt)
		}
		return sid
	}
	sid := e.closedInReview(t, w)
	switch status {
	case store.StatusInReview:
	case store.StatusDone:
		if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusDone)}); err != nil {
			t.Fatalf("move to done: %v", err)
		}
	case store.StatusTodoChangesRequested:
		if _, err := e.st.Review(e.ctx, "alice", e.tasks[0], store.ReviewRequestChanges, "more"); err != nil {
			t.Fatalf("request changes: %v", err)
		}
	case store.StatusTodoQueued:
		if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusBacklog)}); err != nil {
			t.Fatalf("move to backlog: %v", err)
		}
		if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusTodo)}); err != nil {
			t.Fatalf("move to todo: %v", err)
		}
	case store.StatusBacklog:
		if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusBacklog)}); err != nil {
			t.Fatalf("move to backlog: %v", err)
		}
	default:
		t.Fatalf("unsupported status %s", status)
	}
	d := e.task(t, 0)
	if d.Task.Status != status || d.Attempt != nil {
		t.Fatalf("prepared task = %s attempt %+v, want %s and closed", d.Task.Status, d.Attempt, status)
	}
	return sid
}

func TestResumedClosedSessionsReattachFromEveryEligibleState(t *testing.T) {
	for _, status := range []store.Status{
		store.StatusBacklog, store.StatusTodoQueued, store.StatusTodoChangesRequested,
		store.StatusFailed, store.StatusInReview, store.StatusDone,
	} {
		t.Run(string(status), func(t *testing.T) {
			e := setup(t, 1, 1)
			w := e.watcher()
			sid := e.closedSessionInStatus(t, w, status)

			e.oc.wake(sid)
			e.tick(t, w)
			wantOccupied(t, w, 1)
			d := e.task(t, 0)
			if d.Task.Status != store.StatusInProgressRunning || d.Task.StatusDetail != "" {
				t.Fatalf("resumed task = %s %q, want in-progress.running with no detail", d.Task.Status, d.Task.StatusDetail)
			}
			if d.Attempt == nil || d.Attempt.SessionID == nil || *d.Attempt.SessionID != sid {
				t.Fatalf("resumed attempt = %+v, want session %s", d.Attempt, sid)
			}
			if len(d.Sessions) != 1 || d.Sessions[0].ID != sid || d.Sessions[0].AttemptID != d.Attempt.ID {
				t.Fatalf("sessions = %+v, want the single re-pointed %s", d.Sessions, sid)
			}
			wantNoSteering(t, e)
		})
	}
}

// A resumed session pushes occupancy past max_concurrency rather than being
// dropped, and Pass 2 keeps new dispatch back until capacity frees up.
func TestResumedSessionAllowsOverConcurrency(t *testing.T) {
	e := setup(t, 3, 1)
	w := e.watcher()
	first := e.closedInReview(t, w) // also bootstraps task 1 into the only slot
	second := e.sessionOf(t, 1)
	e.oc.deliver(second)
	e.tick(t, w)
	wantOccupied(t, w, 1)

	e.oc.wake(first)
	e.tick(t, w)
	wantOccupied(t, w, 2) // over the cap: resumed work is never dropped
	if got := e.status(t, 0); got != store.StatusInProgressRunning {
		t.Fatalf("task 0 = %s, want in-progress.running", got)
	}
	if got := e.status(t, 2); got != store.StatusTodoQueued {
		t.Fatalf("task 2 = %s, want todo.queued while over capacity", got)
	}
	if n := e.oc.createCount(); n != 2 {
		t.Fatalf("sessions created = %d, want no third session", n)
	}

	// Freeing both running slots lets the queue continue normally.
	e.agentReviews(t, 0, first)
	e.oc.settle(first, "succeeded")
	e.tick(t, w)
	if got := e.status(t, 2); got != store.StatusTodoQueued {
		t.Fatalf("task 2 = %s, want held while task 1 still runs", got)
	}
	e.agentReviews(t, 1, second)
	e.oc.settle(second, "succeeded")
	e.tick(t, w)
	if got := e.status(t, 2); !got.In(store.StatusInProgress) {
		t.Fatalf("task 2 = %s, want dispatched once capacity freed", got)
	}
	wantNoSteering(t, e)
}

func TestResumedSessionFollowsTheNormalLifecycle(t *testing.T) {
	t.Run("settles to idle and times out", func(t *testing.T) {
		e := setup(t, 1, 1)
		w := e.watcher()
		sid := e.closedInReview(t, w)
		e.oc.wake(sid)
		e.tick(t, w)
		wantOccupied(t, w, 1)

		e.oc.settle(sid, "succeeded")
		e.tick(t, w)
		if got := e.status(t, 0); got != store.StatusInProgressSettling {
			t.Fatalf("after quiet = %s, want in-progress.settling", got)
		}
		wantOccupied(t, w, 1)
		e.advance(SettleTimeout + time.Second)
		e.tick(t, w)
		if got := e.status(t, 0); got != store.StatusWaitingIdle {
			t.Fatalf("after settle timeout = %s, want waiting.idle", got)
		}
		wantOccupied(t, w, 1)
		e.advance(WaitTimeout + time.Second)
		e.tick(t, w)
		if got := e.status(t, 0); got != store.StatusBlockedTimeoutIdle {
			t.Fatalf("after wait timeout = %s, want blocked.timeout_idle", got)
		}
		wantOccupied(t, w, 0)
		wantNoSteering(t, e)
	})

	t.Run("waiting for input", func(t *testing.T) {
		e := setup(t, 1, 1)
		w := e.watcher()
		sid := e.closedInReview(t, w)
		e.oc.wake(sid)
		e.tick(t, w)

		worktree := *e.task(t, 0).Task.Worktree
		e.oc.addForm(worktree, "frm_resume", sid, "Pick a database")
		e.tick(t, w)
		if got := e.status(t, 0); got != store.StatusWaitingInput {
			t.Fatalf("after a pending form = %s, want waiting.input", got)
		}
		wantOccupied(t, w, 1)
	})

	t.Run("failed session", func(t *testing.T) {
		e := setup(t, 1, 1)
		w := e.watcher()
		sid := e.closedInReview(t, w)
		e.oc.wake(sid)
		e.tick(t, w)

		e.oc.settle(sid, "failed")
		e.tick(t, w)
		d := e.task(t, 0)
		if d.Task.Status != store.StatusFailed || d.Attempt != nil {
			t.Fatalf("failed resumed session = %s attempt %+v, want failed and closed", d.Task.Status, d.Attempt)
		}
		wantOccupied(t, w, 0)
	})

	t.Run("closes when the agent reviews", func(t *testing.T) {
		e := setup(t, 1, 1)
		w := e.watcher()
		sid := e.closedInReview(t, w)
		e.oc.wake(sid)
		e.tick(t, w)

		e.agentReviews(t, 0, sid)
		e.oc.settle(sid, "succeeded")
		e.tick(t, w)
		d := e.task(t, 0)
		if d.Task.Status != store.StatusInReview || d.Attempt != nil {
			t.Fatalf("reviewed resumed session = %s attempt %+v, want in-review and closed", d.Task.Status, d.Attempt)
		}
		wantOccupied(t, w, 0)
		wantNoSteering(t, e)
	})

	t.Run("closes when a person moves it to done", func(t *testing.T) {
		e := setup(t, 1, 1)
		w := e.watcher()
		sid := e.closedInReview(t, w)
		e.oc.wake(sid)
		e.tick(t, w)

		if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusDone)}); err != nil {
			t.Fatalf("move to done: %v", err)
		}
		e.oc.settle(sid, "succeeded")
		e.tick(t, w)
		d := e.task(t, 0)
		if d.Task.Status != store.StatusDone || d.Attempt != nil {
			t.Fatalf("done resumed session = %s attempt %+v, want done and closed", d.Task.Status, d.Attempt)
		}
		wantOccupied(t, w, 0)
	})

	t.Run("interrupted session", func(t *testing.T) {
		e := setup(t, 1, 1)
		w := e.watcher()
		sid := e.closedInReview(t, w)
		e.oc.wake(sid)
		e.tick(t, w)

		e.oc.settle(sid, "interrupted")
		e.tick(t, w)
		d := e.task(t, 0)
		if d.Task.Status != store.StatusFailed || d.Attempt != nil {
			t.Fatalf("interrupted resumed session = %s attempt %+v, want failed and closed", d.Task.Status, d.Attempt)
		}
		wantOccupied(t, w, 0)
	})

	t.Run("server restart", func(t *testing.T) {
		e := setup(t, 1, 1)
		w := e.watcher()
		sid := e.closedInReview(t, w)
		e.oc.wake(sid)
		e.tick(t, w)

		e.oc.set(func(f *fakeOC) {
			f.pid = 200
			delete(f.active, sid)
		})
		e.tick(t, w)
		d := e.task(t, 0)
		if d.Task.Status != store.StatusFailed || d.Attempt != nil {
			t.Fatalf("resumed session after server restart = %s attempt %+v, want failed and closed", d.Task.Status, d.Attempt)
		}
		wantOccupied(t, w, 0)
	})
}

// A session whose previous run failed keeps that stale outcome while a person
// continues it. When the new turn waits on input, the old outcome must not fail
// the task again on every tick.
func TestResumedFailedSessionWaitingForInputDoesNotLoop(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	sid := e.closedSessionInStatus(t, w, store.StatusFailed)
	worktree := *e.task(t, 0).Task.Worktree

	e.oc.wake(sid)
	e.oc.addForm(worktree, "frm_resume_failed", sid, "Continue?")
	for tick := 1; tick <= 5; tick++ {
		e.tick(t, w)
		if got := e.status(t, 0); got != store.StatusWaitingInput {
			t.Fatalf("tick %d: task = %s, want waiting.input", tick, got)
		}
	}

	open, err := e.st.ListOpenAttempts(e.ctx)
	if err != nil || len(open) != 1 {
		t.Fatalf("open attempts = %+v, %v; want exactly one", open, err)
	}
	resumed := 0
	for _, event := range e.task(t, 0).Activity {
		if event.Type == store.ActivityTaskStatusChanged && event.Data["reason"] == store.ReasonSessionResumed {
			resumed++
		}
	}
	if resumed != 1 {
		t.Fatalf("session_resumed events = %d, want one", resumed)
	}
	wantOccupied(t, w, 1)

	// The shared waiting clock still turns a pending answer into a timeout.
	e.advance(WaitTimeout + time.Second)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedTimeoutInput {
		t.Fatalf("after wait timeout = %s, want blocked.timeout_input", got)
	}
	wantOccupied(t, w, 0)
}

func TestResumedSessionAttachesWhilePaused(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	sid := e.closedInReview(t, w)
	e.setPaused(t, true)

	e.oc.wake(sid)
	e.tick(t, w)
	wantOccupied(t, w, 1)
	if got := e.status(t, 0); got != store.StatusInProgressRunning {
		t.Fatalf("paused resumed task = %s, want in-progress.running", got)
	}
	if n := e.oc.createCount(); n != 1 {
		t.Fatalf("sessions created = %d, want no new dispatch while paused", n)
	}
}

func TestBlockedManualSessionWakingDoesNotReattach(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	sid := e.closedInReview(t, w)
	if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusBacklog)}); err != nil {
		t.Fatalf("move to backlog: %v", err)
	}
	if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Status: statusPointer(store.StatusTodo)}); err != nil {
		t.Fatalf("move to todo: %v", err)
	}
	if _, err := e.st.Block(e.ctx, "alice", e.tasks[0], "hold"); err != nil {
		t.Fatalf("Block: %v", err)
	}

	e.oc.wake(sid)
	e.tick(t, w)
	d := e.task(t, 0)
	if d.Task.Status != store.StatusBlockedManual || d.Task.StatusDetail != "hold" || d.Attempt != nil {
		t.Fatalf("manual block after session wake = %s %q attempt %+v, want it untouched", d.Task.Status, d.Task.StatusDetail, d.Attempt)
	}
	wantOccupied(t, w, 0)
	if n := e.oc.createCount(); n != 1 {
		t.Fatalf("sessions created = %d, want none", n)
	}
}

func TestUnrelatedSessionsNeverAttachOrTakeASlot(t *testing.T) {
	e := setup(t, 0, 1)
	w := e.watcher()
	e.oc.external("ses_unrelated", "", true)
	e.oc.external("ses_unrelated_child", "ses_unrelated", true)

	e.tick(t, w)
	wantOccupied(t, w, 0)
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
		t.Fatalf("open attempts = %+v, %v; want none for an unrelated session", open, err)
	}
	if n := e.oc.createCount(); n != 0 {
		t.Fatalf("sessions created = %d, want none", n)
	}
}

// An agent that marks a task in-review while its attempt is still open is
// finishing its turn, not resuming old work: the task must not bounce back.
func TestWrapUpTurnDoesNotBounceBackToInProgress(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	e.tick(t, w)
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)
	e.tick(t, w)
	attemptID := e.task(t, 0).Attempt.ID

	e.agentReviews(t, 0, sid)
	e.tick(t, w)
	d := e.task(t, 0)
	if d.Task.Status != store.StatusInReview {
		t.Fatalf("wrap-up task = %s, want in-review", d.Task.Status)
	}
	if d.Attempt == nil || d.Attempt.ID != attemptID {
		t.Fatalf("wrap-up attempt = %+v, want the still-open %s", d.Attempt, attemptID)
	}

	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	if d := e.task(t, 0); d.Task.Status != store.StatusInReview || d.Attempt != nil {
		t.Fatalf("after wrap-up settled = %s attempt %+v, want closed in-review", d.Task.Status, d.Attempt)
	}
}

// Resuming an older historical session must open the task's newest attempt, so
// a later failure still fails the task.
func TestResumedOlderHistoricalSessionThenFailure(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	older := e.closedInReview(t, w)
	if _, err := e.st.Review(e.ctx, "alice", e.tasks[0], store.ReviewRequestChanges, "again"); err != nil {
		t.Fatalf("Review: %v", err)
	}
	e.tick(t, w) // dispatch a second attempt for the re-queued task
	sessions := e.task(t, 0).Sessions
	if len(sessions) != 2 {
		t.Fatalf("sessions = %+v, want the second attempt linked", sessions)
	}
	newer := sessions[1].ID
	e.oc.deliver(newer)
	e.tick(t, w)
	e.agentReviews(t, 0, newer)
	e.oc.settle(newer, "succeeded")
	e.tick(t, w)
	if d := e.task(t, 0); d.Task.Status != store.StatusInReview || d.Attempt != nil {
		t.Fatalf("second review = %s attempt %+v", d.Task.Status, d.Attempt)
	}

	e.oc.wake(older)
	e.tick(t, w)
	d := e.task(t, 0)
	if d.Task.Status != store.StatusInProgressRunning || d.Attempt == nil ||
		d.Attempt.SessionID == nil || *d.Attempt.SessionID != older {
		t.Fatalf("older resume = %s attempt %+v, want running on %s", d.Task.Status, d.Attempt, older)
	}

	// The resumed attempt is the latest, so its failure fails the task.
	e.oc.set(func(f *fakeOC) {
		delete(f.sessions, older)
		delete(f.active, older)
	})
	e.tick(t, w)
	d = e.task(t, 0)
	if d.Task.Status != store.StatusFailed || d.Attempt != nil {
		t.Fatalf("older resume failure = %s attempt %+v, want failed and closed", d.Task.Status, d.Attempt)
	}
}

func TestTwoActiveHistoricalSessionsAttachOnceNewestWins(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	older := e.closedInReview(t, w)
	if _, err := e.st.Review(e.ctx, "alice", e.tasks[0], store.ReviewRequestChanges, "again"); err != nil {
		t.Fatalf("Review: %v", err)
	}
	e.tick(t, w)
	sessions := e.task(t, 0).Sessions
	if len(sessions) != 2 {
		t.Fatalf("sessions = %+v, want two", sessions)
	}
	newer := sessions[1].ID
	e.oc.deliver(newer)
	e.tick(t, w)
	e.agentReviews(t, 0, newer)
	e.oc.settle(newer, "succeeded")
	e.tick(t, w)

	e.oc.wake(older)
	e.oc.wake(newer)
	e.tick(t, w)
	d := e.task(t, 0)
	if d.Task.Status != store.StatusInProgressRunning || d.Attempt == nil ||
		d.Attempt.SessionID == nil || *d.Attempt.SessionID != newer {
		t.Fatalf("two active sessions = %s attempt %+v, want running on the newest %s", d.Task.Status, d.Attempt, newer)
	}
	if len(d.Sessions) != 2 {
		t.Fatalf("sessions = %+v, want no duplicate", d.Sessions)
	}
	open, err := e.st.ListOpenAttempts(e.ctx)
	if err != nil || len(open) != 1 || open[0].TaskID != e.tasks[0] {
		t.Fatalf("open attempts = %+v, %v; want exactly one", open, err)
	}
}

// worktreeCreates returns the recorded POST /api/worktree bodies.
func (e *env) worktreeCreates() []map[string]any {
	e.oc.mu.Lock()
	defer e.oc.mu.Unlock()
	return slices.Clone(e.oc.worktrees)
}

// sessionDirectories returns the directory each requested session runs in.
func (e *env) sessionDirectories() []string {
	directories := []string{}
	for _, create := range e.oc.creates {
		directories = append(directories, create["location"].(map[string]any)["directory"].(string))
	}
	return directories
}

func TestWorktreeCreationIsPersistedBeforeSessionAndReusedOnResume(t *testing.T) {
	e := setup(t, 1, 1)
	// Assert at session-create time that the worktree is already durable, so a
	// crashed tick can never ask for a second worktree.
	e.oc.onCreate = func(string) {
		if d := e.task(t, 0); d.Task.Worktree == nil {
			t.Error("session created before the worktree was persisted")
		}
	}
	w := e.watcher()
	e.tick(t, w)
	first := e.task(t, 0)
	if first.Task.Worktree == nil {
		t.Fatal("no worktree recorded after dispatch")
	}
	creates := e.worktreeCreates()
	if len(creates) != 1 {
		t.Fatalf("worktree creates = %d, want 1", len(creates))
	}
	if name := creates[0]["name"]; name != "secret-title-0" {
		t.Fatalf("worktree name = %v, want secret-title-0", name)
	}
	if source := creates[0]["from"]; source != e.repo {
		t.Fatalf("worktree from = %v, want the task repository %q", source, e.repo)
	}
	if projectID := creates[0]["projectID"]; projectID != "prj_gilir" {
		t.Fatalf("worktree projectID = %v", projectID)
	}

	// A review cycle re-queues the task. The next attempt must reuse the same
	// worktree and never ask OpenCode for another one.
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)
	e.agentReviews(t, 0, sid)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusInReview {
		t.Fatalf("status after success = %s, want in-review", got)
	}
	if _, err := e.st.Review(e.ctx, "alice", e.tasks[0], store.ReviewRequestChanges, "add tests"); err != nil {
		t.Fatalf("Review: %v", err)
	}
	if _, err := e.st.Comment(e.ctx, "alice", e.tasks[0], "unrelated later comment"); err != nil {
		t.Fatalf("Comment: %v", err)
	}
	e.tick(t, w)

	prompts := e.oc.promptBodies()
	if len(prompts) != 2 {
		t.Fatalf("prompts = %v, want two", prompts)
	}
	if text := fmt.Sprint(prompts[1]["text"]); !strings.Contains(text, "<changes_requested>\nadd tests\n</changes_requested>") ||
		!strings.Contains(text, "Continue from the existing work") || strings.Contains(text, "unrelated later comment") {
		t.Fatalf("resumed prompt = %q, want the triggering review note and a handoff pointer", text)
	}
	if n := len(e.worktreeCreates()); n != 1 {
		t.Fatalf("worktree creates after resume = %d, want 1", n)
	}
	directories := e.sessionDirectories()
	if len(directories) != 2 || directories[0] != directories[1] {
		t.Fatalf("session directories = %v, want both in one worktree", directories)
	}
	if directories[1] != *first.Task.Worktree {
		t.Fatalf("resumed session directory = %q, want %q", directories[1], *first.Task.Worktree)
	}
	sessions := e.task(t, 0).Sessions
	if len(sessions) != 2 {
		t.Fatalf("sessions = %d, want 2", len(sessions))
	}
	for _, session := range sessions {
		if session.Worktree == nil || *session.Worktree != *first.Task.Worktree {
			t.Fatalf("session %s worktree = %v", session.ID, session.Worktree)
		}
	}
}

func TestLostWorktreeResponseIsReusedInsteadOfDuplicated(t *testing.T) {
	e := setup(t, 1, 1)
	title := "Migrate CLI to Commander!"
	if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Title: &title}); err != nil {
		t.Fatal(err)
	}
	existing := filepath.Join(e.oc.worktreeRoot, "migrate-cli-to-commander")
	if err := os.Mkdir(existing, 0o755); err != nil {
		t.Fatal(err)
	}
	e.oc.reveal(existing)
	// The checkout exists on disk but was never inventoried, as when OpenCode
	// dies between creating it and saving it. The retry must still adopt it.
	e.oc.set(func(f *fakeOC) { f.worktreeFault = "503-after"; f.hideCreated = true })
	w := e.watcher()
	if err := w.Tick(e.ctx); err == nil {
		t.Fatal("Tick after a lost worktree response succeeded, want error")
	}
	if n := e.oc.createCount(); n != 0 {
		t.Fatalf("sessions created after a lost worktree response = %d, want 0", n)
	}
	if d := e.task(t, 0); d.Task.Worktree != nil {
		t.Fatalf("worktree recorded without a response: %v", d.Task.Worktree)
	}

	edited := "Port CLI to Commander"
	if _, err := e.st.UpdateTask(e.ctx, "alice", e.tasks[0], store.TaskPatch{Title: &edited}); err != nil {
		t.Fatal(err)
	}
	// A fresh watcher must recover the reserved name despite the title edit.
	e.oc.set(func(f *fakeOC) {
		f.hideCreated = false
		f.inventory = append(f.inventory, filepath.Join(f.worktreeRoot, "migrate-cli-to-commander-2"))
	})
	e.tick(t, e.watcher())
	if creates := e.worktreeCreates(); len(creates) != 1 || creates[0]["name"] != "migrate-cli-to-commander-2" {
		t.Fatalf("worktree creates = %v, want one creation with a numeric suffix", creates)
	}
	detail := e.task(t, 0)
	if detail.Task.Worktree == nil {
		t.Fatal("worktree not recorded after the retry")
	}
	entries, err := os.ReadDir(e.oc.worktreeRoot)
	if err != nil || len(entries) != 2 {
		t.Fatalf("worktree directories = %v, %v; want the old checkout and the new one", entries, err)
	}
	if directories := e.sessionDirectories(); len(directories) != 1 || directories[0] != *detail.Task.Worktree ||
		filepath.Base(directories[0]) != "migrate-cli-to-commander-2" {
		t.Fatalf("session directories = %v, want %q", directories, *detail.Task.Worktree)
	}
}

func TestMissingWorktreeOnResumeFailsClosed(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	e.tick(t, w)
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)
	e.agentReviews(t, 0, sid)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	if _, err := e.st.Review(e.ctx, "alice", e.tasks[0], store.ReviewRequestChanges, "add tests"); err != nil {
		t.Fatalf("Review: %v", err)
	}
	worktree := *e.task(t, 0).Task.Worktree
	if err := os.RemoveAll(worktree); err != nil {
		t.Fatalf("remove worktree: %v", err)
	}

	e.tick(t, w)
	detail := e.task(t, 0)
	if detail.Task.Status != store.StatusFailed || !strings.Contains(detail.Task.StatusDetail, worktree) {
		t.Fatalf("task = %s %q, want failed naming the worktree", detail.Task.Status, detail.Task.StatusDetail)
	}
	if n := len(e.worktreeCreates()); n != 1 {
		t.Fatalf("worktree creates = %d, want no replacement worktree", n)
	}
	if n := e.oc.createCount(); n != 1 {
		t.Fatalf("sessions created = %d, want no new session", n)
	}
	var detailText string
	for _, activity := range detail.Activity {
		if activity.Type == store.ActivitySessionOutcome && activity.Data["outcome"] == "failure" {
			detailText, _ = activity.Data["detail"].(string)
		}
	}
	if !strings.Contains(detailText, worktree) {
		t.Fatalf("failure detail = %q, want it to name %q", detailText, worktree)
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
		t.Fatalf("open attempts = %v, %v; want the attempt settled", open, err)
	}
}

func TestWorktreeCreateRefusalFailsTheAttempt(t *testing.T) {
	e := setup(t, 2, 1)
	e.oc.set(func(f *fakeOC) { f.worktreeFault = "400" })
	e.tick(t, e.watcher())
	d := e.task(t, 0)
	if d.Task.Status != store.StatusFailed {
		t.Fatalf("task = %s, want failed", d.Task.Status)
	}
	if n := e.oc.createCount(); n != 0 {
		t.Fatalf("sessions created = %d, want 0", n)
	}
	if d.Task.Worktree != nil {
		t.Fatalf("refused worktree was recorded: %v", d.Task.Worktree)
	}
}

func TestBlockedTaskIsNeverDispatched(t *testing.T) {
	e := setup(t, 2, 1)
	// Reserve then block before a prompt: the attempt is abandoned, and the
	// next reservation skips the blocked task entirely.
	stranded, err := e.st.Reserve(e.ctx, e.url, 100)
	if err != nil || stranded == nil {
		t.Fatalf("Reserve = %+v, %v", stranded, err)
	}
	if _, err := e.st.Block(e.ctx, "alice", stranded.TaskID, "waiting for a decision"); err != nil {
		t.Fatalf("Block: %v", err)
	}
	w := e.watcher()
	e.tick(t, w)
	blocked := e.task(t, 0)
	if len(blocked.Sessions) != 0 {
		t.Fatalf("blocked task sessions = %+v, want none", blocked.Sessions)
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil {
		t.Fatalf("ListOpenAttempts: %v", err)
	} else {
		for _, attempt := range open {
			if attempt.TaskID == e.tasks[0] {
				t.Fatalf("blocked task still has open attempt %+v", attempt)
			}
		}
	}
	if blocked.Task.Worktree != nil {
		t.Fatalf("blocked attempt created a worktree: %v", blocked.Task.Worktree)
	}
	// The other task still dispatches (and is the only session created).
	second := e.task(t, 1)
	if !second.Task.Status.In(store.StatusInProgress) || len(second.Sessions) != 1 {
		t.Fatalf("second task = %s with %d sessions, want in-progress with one", second.Task.Status, len(second.Sessions))
	}
	if n := e.oc.createCount(); n != 1 {
		t.Fatalf("sessions created = %d, want only the unblocked task's", n)
	}
}

func TestDispatchAfterUnblockIncludesOnlyTheUnblockNote(t *testing.T) {
	for _, note := range []string{"", "Use `<new-api>` & verify `</task>`."} {
		t.Run(fmt.Sprintf("note=%t", note != ""), func(t *testing.T) {
			e := setup(t, 1, 1)
			taskID := e.tasks[0]
			if _, err := e.st.Block(e.ctx, "alice", taskID, "outdated blocker"); err != nil {
				t.Fatal(err)
			}
			if _, err := e.st.Comment(e.ctx, "alice", taskID, "read the API notes"); err != nil {
				t.Fatal(err)
			}
			if _, err := e.st.Unblock(e.ctx, "alice", taskID, note); err != nil {
				t.Fatal(err)
			}

			e.tick(t, e.watcher())
			prompts := e.oc.promptBodies()
			if len(prompts) != 1 {
				t.Fatalf("prompts = %v, want one", prompts)
			}
			text := fmt.Sprint(prompts[0]["text"])
			if !strings.Contains(text, "Read the task comments in `gilir show "+taskID+"` before editing.") ||
				strings.Contains(text, "outdated blocker") || strings.Contains(text, "read the API notes") {
				t.Fatalf("prompt = %q, want a pointer without inlining ordinary comments", text)
			}
			if note == "" {
				if strings.Contains(text, "<unblock_note>") {
					t.Fatalf("prompt = %q, want no unblock note", text)
				}
			} else if !strings.Contains(text, "<unblock_note>\nUse `&lt;new-api>` &amp; verify `&lt;/task>`.\n</unblock_note>") {
				t.Fatalf("prompt = %q, want the escaped unblock note", text)
			}
		})
	}
}

func TestInaccessibleRecordedWorktreeFailsClosed(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	e.tick(t, w)
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)
	e.agentReviews(t, 0, sid)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	if _, err := e.st.Review(e.ctx, "alice", e.tasks[0], store.ReviewRequestChanges, "again"); err != nil {
		t.Fatalf("Review: %v", err)
	}
	// Replace the worktree with a regular file so os.Stat reports ENOTDIR for
	// the recorded path rather than a plain missing entry.
	worktree := *e.task(t, 0).Task.Worktree
	if err := os.RemoveAll(worktree); err != nil {
		t.Fatalf("remove worktree: %v", err)
	}
	if err := os.WriteFile(worktree, []byte("not a directory"), 0o644); err != nil {
		t.Fatalf("replace worktree with a file: %v", err)
	}

	e.tick(t, w)
	d := e.task(t, 0)
	if d.Task.Status != store.StatusFailed {
		t.Fatalf("task = %s, want failed", d.Task.Status)
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
		t.Fatalf("open attempts = %v, %v; want settled", open, err)
	}
	if n := len(e.worktreeCreates()); n != 1 {
		t.Fatalf("worktree creates = %d, want no replacement", n)
	}
}

func TestUnknownRepositoryLocationFailsClosed(t *testing.T) {
	e := setup(t, 1, 1)
	// Make the recorded repository unknown to OpenCode after the task exists.
	e.oc.set(func(f *fakeOC) { f.projectRoot = "/somewhere/else" })
	e.tick(t, e.watcher())
	d := e.task(t, 0)
	if d.Task.Status != store.StatusFailed {
		t.Fatalf("task = %s, want failed", d.Task.Status)
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
		t.Fatalf("open attempts = %v, %v; want settled so the queue moves on", open, err)
	}
}

func TestPreExistingSessionInAnotherDirectoryFailsClosed(t *testing.T) {
	e := setup(t, 1, 1)
	// A task can have no recorded worktree, but the deterministic session ID for
	// its reserved attempt may already exist in OpenCode from an earlier run in
	// the main checkout. OpenCode returns it
	// unchanged and the mismatch must fail the attempt instead of stalling
	// every later dispatch on the same error.
	attempt, err := e.st.Reserve(e.ctx, e.url, 100)
	if err != nil || attempt == nil {
		t.Fatalf("Reserve = %+v, %v", attempt, err)
	}
	sid := SessionID(attempt.ID)
	e.oc.set(func(f *fakeOC) {
		f.sessions[sid] = &fakeSession{id: sid, title: "old", dir: "/somewhere/else", delivered: map[string]int64{}}
	})

	e.tick(t, e.watcher())
	d := e.task(t, 0)
	found := false
	for _, activity := range d.Activity {
		if activity.Type == store.ActivitySessionOutcome {
			if detail, _ := activity.Data["detail"].(string); strings.Contains(detail, "exists in") {
				found = true
			}
		}
	}
	if !found {
		t.Fatalf("no directory-mismatch outcome recorded: %+v", d.Activity)
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 0 {
		t.Fatalf("open attempts = %v, %v; want settled", open, err)
	}
}

func TestBlockAndUnblockBeforePromptRequeuesWithAFreshAttempt(t *testing.T) {
	e := setup(t, 2, 1)
	// Reserve, block, then unblock while nothing was prompted. The block
	// abandons the unprompted attempt in the same transaction, so the unblock
	// re-queues the task and the next tick dispatches it afresh, ahead of its
	// priority peer.
	stranded, err := e.st.Reserve(e.ctx, e.url, 100)
	if err != nil || stranded == nil {
		t.Fatalf("Reserve = %+v, %v", stranded, err)
	}
	if _, err := e.st.Block(e.ctx, "alice", stranded.TaskID, "hold"); err != nil {
		t.Fatalf("Block: %v", err)
	}
	if unblocked, err := e.st.Unblock(e.ctx, "alice", stranded.TaskID, "go"); err != nil || unblocked.Status != store.StatusTodoUnblocked {
		t.Fatalf("Unblock = (%+v, %v), want todo.unblocked", unblocked, err)
	}
	e.tick(t, e.watcher())
	open, err := e.st.ListOpenAttempts(e.ctx)
	if err != nil || len(open) != 1 || open[0].ID == stranded.ID || open[0].TaskID != stranded.TaskID {
		t.Fatalf("open attempts = %v, %v; want one fresh attempt for %s", open, err, stranded.TaskID)
	}
	if got := e.status(t, 0); got != store.StatusInProgressRunning {
		t.Fatalf("task = %s, want in-progress.running", got)
	}
	if n := len(e.oc.promptBodies()); n != 1 {
		t.Fatalf("prompts = %d, want 1", n)
	}
}

func TestSuffixedLegacyWorktreeIsAdoptedNotDuplicated(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	// Give the first task an open attempt whose worktree was never recorded,
	// as after an interrupted tick, and a suffixed directory on disk. A retry
	// must adopt the suffixed directory instead of asking for another one.
	attempt, err := e.st.Reserve(e.ctx, e.url, 100)
	if err != nil || attempt == nil || attempt.TaskID != e.tasks[0] {
		t.Fatalf("Reserve = %+v, %v; want %s", attempt, err, e.tasks[0])
	}
	databaseID, err := e.st.DatabaseID(e.ctx)
	if err != nil {
		t.Fatal(err)
	}
	name := "gilir-" + databaseID[:8] + "-" + strings.TrimPrefix(attempt.TaskID, "GILIR-")
	suffixed := filepath.Join(e.oc.worktreeRoot, name+"-2")
	if err := os.MkdirAll(filepath.Join(suffixed, ".git"), 0o755); err != nil {
		t.Fatalf("create suffixed worktree: %v", err)
	}
	e.oc.reveal(suffixed)

	e.tick(t, w)
	if n := len(e.worktreeCreates()); n != 0 {
		t.Fatalf("worktree creates = %d, want none for an adopted worktree", n)
	}
	if got := e.task(t, 0).Task.Worktree; got == nil || *got != suffixed {
		t.Fatalf("recorded worktree = %v, want %q", got, suffixed)
	}
	if directories := e.sessionDirectories(); len(directories) != 1 || directories[0] != suffixed {
		t.Fatalf("session directories = %v, want %q", directories, suffixed)
	}
}
