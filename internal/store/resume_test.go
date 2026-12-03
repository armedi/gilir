package store

import (
	"context"
	"errors"
	"testing"
	"time"
)

// closedSessionTask creates a task with one closed attempt whose session is
// still linked, and leaves the task in-review. It returns the task, the
// historical session ID and the closed attempt ID.
func closedSessionTask(t *testing.T, s *Store, project Project, repo Repo, title string) (Task, string, string) {
	t.Helper()
	ctx := context.Background()
	task := queuedTask(t, s, project, repo, title, PriorityMedium)
	attempt := mustReserveForTask(t, s, task.ID)
	worktree := mustRecordWorktree(t, s, attempt.ID)
	sid := "ses_history_" + attempt.ID
	if err := s.LinkSession(ctx, attempt.ID, sid, "http://oc/session/"+sid, worktree); err != nil {
		t.Fatalf("LinkSession: %v", err)
	}
	mustTransition(t, s, attempt.ID, TriggerPromptAccepted, "")
	if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusInReview)}); err != nil {
		t.Fatalf("move to in-review: %v", err)
	}
	if err := s.FinishAttempt(ctx, attempt.ID, OutcomeSuccess, "ready"); err != nil {
		t.Fatalf("FinishAttempt: %v", err)
	}
	return mustShow(t, s, task.ID).Task, sid, attempt.ID
}

// closedSessionInState builds a task with a closed linked session and then
// moves it to target through the store's own transitions (or a direct write for
// failed, which only the scheduler reaches).
func closedSessionInState(t *testing.T, s *Store, project Project, repo Repo, target Status) (Task, string, string) {
	t.Helper()
	ctx := context.Background()
	task, sid, attemptID := closedSessionTask(t, s, project, repo, "resume-"+string(target))
	switch target {
	case StatusInReview:
		// already there
	case StatusDone:
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusDone)}); err != nil {
			t.Fatalf("move to done: %v", err)
		}
	case StatusFailed:
		forceTaskState(t, s, task.ID, StatusFailed, "previous failure", nowUTC().Add(-time.Hour))
	case StatusBacklog:
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusBacklog)}); err != nil {
			t.Fatalf("move to backlog: %v", err)
		}
	case StatusTodoQueued:
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusBacklog)}); err != nil {
			t.Fatalf("move to backlog: %v", err)
		}
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusTodo)}); err != nil {
			t.Fatalf("move to todo: %v", err)
		}
	case StatusTodoChangesRequested:
		if _, err := s.Review(ctx, "alice", task.ID, ReviewRequestChanges, "more work"); err != nil {
			t.Fatalf("request changes: %v", err)
		}
	case StatusTodoUnblocked:
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusBacklog)}); err != nil {
			t.Fatalf("move to backlog: %v", err)
		}
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusTodo)}); err != nil {
			t.Fatalf("move to todo: %v", err)
		}
		if _, err := s.Block(ctx, "alice", task.ID, "hold"); err != nil {
			t.Fatalf("block: %v", err)
		}
		if _, err := s.Unblock(ctx, "alice", task.ID, "go"); err != nil {
			t.Fatalf("unblock: %v", err)
		}
	case StatusBlockedManual:
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusBacklog)}); err != nil {
			t.Fatalf("move to backlog: %v", err)
		}
		if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusTodo)}); err != nil {
			t.Fatalf("move to todo: %v", err)
		}
		if _, err := s.Block(ctx, "alice", task.ID, "hold"); err != nil {
			t.Fatalf("block: %v", err)
		}
	default:
		t.Fatalf("unsupported target %s", target)
	}
	return mustShow(t, s, task.ID).Task, sid, attemptID
}

