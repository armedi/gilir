// Package watcher is Gilir's passive queue scheduler. Each tick it observes
// one OpenCode server, reconciles open dispatch attempts against it, and then
// bootstraps at most one task with its brief when capacity allows.
//
// An attempt is observed as a whole session tree: the root session Gilir
// created plus every descendant (subagents) found through parentID, the
// background shells running in the task worktree, and the forms and
// permission requests its sessions wait on. The observation drives the task
// state machine in the store: running work keeps a task in-progress.running,
// a quiet tree settles for SettleTimeout before it counts as idle, and a task
// that waits on a person for WaitTimeout is blocked so its slot is released.
// Only an explicit status change by the agent or a person moves a task to
// in-review.
//
// The watcher is a strictly passive observer of running sessions: it only
// reads them, and never stops, aborts, interrupts, prompts or otherwise
// steers one; the only writes it sends create the worktree, session and
// first prompt of a new attempt. It fails closed: when OpenCode state cannot
// be read or understood, it dispatches nothing.
package watcher

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/armedi/gilir/internal/opencode"
	"github.com/armedi/gilir/internal/store"
)

// Interval is the pause between ticks in Run.
const Interval = time.Second

const (
	// SettleTimeout is how long a quiet session tree stays in
	// in-progress.settling before it counts as idle. It bridges the gap between
	// a subagent or background shell finishing and its parent waking up.
	SettleTimeout = 10 * time.Second
	// WaitTimeout is how long a task may wait for a person (a pending form or
	// permission, or an idle session that never moved the task to review)
	// before it is blocked and its slot is released. The session is left
	// running and is never interrupted.
	WaitTimeout = 15 * time.Minute
)

// Connection resolves the OpenCode client for one tick. Failed is called with
// a tick error: it reports that credentials or the endpoint were refreshed, so
// the tick should be retried immediately. Redact removes secrets from text.
// *opencode.Connector implements it.
type Connection interface {
	Client(ctx context.Context) (*opencode.Client, string, error)
	Failed(err error) bool
	Redact(text string) string
}

// Snapshot is the watcher's latest view for the service. Occupied is the
// number of dispatch slots held by Gilir's own open attempts in this database,
// the value max_concurrency is compared with; OpenCode sessions Gilir never
// linked to a task never count. A linked session a person resumes by hand is
// re-attached as a fresh open attempt, so it counts like any other and may
// push Occupied past max_concurrency. It is nil when the last tick could not
// establish it. Error is the last tick's error, already redacted and phrased
// for humans. Revision advances only when Occupied or Error changes.
type Snapshot struct {
	Occupied *int
	Error    string
	Revision uint64
	Changed  <-chan struct{}
}

// Watcher schedules queued tasks onto one OpenCode server. Run one instance
// per database; cross-process exclusion is the caller's job.
type Watcher struct {
	store *store.Store
	conn  Connection

	tickMu sync.Mutex
	// uncertain holds attempts whose prompt submission had no definitive
	// answer and has not been observed since. They keep their slot.
	uncertain map[string]bool

	// now is the clock the settle and wait timers are measured with.
	now func() time.Time

	mu      sync.Mutex
	snap    Snapshot
	changed chan struct{}
}

// New returns a watcher that always dispatches to the server at serverURL
// through oc. It is the fixed-endpoint form of NewWithConnection.
func New(st *store.Store, oc *opencode.Client, serverURL string) *Watcher {
	return NewWithConnection(st, fixedConnection{oc: oc, serverURL: serverURL})
}

// NewWithConnection returns a watcher that resolves its client every tick,
// so it can follow a managed OpenCode service that stops, starts or rotates
// its password.
func NewWithConnection(st *store.Store, conn Connection) *Watcher {
	return &Watcher{
		store:     st,
		conn:      conn,
		uncertain: map[string]bool{},
		now:       time.Now,
		snap:      Snapshot{Error: "not yet polled"},
		changed:   make(chan struct{}),
	}
}

type fixedConnection struct {
	oc        *opencode.Client
	serverURL string
}

func (f fixedConnection) Client(context.Context) (*opencode.Client, string, error) {
	return f.oc, f.serverURL, nil
}

func (f fixedConnection) Failed(error) bool      { return false }
func (f fixedConnection) Redact(s string) string { return s }

// Snapshot returns the result of the most recent tick.
func (w *Watcher) Snapshot() Snapshot {
	w.mu.Lock()
	defer w.mu.Unlock()
	s := w.snap
	s.Changed = w.changed
	if s.Occupied != nil {
		n := *s.Occupied
		s.Occupied = &n
	}
	return s
}

