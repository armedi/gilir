package store

import "time"

// Status is a task's position in the hierarchical task state machine. Tasks
// are always stored in exactly one leaf state; the parent (super)states
// todo, in-progress, waiting, blocked and blocked.timeout are accepted only
// as filters and as intuitive transition targets ("--status todo").
type Status string

// Parent (super)states.
const (
	StatusTodo           Status = "todo"
	StatusInProgress     Status = "in-progress"
	StatusWaiting        Status = "waiting"
	StatusBlocked        Status = "blocked"
	StatusBlockedTimeout Status = "blocked.timeout"
)

// Leaf states, the only values persisted in tasks.status.
const (
	StatusBacklog              Status = "backlog"
	StatusTodoQueued           Status = "todo.queued"
	StatusTodoChangesRequested Status = "todo.changes_requested"
	StatusTodoUnblocked        Status = "todo.unblocked"
	StatusInProgressStarting   Status = "in-progress.starting"
	StatusInProgressRunning    Status = "in-progress.running"
	StatusInProgressSettling   Status = "in-progress.settling"
	StatusWaitingInput         Status = "waiting.input"
	StatusWaitingIdle          Status = "waiting.idle"
	StatusBlockedManual        Status = "blocked.manual"
	StatusBlockedTimeoutInput  Status = "blocked.timeout_input"
	StatusBlockedTimeoutIdle   Status = "blocked.timeout_idle"
	StatusFailed               Status = "failed"
	StatusInReview             Status = "in-review"
	StatusDone                 Status = "done"
)

// LeafStatuses lists every persisted leaf state in workflow order.
var LeafStatuses = []Status{
	StatusBacklog,
	StatusTodoQueued, StatusTodoChangesRequested, StatusTodoUnblocked,
	StatusInProgressStarting, StatusInProgressRunning, StatusInProgressSettling,
	StatusWaitingInput, StatusWaitingIdle,
	StatusBlockedManual, StatusBlockedTimeoutInput, StatusBlockedTimeoutIdle,
	StatusFailed,
	StatusInReview,
	StatusDone,
}

// superstateOf maps every state with a superstate to its direct superstate.
var superstateOf = map[Status]Status{
	StatusTodoQueued:           StatusTodo,
	StatusTodoChangesRequested: StatusTodo,
	StatusTodoUnblocked:        StatusTodo,
	StatusInProgressStarting:   StatusInProgress,
	StatusInProgressRunning:    StatusInProgress,
	StatusInProgressSettling:   StatusInProgress,
	StatusWaitingInput:         StatusWaiting,
	StatusWaitingIdle:          StatusWaiting,
	StatusBlockedManual:        StatusBlocked,
	StatusBlockedTimeout:       StatusBlocked,
	StatusBlockedTimeoutInput:  StatusBlockedTimeout,
	StatusBlockedTimeoutIdle:   StatusBlockedTimeout,
}

// IsLeaf reports whether s is one of the persisted leaf states.
func (s Status) IsLeaf() bool {
	for _, leaf := range LeafStatuses {
		if s == leaf {
			return true
		}
	}
	return false
}

// IsSuperstate reports whether s is a parent state that groups leaves.
func (s Status) IsSuperstate() bool {
	switch s {
	case StatusTodo, StatusInProgress, StatusWaiting, StatusBlocked, StatusBlockedTimeout:
		return true
	default:
		return false
	}
}

// ValidFilter reports whether s may be used as a list filter: any leaf or
// parent state.
func (s Status) ValidFilter() bool { return s.IsLeaf() || s.IsSuperstate() }

// Parent returns the coarse top-level state of s: todo.changes_requested is
// todo and blocked.timeout_input is blocked. A top-level state returns itself.
func (s Status) Parent() Status {
	for {
		super, ok := superstateOf[s]
		if !ok {
			return s
		}
		s = super
	}
}

// In reports whether s is parent or nested anywhere below it.
func (s Status) In(parent Status) bool {
	for current := s; ; {
		if current == parent {
			return true
		}
		super, ok := superstateOf[current]
		if !ok {
			return false
		}
		current = super
	}
}

// ExpandFilter returns the leaf states matched by s used as a filter: every
// leaf below a parent state, or s itself for a leaf. Invalid values expand to
// nothing.
func (s Status) ExpandFilter() []Status {
	leaves := []Status{}
	for _, leaf := range LeafStatuses {
		if leaf.In(s) {
			leaves = append(leaves, leaf)
		}
	}
	return leaves
}

// SchedulerOwned reports whether s is a runtime state the scheduler drives
// from OpenCode observations while an attempt is open: in-progress.*,
// waiting.* and blocked.timeout_*.
func (s Status) SchedulerOwned() bool {
	return s.In(StatusInProgress) || s.In(StatusWaiting) || s.In(StatusBlockedTimeout)
}

