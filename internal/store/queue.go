package store

import (
	"cmp"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// QueueSettings returns the persisted dispatch queue settings.
func (s *Store) QueueSettings(ctx context.Context) (QueueSettings, error) {
	return readQueueSettings(ctx, s.db.QueryRowContext(ctx,
		`SELECT paused, max_concurrency, updated_at FROM queue_settings WHERE id = 1`,
	))
}

// UpdateQueueSettings applies a partial queue-settings mutation. A
// nonpositive max_concurrency is rejected. A no-op patch writes no event.
func (s *Store) UpdateQueueSettings(ctx context.Context, actor string, patch QueueSettingsPatch) (QueueSettings, error) {
	actor, err := normalizeActor(actor)
	if err != nil {
		return QueueSettings{}, err
	}
	if patch.MaxConcurrency != nil && *patch.MaxConcurrency <= 0 {
		return QueueSettings{}, fmt.Errorf("%w: max_concurrency must be positive", ErrInvalid)
	}

	var result QueueSettings
	err = s.withTx(ctx, func(tx *transaction) error {
		current, err := readQueueSettings(ctx, tx.QueryRowContext(ctx,
			`SELECT paused, max_concurrency, updated_at FROM queue_settings WHERE id = 1`,
		))
		if err != nil {
			return err
		}
		next := current
		if patch.Paused != nil {
			next.Paused = *patch.Paused
		}
		if patch.MaxConcurrency != nil {
			next.MaxConcurrency = *patch.MaxConcurrency
		}
		if next.Paused == current.Paused && next.MaxConcurrency == current.MaxConcurrency {
			result = current
			return nil
		}
		now := nowUTC()
		next.UpdatedAt = now
		if _, err := tx.ExecContext(ctx, `
			UPDATE queue_settings
			SET paused = ?, max_concurrency = ?, updated_at = ?
			WHERE id = 1`,
			boolInt(next.Paused), next.MaxConcurrency, formatTime(now),
		); err != nil {
			return fmt.Errorf("store: update queue settings: %w", err)
		}
		_, err = appendActivity(ctx, tx, activityInput{
			Type:      ActivityQueueUpdated,
			Actor:     actor,
			Timestamp: now,
			Data: map[string]any{
				"old": map[string]any{
					"paused":          current.Paused,
					"max_concurrency": current.MaxConcurrency,
				},
				"new": map[string]any{
					"paused":          next.Paused,
					"max_concurrency": next.MaxConcurrency,
				},
			},
		})
		if err != nil {
			return err
		}
		result = next
		return nil
	})
	if err != nil {
		return QueueSettings{}, err
	}
	return result, nil
}

func readQueueSettings(ctx context.Context, sc scanner) (QueueSettings, error) {
	var (
		settings  QueueSettings
		paused    int
		updatedAt string
	)
	if err := sc.Scan(&paused, &settings.MaxConcurrency, &updatedAt); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return QueueSettings{}, fmt.Errorf("%w: queue settings", ErrNotFound)
		}
		return QueueSettings{}, fmt.Errorf("store: load queue settings: %w", err)
	}
	settings.Paused = paused != 0
	parsed, err := parseTime(updatedAt)
	if err != nil {
		return QueueSettings{}, fmt.Errorf("store: queue settings updated_at: %w", err)
	}
	settings.UpdatedAt = parsed
	return settings, nil
}

func boolInt(value bool) int {
	if value {
		return 1
	}
	return 0
}

