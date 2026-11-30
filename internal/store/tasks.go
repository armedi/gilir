package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"maps"
	"strconv"
	"strings"
	"time"

	"github.com/armedi/gilir/internal/taskid"
)

const taskColumns = `id, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at`

func scanTask(sc scanner) (Task, error) {
	var (
		task        Task
		status      string
		statusSince string
		priority    string
		worktree    sql.NullString
		createdAt   string
		updatedAt   string
	)
	if err := sc.Scan(
		&task.ID, &task.ProjectID, &task.RepoID, &task.Title, &task.Body,
		&status, &task.StatusDetail, &statusSince, &priority, &worktree, &createdAt, &updatedAt,
	); err != nil {
		return Task{}, err
	}
	task.Status = Status(status)
	if !task.Status.IsLeaf() {
		return Task{}, fmt.Errorf("store: task %s has unsupported status %q", task.ID, status)
	}
	task.Priority = Priority(priority)
	if !task.Priority.Valid() {
		return Task{}, fmt.Errorf("store: task %s has unsupported priority %q", task.ID, priority)
	}
	task.Worktree = nullableText(worktree)
	var err error
	task.StatusSince, err = parseTime(statusSince)
	if err != nil {
		return Task{}, fmt.Errorf("store: task %s status_since: %w", task.ID, err)
	}
	task.CreatedAt, err = parseTime(createdAt)
	if err != nil {
		return Task{}, fmt.Errorf("store: task %s created_at: %w", task.ID, err)
	}
	task.UpdatedAt, err = parseTime(updatedAt)
	if err != nil {
		return Task{}, fmt.Errorf("store: task %s updated_at: %w", task.ID, err)
	}
	return task, nil
}

// nullableText converts an optional text column to a pointer, treating an
// empty value as absent.
func nullableText(value sql.NullString) *string {
	if !value.Valid || strings.TrimSpace(value.String) == "" {
		return nil
	}
	return stringPointer(value.String)
}

func taskByID(ctx context.Context, tx *transaction, taskID string) (Task, error) {
	task, err := scanTask(tx.QueryRowContext(ctx, `SELECT `+taskColumns+` FROM tasks WHERE id = ?`, taskID))
	if errors.Is(err, sql.ErrNoRows) {
		return Task{}, fmt.Errorf("%w: task %s", ErrNotFound, taskID)
	}
	if err != nil {
		return Task{}, fmt.Errorf("store: load task %s: %w", taskID, err)
	}
	return task, nil
}

// creatableStatus maps a requested creation status to the leaf a new task
// starts in. Only human-owned entry states are accepted; every runtime state
// is reached through the state machine.
func creatableStatus(status Status) (Status, error) {
	switch status {
	case "", StatusBacklog:
		return StatusBacklog, nil
	case StatusTodo, StatusTodoQueued:
		return StatusTodoQueued, nil
	case StatusInReview, StatusDone:
		return status, nil
	default:
		return "", fmt.Errorf("%w: a task cannot be created as %q; use backlog, todo, in-review or done", ErrInvalid, status)
	}
}

