package store

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"
)

var allTriggers = []Trigger{
	TriggerQueue, TriggerUnqueue, TriggerBlock, TriggerUnblock, TriggerMarkInReview, TriggerMarkDone,
	TriggerApprove, TriggerRequestChanges, TriggerReserve, TriggerPromptAccepted, TriggerTreeActive,
	TriggerTreeQuiet, TriggerSettleElapsed, TriggerPendingInput, TriggerWaitTimeout, TriggerSessionFailed,
	TriggerSessionResumed,
}

// transitionTable is the complete statechart: for every leaf, each permitted
// trigger and its destination. A destination equal to the source means the
// machine deliberately ignores the trigger there; anything absent is refused.
// Guarded triggers are listed with their default fixture arguments (a message
// present, no open attempt) and covered separately below.
var transitionTable = map[Status]map[Trigger]Status{
	StatusBacklog: {
		TriggerQueue: StatusTodoQueued, TriggerMarkInReview: StatusInReview, TriggerMarkDone: StatusDone,
		TriggerSessionResumed: StatusInProgressRunning,
	},
	StatusTodoQueued:           todoTransitions(),
	StatusTodoChangesRequested: todoTransitions(),
	StatusTodoUnblocked:        todoTransitions(),
	StatusInProgressStarting: {
		TriggerPromptAccepted: StatusInProgressRunning, TriggerQueue: StatusTodoQueued, TriggerUnqueue: StatusBacklog,
		TriggerBlock: StatusBlockedManual, TriggerSessionFailed: StatusFailed,
	},
	StatusInProgressRunning: {
		TriggerTreeQuiet: StatusInProgressSettling, TriggerPendingInput: StatusWaitingInput,
		TriggerMarkInReview: StatusInReview, TriggerMarkDone: StatusDone,
		TriggerTreeActive: StatusInProgressRunning, TriggerPromptAccepted: StatusInProgressRunning,
		TriggerBlock: StatusBlockedManual, TriggerSessionFailed: StatusFailed,
	},
	StatusInProgressSettling: {
		TriggerTreeActive: StatusInProgressRunning, TriggerPendingInput: StatusWaitingInput,
		TriggerSettleElapsed: StatusWaitingIdle, TriggerMarkInReview: StatusInReview, TriggerMarkDone: StatusDone,
		TriggerTreeQuiet: StatusInProgressSettling, TriggerBlock: StatusBlockedManual, TriggerSessionFailed: StatusFailed,
	},
	StatusWaitingInput: {
		TriggerTreeQuiet: StatusWaitingIdle, TriggerWaitTimeout: StatusBlockedTimeoutInput,
		TriggerPendingInput: StatusWaitingInput, TriggerTreeActive: StatusInProgressRunning,
		TriggerBlock: StatusBlockedManual, TriggerSessionFailed: StatusFailed,
	},
	StatusWaitingIdle: {
		TriggerPendingInput: StatusWaitingInput, TriggerWaitTimeout: StatusBlockedTimeoutIdle,
		TriggerMarkInReview: StatusInReview, TriggerMarkDone: StatusDone,
		TriggerTreeQuiet: StatusWaitingIdle, TriggerSettleElapsed: StatusWaitingIdle,
		TriggerTreeActive: StatusInProgressRunning, TriggerBlock: StatusBlockedManual, TriggerSessionFailed: StatusFailed,
	},
	StatusBlockedManual: {
		TriggerUnblock:    StatusTodoUnblocked,
		TriggerTreeActive: StatusBlockedManual, TriggerTreeQuiet: StatusBlockedManual,
		TriggerPendingInput: StatusBlockedManual, TriggerSessionFailed: StatusBlockedManual,
	},
	StatusBlockedTimeoutInput: {
		TriggerTreeQuiet: StatusBlockedTimeoutIdle, TriggerTreeActive: StatusInProgressRunning,
		TriggerSessionFailed: StatusFailed,
		TriggerPendingInput:  StatusBlockedTimeoutInput, TriggerWaitTimeout: StatusBlockedTimeoutInput,
	},
	StatusBlockedTimeoutIdle: {
		TriggerPendingInput: StatusBlockedTimeoutInput, TriggerUnblock: StatusTodoUnblocked,
		TriggerMarkInReview: StatusInReview, TriggerMarkDone: StatusDone,
		TriggerTreeActive: StatusInProgressRunning, TriggerSessionFailed: StatusFailed,
		TriggerTreeQuiet: StatusBlockedTimeoutIdle, TriggerWaitTimeout: StatusBlockedTimeoutIdle,
	},
	StatusFailed: {
		TriggerQueue: StatusTodoQueued, TriggerUnqueue: StatusBacklog,
		TriggerSessionResumed: StatusInProgressRunning,
	},
	StatusInReview: {
		TriggerApprove: StatusDone, TriggerRequestChanges: StatusTodoChangesRequested,
		TriggerMarkDone: StatusDone, TriggerUnqueue: StatusBacklog,
		TriggerSessionResumed: StatusInProgressRunning,
	},
	StatusDone: {
		TriggerQueue: StatusTodoQueued, TriggerUnqueue: StatusBacklog,
		TriggerSessionResumed: StatusInProgressRunning,
	},
}

