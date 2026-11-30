// Top-level task states. Every task is stored in one leaf state below one of
// these (todo.changes_requested, waiting.input, blocked.timeout_idle, ...).
export const STATUSES = [
  'backlog',
  'todo',
  'in-progress',
  'waiting',
  'blocked',
  'failed',
  'in-review',
  'done',
];

export const STATUS_LABELS = {
  backlog: 'Backlog',
  todo: 'Todo',
  'in-progress': 'In progress',
  waiting: 'Waiting',
  blocked: 'Blocked',
  failed: 'Failed',
  'in-review': 'In review',
  done: 'Done',
};

// Substate labels for leaves that tell the reader something. The default
// leaves (todo.queued, blocked.manual) are implied by their parent.
export const SUBSTATE_LABELS = {
  'todo.changes_requested': 'Changes requested',
  'todo.unblocked': 'Unblocked',
  'in-progress.starting': 'Starting',
  'in-progress.running': 'Running',
  'in-progress.settling': 'Settling',
  'waiting.input': 'Needs input',
  'waiting.idle': 'Idle',
  'blocked.timeout_input': 'Timed out (input)',
  'blocked.timeout_idle': 'Timed out (idle)',
};

// States a person can create a task in or move it to; every other state is
// reached through block/unblock, review, or the scheduler. in-review and done
// are valid starts for work that is already finished elsewhere.
export const CREATABLE_STATUSES = ['todo', 'backlog', 'in-review', 'done'];

// Queue groups render most urgent first.
export const TASK_GROUPS = [
  { status: 'waiting', label: 'Waiting' },
  { status: 'in-review', label: 'In review' },
  { status: 'in-progress', label: 'In progress' },
  { status: 'blocked', label: 'Blocked' },
  { status: 'failed', label: 'Failed' },
  { status: 'todo', label: 'Todo' },
  { status: 'backlog', label: 'Backlog' },
  { status: 'done', label: 'Done' },
];

export const PRIORITIES = ['urgent', 'high', 'medium', 'low'];

export const PRIORITY_LABELS = {
  urgent: 'Urgent',
  high: 'High',
  medium: 'Medium',
  low: 'Low',
};

export const KNOWN_STATUSES = new Set(STATUSES);
export const KNOWN_PRIORITIES = new Set(PRIORITIES);