// Reserve atomically selects and claims one eligible todo task and moves it to
// in-progress.starting through the state machine. Eligibility requires the
// queue to be unpaused, the task to be in a todo state, to have no unresolved
// attempt, and every direct blocker to be in-review or done. Candidates are
// ordered by strict priority (urgent, high, medium, low), then
// todo.changes_requested or todo.unblocked tasks, fewer blockers currently in
// review, then task ID. Capacity and external service health are scheduler
// concerns; this method only persists the reservation.
//
// serverURL and serverPID are stored on the attempt so a restarted scheduler
// can fail closed against a different OpenCode process. A missing candidate or
// a paused queue returns (nil, nil).
func (s *Store) Reserve(ctx context.Context, serverURL string, serverPID int64) (*DispatchAttempt, error) {
	serverURL = strings.TrimSpace(serverURL)
	if serverURL == "" {
		return nil, fmt.Errorf("%w: OpenCode server URL is required", ErrInvalid)
	}
	if serverPID <= 0 {
		return nil, fmt.Errorf("%w: OpenCode server PID must be positive", ErrInvalid)
	}
	actor := ActorSystem

	var reserved *DispatchAttempt
	err := s.withTx(ctx, func(tx *transaction) error {
		settings, err := readQueueSettings(ctx, tx.QueryRowContext(ctx,
			`SELECT paused, max_concurrency, updated_at FROM queue_settings WHERE id = 1`,
		))
		if err != nil {
			return err
		}
		if settings.Paused {
			return nil
		}

		var (
			taskID   string
			repoPath string
			worktree sql.NullString
		)
		err = tx.QueryRowContext(ctx, `
			SELECT t.id, r.path, t.worktree
			FROM tasks t
			JOIN repos r ON r.id = t.repo_id
			WHERE t.status IN ('todo.queued', 'todo.changes_requested', 'todo.unblocked')
				AND NOT EXISTS (
					SELECT 1 FROM dispatch_attempts a
					WHERE a.task_id = t.id AND a.state = 'reserved'
				)
				AND NOT EXISTS (
					SELECT 1
					FROM task_dependencies d
					JOIN tasks b ON b.id = d.depends_on_id
					WHERE d.task_id = t.id
						AND b.status NOT IN ('in-review', 'done')
				)
			ORDER BY
				CASE t.priority
					WHEN 'urgent' THEN 0
					WHEN 'high' THEN 1
					WHEN 'medium' THEN 2
					WHEN 'low' THEN 3
					ELSE 4
				END,
				CASE WHEN t.status IN ('todo.changes_requested', 'todo.unblocked') THEN 0 ELSE 1 END,
				(
					SELECT count(*)
					FROM task_dependencies d
					JOIN tasks b ON b.id = d.depends_on_id
					WHERE d.task_id = t.id AND b.status = 'in-review'
				),
				t.seq
			LIMIT 1`,
		).Scan(&taskID, &repoPath, &worktree)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("store: select dispatch candidate: %w", err)
		}

		now := nowUTC()
		var attemptID string
		for attempt := 0; attempt < 3; attempt++ {
			candidate, err := randomHex(16)
			if err != nil {
				return err
			}
			_, err = tx.ExecContext(ctx, `
				INSERT INTO dispatch_attempts
					(id, task_id, repo_path, server_url, server_pid, state, detail, created_at)
				VALUES (?, ?, ?, ?, ?, 'reserved', '', ?)`,
				candidate, taskID, repoPath, serverURL, serverPID, formatTime(now),
			)
			if err == nil {
				attemptID = candidate
				break
			}
			if !isConstraintError(err) {
				return fmt.Errorf("store: create dispatch attempt: %w", err)
			}
		}
		if attemptID == "" {
			return errors.New("store: could not allocate a unique dispatch attempt ID")
		}

		task, err := taskByID(ctx, tx, taskID)
		if err != nil {
			return err
		}
		if _, err := appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskClaimed,
			Actor:     actor,
			TaskID:    stringPointer(taskID),
			ProjectID: int64Pointer(task.ProjectID),
			Timestamp: now,
			Data: map[string]any{
				"attempt_id": attemptID,
				"repo_path":  repoPath,
			},
		}); err != nil {
			return err
		}
		task, _, err = applyTransition(ctx, tx, actor, task, TriggerReserve, fireArgs{HasOpenAttempt: true}, now,
			map[string]any{"attempt_id": attemptID})
		if err != nil {
			return err
		}

		reserved = &DispatchAttempt{
			ID:        attemptID,
			TaskID:    taskID,
			RepoPath:  repoPath,
			Worktree:  nullableTextValue(worktree),
			ServerURL: serverURL,
			ServerPID: serverPID,
			State:     AttemptStateReserved,
			CreatedAt: now,

			TaskStatus:       task.Status,
			TaskStatusDetail: task.StatusDetail,
			TaskStatusSince:  task.StatusSince,
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return reserved, nil
}

// nullableTextValue is nullableText for a scan variable already in hand.
func nullableTextValue(value sql.NullString) string {
	if text := nullableText(value); text != nil {
		return *text
	}
	return ""
}

// resumeSessionBatch bounds the session IDs named in one IN clause, well under
// SQLite's bound-parameter limit.
const resumeSessionBatch = 400

// resumeCandidate is one active session that belongs to a Gilir task, read with
// its link order so the newest session of a task wins.
type resumeCandidate struct {
	SessionID  string
	SessionSeq int64
	TaskID     string
	RepoPath   string
	Worktree   sql.NullString
}