func TestResumeSessionsAttachesEligibleStates(t *testing.T) {
	ctx := context.Background()
	for _, target := range []Status{
		StatusBacklog, StatusTodoQueued, StatusTodoChangesRequested, StatusTodoUnblocked,
		StatusFailed, StatusInReview, StatusDone,
	} {
		t.Run(string(target), func(t *testing.T) {
			s, _ := openTestStore(t)
			project, repo := seedProjectRepo(t, s)
			task, sid, oldAttemptID := closedSessionInState(t, s, project, repo, target)
			oldState, oldOutcome, oldDetail, oldFinished := readAttemptRow(t, s, oldAttemptID)
			sessionsBefore := mustShow(t, s, task.ID).Sessions
			if len(sessionsBefore) != 1 {
				t.Fatalf("sessions before resume = %+v, want one", sessionsBefore)
			}

			now := nowUTC()
			resumed, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 100, []string{sid}, now)
			if err != nil {
				t.Fatalf("ResumeSessions: %v", err)
			}
			if len(resumed) != 1 {
				t.Fatalf("resumed attempts = %+v, want one", resumed)
			}
			attempt := resumed[0]
			if attempt.TaskID != task.ID || attempt.SessionID == nil || *attempt.SessionID != sid {
				t.Fatalf("resumed attempt = %+v, want task %s session %s", attempt, task.ID, sid)
			}
			if attempt.State != AttemptStateReserved || !attempt.PromptClaimed {
				t.Fatalf("resumed attempt state = %s claimed %v, want reserved and claimed", attempt.State, attempt.PromptClaimed)
			}
			if attempt.RepoPath != repo.Path || attempt.ServerURL != "http://127.0.0.1:4096" || attempt.ServerPID != 100 {
				t.Fatalf("resumed attempt endpoint = %+v", attempt)
			}
			if attempt.TaskStatus != StatusInProgressRunning {
				t.Fatalf("resumed attempt task status = %s, want in-progress.running", attempt.TaskStatus)
			}

			after := mustShow(t, s, task.ID)
			if after.Task.Status != StatusInProgressRunning || after.Task.StatusDetail != "" {
				t.Fatalf("task after resume = %s %q, want in-progress.running with no detail", after.Task.Status, after.Task.StatusDetail)
			}
			if !after.Task.StatusSince.Equal(now) {
				t.Fatalf("status_since = %s, want the observed %s", after.Task.StatusSince, now)
			}
			if after.Attempt == nil || after.Attempt.ID != attempt.ID {
				t.Fatalf("open attempt = %+v, want %s", after.Attempt, attempt.ID)
			}
			// The same session row is re-pointed, so Show never lists a duplicate.
			if len(after.Sessions) != 1 {
				t.Fatalf("sessions after resume = %+v, want one", after.Sessions)
			}
			if after.Sessions[0].ID != sid || after.Sessions[0].AttemptID != attempt.ID || after.Sessions[0].State != "linked" {
				t.Fatalf("re-pointed session = %+v, want %s linked to %s", after.Sessions[0], sid, attempt.ID)
			}

			// The prior attempt row is immutable.
			state, outcome, detail, finished := readAttemptRow(t, s, oldAttemptID)
			if state != oldState || outcome != oldOutcome || detail != oldDetail || finished != oldFinished {
				t.Fatalf("old attempt row changed: %s/%s/%q/%v, was %s/%s/%q/%v",
					state, outcome, detail, finished, oldState, oldOutcome, oldDetail, oldFinished)
			}

			last := after.Activity[len(after.Activity)-1]
			if last.Type != ActivityTaskStatusChanged || last.Actor != ActorSystem ||
				last.Data["reason"] != ReasonSessionResumed ||
				last.Data["old"] != string(target) || last.Data["new"] != string(StatusInProgressRunning) ||
				last.Data["attempt_id"] != attempt.ID || last.Data["session_id"] != sid {
				t.Fatalf("resume event = %+v", last)
			}
		})
	}
}

