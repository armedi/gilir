package store

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/qmuntal/stateless"
)

// Trigger is an event that may move a task between states. Every status change
// in the store fires exactly one trigger through the task state machine.
type Trigger string

const (
	// Human- and agent-driven triggers.
	TriggerQueue          Trigger = "QUEUE"           // -> todo.queued
	TriggerUnqueue        Trigger = "UNQUEUE"         // -> backlog
	TriggerBlock          Trigger = "BLOCK"           // -> blocked.manual
	TriggerUnblock        Trigger = "UNBLOCK"         // blocked -> todo.unblocked or in-progress.running
	TriggerMarkInReview   Trigger = "MARK_IN_REVIEW"  // -> in-review
	TriggerMarkDone       Trigger = "MARK_DONE"       // -> done
	TriggerApprove        Trigger = "APPROVE"         // in-review -> done
	TriggerRequestChanges Trigger = "REQUEST_CHANGES" // in-review -> todo.changes_requested

	// Scheduler-driven triggers.
	TriggerReserve        Trigger = "RESERVE"         // todo -> in-progress.starting
	TriggerPromptAccepted Trigger = "PROMPT_ACCEPTED" // starting -> running
	TriggerTreeActive     Trigger = "TREE_ACTIVE"     // session tree or worktree shell working
	TriggerTreeQuiet      Trigger = "TREE_QUIET"      // session tree idle after a clean turn
	TriggerSettleElapsed  Trigger = "SETTLE_ELAPSED"  // settling for SettleTimeout -> waiting.idle
	TriggerPendingInput   Trigger = "PENDING_INPUT"   // pending form or permission in the tree
	TriggerWaitTimeout    Trigger = "WAIT_TIMEOUT"    // waiting for WaitTimeout -> blocked.timeout_*
	TriggerSessionFailed  Trigger = "SESSION_FAILED"  // session failed, vanished or server restarted
	// TriggerSessionResumed re-attaches a task to a linked OpenCode session a
	// person continued by hand. It only lifts non-runtime states; a manual
	// block is a human decision and is never lifted by OpenCode activity.
	TriggerSessionResumed Trigger = "SESSION_RESUMED" // non-runtime -> in-progress.running
)

// Activity reasons recorded on task.status_changed events.
const (
	ReasonQueued           = "queued"
	ReasonUnqueued         = "unqueued"
	ReasonBlocked          = "blocked"
	ReasonUnblocked        = "unblocked"
	ReasonAutoUnblocked    = "auto_unblocked"
	ReasonMarkInReview     = "mark_in_review"
	ReasonMarkDone         = "mark_done"
	ReasonReviewApproved   = "review_approved"
	ReasonChangesRequested = "changes_requested"
	ReasonReserve          = "reserve"
	ReasonPromptAccepted   = "prompt_accepted"
	ReasonTreeActive       = "tree_active"
	ReasonTreeQuiet        = "tree_quiet"
	ReasonSettleElapsed    = "settle_elapsed"
	ReasonPendingInput     = "pending_input"
	ReasonWaitTimeout      = "wait_timeout"
	ReasonSessionFailed    = "session_failed"
	ReasonSessionResumed   = "session_resumed"
)

var triggerReasons = map[Trigger]string{
	TriggerQueue:          ReasonQueued,
	TriggerUnqueue:        ReasonUnqueued,
	TriggerBlock:          ReasonBlocked,
	TriggerUnblock:        ReasonUnblocked,
	TriggerMarkInReview:   ReasonMarkInReview,
	TriggerMarkDone:       ReasonMarkDone,
	TriggerApprove:        ReasonReviewApproved,
	TriggerRequestChanges: ReasonChangesRequested,
	TriggerReserve:        ReasonReserve,
	TriggerPromptAccepted: ReasonPromptAccepted,
	TriggerTreeActive:     ReasonTreeActive,
	TriggerTreeQuiet:      ReasonTreeQuiet,
	TriggerSettleElapsed:  ReasonSettleElapsed,
	TriggerPendingInput:   ReasonPendingInput,
	TriggerWaitTimeout:    ReasonWaitTimeout,
	TriggerSessionFailed:  ReasonSessionFailed,
	TriggerSessionResumed: ReasonSessionResumed,
}

// Default details for states that explain themselves when the caller gives
// none.
const (
	DetailWaitingIdle  = "OpenCode session went idle without moving the task to in-review"
	DetailWaitingInput = "OpenCode is waiting for input"
	DetailTimeoutIdle  = "OpenCode session stayed idle without moving the task to in-review"
	DetailFailed       = "OpenCode session failed"
)