// ResumeSessions re-attaches tasks whose linked OpenCode sessions are active
// again by hand, in one transaction. A person continuing any historical session
// of a task means the work is running: the task moves to in-progress.running and
// the session is re-pointed at a fresh reserved attempt so it occupies a
// dispatch slot and follows the normal scheduler lifecycle.
//
// A task with an open (reserved) attempt is skipped, which keeps an agent's
// wrap-up turn from bouncing the task back after it moved it to review, and
// preserves the one-reserved-attempt-per-task index. A manual block and the
// runtime states are skipped too: a block is a human decision OpenCode activity
// never lifts, and a runtime task is already owned. Any linked session
// qualifies; when several of a task's sessions are active at once the newest
// (highest link sequence) is attached, so at most one attempt is opened.
//
// Sessions unknown to the sessions table are ignored. observedAt stamps the
// transition and the new attempt; a zero value means now.
func (s *Store) ResumeSessions(ctx context.Context, serverURL string, serverPID int64, sessionIDs []string, observedAt time.Time) ([]DispatchAttempt, error) {
	serverURL = strings.TrimSpace(serverURL)
	if serverURL == "" {
		return nil, fmt.Errorf("%w: OpenCode server URL is required", ErrInvalid)
	}
	if serverPID <= 0 {
		return nil, fmt.Errorf("%w: OpenCode server PID must be positive", ErrInvalid)
	}
	ids := make([]string, 0, len(sessionIDs))
	seenID := make(map[string]bool, len(sessionIDs))
	for _, id := range sessionIDs {
		id = strings.TrimSpace(id)
		if id == "" || seenID[id] {
			continue
		}
		seenID[id] = true
		ids = append(ids, id)
	}
	if len(ids) == 0 {
		return nil, nil
	}
	now := nowUTC()
	if !observedAt.IsZero() {
		now = observedAt.UTC().Truncate(time.Microsecond)
	}

	var resumed []DispatchAttempt
	err := s.withTx(ctx, func(tx *transaction) error {
		candidates, err := resumeCandidates(ctx, tx, ids)
		if err != nil {
			return err
		}
		slices.SortFunc(candidates, func(a, b resumeCandidate) int {
			return cmp.Compare(b.SessionSeq, a.SessionSeq)
		})

		attached := map[string]bool{}
		for _, candidate := range candidates {
			if attached[candidate.TaskID] {
				// An older active session of a task already moved it.
				continue
			}
			open, err := hasOpenAttempt(ctx, tx, candidate.TaskID)
			if err != nil {
				return err
			}
			if open {
				continue
			}
			task, err := taskByID(ctx, tx, candidate.TaskID)
			if err != nil {
				return err
			}
			if !canFire(task.Status, TriggerSessionResumed, fireArgs{}) {
				continue
			}

			attemptID, err := insertReservedAttempt(ctx, tx, candidate.TaskID, candidate.RepoPath, serverURL, serverPID, now)
			if err != nil {
				return err
			}
			if _, err := tx.ExecContext(ctx,
				`UPDATE sessions SET attempt_id = ?, state = 'linked' WHERE id = ?`,
				attemptID, candidate.SessionID,
			); err != nil {
				return fmt.Errorf("store: re-link session %s: %w", candidate.SessionID, err)
			}
			sessionID := candidate.SessionID
			moved, changed, err := applyTransition(ctx, tx, ActorSystem, task, TriggerSessionResumed,
				fireArgs{HasOpenAttempt: true}, now, map[string]any{
					"attempt_id": attemptID,
					"session_id": sessionID,
				})
			if err != nil {
				return err
			}
			if !changed {
				return fmt.Errorf("%w: task %s did not move to in-progress.running on session resume", ErrConflict, candidate.TaskID)
			}
			attached[candidate.TaskID] = true
			resumed = append(resumed, DispatchAttempt{
				ID:        attemptID,
				TaskID:    candidate.TaskID,
				RepoPath:  candidate.RepoPath,
				Worktree:  nullableTextValue(candidate.Worktree),
				ServerURL: serverURL,
				ServerPID: serverPID,
				State:     AttemptStateReserved,
				CreatedAt: now,
				SessionID: &sessionID,
				// The session was already prompted by its original attempt; this
				// attempt must never send a bootstrap prompt of its own.
				PromptClaimed:    true,
				TaskStatus:       moved.Status,
				TaskStatusDetail: moved.StatusDetail,
				TaskStatusSince:  moved.StatusSince,
			})
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return resumed, nil
}

// resumeCandidates reads the active session IDs that are known to the sessions
// table, with the task they belong to, in link order. IDs are queried in
// bounded batches so a large active set cannot exceed SQLite's parameter limit.
func resumeCandidates(ctx context.Context, tx *transaction, ids []string) ([]resumeCandidate, error) {
	candidates := []resumeCandidate{}
	for start := 0; start < len(ids); start += resumeSessionBatch {
		end := min(start+resumeSessionBatch, len(ids))
		batch := ids[start:end]
		placeholders := strings.TrimSuffix(strings.Repeat("?, ", len(batch)), ", ")
		args := make([]any, len(batch))
		for i, id := range batch {
			args[i] = id
		}
		rows, err := tx.QueryContext(ctx, `
			SELECT s.id, s.seq, a.task_id, r.path, t.worktree
			FROM sessions s
			JOIN dispatch_attempts a ON a.id = s.attempt_id
			JOIN tasks t ON t.id = a.task_id
			JOIN repos r ON r.id = t.repo_id
			WHERE s.id IN (`+placeholders+`)`,
			args...,
		)
		if err != nil {
			return nil, fmt.Errorf("store: select resumed sessions: %w", err)
		}
		for rows.Next() {
			var candidate resumeCandidate
			if err := rows.Scan(&candidate.SessionID, &candidate.SessionSeq, &candidate.TaskID,
				&candidate.RepoPath, &candidate.Worktree); err != nil {
				rows.Close()
				return nil, fmt.Errorf("store: scan resumed session: %w", err)
			}
			candidates = append(candidates, candidate)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return nil, fmt.Errorf("store: select resumed sessions: %w", err)
		}
		rows.Close()
	}
	return candidates, nil
}

// insertReservedAttempt creates a reserved attempt with an immediate prompt
// claim, so it is never mistaken for an unprompted starting attempt.
func insertReservedAttempt(ctx context.Context, tx *transaction, taskID, repoPath, serverURL string, serverPID int64, now time.Time) (string, error) {
	for attempt := 0; attempt < 3; attempt++ {
		candidate, err := randomHex(16)
		if err != nil {
			return "", err
		}
		_, err = tx.ExecContext(ctx, `
			INSERT INTO dispatch_attempts
				(id, task_id, repo_path, server_url, server_pid, state, detail, created_at, prompt_claimed_at)
			VALUES (?, ?, ?, ?, ?, 'reserved', '', ?, ?)`,
			candidate, taskID, repoPath, serverURL, serverPID, formatTime(now), formatTime(now),
		)
		if err == nil {
			return candidate, nil
		}
		if !isConstraintError(err) {
			return "", fmt.Errorf("store: create dispatch attempt: %w", err)
		}
	}
	return "", errors.New("store: could not allocate a unique dispatch attempt ID")
}

// ListOpenAttempts returns unresolved attempts in reservation order.
func (s *Store) ListOpenAttempts(ctx context.Context) ([]DispatchAttempt, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT a.id, a.task_id, a.repo_path, t.worktree, a.server_url, a.server_pid, a.state, a.outcome,
			a.detail, a.created_at, a.finished_at, a.prompt_claimed_at,
			(SELECT s.id FROM sessions s WHERE s.attempt_id = a.id ORDER BY s.seq LIMIT 1),
			t.status, t.status_detail, t.status_since
		FROM dispatch_attempts a
		JOIN tasks t ON t.id = a.task_id
		WHERE a.state = 'reserved'
		ORDER BY a.seq`)
	if err != nil {
		return nil, fmt.Errorf("store: list open attempts: %w", err)
	}
	defer rows.Close()

	attempts := []DispatchAttempt{}
	for rows.Next() {
		attempt, err := scanAttempt(rows)
		if err != nil {
			return nil, fmt.Errorf("store: scan open attempt: %w", err)
		}
		attempts = append(attempts, attempt)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("store: list open attempts: %w", err)
	}
	return attempts, nil
}

func (s *Store) attemptByID(ctx context.Context, tx *transaction, attemptID string) (DispatchAttempt, int64, error) {
	var seq int64
	attempt, err := scanAttempt(tx.QueryRowContext(ctx, `
		SELECT a.id, a.task_id, a.repo_path, t.worktree, a.server_url, a.server_pid, a.state,
			a.outcome, a.detail, a.created_at, a.finished_at, a.prompt_claimed_at,
			(SELECT s.id FROM sessions s WHERE s.attempt_id = a.id ORDER BY s.seq LIMIT 1),
			t.status, t.status_detail, t.status_since, a.seq
		FROM dispatch_attempts a
		JOIN tasks t ON t.id = a.task_id
		WHERE a.id = ?`, attemptID,
	), &seq)
	if errors.Is(err, sql.ErrNoRows) {
		return DispatchAttempt{}, 0, fmt.Errorf("%w: dispatch attempt %s", ErrNotFound, attemptID)
	}
	if err != nil {
		return DispatchAttempt{}, 0, fmt.Errorf("store: load dispatch attempt %s: %w", attemptID, err)
	}
	return attempt, seq, nil
}

// scanAttempt reads one attempt row joined with its task's state. Extra
// destinations, such as the attempt seq, are scanned after the fixed columns.
func scanAttempt(sc scanner, extra ...any) (DispatchAttempt, error) {
	var (
		attempt     DispatchAttempt
		worktree    sql.NullString
		state       string
		outcome     sql.NullString
		detail      sql.NullString
		created     string
		finished    sql.NullString
		sessionID   sql.NullString
		taskStatus  string
		statusSince string
		claimedAt   sql.NullString
	)
	dest := []any{
		&attempt.ID, &attempt.TaskID, &attempt.RepoPath, &worktree, &attempt.ServerURL,
		&attempt.ServerPID, &state, &outcome, &detail, &created, &finished, &claimedAt, &sessionID,
		&taskStatus, &attempt.TaskStatusDetail, &statusSince,
	}
	if err := sc.Scan(append(dest, extra...)...); err != nil {
		return DispatchAttempt{}, err
	}
	attempt.Worktree = nullableTextValue(worktree)
	attempt.PromptClaimed = claimedAt.Valid
	attempt.State = AttemptState(state)
	if outcome.Valid {
		attempt.Outcome = AttemptOutcome(outcome.String)
	}
	attempt.Detail = detail.String
	if sessionID.Valid {
		id := sessionID.String
		attempt.SessionID = &id
	}
	attempt.TaskStatus = Status(taskStatus)
	if !attempt.TaskStatus.IsLeaf() {
		return DispatchAttempt{}, fmt.Errorf("dispatch attempt %s: task %s has unsupported status %q", attempt.ID, attempt.TaskID, taskStatus)
	}
	var err error
	attempt.TaskStatusSince, err = parseTime(statusSince)
	if err != nil {
		return DispatchAttempt{}, fmt.Errorf("dispatch attempt task status_since: %w", err)
	}
	attempt.CreatedAt, err = parseTime(created)
	if err != nil {
		return DispatchAttempt{}, fmt.Errorf("dispatch attempt created_at: %w", err)
	}
	if finished.Valid {
		finishedAt, err := parseTime(finished.String)
		if err != nil {
			return DispatchAttempt{}, fmt.Errorf("dispatch attempt finished_at: %w", err)
		}
		attempt.FinishedAt = &finishedAt
	}
	return attempt, nil
}

// openAttempt is a task's reserved attempt and its first linked session.
type openAttempt struct {
	ID            string
	SessionID     string
	SessionURL    string
	PromptClaimed bool
}

// openAttemptOf returns the task's reserved attempt, or nil when it has none.
func openAttemptOf(ctx context.Context, tx *transaction, taskID string) (*openAttempt, error) {
	var (
		open       openAttempt
		sessionID  sql.NullString
		sessionURL sql.NullString
	)
	var claimed sql.NullString
	err := tx.QueryRowContext(ctx, `
		SELECT a.id, s.id, s.url, a.prompt_claimed_at
		FROM dispatch_attempts a
		LEFT JOIN sessions s ON s.seq = (
			SELECT min(seq) FROM sessions WHERE attempt_id = a.id
		)
		WHERE a.task_id = ? AND a.state = 'reserved'
		ORDER BY a.seq
		LIMIT 1`, taskID,
	).Scan(&open.ID, &sessionID, &sessionURL, &claimed)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("store: load open attempt for task %s: %w", taskID, err)
	}
	open.SessionID = sessionID.String
	open.SessionURL = sessionURL.String
	open.PromptClaimed = claimed.Valid
	return &open, nil
}

// SetTaskWorktree records the OpenCode worktree directory reserved for a
// task's attempts. It must be called while an attempt for the task is open and
// before the session is created, so a scheduler retry finds the path instead of
// creating another worktree. Repeating the same directory is a no-op without an
// audit event; a different directory is a conflict because a task's worktree
// never changes once recorded.
func (s *Store) SetTaskWorktree(ctx context.Context, attemptID, directory string) (string, error) {
	attemptID = strings.TrimSpace(attemptID)
	if attemptID == "" {
		return "", fmt.Errorf("%w: attempt ID is required", ErrInvalid)
	}
	directory = strings.TrimSpace(directory)
	if directory == "" {
		return "", fmt.Errorf("%w: worktree directory is required", ErrInvalid)
	}
	if !filepath.IsAbs(directory) {
		return "", fmt.Errorf("%w: worktree directory %q is not absolute", ErrInvalid, directory)
	}
	directory = filepath.Clean(directory)

	var recorded string
	err := s.withTx(ctx, func(tx *transaction) error {
		attempt, _, err := s.attemptByID(ctx, tx, attemptID)
		if err != nil {
			return err
		}
		if attempt.State != AttemptStateReserved {
			return fmt.Errorf("%w: attempt %s is already finished", ErrConflict, attemptID)
		}

		var existing sql.NullString
		if err := tx.QueryRowContext(ctx,
			`SELECT worktree FROM tasks WHERE id = ?`, attempt.TaskID,
		).Scan(&existing); err != nil {
			return fmt.Errorf("store: load task %s worktree: %w", attempt.TaskID, err)
		}
		if current := nullableText(existing); current != nil {
			if *current != directory {
				return fmt.Errorf("%w: task %s already uses worktree %s", ErrConflict, attempt.TaskID, *current)
			}
			recorded = *current
			return nil
		}

		now := nowUTC()
		if _, err := tx.ExecContext(ctx,
			`UPDATE tasks SET worktree = ?, updated_at = ? WHERE id = ?`,
			directory, formatTime(now), attempt.TaskID,
		); err != nil {
			return fmt.Errorf("store: record task %s worktree: %w", attempt.TaskID, err)
		}
		if err := clearWorktreeName(ctx, tx, attempt.TaskID); err != nil {
			return err
		}
		projectID, err := requireTask(ctx, tx, attempt.TaskID)
		if err != nil {
			return err
		}
		if _, err := appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskWorktree,
			Actor:     ActorSystem,
			TaskID:    stringPointer(attempt.TaskID),
			ProjectID: int64Pointer(projectID),
			Timestamp: now,
			Data: map[string]any{
				"attempt_id": attemptID,
				"worktree":   directory,
			},
		}); err != nil {
			return err
		}
		recorded = directory
		return nil
	})
	if err != nil {
		return "", err
	}
	return recorded, nil
}

// LinkSession durably records an OpenCode session against a reserved attempt.
// The session must run in the task's recorded worktree, which is copied onto
// the session row for display. Repeating the same link is a no-op without
// another audit event. The session timeline is written before the scheduler
// prompts the model.
func (s *Store) LinkSession(ctx context.Context, attemptID, sessionID, url, worktree string) error {
	attemptID = strings.TrimSpace(attemptID)
	sessionID = strings.TrimSpace(sessionID)
	url = strings.TrimSpace(url)
	worktree = strings.TrimSpace(worktree)
	if attemptID == "" {
		return fmt.Errorf("%w: attempt ID is required", ErrInvalid)
	}
	if sessionID == "" {
		return fmt.Errorf("%w: session ID is required", ErrInvalid)
	}
	if url == "" {
		return fmt.Errorf("%w: session URL is required", ErrInvalid)
	}
	if worktree == "" {
		return fmt.Errorf("%w: session worktree is required", ErrInvalid)
	}
	if !filepath.IsAbs(worktree) {
		return fmt.Errorf("%w: session worktree %q is not absolute", ErrInvalid, worktree)
	}
	worktree = filepath.Clean(worktree)
	actor := ActorSystem

	return s.withTx(ctx, func(tx *transaction) error {
		attempt, _, err := s.attemptByID(ctx, tx, attemptID)
		if err != nil {
			return err
		}
		if attempt.Worktree != worktree {
			return fmt.Errorf("%w: session worktree %s does not match task %s worktree %q",
				ErrConflict, worktree, attempt.TaskID, attempt.Worktree)
		}

		var existingAttempt, existingURL, existingWorktree string
		err = tx.QueryRowContext(ctx,
			`SELECT attempt_id, url, coalesce(worktree, '') FROM sessions WHERE id = ?`, sessionID,
		).Scan(&existingAttempt, &existingURL, &existingWorktree)
		if err == nil {
			if existingAttempt == attemptID && existingURL == url && existingWorktree == worktree {
				return nil
			}
			return fmt.Errorf("%w: session %s is already linked elsewhere", ErrConflict, sessionID)
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return fmt.Errorf("store: load session %s: %w", sessionID, err)
		}
		if attempt.State != AttemptStateReserved {
			return fmt.Errorf("%w: attempt %s is already finished", ErrConflict, attemptID)
		}

		now := nowUTC()
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO sessions (id, url, state, attempt_id, worktree, created_at)
			VALUES (?, ?, 'linked', ?, ?, ?)`,
			sessionID, url, attemptID, worktree, formatTime(now),
		); err != nil {
			return fmt.Errorf("store: link session: %w", mapConstraintError(err))
		}
		projectID, err := requireTask(ctx, tx, attempt.TaskID)
		if err != nil {
			return err
		}
		_, err = appendActivity(ctx, tx, activityInput{
			Type:      ActivitySessionLinked,
			Actor:     actor,
			TaskID:    stringPointer(attempt.TaskID),
			ProjectID: int64Pointer(projectID),
			Timestamp: now,
			Data: map[string]any{
				"attempt_id": attemptID,
				"session_id": sessionID,
				"url":        url,
				"worktree":   worktree,
			},
		})
		return err
	})
}