func todoTransitions() map[Trigger]Status {
	return map[Trigger]Status{
		TriggerUnqueue: StatusBacklog, TriggerReserve: StatusInProgressStarting, TriggerBlock: StatusBlockedManual,
		TriggerMarkInReview: StatusInReview, TriggerMarkDone: StatusDone,
		TriggerSessionResumed: StatusInProgressRunning,
	}
}

func TestStateMachineEveryTransition(t *testing.T) {
	since := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	now := since.Add(time.Hour)
	args := fireArgs{HasMessage: true}
	if len(transitionTable) != len(LeafStatuses) {
		t.Fatalf("transition table covers %d states, want all %d leaves", len(transitionTable), len(LeafStatuses))
	}
	for _, leaf := range LeafStatuses {
		for _, trigger := range allTriggers {
			want, permitted := transitionTable[leaf][trigger]
			current := stateTarget{Status: leaf, StatusDetail: "previous", StatusSince: since}
			next, changed, err := fireTransition(current, trigger, args, now)
			switch {
			case !permitted:
				if !errors.Is(err, ErrConflict) {
					t.Errorf("%s --%s--> err = %v, want ErrConflict", leaf, trigger, err)
				}
				if canFire(leaf, trigger, args) {
					t.Errorf("canFire(%s, %s) = true for a refused trigger", leaf, trigger)
				}
			case err != nil:
				t.Errorf("%s --%s--> err = %v, want %s", leaf, trigger, err, want)
			case want == leaf:
				if changed || next != current {
					t.Errorf("%s --%s--> changed to %+v, want ignored", leaf, trigger, next)
				}
			default:
				if !changed || next.Status != want {
					t.Errorf("%s --%s--> %s (changed %v), want %s", leaf, trigger, next.Status, changed, want)
				}
				if next.Reason == "" {
					t.Errorf("%s --%s--> has no activity reason", leaf, trigger)
				}
			}
		}
	}
}

