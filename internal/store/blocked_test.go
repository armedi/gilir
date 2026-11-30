package store

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

// queuedTask creates a todo task with the given priority and title.
func queuedTask(t *testing.T, s *Store, project Project, repo Repo, title string, priority Priority) Task {
	t.Helper()
	return mustCreateTask(t, s, CreateTaskParams{
		ProjectID: project.ID, RepoID: repo.ID, Title: title,
		Status: StatusTodo, Priority: priority,
	})
}

func statusPointer(status Status) *Status { return &status }

// forceTaskState writes a task state directly, for tests that start from a
// state only the scheduler reaches.
func forceTaskState(t *testing.T, s *Store, taskID string, status Status, detail string, since time.Time) {
	t.Helper()
	if _, err := s.db.Exec(`UPDATE tasks SET status = ?, status_detail = ?, status_since = ? WHERE id = ?`,
		string(status), detail, formatTime(since), taskID); err != nil {
		t.Fatalf("force %s to %s: %v", taskID, status, err)
	}
}

// mustTransition fires a scheduler trigger and fails the test on error.
func mustTransition(t *testing.T, s *Store, attemptID string, trigger Trigger, detail string) (Task, bool) {
	t.Helper()
	task, changed, err := s.TransitionAttempt(context.Background(), attemptID, trigger, detail, time.Time{})
	if err != nil {
		t.Fatalf("TransitionAttempt(%s): %v", trigger, err)
	}
	return task, changed
}

// mustReserveForTask drains the queue until taskID is reserved, abandoning the
// other claims.
func mustReserveForTask(t *testing.T, s *Store, taskID string) *DispatchAttempt {
	t.Helper()
	for range 32 {
		attempt, err := s.Reserve(context.Background(), "http://127.0.0.1:4096", 100)
		if err != nil {
			t.Fatalf("Reserve: %v", err)
		}
		if attempt == nil {
			t.Fatalf("queue drained before %s", taskID)
		}
		if attempt.TaskID == taskID {
			return attempt
		}
		if err := s.FinishAttempt(context.Background(), attempt.ID, OutcomeAbandoned, "drain"); err != nil {
			t.Fatalf("abandon %s: %v", attempt.TaskID, err)
		}
	}
	t.Fatalf("queue did not reach %s", taskID)
	return nil
}

func TestBlockRequiresMessageAndAllowedStatuses(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	backlog := mustCreateTask(t, s, CreateTaskParams{
		ProjectID: project.ID, RepoID: repo.ID, Title: "backlog", Status: StatusBacklog,
	})
	review := mustCreateTask(t, s, CreateTaskParams{
		ProjectID: project.ID, RepoID: repo.ID, Title: "review", Status: StatusInReview,
	})
	done := mustCreateTask(t, s, CreateTaskParams{
		ProjectID: project.ID, RepoID: repo.ID, Title: "done", Status: StatusDone,
	})
	failed := queuedTask(t, s, project, repo, "failed", PriorityMedium)
	forceTaskState(t, s, failed.ID, StatusFailed, "boom", nowUTC())
	todo := queuedTask(t, s, project, repo, "todo", PriorityMedium)

	if _, err := s.Block(ctx, "alice", todo.ID, "   "); !errors.Is(err, ErrInvalid) {
		t.Fatalf("blank block message error = %v, want ErrInvalid", err)
	}
	// backlog is not queued, so there is nothing to block.
	for _, task := range []Task{backlog, review, done, failed} {
		if _, err := s.Block(ctx, "alice", task.ID, "wait"); !errors.Is(err, ErrConflict) {
			t.Fatalf("Block(%s, %s) error = %v, want ErrConflict", task.ID, task.Status, err)
		}
		if detail := mustShow(t, s, task.ID); countActivityType(detail.Activity, ActivityTaskCommented) != 0 {
			t.Fatalf("refused block wrote a comment for %s: %v", task.ID, activityTypes(detail.Activity))
		}
	}

	blocked, err := s.Block(ctx, "alice", todo.ID, "Waiting on the **ledger** migration.")
	if err != nil {
		t.Fatalf("Block todo: %v", err)
	}
	if blocked.Status != StatusBlockedManual || blocked.StatusDetail != "Waiting on the **ledger** migration." {
		t.Fatalf("blocked todo = %+v, want blocked.manual with the message as detail", blocked)
	}
	detail := mustShow(t, s, todo.ID)
	if countActivityType(detail.Activity, ActivityTaskCommented) != 1 {
		t.Fatalf("block comments = %v", activityTypes(detail.Activity))
	}
	last := detail.Activity[len(detail.Activity)-1]
	if last.Type != ActivityTaskStatusChanged || last.Data["reason"] != ReasonBlocked ||
		last.Data["old"] != string(StatusTodoQueued) || last.Data["new"] != string(StatusBlockedManual) {
		t.Fatalf("block status event = %+v", last)
	}
	if _, err := s.Block(ctx, "alice", todo.ID, "again"); !errors.Is(err, ErrConflict) ||
		!strings.Contains(err.Error(), "already blocked") {
		t.Fatalf("double block error = %v, want already blocked conflict", err)
	}
}