// FinishAttempt terminalizes a reserved attempt exactly once and always audits
// the outcome. It never moves a task to in-review: review is an explicit human
// or agent decision.
//
//   - OutcomeSuccess only closes the attempt; the scheduler calls it once the
//     task has already left the runtime states (in-review, done, blocked.manual
//     or a human move) and its session tree went quiet.
//   - OutcomeFailure also fails the task (failed, with detail as its status
//     detail) when the attempt is the task's latest and the task is still in a
//     scheduler-owned runtime state. A manual block stays in place.
//   - OutcomeAbandoned never changes task state.
func (s *Store) FinishAttempt(ctx context.Context, attemptID string, outcome AttemptOutcome, detail string) error {
	attemptID = strings.TrimSpace(attemptID)
	if attemptID == "" {
		return fmt.Errorf("%w: attempt ID is required", ErrInvalid)
	}
	if !outcome.Valid() {
		return fmt.Errorf("%w: unsupported attempt outcome %q", ErrInvalid, outcome)
	}

	return s.withTx(ctx, func(tx *transaction) error {
		attempt, seq, err := s.attemptByID(ctx, tx, attemptID)
		if err != nil {
			return err
		}
		if attempt.State != AttemptStateReserved {
			return fmt.Errorf("%w: attempt %s is already finished", ErrConflict, attemptID)
		}
		task, err := taskByID(ctx, tx, attempt.TaskID)
		if err != nil {
			return err
		}
		var latestSeq int64
		if err := tx.QueryRowContext(ctx,
			`SELECT max(seq) FROM dispatch_attempts WHERE task_id = ?`, attempt.TaskID,
		).Scan(&latestSeq); err != nil {
			return fmt.Errorf("store: load latest attempt: %w", err)
		}

		now := nowUTC()
		if err := finishAttemptTx(ctx, tx, task, attemptID, outcome, detail, now); err != nil {
			return err
		}
		if outcome == OutcomeFailure && latestSeq == seq && task.Status.SchedulerOwned() {
			if _, _, err := applyTransition(ctx, tx, ActorSystem, task, TriggerSessionFailed,
				fireArgs{Detail: detail}, now, map[string]any{"attempt_id": attemptID}); err != nil {
				return err
			}
		}
		return nil
	})
}