// HoldsSlot reports whether an open attempt in s always occupies a dispatch
// slot. in-progress.starting holds one only while its prompt is uncertain or
// its own session tree is already active, blocked.manual only while its session
// tree or worktree shells are active, and blocked.timeout_* never does; the
// scheduler accounts for those separately.
func (s Status) HoldsSlot() bool {
	switch s {
	case StatusInProgressRunning, StatusInProgressSettling, StatusWaitingInput, StatusWaitingIdle:
		return true
	default:
		return false
	}
}

// IsDispatchable reports whether Reserve may claim a task in s.
func (s Status) IsDispatchable() bool { return s.In(StatusTodo) }

// ClearsDependency reports whether a blocker in s releases its dependents.
func (s Status) ClearsDependency() bool { return s == StatusInReview || s == StatusDone }

// Priority is the ordering priority of a task. Higher priorities are reserved
// before lower ones.
type Priority string

const (
	PriorityLow    Priority = "low"
	PriorityMedium Priority = "medium"
	PriorityHigh   Priority = "high"
	PriorityUrgent Priority = "urgent"
)

// Valid reports whether p is a supported task priority.
func (p Priority) Valid() bool {
	switch p {
	case PriorityLow, PriorityMedium, PriorityHigh, PriorityUrgent:
		return true
	default:
		return false
	}
}

// Project identifies a named Gilir project.
type Project struct {
	ID   int64  `json:"id"`
	Name string `json:"name"`
}

// Repo identifies a globally registered Git repository. ProjectIDs lists the
// projects the repository is linked to, sorted ascending. A repo is always
// linked to at least one project.
type Repo struct {
	ID         int64   `json:"id"`
	Path       string  `json:"path"`
	ProjectIDs []int64 `json:"project_ids"`
}

// Task is the task representation exposed by the store. Status is always a
// leaf state. StatusDetail explains a waiting, blocked or failed state (what
// OpenCode waits for, the block message, the failure); StatusSince is when the
// task entered its current state, measured from the waiting or blocked
// superstate entry so moves inside those keep their clocks. Worktree is the
// OpenCode worktree directory reserved for this task; it is nil until the first
// dispatch records one and never changes afterward.
type Task struct {
	ID           string    `json:"id"`
	ProjectID    int64     `json:"project_id"`
	RepoID       int64     `json:"repo_id"`
	Title        string    `json:"title"`
	Body         string    `json:"body"`
	Status       Status    `json:"status"`
	StatusDetail string    `json:"status_detail,omitempty"`
	StatusSince  time.Time `json:"status_since"`
	Priority     Priority  `json:"priority"`
	Worktree     *string   `json:"worktree,omitempty"`
	CreatedAt    time.Time `json:"created_at"`
	UpdatedAt    time.Time `json:"updated_at"`
}

// Session is an OpenCode session linked to a dispatch attempt. Sessions are
// returned in link order. Worktree is the task worktree directory the session
// ran in; it is nil for sessions linked before worktrees were recorded.
type Session struct {
	ID        string    `json:"id"`
	URL       string    `json:"url"`
	State     string    `json:"state"`
	AttemptID string    `json:"attempt_id"`
	Worktree  *string   `json:"worktree,omitempty"`
	CreatedAt time.Time `json:"created_at"`
}

// Activity is one immutable audit record. Data is always a JSON object.
type Activity struct {
	ID        int64          `json:"id"`
	Type      string         `json:"type"`
	Actor     string         `json:"actor"`
	TaskID    *string        `json:"task_id"`
	ProjectID *int64         `json:"project_id"`
	Timestamp time.Time      `json:"timestamp"`
	Data      map[string]any `json:"data"`
}

// CommentPurposeUnblock identifies an optional comment written by Unblock.
const CommentPurposeUnblock = "unblock"

// TaskDetail is the complete view of a task returned by Show. Attempt is the
// task's open dispatch attempt, when one exists, so clients can tell a running
// task from an idle in-progress one without loading the queue.
type TaskDetail struct {
	Task     Task             `json:"task"`
	Blockers []string         `json:"blockers"`
	Sessions []Session        `json:"sessions"`
	Attempt  *DispatchAttempt `json:"attempt,omitempty"`
	Activity []Activity       `json:"activity"`
}

// Audit event types recorded by the store.
const (
	ActivityProjectCreated = "project.created"
	ActivityProjectRenamed = "project.renamed"
	ActivityProjectDeleted = "project.deleted"
	ActivityRepoAdded      = "repo.added"
	ActivityRepoLinked     = "repo.linked"
	ActivityRepoUnlinked   = "repo.unlinked"
	ActivityRepoRemoved    = "repo.removed"
	ActivityQueueUpdated   = "queue.updated"

	ActivityTaskCreated        = "task.created"
	ActivityTaskUpdated        = "task.updated"
	ActivityTaskDeleted        = "task.deleted"
	ActivityTaskStatusChanged  = "task.status_changed"
	ActivityTaskCommented      = "task.commented"
	ActivityTaskCommentEdited  = "task.comment_edited"
	ActivityTaskCommentRemoved = "task.comment_removed"
	ActivityTaskClaimed        = "task.claimed"
	ActivityTaskWorktree       = "task.worktree_recorded"
	ActivityDependencyAdded    = "dependency.added"
	ActivityDependencyRemoved  = "dependency.removed"
	ActivitySessionLinked      = "session.linked"
	ActivitySessionOutcome     = "session.outcome"
)

