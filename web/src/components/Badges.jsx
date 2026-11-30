import { knownPriority, knownStatus } from '../tone';
import { fullStatusLabel, priorityLabel } from '../utils';

// StatusBadge shows a task's parent state, with its substate when that tells
// the reader something ("Blocked · Timed out (input)").
export function StatusBadge(props) {
  return (
    <span class={`semantic-tag semantic-status-${knownStatus(props.value)}`}>
      <span class="semantic-dot" aria-hidden="true" />
      {fullStatusLabel(props.value)}
    </span>
  );
}

export function PriorityBadge(props) {
  return (
    <span class={`semantic-tag semantic-priority-${knownPriority(props.value)}`}>
      {priorityLabel(props.value)}
    </span>
  );
}