func TestStateMachineGuards(t *testing.T) {
	now := nowUTC()
	manual := stateTarget{Status: StatusBlockedManual, StatusDetail: "hold", StatusSince: now.Add(-time.Hour)}
	next, _, err := fireTransition(manual, TriggerUnblock, fireArgs{HasOpenAttempt: true}, now)
	if err != nil || next.Status != StatusInProgressRunning || next.Reason != ReasonUnblocked {
		t.Fatalf("manual unblock with a live attempt = %+v, %v; want running/unblocked", next, err)
	}
	next, _, err = fireTransition(manual, TriggerUnblock, fireArgs{}, now)
	if err != nil || next.Status != StatusTodoUnblocked || next.StatusDetail != "" || !next.StatusSince.Equal(now) {
		t.Fatalf("manual unblock without an attempt = %+v, %v; want todo.unblocked with a fresh clock", next, err)
	}

	review := stateTarget{Status: StatusInReview, StatusSince: now.Add(-time.Hour)}
	if _, _, err := fireTransition(review, TriggerRequestChanges, fireArgs{}, now); !errors.Is(err, ErrConflict) {
		t.Fatalf("request changes without a message error = %v, want ErrConflict", err)
	}

	// Leaving a timeout block on activity is recorded as an auto-unblock.
	for _, leaf := range []Status{StatusBlockedTimeoutInput, StatusBlockedTimeoutIdle} {
		next, _, err := fireTransition(stateTarget{Status: leaf, StatusDetail: "x"}, TriggerTreeActive, fireArgs{}, now)
		if err != nil || next.Status != StatusInProgressRunning || next.Reason != ReasonAutoUnblocked || next.StatusDetail != "" {
			t.Fatalf("%s TREE_ACTIVE = %+v, %v; want running/auto_unblocked", leaf, next, err)
		}
	}
	next, _, _ = fireTransition(stateTarget{Status: StatusInProgressSettling}, TriggerTreeActive, fireArgs{}, now)
	if next.Reason != ReasonTreeActive {
		t.Fatalf("settling TREE_ACTIVE reason = %q, want tree_active", next.Reason)
	}
}

func TestStateMachineClockAndDetailRules(t *testing.T) {
	t0 := time.Date(2026, 1, 2, 3, 0, 0, 0, time.UTC)
	step := func(current stateTarget, trigger Trigger, detail string, at time.Time) stateTarget {
		t.Helper()
		next, changed, err := fireTransition(current, trigger, fireArgs{Detail: detail}, at)
		if err != nil || !changed {
			t.Fatalf("%s --%s--> err %v changed %v", current.Status, trigger, err, changed)
		}
		return next
	}

	running := stateTarget{Status: StatusInProgressRunning, StatusSince: t0}
	settling := step(running, TriggerTreeQuiet, "", t0.Add(time.Minute))
	if !settling.StatusSince.Equal(t0.Add(time.Minute)) {
		t.Fatalf("settling since = %s, want its own entry time", settling.StatusSince)
	}
	idle := step(settling, TriggerSettleElapsed, "", t0.Add(2*time.Minute))
	if idle.Status != StatusWaitingIdle || idle.StatusDetail != DetailWaitingIdle || !idle.StatusSince.Equal(t0.Add(2*time.Minute)) {
		t.Fatalf("waiting.idle = %+v", idle)
	}
	// Moving inside waiting keeps the superstate clock.
	input := step(idle, TriggerPendingInput, "Waiting on question: Pick a database", t0.Add(5*time.Minute))
	if input.Status != StatusWaitingInput || input.StatusDetail != "Waiting on question: Pick a database" ||
		!input.StatusSince.Equal(idle.StatusSince) {
		t.Fatalf("waiting.input after idle = %+v, want the waiting clock preserved", input)
	}
	idleAgain := step(input, TriggerTreeQuiet, "", t0.Add(6*time.Minute))
	if !idleAgain.StatusSince.Equal(idle.StatusSince) || idleAgain.StatusDetail != DetailWaitingIdle {
		t.Fatalf("waiting.idle after input = %+v, want the waiting clock preserved", idleAgain)
	}
	// The timeout keeps what OpenCode was waiting for and starts the block clock.
	blocked := step(input, TriggerWaitTimeout, "", t0.Add(20*time.Minute))
	if blocked.Status != StatusBlockedTimeoutInput || blocked.StatusDetail != input.StatusDetail ||
		!blocked.StatusSince.Equal(t0.Add(20*time.Minute)) {
		t.Fatalf("blocked.timeout_input = %+v", blocked)
	}
	quiet := step(blocked, TriggerTreeQuiet, "", t0.Add(21*time.Minute))
	if quiet.Status != StatusBlockedTimeoutIdle || !quiet.StatusSince.Equal(blocked.StatusSince) || quiet.StatusDetail != DetailTimeoutIdle {
		t.Fatalf("blocked.timeout_idle = %+v, want the blocked clock preserved", quiet)
	}
	resumed := step(quiet, TriggerTreeActive, "", t0.Add(22*time.Minute))
	if resumed.Status != StatusInProgressRunning || resumed.StatusDetail != "" || !resumed.StatusSince.Equal(t0.Add(22*time.Minute)) {
		t.Fatalf("auto-unblocked = %+v", resumed)
	}
	failed := step(resumed, TriggerSessionFailed, "OpenCode session failed: quota", t0.Add(23*time.Minute))
	if failed.StatusDetail != "OpenCode session failed: quota" {
		t.Fatalf("failed detail = %q", failed.StatusDetail)
	}
}