// finishAttemptTx closes a reserved attempt and its sessions with outcome and
// appends the session.outcome event. It never touches task state.
func finishAttemptTx(ctx context.Context, tx *transaction, task Task, attemptID string, outcome AttemptOutcome, detail string, now time.Time) error {
	result, err := tx.ExecContext(ctx, `
		UPDATE dispatch_attempts
		SET state = ?, outcome = ?, detail = ?, finished_at = ?
		WHERE id = ? AND state = 'reserved'`,
		string(outcome), string(outcome), detail, formatTime(now), attemptID,
	)
	if err != nil {
		return fmt.Errorf("store: finish dispatch attempt %s: %w", attemptID, err)
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return fmt.Errorf("store: finish dispatch attempt %s: %w", attemptID, err)
	}
	if affected != 1 {
		return fmt.Errorf("%w: attempt %s is already finished", ErrConflict, attemptID)
	}
	if _, err := tx.ExecContext(ctx,
		`UPDATE sessions SET state = ? WHERE attempt_id = ?`, string(outcome), attemptID,
	); err != nil {
		return fmt.Errorf("store: update session state: %w", err)
	}

	sessionIDs := []string{}
	sessionRows, err := tx.QueryContext(ctx,
		`SELECT id FROM sessions WHERE attempt_id = ? ORDER BY seq`, attemptID,
	)
	if err != nil {
		return fmt.Errorf("store: list attempt sessions: %w", err)
	}
	for sessionRows.Next() {
		var sessionID string
		if err := sessionRows.Scan(&sessionID); err != nil {
			sessionRows.Close()
			return fmt.Errorf("store: scan attempt session: %w", err)
		}
		sessionIDs = append(sessionIDs, sessionID)
	}
	if err := sessionRows.Err(); err != nil {
		sessionRows.Close()
		return fmt.Errorf("store: list attempt sessions: %w", err)
	}
	sessionRows.Close()

	_, err = appendActivity(ctx, tx, activityInput{
		Type:      ActivitySessionOutcome,
		Actor:     ActorSystem,
		TaskID:    stringPointer(task.ID),
		ProjectID: int64Pointer(task.ProjectID),
		Timestamp: now,
		Data: map[string]any{
			"attempt_id":  attemptID,
			"outcome":     string(outcome),
			"detail":      detail,
			"session_ids": sessionIDs,
		},
	})
	return err
}

