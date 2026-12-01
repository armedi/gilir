package watcher

import (
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/armedi/gilir/internal/store"
)

// dispatched starts task 0 on a one-slot queue and delivers its prompt, so its
// session is running. It returns the session ID.
func dispatched(t *testing.T, e *env, w *Watcher) string {
	t.Helper()
	e.tick(t, w)
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusInProgressRunning {
		t.Fatalf("dispatched task = %s, want in-progress.running", got)
	}
	return sid
}

// wantHeld asserts task 0 is in want and still holds the only slot: task 1 was
// not dispatched and no second session exists.
func wantHeld(t *testing.T, e *env, want store.Status) {
	t.Helper()
	if got := e.status(t, 0); got != want {
		t.Fatalf("task 0 = %s, want %s", got, want)
	}
	if got := e.status(t, 1); got != store.StatusTodoQueued {
		t.Fatalf("task 1 = %s, want todo.queued: the slot was released", got)
	}
	if n := e.oc.createCount(); n != 1 {
		t.Fatalf("sessions created = %d, want 1", n)
	}
}

// statusHistory lists the statuses task i passed through, in order.
func statusHistory(t *testing.T, e *env, i int) []store.Status {
	t.Helper()
	var history []store.Status
	for _, event := range e.task(t, i).Activity {
		if event.Type == store.ActivityTaskStatusChanged {
			history = append(history, store.Status(event.Data["new"].(string)))
		}
	}
	return history
}

func wantNoSteering(t *testing.T, e *env) {
	t.Helper()
	if writes := e.oc.steering(); len(writes) != 0 {
		t.Fatalf("watcher wrote to running sessions: %v", writes)
	}
}

func TestSubagentKeepsParentRunningAndHoldsTheSlot(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)

	// The parent pauses its turn for a subagent: OpenCode drops it from the
	// active list and records a clean idle, but the child is running.
	e.oc.child(sid, "ses_sub", true)
	e.oc.child("ses_sub", "ses_subsub", true)
	e.oc.settle(sid, "succeeded")
	for range 3 {
		e.advance(time.Minute)
		e.tick(t, w)
		wantOccupied(t, w, 1)
		wantHeld(t, e, store.StatusInProgressRunning)
	}

	// The subagents finish; the parent wakes within the settle window.
	e.oc.child(sid, "ses_sub", false)
	e.oc.child("ses_sub", "ses_subsub", false)
	e.tick(t, w)
	wantHeld(t, e, store.StatusInProgressSettling)
	e.advance(SettleTimeout / 2)
	e.tick(t, w)
	wantHeld(t, e, store.StatusInProgressSettling)
	e.oc.wake(sid)
	e.advance(SettleTimeout)
	e.tick(t, w)
	wantHeld(t, e, store.StatusInProgressRunning)

	history := statusHistory(t, e, 0)
	if slices.Contains(history, store.StatusInReview) || slices.ContainsFunc(history, func(s store.Status) bool {
		return s.In(store.StatusWaiting)
	}) {
		t.Fatalf("status history = %v, want no review and no waiting", history)
	}
	wantNoSteering(t, e)

	// Only the agent's explicit hand-off moves the task to review; when the
	// tree then goes quiet the attempt closes and the slot is reused.
	e.agentReviews(t, 0, sid)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusInReview {
		t.Fatalf("task 0 = %s, want in-review", got)
	}
	if got := e.status(t, 1); !got.In(store.StatusInProgress) {
		t.Fatalf("task 1 = %s, want dispatched into the freed slot", got)
	}
	for _, event := range e.task(t, 0).Activity {
		if event.Type == store.ActivitySessionOutcome && event.Data["outcome"] != string(store.OutcomeSuccess) {
			t.Fatalf("attempt outcome = %v, want success", event.Data)
		}
	}
}

func TestWorktreeShellKeepsTaskRunning(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	worktree := e.oc.dirOf(sid)

	e.oc.addShell(worktree, "sh_build", "go test ./...")
	e.oc.settle(sid, "succeeded")
	e.advance(time.Hour)
	e.tick(t, w)
	wantOccupied(t, w, 1) // the shell keeps the slot though no session runs
	wantHeld(t, e, store.StatusInProgressRunning)

	// A shell in another directory is not this task's work.
	e.oc.clearLocation(worktree)
	e.oc.addShell("/elsewhere", "sh_other", "sleep 100")
	e.tick(t, w)
	wantHeld(t, e, store.StatusInProgressSettling)
	wantNoSteering(t, e)
}