func TestStatusHierarchyHelpers(t *testing.T) {
	cases := map[Status][]Status{
		StatusTodo:           {StatusTodoQueued, StatusTodoChangesRequested, StatusTodoUnblocked},
		StatusInProgress:     {StatusInProgressStarting, StatusInProgressRunning, StatusInProgressSettling},
		StatusWaiting:        {StatusWaitingInput, StatusWaitingIdle},
		StatusBlocked:        {StatusBlockedManual, StatusBlockedTimeoutInput, StatusBlockedTimeoutIdle},
		StatusBlockedTimeout: {StatusBlockedTimeoutInput, StatusBlockedTimeoutIdle},
		StatusBacklog:        {StatusBacklog},
		StatusFailed:         {StatusFailed},
		StatusInReview:       {StatusInReview},
		StatusDone:           {StatusDone},
		StatusWaitingIdle:    {StatusWaitingIdle},
		Status("bogus"):      {},
	}
	for filter, want := range cases {
		if got := filter.ExpandFilter(); !slices.Equal(got, want) {
			t.Errorf("%q.ExpandFilter() = %v, want %v", filter, got, want)
		}
		if filter.ValidFilter() != (len(want) > 0) {
			t.Errorf("%q.ValidFilter() = %v", filter, filter.ValidFilter())
		}
	}
	if StatusBlockedTimeoutInput.Parent() != StatusBlocked || StatusTodoUnblocked.Parent() != StatusTodo ||
		StatusDone.Parent() != StatusDone {
		t.Fatal("Parent() does not return the top-level state")
	}
	if !StatusBlockedTimeoutIdle.In(StatusBlockedTimeout) || StatusBlockedManual.In(StatusBlockedTimeout) {
		t.Fatal("In() does not follow the hierarchy")
	}
	for _, leaf := range LeafStatuses {
		if !leaf.IsLeaf() || leaf.IsSuperstate() {
			t.Errorf("%s leaf classification is wrong", leaf)
		}
	}
	if StatusTodo.IsLeaf() || !StatusBlockedTimeout.IsSuperstate() {
		t.Fatal("superstates must not be leaves")
	}
	for _, leaf := range LeafStatuses {
		if leaf.IsDispatchable() != leaf.In(StatusTodo) {
			t.Errorf("%s.IsDispatchable() = %v", leaf, leaf.IsDispatchable())
		}
		if leaf.ClearsDependency() != (leaf == StatusInReview || leaf == StatusDone) {
			t.Errorf("%s.ClearsDependency() = %v", leaf, leaf.ClearsDependency())
		}
		owned := leaf.In(StatusInProgress) || leaf.In(StatusWaiting) || leaf.In(StatusBlockedTimeout)
		if leaf.SchedulerOwned() != owned {
			t.Errorf("%s.SchedulerOwned() = %v", leaf, leaf.SchedulerOwned())
		}
	}
	for _, leaf := range []Status{StatusInProgressRunning, StatusInProgressSettling, StatusWaitingInput, StatusWaitingIdle} {
		if !leaf.HoldsSlot() {
			t.Errorf("%s must always hold a slot", leaf)
		}
	}
	for _, leaf := range []Status{StatusInProgressStarting, StatusBlockedManual, StatusBlockedTimeoutInput, StatusBlockedTimeoutIdle, StatusTodoQueued, StatusInReview} {
		if leaf.HoldsSlot() {
			t.Errorf("%s must not unconditionally hold a slot", leaf)
		}
	}
}