// Run ticks immediately and then every Interval until ctx is done. Tick
// errors are reported through Snapshot.
func (w *Watcher) Run(ctx context.Context) {
	t := time.NewTicker(Interval)
	defer t.Stop()
	for {
		_ = w.Tick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Tick runs one reconcile-and-dispatch pass and records its Snapshot. When a
// tick fails because OpenCode credentials or the endpoint changed, discovery
// is refreshed and the tick is retried once with the new client.
func (w *Watcher) Tick(ctx context.Context) error {
	w.tickMu.Lock()
	defer w.tickMu.Unlock()
	view, err := w.tick(ctx)
	if err != nil && w.conn.Failed(err) {
		view, err = w.tick(ctx)
	}
	next := Snapshot{Occupied: &view.occupied}
	if err != nil {
		message := w.conn.Redact(opencode.Describe(err))
		next = Snapshot{Error: message}
		err = errors.New(message)
	}

	w.mu.Lock()
	defer w.mu.Unlock()
	before, after := w.snap.Occupied, next.Occupied
	if w.snap.Error != next.Error || (before == nil) != (after == nil) ||
		(before != nil && after != nil && *before != *after) {
		next.Revision = w.snap.Revision + 1
		w.snap = next
		close(w.changed)
		w.changed = make(chan struct{})
	}
	return err
}

type state int

const (
	finished   state = iota // attempt resolved this tick
	occupying               // holds a dispatch slot
	parked                  // open but holds no slot (timed out or quiet)
	unprompted              // no prompt accepted; a bootstrap candidate
)

// tickView is what one tick observed and settled, reported through Snapshot.
type tickView struct {
	// occupied is the number of dispatch slots in use, the value compared
	// with max_concurrency.
	occupied int
}

func (w *Watcher) tick(ctx context.Context) (tickView, error) {
	oc, serverURL, err := w.conn.Client(ctx)
	if err != nil {
		return tickView{}, err
	}
	pid, err := oc.ServerPID(ctx)
	if err != nil {
		return tickView{}, err
	}
	trees, sessions, err := oc.ActiveTrees(ctx)
	if err != nil {
		return tickView{}, err
	}
	attempts, err := w.store.ListOpenAttempts(ctx)
	if err != nil {
		return tickView{}, err
	}
	for _, a := range attempts {
		if a.ServerURL != serverURL {
			return tickView{}, fmt.Errorf("watcher: attempt %s for task %s belongs to OpenCode server %s, not %s", a.ID, a.TaskID, a.ServerURL, serverURL)
		}
	}

	// Pass 1: observe every attempt, drive its task state machine and settle
	// outcomes. Nothing is sent to OpenCode. Only Gilir's own open attempts
	// take slots, counted by their state. A linked session a person resumes by
	// hand is re-attached here as a fresh open attempt, so it takes a slot like
	// any other; OpenCode sessions not linked to a Gilir task never do.
	occupied := 0
	var candidates []store.DispatchAttempt
	for _, a := range attempts {
		st, err := w.observe(ctx, oc, a, trees, sessions, pid)
		if err != nil {
			return tickView{}, err
		}
		// An attempt whose prompt was never confirmed still holds a slot when
		// its own session tree is already active, even if the link was not
		// persisted before the session started. bootstrap skips such a tree,
		// so this is the only place its slot is counted.
		if st == occupying || st == unprompted && (w.uncertain[a.ID] || busy(trees, SessionID(a.ID))) {
			occupied++
		}
		if st == unprompted {
			candidates = append(candidates, a)
		}
	}

	// Re-attach tasks whose linked OpenCode sessions are active again. This
	// runs before Pass 2 and while paused: pausing stops new dispatch, not
	// observation. Each new attempt is observed here so its slot (or an
	// immediate waiting.input) is counted before capacity is checked.
	resumed, err := w.reattach(ctx, attempts, trees, pid, serverURL)
	if err != nil {
		return tickView{}, err
	}
	for _, a := range resumed {
		st, err := w.observe(ctx, oc, a, trees, sessions, pid)
		if err != nil {
			return tickView{}, err
		}
		if st == occupying {
			occupied++
		}
		if st == unprompted {
			candidates = append(candidates, a)
		}
	}

	// Pass 2: with every slot counted, bootstrap the oldest candidate, or
	// reserve a fresh task when no candidate remains.
	view := tickView{occupied: occupied}
	settings, err := w.store.QueueSettings(ctx)
	if err != nil || settings.Paused {
		return view, err
	}
	// A candidate blocked by capacity is skipped, so a later uncertain one
	// that already owns its slot can still retry its message ID.
	blocked := false
	for _, a := range candidates {
		others := occupied
		retried := w.uncertain[a.ID]
		if retried {
			others-- // its own slot is already counted
		}
		if others >= settings.MaxConcurrency {
			blocked = true
			continue
		}
		done, err := w.bootstrap(ctx, oc, a, others, trees)
		if err != nil || !done {
			// A retry keeps the slot it already held; a fresh admission is
			// counted from the next tick, as before.
			view.occupied = others
			if retried {
				view.occupied = occupied
			}
			return view, err
		}
		occupied = others
	}
	if blocked || occupied >= settings.MaxConcurrency {
		view.occupied = occupied
		return view, nil
	}
	a, err := w.store.Reserve(ctx, serverURL, pid)
	if err != nil || a == nil {
		view.occupied = occupied
		return view, err
	}
	_, err = w.bootstrap(ctx, oc, *a, occupied, trees)
	view.occupied = occupied
	return view, err
}

// SessionID is the deterministic OpenCode session ID for an attempt.
func SessionID(attemptID string) string { return "ses_gilir_" + attemptID }

// reattach re-attaches tasks whose linked sessions are active again. Active
// root session IDs already owned by an open attempt are excluded, so a running
// attempt is never re-linked; the rest are handed to the store, which decides
// which tasks may move (a manual block and runtime states never do) and opens a
// fresh reserved attempt for each. The newly opened attempts are returned so
// the same tick observes them.
func (w *Watcher) reattach(ctx context.Context, attempts []store.DispatchAttempt, trees map[string][]string, pid int64, serverURL string) ([]store.DispatchAttempt, error) {
	owned := make(map[string]bool, len(attempts))
	for _, a := range attempts {
		if a.SessionID != nil {
			owned[*a.SessionID] = true
		}
	}
	active := make([]string, 0, len(trees))
	for root := range trees {
		if !owned[root] {
			active = append(active, root)
		}
	}
	if len(active) == 0 {
		return nil, nil
	}
	slices.Sort(active)
	return w.store.ResumeSessions(ctx, serverURL, pid, active, w.now())
}

// MessageID is the deterministic bootstrap prompt ID for an attempt.
func MessageID(attemptID string) string { return "msg_gilir_" + attemptID }

// treeWork is what an attempt's session tree and worktree are doing now.
type treeWork struct {
	// active lists the running sessions of the tree.
	active []string
	// busy reports work that is not waiting on a person: a running shell in
	// the worktree, an undelivered inbox item, or an active session that is
	// not (and does not wait on a descendant that is) asking for input.
	busy bool
	// waitingFor describes pending forms and permissions in the tree, or is
	// empty when nothing waits on a person.
	waitingFor string
}

// observe classifies one open attempt, drives its task through the state
// machine and terminalizes it when OpenCode shows a durable outcome. Any read
// it cannot interpret is returned as an error. It never writes to OpenCode.
func (w *Watcher) observe(ctx context.Context, oc *opencode.Client, a store.DispatchAttempt, trees map[string][]string, sessions map[string]opencode.Session, pid int64) (state, error) {
	if a.SessionID == nil {
		// Bootstrap order is create, link, prompt: unlinked means unprompted.
		return w.unprompted(ctx, a, pid)
	}
	sid := *a.SessionID
	if !strings.HasPrefix(sid, "ses") {
		return 0, fmt.Errorf("watcher: attempt %s is linked to unexpected session %s", a.ID, sid)
	}
	// A resumed attempt is linked to a session a person continued by hand, not
	// to the deterministic session Gilir would have created for it, so it has
	// no bootstrap prompt to look for.
	resumed := sid != SessionID(a.ID)

	missing := func() (state, error) {
		// A worktree shell can outlive its session. If one is still running
		// under the attempt, the work is not over: keep the slot until it ends
		// rather than failing the task out from under it.
		if w.shellsRunning(ctx, oc, a) {
			return occupying, nil
		}
		return finished, w.finish(ctx, a, store.OutcomeFailure, "OpenCode session "+sid+" no longer exists")
	}
	inbox, err := oc.Inbox(ctx, sid)
	if opencode.IsSessionNotFound(err) {
		return missing()
	}
	if err != nil {
		return 0, err
	}
	var deliveredAt int64
	delivered := false
	if resumed {
		// The person's session was prompted by the attempt that created it.
		delivered = true
	} else {
		mid := MessageID(a.ID)
		queued := slices.Contains(inbox, mid)
		if !queued {
			deliveredAt, err = oc.MessageCreatedAt(ctx, sid, mid)
			switch {
			case err == nil:
				delivered = true
			case opencode.IsSessionNotFound(err):
				return missing()
			case !opencode.IsMessageNotFound(err):
				return 0, err
			}
		}
		if !queued && !delivered {
			s, ok := sessions[sid]
			if !ok {
				var getErr error
				s, getErr = oc.Get(ctx, sid)
				if opencode.IsSessionNotFound(getErr) {
					return missing()
				}
				if getErr != nil {
					return 0, getErr
				}
				sessions[sid] = s
			}
			switch {
			case len(trees[sid]) > 0:
				// Running without our prompt: it takes a slot but is not ours yet.
				return occupying, nil
			case s.Outcome == "failed" || s.Outcome == "interrupted":
				// A run that ended before the bootstrap was delivered can only fail.
				return finished, w.finish(ctx, a, store.OutcomeFailure,
					"OpenCode session "+s.Outcome+" before the task prompt was delivered")
			}
			return w.unprompted(ctx, a, pid)
		}
	}
	s, ok := sessions[sid]
	if !ok {
		var getErr error
		s, getErr = oc.Get(ctx, sid)
		if opencode.IsSessionNotFound(getErr) {
			return missing()
		}
		if getErr != nil {
			return 0, getErr
		}
		sessions[sid] = s
	}
	delete(w.uncertain, a.ID)

	t := taskState{status: a.TaskStatus, since: a.TaskStatusSince}
	if t.status == store.StatusInProgressStarting {
		if err := w.transition(ctx, a, &t, store.TriggerPromptAccepted, ""); err != nil {
			return 0, err
		}
	}

	work, err := w.treeWork(ctx, oc, a, s, trees[sid], sessions)
	if err != nil {
		return 0, err
	}
	// A queued item is work the server will deliver, unless the server
	// restarted under it: then only a running tree proves the run goes on.
	work.busy = work.busy || len(inbox) > 0 && a.ServerPID == pid
	pending := work.waitingFor != ""
	// A resumed session was already prompted by the attempt that created it,
	// so it is never an undelivered bootstrap.
	ranAfterPrompt := resumed || !delivered || s.IdleAt >= deliveredAt
	elapsed := w.now().Sub(t.since)

	switch {
	case !work.busy && len(work.active) == 0 && ranAfterPrompt && (s.Outcome == "failed" || s.Outcome == "interrupted"):
		// A failed or interrupted run is terminal even if it left a question
		// or permission behind: the task is failed, not waiting on a person.
		// An active tree means someone continued the session after that
		// outcome, so the old outcome is stale and must not fail the task
		// again; the pending or busy case below owns it.
		return finished, w.finish(ctx, a, store.OutcomeFailure, "OpenCode session "+s.Outcome)

	case work.busy:
		if t.status == store.StatusInProgressSettling || t.status.In(store.StatusWaiting) || t.status.In(store.StatusBlockedTimeout) {
			err = w.transition(ctx, a, &t, store.TriggerTreeActive, "")
		}

	case a.ServerPID != pid:
		// The server changed under this attempt and nothing in its tree is
		// running: the run is gone. This must be settled before a leftover
		// question, permission or recorded success is read as progress.
		return finished, w.finish(ctx, a, store.OutcomeFailure,
			fmt.Sprintf("OpenCode server restarted (pid %d -> %d) and the session is not running", a.ServerPID, pid))

	case pending:
		switch t.status {
		case store.StatusInProgressRunning, store.StatusInProgressSettling,
			store.StatusWaitingIdle, store.StatusBlockedTimeoutIdle:
			// Enter the input subtype first. Its wait is measured from the
			// waiting superstate, so the deadline is applied below once the
			// task is waiting.input; a running or settling task has no waiting
			// clock to expire and must never be timed out from here.
			err = w.transition(ctx, a, &t, store.TriggerPendingInput, work.waitingFor)
		case store.StatusWaitingInput:
			if elapsed >= WaitTimeout {
				err = w.transition(ctx, a, &t, store.TriggerWaitTimeout, work.waitingFor)
			}
		}

	case delivered && s.Outcome == "succeeded" && s.IdleAt >= deliveredAt:
		switch {
		case !t.status.SchedulerOwned():
			// The task already left the run: the agent moved it to review or
			// blocked it, or a person moved it. The session is done, but only
			// close the attempt if the task is still where it was observed: an
			// Unblock can move a quiet blocked.manual task back into a runtime
			// state between that observation and this write, and closing the
			// attempt then would strand a running task with no attempt.
			closed, err := w.store.FinishAttemptLeavingTask(ctx, a.ID, store.OutcomeSuccess,
				"OpenCode session finished", t.status)
			if err != nil {
				return 0, err
			}
			if !closed {
				return parked, nil
			}
			delete(w.uncertain, a.ID)
			return finished, nil
		case t.status == store.StatusWaitingInput && elapsed >= WaitTimeout:
			// The shared waiting clock already expired: block instead of
			// merely switching subtype, so alternating input and idle cannot
			// keep the task alive forever.
			err = w.transition(ctx, a, &t, store.TriggerWaitTimeout, "")
		case t.status == store.StatusInProgressRunning, t.status == store.StatusWaitingInput,
			t.status == store.StatusBlockedTimeoutInput:
			err = w.transition(ctx, a, &t, store.TriggerTreeQuiet, "")
		case t.status == store.StatusInProgressSettling && elapsed >= SettleTimeout:
			err = w.transition(ctx, a, &t, store.TriggerSettleElapsed, store.DetailWaitingIdle)
		case t.status == store.StatusWaitingIdle && elapsed >= WaitTimeout:
			err = w.transition(ctx, a, &t, store.TriggerWaitTimeout, "")
		}
	}
	if err != nil {
		return 0, err
	}

	switch {
	case t.status.HoldsSlot():
		return occupying, nil
	case t.status.In(store.StatusBlockedTimeout):
		// A timed-out wait never holds a slot, even while OpenCode still
		// lists its paused session as active.
		return parked, nil
	case !t.status.SchedulerOwned() && !t.status.In(store.StatusBlocked):
		// The task left the run entirely (review, done, backlog, todo). A live
		// session here is a person's own work on a task Gilir no longer
		// schedules, so it must not keep occupying a slot. blocked.manual is
		// excluded on purpose: a manual block whose session still runs holds
		// its slot until that session goes quiet.
		return parked, nil
	case len(work.active) > 0 || work.busy:
		return occupying, nil
	}
	return parked, nil
}

// shellsRunning reports whether a background shell still runs in the attempt's
// worktree. It is a cheap, conservative probe used when the root session has
// vanished: an unreadable directory with shells unknown counts as running so a
// live command is never cut off by a task failure.
func (w *Watcher) shellsRunning(ctx context.Context, oc *opencode.Client, a store.DispatchAttempt) bool {
	directory := a.Worktree
	if directory == "" {
		return false
	}
	shells, err := oc.RunningShells(ctx, directory)
	if err != nil {
		return true
	}
	return len(shells) > 0
}

// taskState is the observed task state an observation pass works on.
type taskState struct {
	status store.Status
	since  time.Time
}

// transition fires a scheduler trigger and folds the result into t. A trigger
// the machine refuses because a person moved the task since it was read is not
// an error: the flow follows the task's current state, which the store returns
// with the conflict.
func (w *Watcher) transition(ctx context.Context, a store.DispatchAttempt, t *taskState, trigger store.Trigger, detail string) error {
	task, _, err := w.store.TransitionAttempt(ctx, a.ID, trigger, detail, w.now())
	if errors.Is(err, store.ErrConflict) {
		// Reload the task so slot accounting uses what is persisted now, not
		// the state this pass observed before a concurrent move.
		detail, showErr := w.store.Show(ctx, a.TaskID)
		if showErr != nil {
			return showErr
		}
		t.status, t.since = detail.Task.Status, detail.Task.StatusSince
		return nil
	}
	if err != nil {
		return err
	}
	t.status, t.since = task.Status, task.StatusSince
	return nil
}

// treeWork reads what the attempt's session tree is doing in its worktree:
// running shells, and the pending forms and permissions owned by sessions of
// this tree. Items owned by other trees in the same directory are ignored.
func (w *Watcher) treeWork(ctx context.Context, oc *opencode.Client, a store.DispatchAttempt, s opencode.Session, active []string, sessions map[string]opencode.Session) (treeWork, error) {
	work := treeWork{active: active}
	directory := a.Worktree
	if directory == "" {
		directory = s.Directory
	}
	sid := s.ID
	shells, err := oc.RunningShells(ctx, directory)
	if err != nil {
		return work, err
	}
	forms, err := oc.LocationForms(ctx, directory)
	if err != nil {
		return work, err
	}
	permissions, err := oc.LocationPermissions(ctx, directory)
	if err != nil {
		return work, err
	}

	inTree := func(sessionID string) (bool, error) {
		root, err := oc.SessionRoot(ctx, sessionID, sessions)
		if opencode.IsSessionNotFound(err) {
			return false, nil
		}
		return root == sid, err
	}
	var waiting []string
	asking := map[string]bool{}
	for _, form := range forms {
		ok, err := inTree(form.SessionID)
		if err != nil {
			return work, err
		}
		if ok {
			waiting = append(waiting, "question: "+orUntitled(form.Title))
			asking[form.SessionID] = true
		}
	}
	for _, permission := range permissions {
		ok, err := inTree(permission.SessionID)
		if err != nil {
			return work, err
		}
		if ok {
			what := permission.Action
			if len(permission.Resources) > 0 {
				what += " " + strings.Join(permission.Resources, ", ")
			}
			waiting = append(waiting, "permission: "+what)
			asking[permission.SessionID] = true
		}
	}
	if len(waiting) > 0 {
		work.waitingFor = "Waiting on " + waiting[0]
		if len(waiting) > 1 {
			work.waitingFor += fmt.Sprintf(" (and %d more)", len(waiting)-1)
		}
	}

	// A session asking for input, and every ancestor waiting on it, is not
	// working; anything else active in the tree is.
	blocked := map[string]bool{}
	for id := range asking {
		for current, depth := id, 0; current != "" && depth < 64 && !blocked[current]; depth++ {
			blocked[current] = true
			current = sessions[current].ParentID
		}
	}
	work.busy = len(shells) > 0
	for _, id := range active {
		if !blocked[id] {
			work.busy = true
		}
	}
	return work, nil
}

func orUntitled(title string) string {
	if strings.TrimSpace(title) == "" {
		return "untitled"
	}
	return title
}

// unprompted keeps an attempt with no accepted prompt as a candidate, unless
// it was reserved against an earlier server process. That is settled now,
// even while paused or full: abandoned if the task was moved away, otherwise
// a visible failure the user can retry by moving the task back to todo.
func (w *Watcher) unprompted(ctx context.Context, a store.DispatchAttempt, pid int64) (state, error) {
	if a.ServerPID == pid {
		return unprompted, nil
	}
	if stale, err := w.abandonIfMoved(ctx, a); stale || err != nil {
		return finished, err
	}
	return finished, w.finish(ctx, a, store.OutcomeFailure,
		fmt.Sprintf("OpenCode server restarted (pid %d -> %d) before the task prompt was sent; move the task to todo to retry", a.ServerPID, pid))
}

// bootstrap creates, links and prompts an attempt with no accepted prompt,
// given the slots occupied by everything else. The session runs in the task's
// worktree: a recorded directory is reused and its absence fails the attempt
// closed. The reserved worktree name and deterministic session and message IDs
// let retries recover prior work. done reports that the attempt was resolved
// without sending, so the caller may move on to the next one.
func (w *Watcher) bootstrap(ctx context.Context, oc *opencode.Client, a store.DispatchAttempt, others int, trees map[string][]string) (done bool, err error) {
	sid, mid := SessionID(a.ID), MessageID(a.ID)
	if proceed, done, err := w.ready(ctx, a, others); !proceed {
		return done, err
	}
	if busy(trees, sid) {
		// Someone started the session (or OpenCode recovered it) before the
		// prompt was sent. Never send a new message into a running session:
		// the next tick observes it and follows the run instead. Report it as
		// resolved so the caller stops considering it, but the attempt stays
		// open and its own slot is counted by the observation pass.
		return true, nil
	}
	worktree, done, err := w.worktree(ctx, oc, a)
	if err != nil && w.closedMeanwhile(ctx, a, err) {
		return true, nil
	}
	if done || err != nil {
		return done, err
	}
	if _, err := oc.Create(ctx, sid, fmt.Sprintf("Gilir task %s", a.TaskID), worktree); err != nil {
		if diff := opencode.SessionDirectoryMismatch(err); diff != "" {
			// A pre-existing session from a different directory cannot serve
			// this attempt. Fail it closed instead of stalling the queue.
			return true, w.finish(ctx, a, store.OutcomeFailure,
				fmt.Sprintf("OpenCode session %s exists in %q, not the task worktree %q; "+
					"delete the session or recreate the task", sid, diff, worktree))
		}
		return w.rejected(ctx, a, "create session", err)
	}
	if err := w.store.LinkSession(ctx, a.ID, sid, oc.Link(sid), worktree); err != nil {
		if w.closedMeanwhile(ctx, a, err) {
			return true, nil
		}
		return false, err
	}
	detail, err := w.store.Show(ctx, a.TaskID)
	if err != nil {
		return false, err
	}
	if proceed, done, err := w.ready(ctx, a, others); !proceed {
		return done, err
	}
	// Recheck just before sending: the session may have started while the
	// worktree was prepared. A running session must never be prompted. This
	// reads the server again because minutes may have passed.
	if w.running(ctx, oc, sid) {
		return true, nil
	}
	// Claim the prompt before sending it. A concurrent block, move or another
	// tick that already claimed it must win: sending a second prompt into a
	// session the task no longer owns would steer someone else's run.
	claimed, err := w.store.ClaimPrompt(ctx, a.ID)
	if err != nil {
		return false, err
	}
	if !claimed {
		return true, nil
	}
	release := func() {
		// The prompt definitely did not reach OpenCode, so the claim can be
		// given back for a later retry.
		_ = w.store.ReleasePrompt(ctx, a.ID)
	}
	if err := oc.Prompt(ctx, sid, mid, dispatchPrompt(detail, a.ID)); err != nil {
		// The prompt ID is deterministic and resending it returns the original
		// message, so a retry is safe. Release the claim so the next tick can
		// retry; a concurrent block may then take the attempt instead, which is
		// correct because nothing was accepted.
		release()
		done, err := w.rejected(ctx, a, "send prompt", err)
		if !done {
			// No definitive answer: hold the slot until the same message ID
			// is observed or resent.
			w.uncertain[a.ID] = true
		}
		return done, err
	}
	delete(w.uncertain, a.ID)
	// OpenCode accepted the message: the run has started from Gilir's side.
	t := taskState{status: a.TaskStatus}
	return false, w.transition(ctx, a, &t, store.TriggerPromptAccepted, "")
}

// worktree returns the directory the attempt must run in. A task that already
// recorded a worktree reuses it and fails closed when it disappeared, because
// silently creating another one would abandon whatever the agent left there.
// Otherwise it reserves a title-based name before creation and records the
// directory before creating the session.
func (w *Watcher) worktree(ctx context.Context, oc *opencode.Client, a store.DispatchAttempt) (directory string, done bool, err error) {
	if a.Worktree != "" {
		switch info, err := os.Stat(a.Worktree); {
		case err == nil && info.IsDir():
			return a.Worktree, false, nil
		case err != nil:
			// A recorded worktree that cannot be reached is a permanent,
			// task-specific failure: fail it closed instead of holding the
			// attempt (and its slot) forever.
			return "", true, w.finish(ctx, a, store.OutcomeFailure,
				"task worktree "+a.Worktree+" is not accessible ("+err.Error()+"); restore it with "+
					"`git -C "+a.RepoPath+" worktree add --detach "+a.Worktree+"` or recreate the task")
		default:
			return "", true, w.finish(ctx, a, store.OutcomeFailure,
				"task worktree "+a.Worktree+" is no longer a directory; restore it or recreate the task")
		}
	}

	projectID, err := oc.ProjectID(ctx, a.RepoPath)
	if err != nil {
		// An unknown location is a permanent failure for this task: without a
		// project there is no worktree to create.
		if opencode.IsNotFound(err) {
			return "", true, w.finish(ctx, a, store.OutcomeFailure,
				"OpenCode does not know repository "+a.RepoPath+"; re-add it to a running OpenCode server")
		}
		return "", false, err
	}
	worktrees, err := oc.ListWorktrees(ctx, projectID)
	if err != nil {
		return "", false, err
	}
	directories := make([]string, 0, len(worktrees))
	for _, candidate := range worktrees {
		directories = append(directories, candidate.Directory)
	}
	name, reserved, err := w.store.ReserveWorktreeName(ctx, a.ID, projectID, directories)
	if err != nil {
		return "", false, err
	}
	if !reserved {
		// A create sent by an older Gilir may have succeeded before the
		// directory was recorded. Recover it using the old naming scheme.
		legacy, err := w.legacyWorktreeName(ctx, a)
		if err != nil {
			return "", false, err
		}
		for _, candidate := range directories {
			if candidate != a.RepoPath && matchesLegacyWorktreeName(filepath.Base(candidate), legacy) {
				directory, err := w.store.SetTaskWorktree(ctx, a.ID, candidate)
				return directory, false, err
			}
		}
	} else {
		var recovered string
		for _, candidate := range directories {
			if candidate == a.RepoPath || filepath.Base(candidate) != name {
				continue
			}
			if recovered != "" && recovered != candidate {
				return "", true, w.finish(ctx, a, store.OutcomeFailure,
					fmt.Sprintf("multiple OpenCode worktrees are named %q; resolve the duplicate before retrying", name))
			}
			recovered = candidate
		}
		if recovered != "" {
			directory, err := w.store.SetTaskWorktree(ctx, a.ID, recovered)
			return directory, false, err
		}
	}

	created, err := oc.CreateWorktreeFrom(ctx, projectID, a.RepoPath, name)
	if err != nil {
		done, err := w.rejected(ctx, a, "create worktree", err)
		return "", done, err
	}
	// Persist before the session exists so a retry reuses this directory.
	if _, err := w.store.SetTaskWorktree(ctx, a.ID, created.Directory); err != nil {
		return "", false, err
	}
	return created.Directory, false, nil
}

// matchesLegacyWorktreeName recognizes a legacy worktree name and OpenCode's numeric
// suffix on it. New worktrees recover only by the exact name they reserved.
func matchesLegacyWorktreeName(base, name string) bool {
	if base == name {
		return true
	}
	suffix := strings.TrimPrefix(base, name+"-")
	if suffix == base {
		return false
	}
	n, err := strconv.Atoi(suffix)
	return err == nil && n >= 2 && strconv.Itoa(n) == suffix
}

// legacyWorktreeName reconstructs the name used before names were reserved.
func (w *Watcher) legacyWorktreeName(ctx context.Context, a store.DispatchAttempt) (string, error) {
	databaseID, err := w.store.DatabaseID(ctx)
	if err != nil {
		return "", err
	}
	if len(databaseID) > 8 {
		databaseID = databaseID[:8]
	}
	return "gilir-" + databaseID + "-" + strings.TrimPrefix(a.TaskID, "GILIR-"), nil
}

// ready rereads state just before unprompted work. A task that left the run is
// abandoned; a paused or full queue holds without progress.
func (w *Watcher) ready(ctx context.Context, a store.DispatchAttempt, others int) (proceed, done bool, err error) {
	if stale, err := w.abandonIfMoved(ctx, a); stale || err != nil {
		return false, stale, err
	}
	settings, err := w.store.QueueSettings(ctx)
	if err != nil {
		return false, false, err
	}
	return !settings.Paused && others < settings.MaxConcurrency, false, nil
}

// busy reports whether this tick observed a running tree for sid.
func busy(trees map[string][]string, sid string) bool {
	_, active := trees[sid]
	return active
}

// running reports whether a session tree for sid is active on the server now. A
// bootstrap must never send a prompt into a tree that is already working: that
// would steer a run Gilir does not own. A session the server does not know is
// not running, and an unreadable server is treated as running so the attempt
// waits rather than guessing.
func (w *Watcher) running(ctx context.Context, oc *opencode.Client, sid string) bool {
	trees, _, err := oc.ActiveTrees(ctx)
	if err != nil {
		return true
	}
	return busy(trees, sid)
}

// closedMeanwhile reports whether err is a store conflict because the attempt
// was finished while it was being bootstrapped, as when a person moves an
// unprompted task back to the queue and the store abandons its attempt. The
// attempt is then simply done; nothing was prompted.
func (w *Watcher) closedMeanwhile(ctx context.Context, a store.DispatchAttempt, err error) bool {
	if !errors.Is(err, store.ErrConflict) {
		return false
	}
	open, listErr := w.store.ListOpenAttempts(ctx)
	if listErr != nil {
		return false
	}
	return !slices.ContainsFunc(open, func(o store.DispatchAttempt) bool { return o.ID == a.ID })
}

// abandonIfMoved finishes an unprompted attempt as abandoned when its task
// left the run (moved back to the queue, blocked, reviewed) before a prompt was
// sent, in one transaction with that check so it cannot race a concurrent
// move. A task that left the run must not start a new one.
func (w *Watcher) abandonIfMoved(ctx context.Context, a store.DispatchAttempt) (bool, error) {
	return w.store.AbandonAttemptBeforePrompt(ctx, a.ID)
}

// rejected fails the attempt when OpenCode definitively refused a request
// with a 4xx response. Timeouts stay uncertain and auth or rate-limit
// refusals fail closed; anything else is left pending.
func (w *Watcher) rejected(ctx context.Context, a store.DispatchAttempt, op string, err error) (done bool, _ error) {
	var se *opencode.StatusError
	if errors.As(err, &se) && definitive(se.StatusCode) {
		return true, w.finish(ctx, a, store.OutcomeFailure, "OpenCode rejected "+op+": "+se.Error())
	}
	return false, err
}

func definitive(code int) bool {
	switch code {
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusRequestTimeout, http.StatusTooManyRequests:
		return false
	}
	return code >= http.StatusBadRequest && code < http.StatusInternalServerError
}

func (w *Watcher) finish(ctx context.Context, a store.DispatchAttempt, outcome store.AttemptOutcome, detail string) error {
	delete(w.uncertain, a.ID)
	return w.store.FinishAttempt(ctx, a.ID, outcome, detail)
}