// CreateTaskParams describes a new task. RepoID is required. A zero ProjectID
// infers the project when the repository belongs to exactly one; a repository
// linked to multiple projects requires an explicit ProjectID. Empty Status and
// Priority select the defaults backlog and medium. Status may only be one of
// the human-owned entry states backlog, todo (todo.queued), in-review or done.
type CreateTaskParams struct {
	ProjectID int64
	RepoID    int64
	Title     string
	Body      string
	Status    Status
	Priority  Priority
}

// TaskPatch is a partial task edit. Nil pointer fields are left unchanged;
// non-nil pointers distinguish an explicit empty value from an unset field.
// Status may name a parent state (todo) or a leaf; runtime states are owned by
// the scheduler and Block. Message is required when Status moves a task from
// in-review back to todo and is recorded as a review comment.
type TaskPatch struct {
	Title    *string
	Body     *string
	Priority *Priority
	RepoID   *int64
	Status   *Status
	Message  *string
}

// TaskFilter restricts ListTasks. Zero values mean no restriction. Status may
// be a leaf or a parent state, which matches every leaf below it.
type TaskFilter struct {
	ProjectID int64
	RepoID    int64
	Status    Status
	Priority  Priority
}

// ReviewDecision is the outcome of a task review.
type ReviewDecision string

const (
	ReviewApprove        ReviewDecision = "approve"
	ReviewRequestChanges ReviewDecision = "request_changes"
)

// AttemptState is the persisted lifecycle state of a dispatch attempt.
type AttemptState string

const (
	AttemptStateReserved  AttemptState = "reserved"
	AttemptStateSuccess   AttemptState = "success"
	AttemptStateFailure   AttemptState = "failure"
	AttemptStateAbandoned AttemptState = "abandoned"
)

// AttemptOutcome is a terminal dispatch outcome accepted by FinishAttempt.
type AttemptOutcome string

const (
	OutcomeSuccess   AttemptOutcome = "success"
	OutcomeFailure   AttemptOutcome = "failure"
	OutcomeAbandoned AttemptOutcome = "abandoned"
)

// Valid reports whether the outcome is terminal and supported.
func (o AttemptOutcome) Valid() bool {
	switch o {
	case OutcomeSuccess, OutcomeFailure, OutcomeAbandoned:
		return true
	default:
		return false
	}
}

// DispatchAttempt records a durable reservation of a task for one external
// OpenCode run. RepoPath is snapshotted at reservation time. SessionID is the
// first session linked to the attempt, when one exists; ListOpenAttempts fills
// it from the session table so watchers need not load TaskDetail. TaskStatus,
// TaskStatusDetail and TaskStatusSince read through the task's current leaf
// state so the watcher can drive the state machine without extra queries.
type DispatchAttempt struct {
	ID       string `json:"id"`
	TaskID   string `json:"task_id"`
	RepoPath string `json:"repo_path"`
	// Worktree is the task's recorded worktree directory, read through from
	// the task row; it is empty until the watcher records one.
	Worktree   string         `json:"worktree,omitempty"`
	ServerURL  string         `json:"server_url"`
	ServerPID  int64          `json:"server_pid"`
	State      AttemptState   `json:"state"`
	Outcome    AttemptOutcome `json:"outcome,omitempty"`
	Detail     string         `json:"detail,omitempty"`
	SessionID  *string        `json:"session_id,omitempty"`
	CreatedAt  time.Time      `json:"created_at"`
	FinishedAt *time.Time     `json:"finished_at"`
	// PromptClaimed reports that the attempt's first prompt was claimed by a
	// bootstrap, so it may already be in flight.
	PromptClaimed bool `json:"prompt_claimed,omitempty"`

	TaskStatus       Status    `json:"task_status"`
	TaskStatusDetail string    `json:"task_status_detail,omitempty"`
	TaskStatusSince  time.Time `json:"task_status_since"`
}

// QueueSettings controls dispatch reservation.
type QueueSettings struct {
	Paused         bool      `json:"paused"`
	MaxConcurrency int       `json:"max_concurrency"`
	UpdatedAt      time.Time `json:"updated_at"`
}

// QueueSettingsPatch is a partial queue-settings update.
type QueueSettingsPatch struct {
	Paused         *bool
	MaxConcurrency *int
}