func TestTaskStateMachineGraph(t *testing.T) {
	graph := TaskStateMachineGraph()
	for _, want := range []string{"digraph", string(StatusWaitingInput), string(TriggerWaitTimeout)} {
		if !strings.Contains(graph, want) {
			t.Fatalf("graph does not mention %q:\n%s", want, graph)
		}
	}
}

func TestCreateTaskAcceptsOnlyEntryStates(t *testing.T) {
	s, _ := openTestStore(t)
	project, repo := seedProjectRepo(t, s)
	accepted := map[Status]Status{
		"": StatusBacklog, StatusBacklog: StatusBacklog, StatusTodo: StatusTodoQueued,
		StatusTodoQueued: StatusTodoQueued, StatusInReview: StatusInReview, StatusDone: StatusDone,
	}
	for requested, want := range accepted {
		task := mustCreateTask(t, s, CreateTaskParams{ProjectID: project.ID, RepoID: repo.ID, Title: "x", Status: requested})
		if task.Status != want || task.StatusSince.IsZero() {
			t.Errorf("CreateTask(%q) = %s since %s, want %s", requested, task.Status, task.StatusSince, want)
		}
	}
	for _, requested := range []Status{
		StatusTodoChangesRequested, StatusTodoUnblocked, StatusInProgress, StatusInProgressRunning,
		StatusWaiting, StatusWaitingIdle, StatusBlocked, StatusBlockedManual, StatusBlockedTimeoutInput,
		StatusFailed, "bogus",
	} {
		if _, err := s.CreateTask(context.Background(), "alice", CreateTaskParams{
			ProjectID: project.ID, RepoID: repo.ID, Title: "x", Status: requested,
		}); !errors.Is(err, ErrInvalid) {
			t.Errorf("CreateTask(%q) error = %v, want ErrInvalid", requested, err)
		}
	}
}

func TestUpdateTaskRejectsRuntimeStates(t *testing.T) {
	s, _ := openTestStore(t)
	project, repo := seedProjectRepo(t, s)
	task := queuedTask(t, s, project, repo, "x", PriorityMedium)
	for _, requested := range []Status{
		StatusTodoChangesRequested, StatusTodoUnblocked, StatusInProgress, StatusInProgressRunning,
		StatusWaitingInput, StatusBlockedManual, StatusBlocked, StatusFailed, "bogus",
	} {
		if _, err := s.UpdateTask(context.Background(), "alice", task.ID, TaskPatch{Status: statusPointer(requested)}); !errors.Is(err, ErrInvalid) {
			t.Errorf("UpdateTask(%s) error = %v, want ErrInvalid", requested, err)
		}
	}
	// A parent the task is already in is a no-op without an event.
	before := len(mustShow(t, s, task.ID).Activity)
	updated, err := s.UpdateTask(context.Background(), "alice", task.ID, TaskPatch{Status: statusPointer(StatusTodo)})
	if err != nil || updated.Status != StatusTodoQueued || len(mustShow(t, s, task.ID).Activity) != before {
		t.Fatalf("UpdateTask(todo) on a todo task = (%s, %v), want a silent no-op", updated.Status, err)
	}
}