func TestResumeSessionsOlderHistoricalSessionThenFailure(t *testing.T) {
	ctx := context.Background()
	s, _ := openTestStore(t)
	project, repo := seedProjectRepo(t, s)
	task, older, oldAttemptID := closedSessionTask(t, s, project, repo, "two sessions")

	// A second review cycle creates a newer session for the same task.
	if _, err := s.Review(ctx, "alice", task.ID, ReviewRequestChanges, "again"); err != nil {
		t.Fatalf("Review: %v", err)
	}
	second := mustReserveForTask(t, s, task.ID)
	worktree := *task.Worktree // the task reuses one worktree across attempts
	newer := "ses_history_" + second.ID
	if err := s.LinkSession(ctx, second.ID, newer, "http://oc/session/"+newer, worktree); err != nil {
		t.Fatalf("LinkSession: %v", err)
	}
	mustTransition(t, s, second.ID, TriggerPromptAccepted, "")
	if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusInReview)}); err != nil {
		t.Fatalf("move to in-review: %v", err)
	}
	if err := s.FinishAttempt(ctx, second.ID, OutcomeSuccess, "ready again"); err != nil {
		t.Fatalf("FinishAttempt: %v", err)
	}

	// Resuming the older session opens the newest attempt for the task.
	resumed, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 100, []string{older}, nowUTC())
	if err != nil || len(resumed) != 1 {
		t.Fatalf("ResumeSessions = %+v, %v", resumed, err)
	}
	if got := resumed[0].SessionID; got == nil || *got != older {
		t.Fatalf("resumed session = %v, want the older %s", got, older)
	}
	after := mustShow(t, s, task.ID)
	if len(after.Sessions) != 2 {
		t.Fatalf("sessions = %+v, want the two historical sessions", after.Sessions)
	}
	sessionAttempt := map[string]string{}
	for _, session := range after.Sessions {
		sessionAttempt[session.ID] = session.AttemptID
	}
	if sessionAttempt[older] != resumed[0].ID || sessionAttempt[newer] != second.ID {
		t.Fatalf("session attempts = %v, want %s -> %s and %s -> %s", sessionAttempt, older, resumed[0].ID, newer, second.ID)
	}

	// The new attempt is the latest, so failing it fails the task even though
	// the session it resumed is older than the task's newest history.
	if err := s.FinishAttempt(ctx, resumed[0].ID, OutcomeFailure, "resumed session failed"); err != nil {
		t.Fatalf("FinishAttempt: %v", err)
	}
	failed := mustShow(t, s, task.ID)
	if failed.Task.Status != StatusFailed || failed.Task.StatusDetail != "resumed session failed" {
		t.Fatalf("task after resumed failure = %s %q", failed.Task.Status, failed.Task.StatusDetail)
	}
	if failed.Attempt != nil {
		t.Fatalf("failed task still has an open attempt: %+v", failed.Attempt)
	}
	if state, _, _, _ := readAttemptRow(t, s, oldAttemptID); state != string(AttemptStateSuccess) {
		t.Fatalf("older historical attempt = %s, want its original success", state)
	}
}