func TestBlockAbandonsUnpromptedAttempt(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	task := queuedTask(t, s, project, repo, "starting", PriorityMedium)
	attempt := mustReserveForTask(t, s, task.ID)
	if attempt.TaskStatus != StatusInProgressStarting {
		t.Fatalf("reserved task status = %s, want in-progress.starting", attempt.TaskStatus)
	}
	if _, err := s.Block(ctx, "alice", task.ID, "not yet"); err != nil {
		t.Fatalf("Block starting: %v", err)
	}
	detail := mustShow(t, s, task.ID)
	if detail.Attempt != nil || detail.Task.Status != StatusBlockedManual {
		t.Fatalf("blocked starting task = %+v attempt %+v, want blocked.manual without an attempt", detail.Task, detail.Attempt)
	}
	state, outcome, _, _ := readAttemptRow(t, s, attempt.ID)
	if state != string(AttemptStateAbandoned) || outcome != string(OutcomeAbandoned) {
		t.Fatalf("attempt after block = %s/%s, want abandoned", state, outcome)
	}
	unblocked, err := s.Unblock(ctx, "alice", task.ID, "")
	if err != nil || unblocked.Status != StatusTodoUnblocked {
		t.Fatalf("Unblock = (%+v, %v), want todo.unblocked", unblocked, err)
	}
}

func TestUnblockManualRequeuesOrResumes(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	never := queuedTask(t, s, project, repo, "never blocked", PriorityMedium)
	if _, err := s.Unblock(ctx, "alice", never.ID, ""); !errors.Is(err, ErrConflict) {
		t.Fatalf("Unblock unblocked error = %v, want ErrConflict", err)
	}

	// Without an open attempt the task re-queues with the boost and an
	// optional unblock comment written right before the status change.
	todo := queuedTask(t, s, project, repo, "todo", PriorityMedium)
	if _, err := s.Block(ctx, "alice", todo.ID, "hold"); err != nil {
		t.Fatalf("Block todo: %v", err)
	}
	unblocked, err := s.Unblock(ctx, "alice", todo.ID, "resumed")
	if err != nil {
		t.Fatalf("Unblock todo: %v", err)
	}
	if unblocked.Status != StatusTodoUnblocked || unblocked.StatusDetail != "" {
		t.Fatalf("unblocked todo = %+v, want todo.unblocked", unblocked)
	}
	detail := mustShow(t, s, todo.ID)
	assertCommentMessages(t, detail.Activity, "hold", "resumed")
	n := len(detail.Activity)
	comment, change := detail.Activity[n-2], detail.Activity[n-1]
	if comment.Data["purpose"] != CommentPurposeUnblock || change.Data["reason"] != ReasonUnblocked ||
		comment.ID+1 != change.ID {
		t.Fatalf("unblock events = %+v, %+v", comment, change)
	}

	// A blank message writes no comment.
	quiet := queuedTask(t, s, project, repo, "quiet", PriorityMedium)
	if _, err := s.Block(ctx, "alice", quiet.ID, "hold"); err != nil {
		t.Fatalf("Block quiet: %v", err)
	}
	if _, err := s.Unblock(ctx, "alice", quiet.ID, "   "); err != nil {
		t.Fatalf("Unblock quiet: %v", err)
	}
	if detail := mustShow(t, s, quiet.ID); countActivityType(detail.Activity, ActivityTaskCommented) != 1 {
		t.Fatalf("blank unblock wrote a comment: %v", activityTypes(detail.Activity))
	}

	// A task blocked while its session runs keeps its attempt and resumes
	// running when unblocked.
	running := queuedTask(t, s, project, repo, "running", PriorityMedium)
	active := mustReserveForTask(t, s, running.ID)
	mustTransition(t, s, active.ID, TriggerPromptAccepted, "")
	if _, err := s.Block(ctx, "alice", running.ID, "hold"); err != nil {
		t.Fatalf("Block running: %v", err)
	}
	if after := mustShow(t, s, running.ID); after.Attempt == nil || after.Attempt.ID != active.ID ||
		after.Task.Status != StatusBlockedManual {
		t.Fatalf("blocked running task = %+v attempt %+v", after.Task, after.Attempt)
	}
	unblocked, err = s.Unblock(ctx, "alice", running.ID, "")
	if err != nil {
		t.Fatalf("Unblock running: %v", err)
	}
	if unblocked.Status != StatusInProgressRunning {
		t.Fatalf("unblocked running task = %s, want in-progress.running", unblocked.Status)
	}
	if after := mustShow(t, s, running.ID); after.Attempt == nil || after.Attempt.ID != active.ID {
		t.Fatalf("unblock closed the live attempt: %+v", after.Attempt)
	}
}