func TestRequestChangesNeedsMessageAndBoostsTask(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)
	task := mustCreateTask(t, s, CreateTaskParams{ProjectID: project.ID, RepoID: repo.ID, Title: "x", Status: StatusInReview})
	if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusTodo)}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("request changes without message error = %v, want ErrInvalid", err)
	}
	message := "Handle the empty case."
	updated, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusTodo), Message: &message})
	if err != nil || updated.Status != StatusTodoChangesRequested {
		t.Fatalf("request changes = (%s, %v), want todo.changes_requested", updated.Status, err)
	}
	activity := mustShow(t, s, task.ID).Activity
	n := len(activity)
	if activity[n-2].Type != ActivityTaskCommented || activity[n-1].Data["reason"] != ReasonChangesRequested {
		t.Fatalf("request-changes events = %v", activityTypes(activity))
	}
}

// timedOutTask reserves a task, links its session and drives it to the
// requested timeout block through the scheduler triggers.
func timedOutTask(t *testing.T, s *Store, project Project, repo Repo, input bool) (Task, *DispatchAttempt) {
	t.Helper()
	task := queuedTask(t, s, project, repo, "timeout", PriorityMedium)
	attempt := mustReserveForTask(t, s, task.ID)
	worktree := mustRecordWorktree(t, s, attempt.ID)
	if err := s.LinkSession(context.Background(), attempt.ID, "ses_wait_"+attempt.ID, "http://oc/session/ses_wait_"+attempt.ID, worktree); err != nil {
		t.Fatalf("LinkSession: %v", err)
	}
	mustTransition(t, s, attempt.ID, TriggerPromptAccepted, "")
	if input {
		mustTransition(t, s, attempt.ID, TriggerPendingInput, "Waiting on permission: bash")
	} else {
		mustTransition(t, s, attempt.ID, TriggerTreeQuiet, "")
		mustTransition(t, s, attempt.ID, TriggerSettleElapsed, "")
	}
	blocked, changed := mustTransition(t, s, attempt.ID, TriggerWaitTimeout, "")
	if !changed {
		t.Fatal("WAIT_TIMEOUT did not change the task")
	}
	return blocked, attempt
}

func TestTimeoutInputRefusesUnblockAndReview(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)
	task, attempt := timedOutTask(t, s, project, repo, true)
	if task.Status != StatusBlockedTimeoutInput || task.StatusDetail != "Waiting on permission: bash" {
		t.Fatalf("timed-out task = %+v", task)
	}

	activity := mustShow(t, s, task.ID).Activity
	last := activity[len(activity)-1]
	if last.Type != ActivityTaskCommented || last.Actor != ActorSystem ||
		!strings.Contains(last.Data["message"].(string), "Waiting on permission: bash") ||
		!strings.Contains(last.Data["message"].(string), "ses_wait") {
		t.Fatalf("timeout comment = %+v", last)
	}
	if prev := activity[len(activity)-2]; prev.Data["reason"] != ReasonWaitTimeout {
		t.Fatalf("timeout status event = %+v", prev)
	}

	for _, refused := range []func() error{
		func() error { _, err := s.Unblock(ctx, "alice", task.ID, ""); return err },
		func() error {
			_, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusInReview)})
			return err
		},
		func() error {
			_, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusDone)})
			return err
		},
	} {
		err := refused()
		if !errors.Is(err, ErrConflict) || !strings.Contains(err.Error(), "ses_wait") ||
			!strings.Contains(err.Error(), "http://oc/session/ses_wait") {
			t.Fatalf("refusal error = %v, want a conflict naming the session and its URL", err)
		}
	}
	if after := mustShow(t, s, task.ID); after.Task.Status != StatusBlockedTimeoutInput || after.Attempt == nil {
		t.Fatalf("refusals changed the task: %+v", after.Task)
	}

	// Answering in OpenCode lifts the block automatically.
	resumed, _ := mustTransition(t, s, attempt.ID, TriggerTreeActive, "")
	if resumed.Status != StatusInProgressRunning {
		t.Fatalf("TREE_ACTIVE after timeout = %s", resumed.Status)
	}
	activity = mustShow(t, s, task.ID).Activity
	if last := activity[len(activity)-1]; last.Data["reason"] != ReasonAutoUnblocked {
		t.Fatalf("auto-unblock event = %+v", last)
	}
}

