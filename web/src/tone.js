import { KNOWN_PRIORITIES, KNOWN_STATUSES } from './constants';
import { parentStatus } from './utils';

// knownStatus maps a leaf or parent status to its parent for styling.
export function knownStatus(value) {
  const parent = parentStatus(value);
  return KNOWN_STATUSES.has(parent) ? parent : 'neutral';
}

export function knownPriority(value) {
  return KNOWN_PRIORITIES.has(value) ? value : 'neutral';
}

// isBlocked reports whether a task is in any blocked state, which keeps it out
// of dispatch and review until it is unblocked or its session resumes.
export function isBlocked(task) {
  return parentStatus(task?.status) === 'blocked';
}