var defaultDetails = map[Status]string{
	StatusWaitingInput:        DetailWaitingInput,
	StatusWaitingIdle:         DetailWaitingIdle,
	StatusBlockedTimeoutInput: DetailWaitingInput,
	StatusBlockedTimeoutIdle:  DetailTimeoutIdle,
	StatusFailed:              DetailFailed,
}

// stateTarget is the in-memory task state the machine reads and writes. The
// store loads it from the task row and persists it in the same transaction, so
// the machine never owns storage of its own.
type stateTarget struct {
	Status       Status
	StatusDetail string
	StatusSince  time.Time
	// Reason is the activity reason for the transition, chosen by the machine.
	Reason string
}

// fireArgs are passed to guards and entry actions.
type fireArgs struct {
	// Detail explains the destination state (block message, what OpenCode
	// waits for, failure detail).
	Detail string
	// HasOpenAttempt reports whether the task has a reserved attempt.
	HasOpenAttempt bool
	// HasMessage reports whether the caller supplied a nonblank message.
	HasMessage bool
}

func argsOf(args []any) fireArgs {
	if len(args) > 0 {
		if a, ok := args[0].(fireArgs); ok {
			return a
		}
	}
	return fireArgs{}
}

// newTaskMachine configures the complete task statechart over target. Entry
// actions implement the status_since and status_detail rules:
//
//   - entering a superstate (todo, waiting, blocked) from outside starts its
//     clock once, so waiting.input <-> waiting.idle and blocked.timeout_input
//     <-> blocked.timeout_idle keep measuring the same wait;
//   - every in-progress leaf, and every top-level leaf, restarts the clock,
//     because the settle debounce is measured from in-progress.settling;
//   - leaves that explain themselves record the caller's detail or a default,
//     and every other leaf clears it.
func newTaskMachine(target *stateTarget, now time.Time) *stateless.StateMachine {
	sm := stateless.NewStateMachineWithExternalStorage(
		func(context.Context) (stateless.State, error) { return target.Status, nil },
		func(_ context.Context, state stateless.State) error {
			target.Status = state.(Status)
			return nil
		},
		stateless.FiringImmediate,
	)

	clock := func(context.Context, ...any) error {
		target.StatusSince = now
		return nil
	}
	clearDetail := func(context.Context, ...any) error {
		target.StatusDetail = ""
		return nil
	}
	detail := func(leaf Status) stateless.ActionFunc {
		return func(ctx context.Context, args ...any) error {
			a := argsOf(args)
			switch {
			case strings.TrimSpace(a.Detail) != "":
				target.StatusDetail = strings.TrimSpace(a.Detail)
			case stateless.GetTransition(ctx).Trigger == TriggerWaitTimeout && target.StatusDetail != "":
				// Keep what OpenCode was waiting for when the wait times out.
			default:
				target.StatusDetail = defaultDetails[leaf]
			}
			return nil
		}
	}
	autoUnblock := func(ctx context.Context, _ ...any) error {
		if source, ok := stateless.GetTransition(ctx).Source.(Status); ok && source.In(StatusBlockedTimeout) {
			target.Reason = ReasonAutoUnblocked
		}
		return nil
	}
	hasOpenAttempt := func(_ context.Context, args ...any) bool { return argsOf(args).HasOpenAttempt }
	noOpenAttempt := func(_ context.Context, args ...any) bool { return !argsOf(args).HasOpenAttempt }
	hasMessage := func(_ context.Context, args ...any) bool { return argsOf(args).HasMessage }

	sm.Configure(StatusBacklog).
		OnEntry(clock).OnEntry(clearDetail).
		Permit(TriggerQueue, StatusTodoQueued).
		Permit(TriggerMarkInReview, StatusInReview).
		Permit(TriggerMarkDone, StatusDone).
		Permit(TriggerSessionResumed, StatusInProgressRunning)

	sm.Configure(StatusTodo).
		OnEntry(clock).
		Permit(TriggerUnqueue, StatusBacklog).
		Permit(TriggerReserve, StatusInProgressStarting).
		Permit(TriggerBlock, StatusBlockedManual).
		Permit(TriggerMarkInReview, StatusInReview).
		Permit(TriggerMarkDone, StatusDone).
		Permit(TriggerSessionResumed, StatusInProgressRunning)
	for _, leaf := range []Status{StatusTodoQueued, StatusTodoChangesRequested, StatusTodoUnblocked} {
		sm.Configure(leaf).SubstateOf(StatusTodo).OnEntry(clearDetail)
	}

	sm.Configure(StatusInProgress).
		Permit(TriggerBlock, StatusBlockedManual).
		Permit(TriggerSessionFailed, StatusFailed)
	sm.Configure(StatusInProgressStarting).
		SubstateOf(StatusInProgress).
		OnEntry(clock).OnEntry(clearDetail).
		Permit(TriggerPromptAccepted, StatusInProgressRunning).
		Permit(TriggerQueue, StatusTodoQueued).
		Permit(TriggerUnqueue, StatusBacklog)
	sm.Configure(StatusInProgressRunning).
		SubstateOf(StatusInProgress).
		OnEntry(clock).OnEntry(clearDetail).OnEntry(autoUnblock).
		Permit(TriggerTreeQuiet, StatusInProgressSettling).
		Permit(TriggerPendingInput, StatusWaitingInput).
		Permit(TriggerMarkInReview, StatusInReview).
		Permit(TriggerMarkDone, StatusDone).
		Ignore(TriggerTreeActive).
		Ignore(TriggerPromptAccepted)
	sm.Configure(StatusInProgressSettling).
		SubstateOf(StatusInProgress).
		OnEntry(clock).OnEntry(clearDetail).
		Permit(TriggerTreeActive, StatusInProgressRunning).
		Permit(TriggerPendingInput, StatusWaitingInput).
		Permit(TriggerSettleElapsed, StatusWaitingIdle).
		Permit(TriggerMarkInReview, StatusInReview).
		Permit(TriggerMarkDone, StatusDone).
		Ignore(TriggerTreeQuiet)

	sm.Configure(StatusWaiting).
		OnEntry(clock).
		Permit(TriggerTreeActive, StatusInProgressRunning).
		Permit(TriggerBlock, StatusBlockedManual).
		Permit(TriggerSessionFailed, StatusFailed)
	sm.Configure(StatusWaitingInput).
		SubstateOf(StatusWaiting).
		OnEntry(detail(StatusWaitingInput)).
		Permit(TriggerTreeQuiet, StatusWaitingIdle).
		Permit(TriggerWaitTimeout, StatusBlockedTimeoutInput).
		Ignore(TriggerPendingInput)
	sm.Configure(StatusWaitingIdle).
		SubstateOf(StatusWaiting).
		OnEntry(detail(StatusWaitingIdle)).
		Permit(TriggerPendingInput, StatusWaitingInput).
		Permit(TriggerWaitTimeout, StatusBlockedTimeoutIdle).
		Permit(TriggerMarkInReview, StatusInReview).
		Permit(TriggerMarkDone, StatusDone).
		Ignore(TriggerTreeQuiet).
		Ignore(TriggerSettleElapsed)

	sm.Configure(StatusBlocked).
		OnEntry(clock)
	// A manual block is a human decision: OpenCode activity never lifts it,
	// and a failing session leaves it in place for the human to read.
	sm.Configure(StatusBlockedManual).
		SubstateOf(StatusBlocked).
		OnEntry(detail(StatusBlockedManual)).
		Permit(TriggerUnblock, StatusInProgressRunning, hasOpenAttempt).
		Permit(TriggerUnblock, StatusTodoUnblocked, noOpenAttempt).
		Ignore(TriggerTreeActive).
		Ignore(TriggerTreeQuiet).
		Ignore(TriggerPendingInput).
		Ignore(TriggerSessionFailed)
	sm.Configure(StatusBlockedTimeout).
		SubstateOf(StatusBlocked).
		Permit(TriggerTreeActive, StatusInProgressRunning).
		Permit(TriggerSessionFailed, StatusFailed)
	sm.Configure(StatusBlockedTimeoutInput).
		SubstateOf(StatusBlockedTimeout).
		OnEntry(detail(StatusBlockedTimeoutInput)).
		Permit(TriggerTreeQuiet, StatusBlockedTimeoutIdle).
		Ignore(TriggerPendingInput).
		Ignore(TriggerWaitTimeout)
	sm.Configure(StatusBlockedTimeoutIdle).
		SubstateOf(StatusBlockedTimeout).
		OnEntry(detail(StatusBlockedTimeoutIdle)).
		Permit(TriggerPendingInput, StatusBlockedTimeoutInput).
		Permit(TriggerUnblock, StatusTodoUnblocked).
		Permit(TriggerMarkInReview, StatusInReview).
		Permit(TriggerMarkDone, StatusDone).
		Ignore(TriggerTreeQuiet).
		Ignore(TriggerWaitTimeout)

	sm.Configure(StatusFailed).
		OnEntry(clock).OnEntry(detail(StatusFailed)).
		Permit(TriggerQueue, StatusTodoQueued).
		Permit(TriggerUnqueue, StatusBacklog).
		Permit(TriggerSessionResumed, StatusInProgressRunning)

	sm.Configure(StatusInReview).
		OnEntry(clock).OnEntry(clearDetail).
		Permit(TriggerApprove, StatusDone).
		Permit(TriggerRequestChanges, StatusTodoChangesRequested, hasMessage).
		Permit(TriggerMarkDone, StatusDone).
		Permit(TriggerUnqueue, StatusBacklog).
		Permit(TriggerSessionResumed, StatusInProgressRunning)

	sm.Configure(StatusDone).
		OnEntry(clock).OnEntry(clearDetail).
		Permit(TriggerQueue, StatusTodoQueued).
		Permit(TriggerUnqueue, StatusBacklog).
		Permit(TriggerSessionResumed, StatusInProgressRunning)

	return sm
}