func TestReserveSkipsBlockedAndBoostsResumedTasks(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	// A blocked urgent task must not outrank a fresh task at all.
	blockedUrgent := queuedTask(t, s, project, repo, "blocked urgent", PriorityUrgent)
	if _, err := s.Block(ctx, "alice", blockedUrgent.ID, "stop"); err != nil {
		t.Fatalf("Block urgent: %v", err)
	}
	plain := queuedTask(t, s, project, repo, "plain", PriorityMedium)
	if attempt := mustReserve(t, s, "http://127.0.0.1:4096", 100); attempt.TaskID != plain.ID {
		t.Fatalf("reserved %s, want %s (blocked urgent must be skipped)", attempt.TaskID, plain.ID)
	}
	if detail := mustShow(t, s, blockedUrgent.ID); detail.Task.Status != StatusBlockedManual {
		t.Fatalf("Reserve moved the blocked task to %s", detail.Task.Status)
	}

	// Unblocking re-queues with a boost. The resumed task is created after an
	// older same-priority peer, so only the boost can put it first; without it
	// the older task would win on seq.
	older := queuedTask(t, s, project, repo, "older low", PriorityLow)
	resumed := queuedTask(t, s, project, repo, "resumed", PriorityLow)
	if _, err := s.Block(ctx, "alice", resumed.ID, "wait"); err != nil {
		t.Fatalf("Block resumed: %v", err)
	}
	fresher := queuedTask(t, s, project, repo, "fresher", PriorityLow)
	if _, err := s.Unblock(ctx, "alice", resumed.ID, ""); err != nil {
		t.Fatalf("Unblock resumed: %v", err)
	}
	for range 32 {
		attempt, err := s.Reserve(ctx, "http://127.0.0.1:4096", 100)
		if err != nil {
			t.Fatalf("Reserve: %v", err)
		}
		if attempt == nil {
			t.Fatalf("queue drained before %s", resumed.ID)
		}
		if attempt.TaskID == older.ID || attempt.TaskID == fresher.ID {
			t.Fatalf("reserved %s before the boosted %s", attempt.TaskID, resumed.ID)
		}
		if attempt.TaskID == resumed.ID {
			if after := mustShow(t, s, resumed.ID); after.Task.Status != StatusInProgressStarting {
				t.Fatalf("reserved boosted task status = %s, want in-progress.starting", after.Task.Status)
			}
			break
		}
		if err := s.FinishAttempt(ctx, attempt.ID, OutcomeAbandoned, "drain"); err != nil {
			t.Fatalf("abandon drain: %v", err)
		}
	}
}

func TestFinishAttemptLeavesManualBlockInPlace(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	for _, outcome := range []AttemptOutcome{OutcomeFailure, OutcomeSuccess} {
		task := queuedTask(t, s, project, repo, "blocked run "+string(outcome), PriorityMedium)
		attempt := mustReserveForTask(t, s, task.ID)
		mustTransition(t, s, attempt.ID, TriggerPromptAccepted, "")
		if _, err := s.Block(ctx, "alice", task.ID, "stop after this run"); err != nil {
			t.Fatalf("Block: %v", err)
		}
		if err := s.FinishAttempt(ctx, attempt.ID, outcome, "run ended"); err != nil {
			t.Fatalf("FinishAttempt %s: %v", outcome, err)
		}
		after := mustShow(t, s, task.ID)
		if after.Task.Status != StatusBlockedManual || after.Task.StatusDetail != "stop after this run" || after.Attempt != nil {
			t.Fatalf("blocked %s = %+v attempt %+v, want blocked.manual without attempt", outcome, after.Task, after.Attempt)
		}
		if countActivityType(after.Activity, ActivitySessionOutcome) != 1 {
			t.Fatalf("blocked %s outcome audit = %v, want exactly one", outcome, activityTypes(after.Activity))
		}
		// With no open attempt, Unblock re-queues for a fresh attempt.
		unblocked, err := s.Unblock(ctx, "alice", task.ID, "")
		if err != nil || unblocked.Status != StatusTodoUnblocked {
			t.Fatalf("Unblock after %s = (%+v, %v), want todo.unblocked", outcome, unblocked, err)
		}
	}
}

func TestManualBlockCannotReachReviewDoneOrBacklog(t *testing.T) {
	s, _ := openTestStore(t)
	ctx := context.Background()
	project, repo := seedProjectRepo(t, s)

	task := queuedTask(t, s, project, repo, "guard", PriorityMedium)
	if _, err := s.Block(ctx, "alice", task.ID, "hold"); err != nil {
		t.Fatalf("Block: %v", err)
	}
	for _, status := range []Status{StatusInReview, StatusDone, StatusBacklog, StatusTodo} {
		_, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(status)})
		if !errors.Is(err, ErrConflict) || !strings.Contains(err.Error(), "unblock it") {
			t.Fatalf("move blocked task to %s error = %v, want unblock conflict", status, err)
		}
	}
	if after := mustShow(t, s, task.ID); after.Task.Status != StatusBlockedManual {
		t.Fatalf("refused moves changed status to %s", after.Task.Status)
	}
}