func TestIdleTreeWaitsThenTimesOutAndReleasesTheSlot(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)

	// The agent stops without moving the task to review.
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	wantHeld(t, e, store.StatusInProgressSettling)
	e.advance(SettleTimeout + time.Second)
	e.tick(t, w)
	wantHeld(t, e, store.StatusWaitingIdle)
	if d := e.task(t, 0); d.Task.StatusDetail != store.DetailWaitingIdle {
		t.Fatalf("waiting detail = %q", d.Task.StatusDetail)
	}
	e.advance(WaitTimeout - time.Minute)
	e.tick(t, w)
	wantHeld(t, e, store.StatusWaitingIdle)

	e.advance(2 * time.Minute)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedTimeoutIdle {
		t.Fatalf("task 0 = %s, want blocked.timeout_idle", got)
	}
	if got := e.status(t, 1); !got.In(store.StatusInProgress) {
		t.Fatalf("task 1 = %s, want dispatched into the released slot", got)
	}
	detail := e.task(t, 0)
	if detail.Attempt == nil {
		t.Fatal("timed-out attempt was closed; the session must be left alone")
	}
	last := detail.Activity[len(detail.Activity)-1]
	if last.Type != store.ActivityTaskCommented || !strings.Contains(last.Data["message"].(string), "not interrupted") {
		t.Fatalf("timeout comment = %+v", last)
	}
	wantNoSteering(t, e)

	// Unblocking gives the task a fresh attempt once a slot frees up.
	if task, err := e.st.Unblock(e.ctx, "alice", e.tasks[0], "try again"); err != nil || task.Status != store.StatusTodoUnblocked {
		t.Fatalf("Unblock = (%+v, %v)", task, err)
	}
}

func TestIdleTimeoutResumesWhenTheSessionContinues(t *testing.T) {
	e := setup(t, 2, 2)
	w := e.watcher()
	sid := dispatched(t, e, w)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	e.advance(SettleTimeout + time.Second)
	e.tick(t, w)
	e.advance(WaitTimeout + time.Second)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedTimeoutIdle {
		t.Fatalf("task 0 = %s, want blocked.timeout_idle", got)
	}
	// Someone continues the session in OpenCode: the block lifts by itself.
	e.oc.wake(sid)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusInProgressRunning {
		t.Fatalf("task 0 = %s, want in-progress.running", got)
	}
	history := e.task(t, 0).Activity
	if last := history[len(history)-1]; last.Data["reason"] != store.ReasonAutoUnblocked {
		t.Fatalf("resume event = %+v, want auto_unblocked", last)
	}
}

func TestPendingInputWaitsThenTimesOutAndAutoResumes(t *testing.T) {
	for _, tc := range []struct {
		name   string
		ask    func(e *env, dir, sid string)
		detail string
	}{
		{"form on the root", func(e *env, dir, sid string) {
			e.oc.addForm(dir, "frm_1", sid, "Which database?")
		}, "Waiting on question: Which database?"},
		{"permission on a subagent", func(e *env, dir, sid string) {
			// The root waits on its subagent, which waits on the permission.
			e.oc.child(sid, "ses_sub", true)
			e.oc.addPermission(dir, "per_1", "ses_sub", "bash", "rm -rf build")
		}, "Waiting on permission: bash rm -rf build"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := setup(t, 2, 1)
			w := e.watcher()
			sid := dispatched(t, e, w)
			dir := e.oc.dirOf(sid)

			// Input pending for another tree in the same directory is ignored.
			e.oc.external("ses_stranger", "", false)
			e.oc.addForm(dir, "frm_x", "ses_stranger", "Not ours")
			e.tick(t, w)
			wantHeld(t, e, store.StatusInProgressRunning)

			// The session stays active in OpenCode while it waits.
			tc.ask(e, dir, sid)
			e.tick(t, w)
			wantOccupied(t, w, 1)
			wantHeld(t, e, store.StatusWaitingInput)
			if got := e.task(t, 0).Task.StatusDetail; got != tc.detail {
				t.Fatalf("waiting detail = %q, want %q", got, tc.detail)
			}
			e.advance(WaitTimeout - time.Second)
			e.tick(t, w)
			wantHeld(t, e, store.StatusWaitingInput)

			e.advance(2 * time.Second)
			e.tick(t, w)
			// The timed-out attempt releases its slot although OpenCode still
			// lists its session; task 1 is counted from the next tick.
			wantOccupied(t, w, 0)
			if got := e.status(t, 0); got != store.StatusBlockedTimeoutInput {
				t.Fatalf("task 0 = %s, want blocked.timeout_input", got)
			}
			if got := e.status(t, 1); !got.In(store.StatusInProgress) {
				t.Fatalf("task 1 = %s, want dispatched although OpenCode still lists the waiting session", got)
			}
			if _, err := e.st.Unblock(e.ctx, "alice", e.tasks[0], ""); !errors.Is(err, store.ErrConflict) || !strings.Contains(err.Error(), sid) {
				t.Fatalf("Unblock while input is pending error = %v, want a conflict naming %s", err, sid)
			}
			wantNoSteering(t, e)

			// The person answers in OpenCode and the run continues.
			e.oc.clearLocation(dir)
			e.oc.child(sid, "ses_sub", false)
			e.tick(t, w)
			if got := e.status(t, 0); got != store.StatusInProgressRunning {
				t.Fatalf("task 0 after the answer = %s, want in-progress.running", got)
			}
			activity := e.task(t, 0).Activity
			if last := activity[len(activity)-1]; last.Data["reason"] != store.ReasonAutoUnblocked {
				t.Fatalf("resume event = %+v, want auto_unblocked", last)
			}
		})
	}
}