func TestTimeoutIdleAllowsUnblockAndReview(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	task, attempt := timedOutTask(t, s, project, repo, false)
	if task.Status != StatusBlockedTimeoutIdle {
		t.Fatalf("idle timeout = %s", task.Status)
	}
	unblocked, err := s.Unblock(ctx, "alice", task.ID, "try again")
	if err != nil || unblocked.Status != StatusTodoUnblocked {
		t.Fatalf("Unblock idle timeout = (%+v, %v), want todo.unblocked", unblocked, err)
	}
	state, outcome, detail, _ := readAttemptRow(t, s, attempt.ID)
	if state != string(AttemptStateAbandoned) || outcome != string(OutcomeAbandoned) || detail != AbandonedForFreshAttempt {
		t.Fatalf("idle attempt after unblock = %s/%s/%q", state, outcome, detail)
	}

	review, attempt := timedOutTask(t, s, project, repo, false)
	moved, err := s.UpdateTask(ctx, "alice", review.ID, TaskPatch{Status: statusPointer(StatusInReview)})
	if err != nil || moved.Status != StatusInReview {
		t.Fatalf("move idle timeout to review = (%+v, %v)", moved, err)
	}
	if state, outcome, _, _ := readAttemptRow(t, s, attempt.ID); state != string(AttemptStateSuccess) || outcome != string(OutcomeSuccess) {
		t.Fatalf("idle attempt after review = %s/%s, want success", state, outcome)
	}
}

func TestWaitingIdleToReviewClosesAttempt(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)
	task := queuedTask(t, s, project, repo, "idle", PriorityMedium)
	attempt := mustReserveForTask(t, s, task.ID)
	mustTransition(t, s, attempt.ID, TriggerPromptAccepted, "")
	mustTransition(t, s, attempt.ID, TriggerTreeQuiet, "")
	mustTransition(t, s, attempt.ID, TriggerSettleElapsed, "")
	if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusDone)}); err != nil {
		t.Fatalf("move waiting.idle to done: %v", err)
	}
	if detail := mustShow(t, s, task.ID); detail.Attempt != nil || detail.Task.Status != StatusDone {
		t.Fatalf("done task = %+v attempt %+v", detail.Task, detail.Attempt)
	}

	// A running task moved to review keeps its attempt; the scheduler closes it
	// once the session tree goes quiet.
	running := queuedTask(t, s, project, repo, "running", PriorityMedium)
	active := mustReserveForTask(t, s, running.ID)
	mustTransition(t, s, active.ID, TriggerPromptAccepted, "")
	if _, err := s.UpdateTask(ctx, "agent:ses_x", running.ID, TaskPatch{Status: statusPointer(StatusInReview)}); err != nil {
		t.Fatalf("agent moves running task to review: %v", err)
	}
	if detail := mustShow(t, s, running.ID); detail.Attempt == nil || detail.Attempt.ID != active.ID {
		t.Fatalf("running review closed the live attempt: %+v", detail.Attempt)
	}
	// Scheduler triggers on a task a human moved away are conflicts.
	if _, _, err := s.TransitionAttempt(ctx, active.ID, TriggerTreeQuiet, "", time.Time{}); !errors.Is(err, ErrConflict) {
		t.Fatalf("TREE_QUIET on in-review error = %v, want ErrConflict", err)
	}
}