// ClaimPrompt reserves the right to send an attempt's first prompt. It returns
// true exactly once per attempt. Claiming before the POST lets a concurrent
// block or move see that a prompt may already be in flight: once claimed, its
// attempt is never abandoned as if nothing had been sent, and a blocked task
// keeps that attempt open for the session to be observed and closed.
func (s *Store) ClaimPrompt(ctx context.Context, attemptID string) (bool, error) {
	attemptID = strings.TrimSpace(attemptID)
	if attemptID == "" {
		return false, fmt.Errorf("%w: attempt ID is required", ErrInvalid)
	}
	var claimed bool
	err := s.withTx(ctx, func(tx *transaction) error {
		result, err := tx.ExecContext(ctx, `
			UPDATE dispatch_attempts
			SET prompt_claimed_at = ?
			WHERE id = ? AND state = 'reserved' AND prompt_claimed_at IS NULL`,
			formatTime(nowUTC()), attemptID,
		)
		if err != nil {
			return fmt.Errorf("store: claim prompt for attempt %s: %w", attemptID, err)
		}
		affected, err := result.RowsAffected()
		if err != nil {
			return fmt.Errorf("store: claim prompt for attempt %s: %w", attemptID, err)
		}
		claimed = affected == 1
		if !claimed {
			// Distinguish an already-claimed attempt from a missing one.
			var exists bool
			if err := tx.QueryRowContext(ctx,
				`SELECT EXISTS (SELECT 1 FROM dispatch_attempts WHERE id = ?)`, attemptID,
			).Scan(&exists); err != nil {
				return fmt.Errorf("store: load dispatch attempt %s: %w", attemptID, err)
			}
			if !exists {
				return fmt.Errorf("%w: dispatch attempt %s", ErrNotFound, attemptID)
			}
		}
		return nil
	})
	if err != nil {
		return false, err
	}
	return claimed, nil
}