// fireTransition runs trigger against current and returns the resulting state.
// changed is false when the machine deliberately ignores the trigger in the
// current state (an idempotent repeat). A trigger the machine does not permit
// is an ErrConflict naming the state and trigger.
func fireTransition(current stateTarget, trigger Trigger, args fireArgs, now time.Time) (stateTarget, bool, error) {
	if !current.Status.IsLeaf() {
		return current, false, fmt.Errorf("%w: task state %q is not a leaf state", ErrInvalid, current.Status)
	}
	next := current
	next.Reason = triggerReasons[trigger]
	sm := newTaskMachine(&next, now)
	ctx := context.Background()
	ok, err := sm.CanFireCtx(ctx, trigger, args)
	if err != nil {
		return current, false, fmt.Errorf("store: evaluate %s from %s: %w", trigger, current.Status, err)
	}
	if !ok {
		return current, false, fmt.Errorf("%w: %s is not permitted while the task is %s", ErrConflict, trigger, current.Status)
	}
	if err := sm.FireCtx(ctx, trigger, args); err != nil {
		return current, false, fmt.Errorf("%w: %s from %s: %v", ErrConflict, trigger, current.Status, err)
	}
	if next.Status == current.Status && next.StatusDetail == current.StatusDetail && next.StatusSince.Equal(current.StatusSince) {
		return current, false, nil
	}
	return next, true, nil
}