func TestWaitingClockSurvivesInputAndIdleChanges(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	dir := e.oc.dirOf(sid)

	e.oc.addForm(dir, "frm_1", sid, "Proceed?")
	e.tick(t, w)
	since := e.task(t, 0).Task.StatusSince
	// The form is answered and the session stops; then it asks again.
	e.advance(10 * time.Minute)
	e.oc.clearLocation(dir)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	wantHeld(t, e, store.StatusWaitingIdle)
	e.oc.addForm(dir, "frm_2", sid, "Really proceed?")
	e.tick(t, w)
	wantHeld(t, e, store.StatusWaitingInput)
	if got := e.task(t, 0).Task.StatusSince; !got.Equal(since) {
		t.Fatalf("waiting clock restarted: %s -> %s", since, got)
	}
	e.advance(6 * time.Minute)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedTimeoutInput {
		t.Fatalf("task 0 = %s, want the original 15m clock to expire", got)
	}
}

func TestManualBlockHoldsWhileRunningAndClosesWhenQuiet(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)

	// The agent blocks itself and keeps writing its hand-off.
	if _, err := e.st.Block(e.ctx, "agent:"+sid, e.tasks[0], "Need the API key."); err != nil {
		t.Fatal(err)
	}
	e.advance(WaitTimeout + time.Minute)
	e.tick(t, w)
	wantHeld(t, e, store.StatusBlockedManual)

	// Activity never lifts a manual block, not even a pending form.
	e.oc.addForm(e.oc.dirOf(sid), "frm_1", sid, "Anything else?")
	e.tick(t, w)
	wantHeld(t, e, store.StatusBlockedManual)
	e.oc.clearLocation(e.oc.dirOf(sid))

	// Once it goes quiet the attempt closes at once, with no settle or wait.
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	detail := e.task(t, 0)
	if detail.Task.Status != store.StatusBlockedManual || detail.Attempt != nil {
		t.Fatalf("task 0 = %s attempt %+v, want blocked.manual and closed", detail.Task.Status, detail.Attempt)
	}
	if got := e.status(t, 1); !got.In(store.StatusInProgress) {
		t.Fatalf("task 1 = %s, want dispatched", got)
	}
	// The session waking up later does not unblock the task either.
	e.oc.wake(sid)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedManual {
		t.Fatalf("task 0 = %s, want blocked.manual", got)
	}
	wantNoSteering(t, e)
}

func TestUnpromptedReservationOwnsOnlyItsOwnSlot(t *testing.T) {
	for _, tc := range []struct {
		max, wantSessions int
	}{{1, 1}, {2, 2}} {
		e := setup(t, 2, tc.max)
		// A reservation left by a crashed tick is a bootstrap candidate, not
		// an occupied slot plus a candidate.
		stranded, err := e.st.Reserve(e.ctx, e.url, 100)
		if err != nil || stranded == nil {
			t.Fatalf("Reserve = %+v, %v", stranded, err)
		}
		w := e.watcher()
		e.tick(t, w)
		if n := e.oc.createCount(); n != 1 {
			t.Fatalf("max %d: sessions after the first tick = %d, want the stranded attempt only", tc.max, n)
		}
		e.tick(t, w)
		e.tick(t, w)
		if n := e.oc.createCount(); n != tc.wantSessions {
			t.Fatalf("max %d: sessions = %d, want %d", tc.max, n, tc.wantSessions)
		}
	}
}