// ReleasePrompt undoes a claim whose prompt was definitely not sent. It never
// reopens an attempt that a concurrent write already finished.
func (s *Store) ReleasePrompt(ctx context.Context, attemptID string) error {
	return s.withTx(ctx, func(tx *transaction) error {
		_, err := tx.ExecContext(ctx, `
			UPDATE dispatch_attempts SET prompt_claimed_at = NULL
			WHERE id = ? AND state = 'reserved' AND prompt_claimed_at IS NOT NULL`, attemptID)
		if err != nil {
			return fmt.Errorf("store: release prompt for attempt %s: %w", attemptID, err)
		}
		return nil
	})
}

// FinishAttemptLeavingTask closes an attempt without changing the task when the
// task is still in one of the expected states, which is the state the scheduler
// decided on when it observed the session settle. It reports false, changing
// nothing, when the task has since moved on: a person can Unblock a quiet task
// back into in-progress between the observation and this write, and closing the
// attempt then would strand a running task with no attempt to reconcile.
func (s *Store) FinishAttemptLeavingTask(ctx context.Context, attemptID string, outcome AttemptOutcome, detail string, expected ...Status) (bool, error) {
	attemptID = strings.TrimSpace(attemptID)
	if attemptID == "" {
		return false, fmt.Errorf("%w: attempt ID is required", ErrInvalid)
	}
	if !outcome.Valid() {
		return false, fmt.Errorf("%w: unsupported attempt outcome %q", ErrInvalid, outcome)
	}
	var closed bool
	err := s.withTx(ctx, func(tx *transaction) error {
		attempt, _, err := s.attemptByID(ctx, tx, attemptID)
		if err != nil {
			return err
		}
		if attempt.State != AttemptStateReserved {
			return fmt.Errorf("%w: attempt %s is already finished", ErrConflict, attemptID)
		}
		task, err := taskByID(ctx, tx, attempt.TaskID)
		if err != nil {
			return err
		}
		matched := false
		for _, status := range expected {
			if task.Status == status {
				matched = true
				break
			}
		}
		if !matched {
			return nil
		}
		if err := finishAttemptTx(ctx, tx, task, attemptID, outcome, detail, nowUTC()); err != nil {
			return err
		}
		closed = true
		return nil
	})
	if err != nil {
		return false, err
	}
	return closed, nil
}