func TestResumeSessionsSkipsBlockedManualAndOpenAttempts(t *testing.T) {
	ctx := context.Background()
	s, _ := openTestStore(t)
	project, repo := seedProjectRepo(t, s)

	blocked, sid, _ := closedSessionInState(t, s, project, repo, StatusBlockedManual)
	if resumed, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 100, []string{sid}, nowUTC()); err != nil || len(resumed) != 0 {
		t.Fatalf("ResumeSessions on a manual block = %+v, %v; want none", resumed, err)
	}
	if after := mustShow(t, s, blocked.ID); after.Task.Status != StatusBlockedManual ||
		after.Task.StatusDetail != "hold" || after.Attempt != nil {
		t.Fatalf("manual block was lifted: %+v", after)
	}

	// A task whose session is still owned by an open attempt is not attached.
	openTask := queuedTask(t, s, project, repo, "open", PriorityMedium)
	open := mustReserveForTask(t, s, openTask.ID)
	worktree := mustRecordWorktree(t, s, open.ID)
	openSID := "ses_open_" + open.ID
	if err := s.LinkSession(ctx, open.ID, openSID, "http://oc/session/"+openSID, worktree); err != nil {
		t.Fatalf("LinkSession: %v", err)
	}
	if resumed, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 100, []string{openSID}, nowUTC()); err != nil || len(resumed) != 0 {
		t.Fatalf("ResumeSessions on an open attempt = %+v, %v; want none", resumed, err)
	}
	attempts, err := s.ListOpenAttempts(ctx)
	if err != nil || len(attempts) != 1 || attempts[0].ID != open.ID {
		t.Fatalf("open attempts = %+v, %v; want only %s", attempts, err, open.ID)
	}

	// A session the sessions table does not know is ignored.
	if resumed, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 100, []string{"ses_unrelated"}, nowUTC()); err != nil || len(resumed) != 0 {
		t.Fatalf("ResumeSessions on an unrelated session = %+v, %v; want none", resumed, err)
	}
}

func TestResumeSessionsNewestActiveSessionWins(t *testing.T) {
	ctx := context.Background()
	s, _ := openTestStore(t)
	project, repo := seedProjectRepo(t, s)
	task, older, _ := closedSessionTask(t, s, project, repo, "two active")

	if _, err := s.Review(ctx, "alice", task.ID, ReviewRequestChanges, "again"); err != nil {
		t.Fatalf("Review: %v", err)
	}
	second := mustReserveForTask(t, s, task.ID)
	worktree := *task.Worktree // the task reuses one worktree across attempts
	newer := "ses_history_" + second.ID
	if err := s.LinkSession(ctx, second.ID, newer, "http://oc/session/"+newer, worktree); err != nil {
		t.Fatalf("LinkSession: %v", err)
	}
	mustTransition(t, s, second.ID, TriggerPromptAccepted, "")
	if _, err := s.UpdateTask(ctx, "alice", task.ID, TaskPatch{Status: statusPointer(StatusInReview)}); err != nil {
		t.Fatalf("move to in-review: %v", err)
	}
	if err := s.FinishAttempt(ctx, second.ID, OutcomeSuccess, "ready again"); err != nil {
		t.Fatalf("FinishAttempt: %v", err)
	}

	// Both sessions are active; the newest link must win deterministically.
	resumed, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 100, []string{older, newer}, nowUTC())
	if err != nil {
		t.Fatalf("ResumeSessions: %v", err)
	}
	if len(resumed) != 1 {
		t.Fatalf("resumed attempts = %+v, want exactly one", resumed)
	}
	if got := resumed[0].SessionID; got == nil || *got != newer {
		t.Fatalf("resumed session = %v, want the newest %s", got, newer)
	}
	open, err := s.ListOpenAttempts(ctx)
	if err != nil || len(open) != 1 || open[0].TaskID != task.ID || open[0].ID != resumed[0].ID {
		t.Fatalf("open attempts = %+v, %v; want one attempt for %s", open, err, task.ID)
	}
}

func TestResumeSessionsValidatesEndpoint(t *testing.T) {
	ctx := context.Background()
	s, _ := openTestStore(t)
	if _, err := s.ResumeSessions(ctx, "  ", 100, []string{"ses_x"}, time.Time{}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("blank URL error = %v, want ErrInvalid", err)
	}
	if _, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 0, []string{"ses_x"}, time.Time{}); !errors.Is(err, ErrInvalid) {
		t.Fatalf("zero PID error = %v, want ErrInvalid", err)
	}
	resumed, err := s.ResumeSessions(ctx, "http://127.0.0.1:4096", 100, nil, time.Time{})
	if err != nil || len(resumed) != 0 {
		t.Fatalf("ResumeSessions with no sessions = %+v, %v; want none", resumed, err)
	}
}