// canFire reports whether the machine permits trigger from status with args.
func canFire(status Status, trigger Trigger, args fireArgs) bool {
	target := stateTarget{Status: status}
	ok, err := newTaskMachine(&target, time.Time{}).CanFireCtx(context.Background(), trigger, args)
	return err == nil && ok
}

// TaskStateMachineGraph returns the task state machine in Graphviz DOT form,
// for documentation and tests.
func TaskStateMachineGraph() string {
	target := stateTarget{Status: StatusBacklog}
	return newTaskMachine(&target, time.Time{}).ToGraph()
}

// applyTransition fires trigger for task inside tx, persists the new state and
// appends one task.status_changed event carrying old, new and reason plus any
// extra data. It returns the updated task and whether anything changed; an
// ignored trigger writes nothing.
func applyTransition(ctx context.Context, tx *transaction, actor string, task Task, trigger Trigger, args fireArgs, now time.Time, extra map[string]any) (Task, bool, error) {
	current := stateTarget{Status: task.Status, StatusDetail: task.StatusDetail, StatusSince: task.StatusSince}
	next, changed, err := fireTransition(current, trigger, args, now)
	if err != nil {
		return task, false, fmt.Errorf("task %s: %w", task.ID, err)
	}
	if !changed {
		return task, false, nil
	}
	if _, err := tx.ExecContext(ctx, `
		UPDATE tasks SET status = ?, status_detail = ?, status_since = ?, updated_at = ?
		WHERE id = ?`,
		string(next.Status), next.StatusDetail, formatTime(next.StatusSince), formatTime(now), task.ID,
	); err != nil {
		return task, false, fmt.Errorf("store: move task %s to %s: %w", task.ID, next.Status, err)
	}
	data := map[string]any{
		"old":    string(task.Status),
		"new":    string(next.Status),
		"reason": next.Reason,
	}
	if next.StatusDetail != "" {
		data["detail"] = next.StatusDetail
	}
	for key, value := range extra {
		data[key] = value
	}
	if next.Status != task.Status {
		if _, err := appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskStatusChanged,
			Actor:     actor,
			TaskID:    stringPointer(task.ID),
			ProjectID: int64Pointer(task.ProjectID),
			Timestamp: now,
			Data:      data,
		}); err != nil {
			return task, false, err
		}
	}
	task.Status = next.Status
	task.StatusDetail = next.StatusDetail
	task.StatusSince = next.StatusSince
	task.UpdatedAt = now
	return task, true, nil
}