// TransitionAttempt fires one scheduler trigger for the task of an open
// attempt, in one transaction with loading both, and returns the task. It is
// idempotent: a trigger the machine ignores in the current state (the same
// observation repeated) writes nothing and reports changed false. A trigger
// the machine does not permit, for example because a human moved the task
// since the scheduler last read it, is an ErrConflict; so is a finished
// attempt.
//
// observedAt is when the scheduler observed the condition; it stamps the new
// status_since and the activity so the scheduler's settle and wait timers are
// measured on its own clock. A zero observedAt means now.
//
// WAIT_TIMEOUT also appends a task.commented record from the scheduler that
// explains what OpenCode is waiting on, that the session was left running,
// and how to resume. A TREE_ACTIVE that lifts a timeout block is recorded with
// reason auto_unblocked.
func (s *Store) TransitionAttempt(ctx context.Context, attemptID string, trigger Trigger, detail string, observedAt time.Time) (Task, bool, error) {
	attemptID = strings.TrimSpace(attemptID)
	if attemptID == "" {
		return Task{}, false, fmt.Errorf("%w: attempt ID is required", ErrInvalid)
	}
	switch trigger {
	case TriggerPromptAccepted, TriggerTreeActive, TriggerTreeQuiet, TriggerSettleElapsed,
		TriggerPendingInput, TriggerWaitTimeout:
	default:
		return Task{}, false, fmt.Errorf("%w: %s is not a scheduler attempt trigger", ErrInvalid, trigger)
	}

	var (
		task    Task
		changed bool
	)
	err := s.withTx(ctx, func(tx *transaction) error {
		attempt, _, err := s.attemptByID(ctx, tx, attemptID)
		if err != nil {
			return err
		}
		if attempt.State != AttemptStateReserved {
			return fmt.Errorf("%w: attempt %s is already finished", ErrConflict, attemptID)
		}
		current, err := taskByID(ctx, tx, attempt.TaskID)
		if err != nil {
			return err
		}
		now := nowUTC()
		if !observedAt.IsZero() {
			now = observedAt.UTC().Truncate(time.Microsecond)
		}
		task, changed, err = applyTransition(ctx, tx, ActorSystem, current, trigger,
			fireArgs{Detail: detail, HasOpenAttempt: true}, now, map[string]any{"attempt_id": attemptID})
		if err != nil || !changed || trigger != TriggerWaitTimeout {
			return err
		}
		open, err := openAttemptOf(ctx, tx, task.ID)
		if err != nil {
			return err
		}
		_, err = appendActivity(ctx, tx, activityInput{
			Type:      ActivityTaskCommented,
			Actor:     ActorSystem,
			TaskID:    stringPointer(task.ID),
			ProjectID: int64Pointer(task.ProjectID),
			Timestamp: now,
			Data:      map[string]any{"message": waitTimeoutComment(current, task, open, now)},
		})
		return err
	})
	if err != nil {
		return Task{}, false, err
	}
	return task, changed, nil
}

// waitTimeoutComment explains a WAIT_TIMEOUT block to the people reading the
// task: what OpenCode waits on, that its session keeps running, and how to
// resume.
func waitTimeoutComment(before, after Task, open *openAttempt, now time.Time) string {
	waited := now.Sub(before.StatusSince).Round(time.Minute)
	session := "Its OpenCode session"
	if open != nil && open.SessionID != "" {
		session = "OpenCode session " + open.SessionID
		if open.SessionURL != "" {
			session += " (" + open.SessionURL + ")"
		}
	}
	var b strings.Builder
	fmt.Fprintf(&b, "Gilir stopped counting this task against the concurrency limit after waiting %s: %s.\n\n",
		waited, strings.TrimSuffix(after.StatusDetail, "."))
	fmt.Fprintf(&b, "%s was left running and was not interrupted. ", session)
	if after.Status == StatusBlockedTimeoutInput {
		b.WriteString("Answer the pending question or permission in OpenCode and the task resumes automatically.")
	} else {
		b.WriteString("Continue the session in OpenCode to resume automatically, move the task to in-review if the work is done, or unblock it for a fresh attempt.")
	}
	return b.String()
}