// CreateTask creates a task targeting one repository in its project. A blank
// status defaults to backlog, todo means todo.queued, and a blank priority
// defaults to medium.
func (s *Store) CreateTask(ctx context.Context, actor string, in CreateTaskParams) (Task, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return Task{}, err
	}
	if in.ProjectID < 0 {
		return Task{}, fmt.Errorf("%w: project must be a non-negative ID", ErrInvalid)
	}
	if err := validateID("repository", in.RepoID); err != nil {
		return Task{}, err
	}
	title := strings.TrimSpace(in.Title)
	if title == "" {
		return Task{}, fmt.Errorf("%w: task title is required", ErrInvalid)
	}
	status, err := creatableStatus(in.Status)
	if err != nil {
		return Task{}, err
	}
	priority := in.Priority
	if priority == "" {
		priority = PriorityMedium
	}
	if !priority.Valid() {
		return Task{}, fmt.Errorf("%w: unsupported task priority %q", ErrInvalid, priority)
	}

	var created Task
	err = s.withTx(ctx, func(tx *transaction) error {
		projectID := in.ProjectID
		if projectID > 0 {
			if _, err := requireProjectName(ctx, tx, projectID); err != nil {
				return err
			}
		}
		repo, err := repoByID(ctx, tx, in.RepoID)
		if err != nil {
			return err
		}
		if projectID == 0 {
			switch len(repo.ProjectIDs) {
			case 1:
				projectID = repo.ProjectIDs[0]
			case 0:
				return fmt.Errorf("%w: repository %d is not linked to any project", ErrConflict, in.RepoID)
			default:
				return fmt.Errorf("%w: project_id is required: repository %d belongs to projects %v",
					ErrInvalid, in.RepoID, repo.ProjectIDs)
			}
		} else {
			linked, err := projectRepoLinked(ctx, tx, projectID, in.RepoID)
			if err != nil {
				return err
			}
			if !linked {
				return fmt.Errorf("%w: repository %d does not belong to project %d", ErrInvalid, in.RepoID, projectID)
			}
		}

		now := nowUTC()
		result, err := tx.ExecContext(ctx, `
			INSERT INTO tasks (project_id, repo_id, title, body, status, status_since, priority, created_at, updated_at)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			projectID, in.RepoID, title, in.Body, string(status), formatTime(now), string(priority),
			formatTime(now), formatTime(now),
		)
		if err != nil {
			return fmt.Errorf("store: create task: %w", mapConstraintError(err))
		}
		seq, err := result.LastInsertId()
		if err != nil {
			return fmt.Errorf("store: read task sequence: %w", err)
		}
		id := taskid.Format(seq)
		created = Task{
			ID:          id,
			ProjectID:   projectID,
			RepoID:      in.RepoID,
			Title:       title,
			Body:        in.Body,
			Status:      status,
			StatusSince: now,
			Priority:    priority,
			CreatedAt:   now,
			UpdatedAt:   now,
		}
		_, err = appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskCreated,
			Actor:     actor,
			TaskID:    stringPointer(id),
			ProjectID: int64Pointer(projectID),
			Timestamp: now,
			Data: map[string]any{
				"repo_id":  in.RepoID,
				"title":    title,
				"status":   string(status),
				"priority": string(priority),
			},
		})
		return err
	})
	if err != nil {
		return Task{}, err
	}
	return created, nil
}

// DeleteTask removes a task and its local dispatch history. A task with a
// reserved dispatch attempt or an incoming dependency cannot be deleted.
// Outgoing dependencies and terminal attempts and their sessions are removed in
// the same transaction that appends the task.deleted audit event;
// the append-only activity history is never discarded.
func (s *Store) DeleteTask(ctx context.Context, actor string, taskID string) error {
	actor, err := normalizeActor(actor)
	if err != nil {
		return err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return err
	}

	return s.withTx(ctx, func(tx *transaction) error {
		task, err := taskByID(ctx, tx, taskID)
		if err != nil {
			return err
		}

		var reservedAttempt string
		err = tx.QueryRowContext(ctx, `
			SELECT id
			FROM dispatch_attempts
			WHERE task_id = ? AND state = 'reserved'
			ORDER BY seq
			LIMIT 1`, taskID,
		).Scan(&reservedAttempt)
		if err == nil {
			return fmt.Errorf("%w: task %s has reserved dispatch attempt %s; wait for it to finish before deleting the task",
				ErrConflict, taskID, reservedAttempt)
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("store: load reserved task attempt: %w", err)
		}

		rows, err := tx.QueryContext(ctx,
			`SELECT task_id FROM task_dependencies WHERE depends_on_id = ? ORDER BY length(task_id), task_id`, taskID,
		)
		if err != nil {
			return fmt.Errorf("store: list task dependents: %w", err)
		}
		dependentIDs := []string{}
		for rows.Next() {
			var dependentID string
			if err := rows.Scan(&dependentID); err != nil {
				rows.Close()
				return fmt.Errorf("store: scan task dependent: %w", err)
			}
			dependentIDs = append(dependentIDs, dependentID)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return fmt.Errorf("store: list task dependents: %w", err)
		}
		rows.Close()
		if len(dependentIDs) > 0 {
			return fmt.Errorf("%w: task %s still has incoming dependencies from tasks %v; remove those dependencies before deleting the task",
				ErrConflict, taskID, dependentIDs)
		}

		if _, err := tx.ExecContext(ctx,
			`DELETE FROM task_dependencies WHERE task_id = ?`, taskID,
		); err != nil {
			return fmt.Errorf("store: delete task %s dependencies: %w", taskID, err)
		}
		if _, err := tx.ExecContext(ctx, `
			DELETE FROM sessions
			WHERE attempt_id IN (
				SELECT id FROM dispatch_attempts
				WHERE task_id = ? AND state <> 'reserved'
			)`, taskID,
		); err != nil {
			return fmt.Errorf("store: delete task %s sessions: %w", taskID, err)
		}
		if _, err := tx.ExecContext(ctx,
			`DELETE FROM dispatch_attempts WHERE task_id = ? AND state <> 'reserved'`, taskID,
		); err != nil {
			return fmt.Errorf("store: delete task %s dispatch attempts: %w", taskID, err)
		}
		if _, err := tx.ExecContext(ctx,
			`DELETE FROM tasks WHERE id = ?`, taskID,
		); err != nil {
			return fmt.Errorf("store: delete task %s: %w", taskID, err)
		}
		if err := clearWorktreeName(ctx, tx, taskID); err != nil {
			return err
		}

		_, err = appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskDeleted,
			Actor:     actor,
			TaskID:    stringPointer(taskID),
			ProjectID: int64Pointer(task.ProjectID),
		})
		return err
	})
}

// UpdateTask applies a partial edit. Nil patch fields are unchanged. A no-op
// patch writes no audit event. A status change is resolved to one state
// machine trigger:
//
//   - todo (or todo.queued) queues the task; from in-review it requests
//     changes, which requires Message and lands in todo.changes_requested;
//   - backlog unqueues it;
//   - in-review and done record a human or agent decision. Moving an idle
//     task (waiting.idle, blocked.timeout_idle) closes its open attempt as a
//     success in the same transaction.
//
// Moving an unprompted in-progress.starting task back to todo or backlog
// abandons its attempt. Runtime states (in-progress.*, waiting.*, blocked.*,
// failed) and the machine-owned todo substates cannot be requested directly.
func (s *Store) UpdateTask(ctx context.Context, actor string, taskID string, patch TaskPatch) (Task, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return Task{}, err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return Task{}, err
	}

	if patch.Title != nil {
		title := strings.TrimSpace(*patch.Title)
		if title == "" {
			return Task{}, fmt.Errorf("%w: task title is required", ErrInvalid)
		}
		patch.Title = &title
	}
	if patch.Priority != nil && !patch.Priority.Valid() {
		return Task{}, fmt.Errorf("%w: unsupported task priority %q", ErrInvalid, *patch.Priority)
	}
	if patch.Status != nil && !patch.Status.ValidFilter() {
		return Task{}, fmt.Errorf("%w: unsupported task status %q", ErrInvalid, *patch.Status)
	}
	if patch.RepoID != nil {
		if err := validateID("repository", *patch.RepoID); err != nil {
			return Task{}, err
		}
	}
	message := ""
	if patch.Message != nil {
		message = strings.TrimSpace(*patch.Message)
	}

	var updated Task
	err = s.withTx(ctx, func(tx *transaction) error {
		old, err := taskByID(ctx, tx, taskID)
		if err != nil {
			return err
		}

		trigger, statusChanged, err := updateTrigger(old.Status, patch.Status)
		if err != nil {
			return fmt.Errorf("task %s: %w", taskID, err)
		}
		if trigger == TriggerRequestChanges {
			if message == "" {
				return fmt.Errorf("%w: a message is required when requesting changes", ErrInvalid)
			}
		} else if message != "" {
			return fmt.Errorf("%w: a message is only valid when requesting changes", ErrInvalid)
		}
		if statusChanged {
			if err := explainRefusedUpdate(ctx, tx, old, trigger, *patch.Status); err != nil {
				return err
			}
		}

		newTitle := old.Title
		newBody := old.Body
		newPriority := old.Priority
		newRepoID := old.RepoID
		if patch.Title != nil {
			newTitle = *patch.Title
		}
		if patch.Body != nil {
			newBody = *patch.Body
		}
		if patch.Priority != nil {
			newPriority = *patch.Priority
		}
		if patch.RepoID != nil {
			newRepoID = *patch.RepoID
		}

		repoChanged := newRepoID != old.RepoID
		if repoChanged {
			if old.Worktree != nil {
				return fmt.Errorf("%w: task %s already has worktree %s; its repository cannot change",
					ErrConflict, taskID, *old.Worktree)
			}
			open, err := hasOpenAttempt(ctx, tx, taskID)
			if err != nil {
				return err
			}
			if open {
				return fmt.Errorf("%w: task %s has an outstanding dispatch attempt", ErrConflict, taskID)
			}
			linked, err := projectRepoLinked(ctx, tx, old.ProjectID, newRepoID)
			if err != nil {
				return err
			}
			if !linked {
				return fmt.Errorf("%w: repository %d does not belong to project %d", ErrInvalid, newRepoID, old.ProjectID)
			}
			if err := clearWorktreeName(ctx, tx, taskID); err != nil {
				return err
			}
		}

		titleChanged := newTitle != old.Title
		bodyChanged := newBody != old.Body
		priorityChanged := newPriority != old.Priority

		if !statusChanged && !titleChanged && !bodyChanged && !priorityChanged && !repoChanged {
			updated = old
			return nil
		}

		now := nowUTC()
		if titleChanged || bodyChanged || priorityChanged || repoChanged {
			if _, err := tx.ExecContext(ctx, `
				UPDATE tasks
				SET title = ?, body = ?, priority = ?, repo_id = ?, updated_at = ?
				WHERE id = ?`,
				newTitle, newBody, string(newPriority), newRepoID, formatTime(now), taskID,
			); err != nil {
				return fmt.Errorf("store: update task %s: %w", taskID, err)
			}
			oldFields := map[string]any{}
			newFields := map[string]any{}
			if titleChanged {
				oldFields["title"] = old.Title
				newFields["title"] = newTitle
			}
			if bodyChanged {
				oldFields["body"] = old.Body
				newFields["body"] = newBody
			}
			if priorityChanged {
				oldFields["priority"] = string(old.Priority)
				newFields["priority"] = string(newPriority)
			}
			if repoChanged {
				oldFields["repo_id"] = old.RepoID
				newFields["repo_id"] = newRepoID
			}
			if _, err := appendActivity(ctx, tx, activityInput{
				Type:      ActivityTaskUpdated,
				Actor:     actor,
				TaskID:    stringPointer(taskID),
				ProjectID: int64Pointer(old.ProjectID),
				Timestamp: now,
				Data:      map[string]any{"old": oldFields, "new": newFields},
			}); err != nil {
				return err
			}
		}

		if statusChanged {
			if trigger == TriggerRequestChanges {
				if _, err := appendActivity(ctx, tx, activityInput{
					Type:      ActivityTaskCommented,
					Actor:     actor,
					TaskID:    stringPointer(taskID),
					ProjectID: int64Pointer(old.ProjectID),
					Timestamp: now,
					Data:      map[string]any{"message": message},
				}); err != nil {
					return err
				}
			}
			open, err := openAttemptOf(ctx, tx, taskID)
			if err != nil {
				return err
			}
			moved, _, err := applyTransition(ctx, tx, actor, old, trigger, fireArgs{
				HasOpenAttempt: open != nil,
				HasMessage:     message != "",
			}, now, nil)
			if err != nil {
				return err
			}
			if err := settleAttemptAfterMove(ctx, tx, old, moved, open, now); err != nil {
				return err
			}
		}

		updated, err = taskByID(ctx, tx, taskID)
		return err
	})
	if err != nil {
		return Task{}, err
	}
	return updated, nil
}

// updateTrigger resolves a requested status to the trigger that reaches it
// from current. changed is false when the task is already there: the exact
// leaf, or any leaf below a requested parent.
func updateTrigger(current Status, requested *Status) (trigger Trigger, changed bool, err error) {
	if requested == nil || *requested == current || (requested.IsSuperstate() && current.In(*requested)) {
		return "", false, nil
	}
	switch *requested {
	case StatusTodo, StatusTodoQueued:
		if current == StatusInReview {
			return TriggerRequestChanges, true, nil
		}
		return TriggerQueue, true, nil
	case StatusBacklog:
		return TriggerUnqueue, true, nil
	case StatusInReview:
		return TriggerMarkInReview, true, nil
	case StatusDone:
		return TriggerMarkDone, true, nil
	default:
		if requested.In(StatusBlocked) {
			return "", false, fmt.Errorf("%w: use `gilir block` to block a task", ErrInvalid)
		}
		return "", false, fmt.Errorf("%w: status %s is managed by the scheduler and cannot be set directly", ErrInvalid, *requested)
	}
}

// explainRefusedUpdate turns a status change the machine refuses into an
// actionable error, or returns nil when the machine permits it.
func explainRefusedUpdate(ctx context.Context, tx *transaction, task Task, trigger Trigger, requested Status) error {
	open, err := openAttemptOf(ctx, tx, task.ID)
	if err != nil {
		return err
	}
	if canFire(task.Status, trigger, fireArgs{HasOpenAttempt: open != nil, HasMessage: trigger == TriggerRequestChanges}) {
		return nil
	}
	switch {
	case task.Status == StatusBlockedTimeoutInput:
		return fmt.Errorf("%w: task %s cannot move to %s: %s", ErrConflict, task.ID, requested, waitingForInputHint(open))
	case task.Status == StatusBlockedManual:
		return fmt.Errorf("%w: task %s is blocked; unblock it before moving it to %s", ErrConflict, task.ID, requested)
	case task.Status.In(StatusInProgress) || task.Status.In(StatusWaiting) || task.Status.In(StatusBlockedTimeout):
		return fmt.Errorf("%w: task %s is %s; the scheduler owns it until its OpenCode session settles (block it to take it back)",
			ErrConflict, task.ID, task.Status)
	default:
		return fmt.Errorf("%w: task %s cannot move from %s to %s", ErrConflict, task.ID, task.Status, requested)
	}
}

// waitingForInputHint names the OpenCode session a timed-out task still
// waits on and where to answer it.
func waitingForInputHint(open *openAttempt) string {
	if open == nil || open.SessionID == "" {
		return "its OpenCode session is still waiting for input; answer it in OpenCode or stop that session first"
	}
	hint := "session " + open.SessionID + " is still waiting for input; answer it in OpenCode"
	if open.SessionURL != "" {
		hint += " (" + open.SessionURL + ")"
	}
	return hint + " or stop that session first"
}

// settleAttemptAfterMove applies the attempt side effects of a human status
// change in the same transaction: an idle attempt is closed as a success when
// its task is moved to review or done, and a reservation that never created a
// session is abandoned when its task leaves the run. A reservation with a
// linked session is left to the watcher: only it can tell whether the prompt
// was accepted, and abandoning a prompted attempt would cut off live work.
func settleAttemptAfterMove(ctx context.Context, tx *transaction, before, after Task, open *openAttempt, now time.Time) error {
	if open == nil || before.Status == after.Status {
		return nil
	}
	switch {
	case before.Status == StatusInProgressStarting && !after.Status.In(StatusInProgress) && !open.PromptClaimed:
		// The attempt was still starting and no prompt was claimed for it, so
		// nothing can be on the wire. Abandoning it keeps a blocked task from
		// being prompted afterwards. A claimed prompt is left for the watcher
		// to observe and close instead.
		return finishAttemptTx(ctx, tx, after, open.ID, OutcomeAbandoned,
			fmt.Sprintf("task moved to %s before the prompt was accepted", after.Status), now)
	case (before.Status == StatusInProgressSettling ||
		before.Status == StatusWaitingIdle ||
		before.Status == StatusBlockedTimeoutIdle) && after.Status.ClearsDependency():
		return finishAttemptTx(ctx, tx, after, open.ID, OutcomeSuccess,
			fmt.Sprintf("task moved to %s while the OpenCode session was idle", after.Status), now)
	}
	return nil
}

// Block appends a required Markdown message as a comment and moves the task to
// blocked.manual in one transaction, recording the message as its status
// detail. Only todo, in-progress and waiting tasks can be blocked; backlog is
// not queued so it has nothing to block, and a blocked task is a conflict
// because the message would be an ordinary comment. Blocking an unprompted
// in-progress.starting task abandons its attempt. A running session is left
// alone: OpenCode activity never lifts a manual block.
func (s *Store) Block(ctx context.Context, actor string, taskID, message string) (Task, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return Task{}, err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return Task{}, err
	}
	message = strings.TrimSpace(message)
	if message == "" {
		return Task{}, fmt.Errorf("%w: a message is required when blocking a task", ErrInvalid)
	}

	var task Task
	err = s.withTx(ctx, func(tx *transaction) error {
		current, err := taskByID(ctx, tx, taskID)
		if err != nil {
			return err
		}
		if !canFire(current.Status, TriggerBlock, fireArgs{Detail: message}) {
			if current.Status.In(StatusBlocked) {
				return fmt.Errorf("%w: task %s is already blocked; add an ordinary comment instead", ErrConflict, taskID)
			}
			return fmt.Errorf("%w: task %s is %s; only todo, in-progress and waiting tasks can be blocked",
				ErrConflict, taskID, current.Status)
		}
		open, err := openAttemptOf(ctx, tx, taskID)
		if err != nil {
			return err
		}

		now := nowUTC()
		if _, err := appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskCommented,
			Actor:     actor,
			TaskID:    stringPointer(taskID),
			ProjectID: int64Pointer(current.ProjectID),
			Timestamp: now,
			Data:      map[string]any{"message": message},
		}); err != nil {
			return err
		}
		moved, _, err := applyTransition(ctx, tx, actor, current, TriggerBlock, fireArgs{
			Detail: message, HasOpenAttempt: open != nil,
		}, now, nil)
		if err != nil {
			return err
		}
		if err := settleAttemptAfterMove(ctx, tx, current, moved, open, now); err != nil {
			return err
		}
		task, err = taskByID(ctx, tx, taskID)
		return err
	})
	if err != nil {
		return Task{}, err
	}
	return task, nil
}

// AbandonedForFreshAttempt is the outcome detail of an idle attempt closed by
// Unblock so the task can be dispatched again. Its session did real work, so
// the next attempt is told to continue from it.
const AbandonedForFreshAttempt = "unblocked for a fresh attempt"

// Unblock lifts a block in one transaction, optionally recording a Markdown
// message as a comment with purpose "unblock":
//
//   - blocked.manual with an open attempt (the session was still running)
//     resumes in-progress.running; without one it re-queues as todo.unblocked,
//     which is dispatched ahead of its priority peers;
//   - blocked.timeout_idle closes the idle attempt as abandoned and re-queues
//     as todo.unblocked for a fresh attempt;
//   - blocked.timeout_input is refused, naming the OpenCode session that still
//     waits for an answer, because a fresh attempt would race it.
func (s *Store) Unblock(ctx context.Context, actor string, taskID, message string) (Task, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return Task{}, err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return Task{}, err
	}
	message = strings.TrimSpace(message)

	var task Task
	err = s.withTx(ctx, func(tx *transaction) error {
		current, err := taskByID(ctx, tx, taskID)
		if err != nil {
			return err
		}
		open, err := openAttemptOf(ctx, tx, taskID)
		if err != nil {
			return err
		}
		args := fireArgs{HasOpenAttempt: open != nil}
		if !canFire(current.Status, TriggerUnblock, args) {
			if current.Status == StatusBlockedTimeoutInput {
				return fmt.Errorf("%w: task %s cannot be unblocked: %s", ErrConflict, taskID, waitingForInputHint(open))
			}
			return fmt.Errorf("%w: task %s is not blocked", ErrConflict, taskID)
		}

		now := nowUTC()
		if message != "" {
			if _, err := appendActivity(ctx, tx, activityInput{
				Type:      ActivityTaskCommented,
				Actor:     actor,
				TaskID:    stringPointer(taskID),
				ProjectID: int64Pointer(current.ProjectID),
				Timestamp: now,
				Data:      map[string]any{"message": message, "purpose": CommentPurposeUnblock},
			}); err != nil {
				return err
			}
		}
		moved, _, err := applyTransition(ctx, tx, actor, current, TriggerUnblock, args, now, nil)
		if err != nil {
			return err
		}
		if open != nil && moved.Status == StatusTodoUnblocked {
			if err := finishAttemptTx(ctx, tx, moved, open.ID, OutcomeAbandoned, AbandonedForFreshAttempt, now); err != nil {
				return err
			}
		}
		task, err = taskByID(ctx, tx, taskID)
		return err
	})
	if err != nil {
		return Task{}, err
	}
	return task, nil
}

// hasOpenAttempt reports whether the task has a reserved dispatch attempt.
func hasOpenAttempt(ctx context.Context, tx *transaction, taskID string) (bool, error) {
	open, err := openAttemptOf(ctx, tx, taskID)
	return open != nil, err
}

// AbandonAttemptBeforePrompt terminalizes a reserved attempt as abandoned when
// its task left the run (it is no longer in a scheduler-owned state) before a
// prompt was sent, in one transaction with the check. It reports whether the
// attempt was abandoned, so a watcher racing a human move cannot prompt a task
// that just left the queue: the method reads the same state it acts on. A task
// still in a runtime state keeps its attempt, so a prompt OpenCode dropped is
// resent with the same message ID.
func (s *Store) AbandonAttemptBeforePrompt(ctx context.Context, attemptID string) (bool, error) {
	attemptID = strings.TrimSpace(attemptID)
	if attemptID == "" {
		return false, fmt.Errorf("%w: attempt ID is required", ErrInvalid)
	}

	var abandoned bool
	err := s.withTx(ctx, func(tx *transaction) error {
		attempt, _, err := s.attemptByID(ctx, tx, attemptID)
		if err != nil {
			return err
		}
		if attempt.State != AttemptStateReserved {
			// The attempt was closed by a concurrent write. It is no longer a
			// bootstrap candidate; reporting it as abandoned stops the caller
			// from prompting a session nothing will reconcile.
			abandoned = true
			return nil
		}
		task, err := taskByID(ctx, tx, attempt.TaskID)
		if err != nil {
			return err
		}
		if task.Status.SchedulerOwned() {
			return nil
		}
		if attempt.PromptClaimed {
			// A prompt may already be on the wire: abandoning this attempt
			// would leave live work attached to a closed attempt. Leave it for
			// the watcher, which observes the session and closes it.
			return nil
		}
		reason := fmt.Sprintf("task moved to %s before the prompt was sent", task.Status)
		if task.Status.In(StatusBlocked) {
			reason = "task was blocked before the prompt was sent"
		}
		// An abandoned outcome never changes task state; only the attempt and
		// its sessions settle.
		if err := finishAttemptTx(ctx, tx, task, attemptID, OutcomeAbandoned, reason, nowUTC()); err != nil {
			return err
		}
		abandoned = true
		return nil
	})
	if err != nil {
		return false, err
	}
	return abandoned, nil
}

// SetDependency adds or removes a blocker relationship. Both tasks must belong
// to the same project. Adding a dependency that would create a cycle fails with
// ErrConflict. Duplicate adds and removes are no-ops without audit events.
func (s *Store) SetDependency(ctx context.Context, actor string, taskID, dependsOnTaskID string, present bool) error {
	actor, err := normalizeActor(actor)
	if err != nil {
		return err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return err
	}
	if dependsOnTaskID, err = normalizeTaskID(dependsOnTaskID); err != nil {
		return err
	}
	if taskID == dependsOnTaskID {
		return fmt.Errorf("%w: a task cannot depend on itself", ErrInvalid)
	}

	return s.withTx(ctx, func(tx *transaction) error {
		projectID, err := requireTask(ctx, tx, taskID)
		if err != nil {
			return err
		}
		blockerProjectID, err := requireTask(ctx, tx, dependsOnTaskID)
		if err != nil {
			return err
		}
		if projectID != blockerProjectID {
			return fmt.Errorf("%w: dependencies must stay inside one project", ErrInvalid)
		}

		var marker int
		err = tx.QueryRowContext(ctx,
			`SELECT 1 FROM task_dependencies WHERE task_id = ? AND depends_on_id = ?`,
			taskID, dependsOnTaskID,
		).Scan(&marker)
		exists := err == nil
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("store: load dependency: %w", err)
		}

		if present {
			if exists {
				return nil
			}
			cycle, err := dependencyCreatesCycle(ctx, tx, taskID, dependsOnTaskID)
			if err != nil {
				return err
			}
			if cycle {
				return fmt.Errorf("%w: dependency would create a cycle", ErrConflict)
			}
			now := nowUTC()
			if _, err := tx.ExecContext(ctx,
				`INSERT INTO task_dependencies (task_id, depends_on_id, project_id, created_at) VALUES (?, ?, ?, ?)`,
				taskID, dependsOnTaskID, projectID, formatTime(now),
			); err != nil {
				return fmt.Errorf("store: add dependency: %w", mapConstraintError(err))
			}
			if _, err := tx.ExecContext(ctx,
				`UPDATE tasks SET updated_at = ? WHERE id = ?`, formatTime(now), taskID,
			); err != nil {
				return fmt.Errorf("store: touch task after dependency add: %w", err)
			}
			_, err = appendActivity(ctx, tx, activityInput{
				Type:      ActivityDependencyAdded,
				Actor:     actor,
				TaskID:    stringPointer(taskID),
				ProjectID: int64Pointer(projectID),
				Timestamp: now,
				Data:      map[string]any{"depends_on_id": dependsOnTaskID},
			})
			return err
		}

		if !exists {
			return nil
		}
		now := nowUTC()
		if _, err := tx.ExecContext(ctx,
			`DELETE FROM task_dependencies WHERE task_id = ? AND depends_on_id = ?`,
			taskID, dependsOnTaskID,
		); err != nil {
			return fmt.Errorf("store: remove dependency: %w", err)
		}
		if _, err := tx.ExecContext(ctx,
			`UPDATE tasks SET updated_at = ? WHERE id = ?`, formatTime(now), taskID,
		); err != nil {
			return fmt.Errorf("store: touch task after dependency remove: %w", err)
		}
		_, err = appendActivity(ctx, tx, activityInput{
			Type:      ActivityDependencyRemoved,
			Actor:     actor,
			TaskID:    stringPointer(taskID),
			ProjectID: int64Pointer(projectID),
			Timestamp: now,
			Data:      map[string]any{"depends_on_id": dependsOnTaskID},
		})
		return err
	})
}

func dependencyCreatesCycle(ctx context.Context, tx *transaction, taskID, dependsOnTaskID string) (bool, error) {
	var found int
	err := tx.QueryRowContext(ctx, `
		WITH RECURSIVE reachable(id) AS (
			SELECT depends_on_id FROM task_dependencies WHERE task_id = ?
			UNION
			SELECT d.depends_on_id
			FROM task_dependencies d
			JOIN reachable r ON d.task_id = r.id
		)
		SELECT 1 FROM reachable WHERE id = ? LIMIT 1`,
		dependsOnTaskID, taskID,
	).Scan(&found)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("store: check dependency cycle: %w", err)
	}
	return true, nil
}

// Comment appends a comment as an immutable task.commented activity record.
// Blank comments are rejected.
func (s *Store) Comment(ctx context.Context, actor string, taskID string, message string) (Activity, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return Activity{}, err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return Activity{}, err
	}
	if strings.TrimSpace(message) == "" {
		return Activity{}, fmt.Errorf("%w: comment message is required", ErrInvalid)
	}

	var comment Activity
	err = s.withTx(ctx, func(tx *transaction) error {
		projectID, err := requireTask(ctx, tx, taskID)
		if err != nil {
			return err
		}
		comment, err = appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskCommented,
			Actor:     actor,
			TaskID:    stringPointer(taskID),
			ProjectID: int64Pointer(projectID),
			Data:      map[string]any{"message": message},
		})
		return err
	})
	if err != nil {
		return Activity{}, err
	}
	return comment, nil
}

// EditComment appends an edit event for an existing comment. The comment must
// be a task.commented event on taskID owned by actor. Removed comments cannot
// be edited.
func (s *Store) EditComment(ctx context.Context, actor string, taskID string, commentID int64, message string) (Activity, error) {
	if strings.TrimSpace(message) == "" {
		return Activity{}, fmt.Errorf("%w: comment message is required", ErrInvalid)
	}
	return s.mutateComment(ctx, actor, taskID, commentID, ActivityTaskCommentEdited, map[string]any{"message": message})
}

// RemoveComment appends a removal event for an existing comment. The comment
// must be a task.commented event on taskID owned by actor. Removing an already
// removed comment is a conflict.
func (s *Store) RemoveComment(ctx context.Context, actor string, taskID string, commentID int64) (Activity, error) {
	return s.mutateComment(ctx, actor, taskID, commentID, ActivityTaskCommentRemoved, nil)
}

// mutateComment validates a comment mutation and appends its audit event in
// one transaction. Removal is terminal, so a removed comment cannot be mutated
// again.
func (s *Store) mutateComment(ctx context.Context, actor string, taskID string, commentID int64, activityType string, data map[string]any) (Activity, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return Activity{}, err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return Activity{}, err
	}
	if err := validateID("comment", commentID); err != nil {
		return Activity{}, err
	}
	commentKey := strconv.FormatInt(commentID, 10)
	if data == nil {
		data = map[string]any{}
	}

	var mutation Activity
	err = s.withTx(ctx, func(tx *transaction) error {
		projectID, err := commentProjectID(ctx, tx, actor, taskID, commentID)
		if err != nil {
			return err
		}
		removed, err := commentRemoved(ctx, tx, taskID, commentKey)
		if err != nil {
			return err
		}
		if removed {
			return fmt.Errorf("%w: comment %d has been removed", ErrConflict, commentID)
		}
		data["comment_id"] = commentKey
		mutation, err = appendActivity(ctx, tx, activityInput{
			Type:      activityType,
			Actor:     actor,
			TaskID:    stringPointer(taskID),
			ProjectID: int64Pointer(projectID),
			Data:      data,
		})
		return err
	})
	if err != nil {
		return Activity{}, err
	}
	return mutation, nil
}

// commentProjectID verifies that commentID is a task.commented event on taskID
// owned by actor and returns the project to record on the mutation.
func commentProjectID(ctx context.Context, tx *transaction, actor string, taskID string, commentID int64) (int64, error) {
	var projectID sql.NullInt64
	err := tx.QueryRowContext(ctx, `
		SELECT project_id
		FROM activity
		WHERE id = ? AND task_id = ? AND actor = ? AND type = ?`,
		commentID, taskID, actor, ActivityTaskCommented,
	).Scan(&projectID)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, fmt.Errorf("%w: comment %d", ErrNotFound, commentID)
	}
	if err != nil {
		return 0, fmt.Errorf("store: load comment %d: %w", commentID, err)
	}
	if !projectID.Valid {
		return requireTask(ctx, tx, taskID)
	}
	return projectID.Int64, nil
}

func commentRemoved(ctx context.Context, tx *transaction, taskID string, commentKey string) (bool, error) {
	var removed bool
	err := tx.QueryRowContext(ctx, `
		SELECT EXISTS (
			SELECT 1
			FROM activity
			WHERE task_id = ? AND type = ? AND json_extract(data, '$.comment_id') = ?
		)`,
		taskID, ActivityTaskCommentRemoved, commentKey,
	).Scan(&removed)
	if err != nil {
		return false, fmt.Errorf("store: check comment removal: %w", err)
	}
	return removed, nil
}

func commentEventID(data map[string]any) (int64, bool) {
	value, ok := data["comment_id"].(string)
	if !ok {
		return 0, false
	}
	id, err := strconv.ParseInt(value, 10, 64)
	if err != nil || id <= 0 {
		return 0, false
	}
	return id, true
}

// projectTaskActivity hides comment mutation events and folds the latest
// mutation for each comment into its original task.commented event. An edit
// replaces the message and adds edited_at; removal hides the original comment. Raw
// transaction history remains available through ActivityAfter.
func projectTaskActivity(activities []Activity) []Activity {
	latest := map[int64]Activity{}
	for _, activity := range activities {
		if activity.Type != ActivityTaskCommentEdited && activity.Type != ActivityTaskCommentRemoved {
			continue
		}
		if id, ok := commentEventID(activity.Data); ok {
			latest[id] = activity
		}
	}

	projected := make([]Activity, 0, len(activities))
	for _, activity := range activities {
		switch activity.Type {
		case ActivityTaskCommentEdited, ActivityTaskCommentRemoved:
			continue
		case ActivityTaskCommented:
			mutation, ok := latest[activity.ID]
			if !ok {
				break
			}
			if mutation.Type == ActivityTaskCommentRemoved {
				continue
			}
			data := maps.Clone(activity.Data)
			if data == nil {
				data = map[string]any{}
			}
			data["message"] = mutation.Data["message"]
			data["edited_at"] = formatTime(mutation.Timestamp)
			activity.Data = data
		}
		projected = append(projected, activity)
	}
	return projected
}

// Review records a review decision. Only tasks currently in review may be
// reviewed. Approval moves the task to done. Requesting changes requires a
// non-blank message, records it as a comment, and moves the task to
// todo.changes_requested, which is dispatched ahead of its priority peers. A
// non-blank approval message is recorded as a comment too.
func (s *Store) Review(ctx context.Context, actor string, taskID string, decision ReviewDecision, message string) (Task, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return Task{}, err
	}
	if taskID, err = normalizeTaskID(taskID); err != nil {
		return Task{}, err
	}
	trigger := TriggerApprove
	switch decision {
	case ReviewApprove:
	case ReviewRequestChanges:
		trigger = TriggerRequestChanges
	default:
		return Task{}, fmt.Errorf("%w: unsupported review decision %q", ErrInvalid, decision)
	}
	message = strings.TrimSpace(message)
	if decision == ReviewRequestChanges && message == "" {
		return Task{}, fmt.Errorf("%w: a message is required when requesting changes", ErrInvalid)
	}

	var task Task
	err = s.withTx(ctx, func(tx *transaction) error {
		current, err := taskByID(ctx, tx, taskID)
		if err != nil {
			return err
		}
		args := fireArgs{HasMessage: message != ""}
		if !canFire(current.Status, trigger, args) {
			return fmt.Errorf("%w: task %s is not in review", ErrConflict, taskID)
		}

		now := nowUTC()
		if message != "" {
			if _, err := appendActivity(ctx, tx, activityInput{
				Type:      ActivityTaskCommented,
				Actor:     actor,
				TaskID:    stringPointer(taskID),
				ProjectID: int64Pointer(current.ProjectID),
				Timestamp: now,
				Data:      map[string]any{"message": message},
			}); err != nil {
				return err
			}
		}
		if _, _, err := applyTransition(ctx, tx, actor, current, trigger, args, now, nil); err != nil {
			return err
		}
		task, err = taskByID(ctx, tx, taskID)
		return err
	})
	if err != nil {
		return Task{}, err
	}
	return task, nil
}

// ListTasks returns tasks matching all nonzero filter fields, in creation
// order. A parent status filter (todo, in-progress, waiting, blocked) matches
// every leaf below it.
func (s *Store) ListTasks(ctx context.Context, filter TaskFilter) ([]Task, error) {
	if filter.ProjectID < 0 || filter.RepoID < 0 {
		return nil, fmt.Errorf("%w: filters must use positive IDs", ErrInvalid)
	}
	if filter.Status != "" && !filter.Status.ValidFilter() {
		return nil, fmt.Errorf("%w: unsupported task status %q", ErrInvalid, filter.Status)
	}
	if filter.Priority != "" && !filter.Priority.Valid() {
		return nil, fmt.Errorf("%w: unsupported task priority %q", ErrInvalid, filter.Priority)
	}

	var tasks []Task
	err := s.withTx(ctx, func(tx *transaction) error {
		query := `SELECT ` + taskColumns + ` FROM tasks`
		conditions := []string{}
		args := []any{}
		if filter.ProjectID > 0 {
			conditions = append(conditions, `project_id = ?`)
			args = append(args, filter.ProjectID)
		}
		if filter.RepoID > 0 {
			conditions = append(conditions, `repo_id = ?`)
			args = append(args, filter.RepoID)
		}
		if filter.Status != "" {
			leaves := filter.Status.ExpandFilter()
			conditions = append(conditions, `status IN (`+strings.TrimSuffix(strings.Repeat("?, ", len(leaves)), ", ")+`)`)
			for _, leaf := range leaves {
				args = append(args, string(leaf))
			}
		}
		if filter.Priority != "" {
			conditions = append(conditions, `priority = ?`)
			args = append(args, string(filter.Priority))
		}
		if len(conditions) > 0 {
			query += ` WHERE ` + strings.Join(conditions, ` AND `)
		}
		query += ` ORDER BY seq`

		rows, err := tx.QueryContext(ctx, query, args...)
		if err != nil {
			return fmt.Errorf("store: list tasks: %w", err)
		}
		defer rows.Close()

		tasks = []Task{}
		for rows.Next() {
			task, err := scanTask(rows)
			if err != nil {
				return fmt.Errorf("store: scan task: %w", err)
			}
			tasks = append(tasks, task)
		}
		if err := rows.Err(); err != nil {
			return fmt.Errorf("store: list tasks: %w", err)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return tasks, nil
}

// Show returns a task with its direct blocker IDs, linked sessions in link
// order, and projected task activity in audit order.
func (s *Store) Show(ctx context.Context, taskID string) (TaskDetail, error) {
	normalized, err := normalizeTaskID(taskID)
	if err != nil {
		return TaskDetail{}, err
	}
	taskID = normalized

	var detail TaskDetail
	err = s.withTx(ctx, func(tx *transaction) error {
		task, err := taskByID(ctx, tx, taskID)
		if err != nil {
			return err
		}
		detail = TaskDetail{
			Task:     task,
			Blockers: []string{},
			Sessions: []Session{},
			Activity: []Activity{},
		}

		var openAttemptID string
		err = tx.QueryRowContext(ctx,
			`SELECT id FROM dispatch_attempts WHERE task_id = ? AND state = 'reserved' ORDER BY seq LIMIT 1`,
			taskID,
		).Scan(&openAttemptID)
		switch {
		case err == nil:
			attempt, _, err := s.attemptByID(ctx, tx, openAttemptID)
			if err != nil {
				return err
			}
			detail.Attempt = &attempt
		case errors.Is(err, sql.ErrNoRows):
			// No running attempt.
		default:
			return fmt.Errorf("store: load open task attempt: %w", err)
		}

		blockerRows, err := tx.QueryContext(ctx,
			`SELECT depends_on_id FROM task_dependencies WHERE task_id = ? ORDER BY length(depends_on_id), depends_on_id`, taskID,
		)
		if err != nil {
			return fmt.Errorf("store: list task blockers: %w", err)
		}
		for blockerRows.Next() {
			var blockerID string
			if err := blockerRows.Scan(&blockerID); err != nil {
				blockerRows.Close()
				return fmt.Errorf("store: scan task blocker: %w", err)
			}
			detail.Blockers = append(detail.Blockers, blockerID)
		}
		if err := blockerRows.Err(); err != nil {
			blockerRows.Close()
			return fmt.Errorf("store: list task blockers: %w", err)
		}
		blockerRows.Close()

		sessionRows, err := tx.QueryContext(ctx, `
			SELECT s.id, s.url, s.state, s.attempt_id, s.worktree, s.created_at
			FROM sessions s
			JOIN dispatch_attempts a ON a.id = s.attempt_id
			WHERE a.task_id = ?
			ORDER BY s.seq`, taskID,
		)
		if err != nil {
			return fmt.Errorf("store: list task sessions: %w", err)
		}
		for sessionRows.Next() {
			var (
				session   Session
				worktree  sql.NullString
				createdAt string
			)
			if err := sessionRows.Scan(&session.ID, &session.URL, &session.State, &session.AttemptID, &worktree, &createdAt); err != nil {
				sessionRows.Close()
				return fmt.Errorf("store: scan task session: %w", err)
			}
			session.Worktree = nullableText(worktree)
			session.CreatedAt, err = parseTime(createdAt)
			if err != nil {
				sessionRows.Close()
				return fmt.Errorf("store: task session %s: %w", session.ID, err)
			}
			detail.Sessions = append(detail.Sessions, session)
		}
		if err := sessionRows.Err(); err != nil {
			sessionRows.Close()
			return fmt.Errorf("store: list task sessions: %w", err)
		}
		sessionRows.Close()

		activityRows, err := tx.QueryContext(ctx, `
			SELECT id, type, actor, task_id, project_id, timestamp, data
			FROM activity
			WHERE task_id = ?
			ORDER BY id`, taskID,
		)
		if err != nil {
			return fmt.Errorf("store: list task activity: %w", err)
		}
		for activityRows.Next() {
			activity, err := scanActivity(activityRows)
			if err != nil {
				activityRows.Close()
				return fmt.Errorf("store: scan task activity: %w", err)
			}
			detail.Activity = append(detail.Activity, activity)
		}
		if err := activityRows.Err(); err != nil {
			activityRows.Close()
			return fmt.Errorf("store: list task activity: %w", err)
		}
		activityRows.Close()
		detail.Activity = projectTaskActivity(detail.Activity)
		return nil
	})
	if err != nil {
		return TaskDetail{}, err
	}
	return detail, nil
}