func TestTransitionAttemptIsIdempotentAndValidated(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)
	task := queuedTask(t, s, project, repo, "x", PriorityMedium)
	attempt := mustReserveForTask(t, s, task.ID)

	if _, _, err := s.TransitionAttempt(ctx, attempt.ID, TriggerBlock, "", time.Time{}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("non-scheduler trigger error = %v, want ErrInvalid", err)
	}
	if _, _, err := s.TransitionAttempt(ctx, attempt.ID, TriggerTreeQuiet, "", time.Time{}); !errors.Is(err, ErrConflict) {
		t.Fatalf("TREE_QUIET from starting error = %v, want ErrConflict", err)
	}
	mustTransition(t, s, attempt.ID, TriggerPromptAccepted, "")
	mustTransition(t, s, attempt.ID, TriggerPendingInput, "Waiting on question: A")
	before := len(mustShow(t, s, task.ID).Activity)
	for range 3 {
		if _, changed := mustTransition(t, s, attempt.ID, TriggerPendingInput, "Waiting on question: A"); changed {
			t.Fatal("repeated PENDING_INPUT changed the task")
		}
	}
	if _, _, err := s.TransitionAttempt(ctx, attempt.ID, TriggerPromptAccepted, "", time.Time{}); !errors.Is(err, ErrConflict) {
		// waiting.input does not handle PROMPT_ACCEPTED, so this is a conflict.
		t.Fatal("PROMPT_ACCEPTED from waiting.input must be refused")
	}
	if after := len(mustShow(t, s, task.ID).Activity); after != before {
		t.Fatalf("idempotent triggers wrote %d events", after-before)
	}
	if err := s.FinishAttempt(ctx, attempt.ID, OutcomeAbandoned, "x"); err != nil {
		t.Fatalf("FinishAttempt: %v", err)
	}
	if _, _, err := s.TransitionAttempt(ctx, attempt.ID, TriggerTreeActive, "", time.Time{}); !errors.Is(err, ErrConflict) {
		t.Fatalf("trigger on a finished attempt error = %v, want ErrConflict", err)
	}
}

func TestFinishAttemptOutcomesAndTaskState(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	// Success never changes status, from any runtime or human state.
	for _, setup := range []func(attemptID string){
		func(string) {},
		func(id string) { mustTransition(t, s, id, TriggerPromptAccepted, "") },
		func(id string) {
			mustTransition(t, s, id, TriggerPromptAccepted, "")
			mustTransition(t, s, id, TriggerPendingInput, "")
		},
	} {
		task := queuedTask(t, s, project, repo, "success", PriorityMedium)
		attempt := mustReserveForTask(t, s, task.ID)
		setup(attempt.ID)
		before := mustShow(t, s, task.ID).Task
		if err := s.FinishAttempt(ctx, attempt.ID, OutcomeSuccess, "finished"); err != nil {
			t.Fatalf("FinishAttempt success: %v", err)
		}
		if after := mustShow(t, s, task.ID).Task; after.Status != before.Status || after.Status == StatusInReview {
			t.Fatalf("success moved %s to %s", before.Status, after.Status)
		}
	}

	// Failure fails every scheduler-owned state with the failure detail.
	for _, setup := range []func(attemptID string){
		func(string) {},
		func(id string) { mustTransition(t, s, id, TriggerPromptAccepted, "") },
		func(id string) {
			mustTransition(t, s, id, TriggerPromptAccepted, "")
			mustTransition(t, s, id, TriggerPendingInput, "")
			mustTransition(t, s, id, TriggerWaitTimeout, "")
		},
	} {
		task := queuedTask(t, s, project, repo, "failure", PriorityMedium)
		attempt := mustReserveForTask(t, s, task.ID)
		setup(attempt.ID)
		if err := s.FinishAttempt(ctx, attempt.ID, OutcomeFailure, "OpenCode session failed"); err != nil {
			t.Fatalf("FinishAttempt failure: %v", err)
		}
		after := mustShow(t, s, task.ID)
		if after.Task.Status != StatusFailed || after.Task.StatusDetail != "OpenCode session failed" {
			t.Fatalf("failure = %+v, want failed with detail", after.Task)
		}
		if last := after.Activity[len(after.Activity)-1]; last.Data["reason"] != ReasonSessionFailed {
			t.Fatalf("failure event = %+v", last)
		}
		// failed re-queues on request.
		if requeued, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusTodo)}); err != nil ||
			requeued.Status != StatusTodoQueued || requeued.StatusDetail != "" {
			t.Fatalf("retry failed task = (%+v, %v)", requeued, err)
		}
	}
}