// A failed run is terminal even if it left a question behind: the task fails
// instead of being read as waiting on a person.
func TestFailedRunWithLeftoverFormFails(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	e.oc.addForm(e.oc.dirOf(sid), "frm_left", sid, "Left behind?")
	e.oc.settle(sid, "failed")
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusFailed {
		t.Fatalf("task 0 = %s, want failed", got)
	}
	// The freed slot dispatches the next task.
	if got := e.status(t, 1); !got.In(store.StatusInProgress) {
		t.Fatalf("task 1 = %s, want dispatched", got)
	}
}

// A server restart settles the attempt before a leftover question or a stale
// success is read as progress.
func TestServerRestartWithLeftoverInputFails(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	e.oc.addForm(e.oc.dirOf(sid), "frm_left", sid, "Left behind?")
	e.oc.set(func(f *fakeOC) { f.pid = 200 })
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusFailed {
		t.Fatalf("task 0 = %s, want failed after the server restart", got)
	}
}

// A missing session does not fail the attempt while a worktree shell still
// runs: the command keeps its slot.
func TestMissingSessionWithRunningShellKeepsTheSlot(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	e.oc.addShell(e.oc.dirOf(sid), "sh_build", "go test ./...")
	e.oc.set(func(f *fakeOC) { delete(f.sessions, sid) })
	e.tick(t, w)
	wantHeld(t, e, store.StatusInProgressRunning)
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 1 {
		t.Fatalf("open attempts = %v, %v; want the attempt kept", open, err)
	}
}

// An expired wait must block even when a form and an idle session alternate
// between ticks: the clock lives on the waiting superstate, not the subtype.
func TestWaitTimeoutFiresDespiteAlternatingInputAndIdle(t *testing.T) {
	e := setup(t, 2, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	dir := e.oc.dirOf(sid)

	e.oc.addForm(dir, "frm_1", sid, "Proceed?")
	e.tick(t, w)
	wantHeld(t, e, store.StatusWaitingInput)
	e.advance(WaitTimeout + time.Second)

	// Alternate: idle first, then a form again. Neither subtype change may
	// reset or outrun the timeout.
	e.oc.clearLocation(dir)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedTimeoutIdle && got != store.StatusBlockedTimeoutInput {
		t.Fatalf("task 0 after the expired wait = %s, want a timeout block", got)
	}
}

// Bootstrap must never prompt a session whose tree is already running.
func TestBootstrapNeverPromptsARunningSession(t *testing.T) {
	e := setup(t, 1, 1)
	attempt, err := e.st.Reserve(e.ctx, e.url, 100)
	if err != nil || attempt == nil {
		t.Fatalf("Reserve = %+v, %v", attempt, err)
	}
	// The deterministic session exists and someone started it before Gilir
	// linked or prompted it.
	sid := SessionID(attempt.ID)
	e.oc.set(func(f *fakeOC) {
		f.sessions[sid] = &fakeSession{id: sid, title: "started by hand", dir: e.oc.projectRoot, delivered: map[string]int64{}}
		f.active[sid] = true
	})
	e.tick(t, e.watcher())
	if n := len(e.oc.promptBodies()); n != 0 {
		t.Fatalf("prompts = %d, want none into a running session", n)
	}
	wantNoSteering(t, e)
}

// A timed-out running task must never be wedged: its waiting clock only starts
// once it actually enters a waiting leaf.
func TestLongRunIsNotTimedOutBeforeItWaits(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	for range 3 {
		e.advance(WaitTimeout)
		e.tick(t, w)
		if got := e.status(t, 0); got != store.StatusInProgressRunning {
			t.Fatalf("long run = %s, want in-progress.running", got)
		}
	}
	// It only starts waiting when it asks, and only then does the clock run.
	e.oc.addForm(e.oc.dirOf(sid), "frm_1", sid, "Proceed?")
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusWaitingInput {
		t.Fatalf("waiting task = %s, want waiting.input", got)
	}
	e.advance(WaitTimeout + time.Second)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedTimeoutInput {
		t.Fatalf("expired wait = %s, want blocked.timeout_input", got)
	}
}

// A pending question that appears as the idle wait expires must block as input,
// not as idle: unblock is then refused, because the session still waits.
func TestQuestionAtExpiryBlocksAsInput(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	e.oc.settle(sid, "succeeded")
	e.tick(t, w)
	e.advance(SettleTimeout + time.Second)
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusWaitingIdle {
		t.Fatalf("idle task = %s, want waiting.idle", got)
	}
	e.advance(WaitTimeout - time.Second)
	e.oc.addForm(e.oc.dirOf(sid), "frm_late", sid, "Late question?")
	e.advance(2 * time.Second)
	// The question arrives as the idle wait expires: the task enters the input
	// subtype (keeping the shared clock), then the expired clock blocks it on
	// the next tick as an input timeout, not an idle one.
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusWaitingInput {
		t.Fatalf("late question = %s, want waiting.input", got)
	}
	e.tick(t, w)
	if got := e.status(t, 0); got != store.StatusBlockedTimeoutInput {
		t.Fatalf("expired wait with a question = %s, want blocked.timeout_input", got)
	}
	if _, err := e.st.Unblock(e.ctx, "alice", e.tasks[0], ""); !errors.Is(err, store.ErrConflict) {
		t.Fatalf("Unblock while the question is pending = %v, want a conflict", err)
	}
}

// A block that lands while the prompt is being sent must not close an attempt
// whose prompt OpenCode already accepted.
func TestBlockDuringPromptDoesNotAbandonLiveWork(t *testing.T) {
	e := setup(t, 1, 1)
	// A prompt is sent, and a block commits from the prompt callback, exactly
	// as a person (or agent) could while the POST is in flight.
	e.oc.onPrompt = func(string) {
		if _, err := e.st.Block(e.ctx, "alice", e.tasks[0], "stop"); err != nil {
			t.Errorf("Block: %v", err)
		}
	}
	e.tick(t, e.watcher())
	sid := e.sessionOf(t, 0)
	e.oc.deliver(sid)

	open, err := e.st.ListOpenAttempts(e.ctx)
	if err != nil || len(open) != 1 {
		t.Fatalf("open attempts = %v, %v; want the prompted attempt kept", open, err)
	}
	if got := e.status(t, 0); got != store.StatusBlockedManual {
		t.Fatalf("task = %s, want blocked.manual", got)
	}
	// The live session is observed and closed; the task stays blocked.
	e.oc.settle(sid, "succeeded")
	e.tick(t, e.watcher())
	detail := e.task(t, 0)
	if detail.Task.Status != store.StatusBlockedManual || detail.Attempt != nil {
		t.Fatalf("task = %s attempt %v, want blocked.manual and closed", detail.Task.Status, detail.Attempt != nil)
	}
	wantNoSteering(t, e)
}

// Success observed from a stale snapshot must not close an attempt after a
// person unblocked the task back into a live run.
func TestUnblockDuringQuietFinalizeKeepsTheAttempt(t *testing.T) {
	e := setup(t, 1, 1)
	w := e.watcher()
	sid := dispatched(t, e, w)
	if _, err := e.st.Block(e.ctx, "alice", e.tasks[0], "hold"); err != nil {
		t.Fatal(err)
	}
	e.oc.settle(sid, "succeeded")

	// The watcher decides the quiet session is done, then Unblock resumes the
	// still-open attempt before the close lands.
	closed, err := e.st.FinishAttemptLeavingTask(e.ctx, attemptOf(t, e, 0), store.OutcomeSuccess,
		"OpenCode session finished", store.StatusInProgressRunning)
	if err != nil {
		t.Fatalf("FinishAttemptLeavingTask: %v", err)
	}
	if closed {
		t.Fatal("success closed an attempt whose task still runs")
	}
	if open, err := e.st.ListOpenAttempts(e.ctx); err != nil || len(open) != 1 {
		t.Fatalf("open attempts = %v, %v; want it kept", open, err)
	}
}

// attemptOf returns the open attempt ID for task i.
func attemptOf(t *testing.T, e *env, i int) string {
	t.Helper()
	d := e.task(t, i)
	if d.Attempt == nil {
		t.Fatalf("task %s has no open attempt", e.tasks[i])
	}
	return d.Attempt.ID
}
