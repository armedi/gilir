package cli

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"slices"
	"strings"
	"time"
	"unicode"

	"github.com/armedi/gilir/internal/store"
)

func writeTaskDetail(w io.Writer, value any) error {
	// Read the service response into the shared task model. --json bypasses
	// this renderer and writes the original response.
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	var detail store.TaskDetail
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber() // Keep comment IDs in activity data exact.
	if err := decoder.Decode(&detail); err != nil || detail.Task.ID == "" {
		return writeHumanErr(w, value)
	}

	var out strings.Builder
	task := detail.Task
	header := []string{task.ID, statusLabel(task.Status), issueLabel(string(task.Priority)) + " priority"}
	writeText(&out, strings.Join(header, " · "))
	writeText(&out, task.Title)
	if task.Body != "" {
		fmt.Fprintln(&out)
		writeText(&out, task.Body)
	}
	if task.StatusDetail != "" {
		fmt.Fprintf(&out, "\n%s\n", statusDetailHeading(task.Status))
		writeText(&out, indentText(task.StatusDetail))
	}

	if len(detail.Blockers) > 0 {
		fmt.Fprintf(&out, "\nBlockers\n  %s\n", strings.Join(detail.Blockers, ", "))
	}
	if task.Worktree != nil && !slices.ContainsFunc(detail.Sessions, func(session store.Session) bool {
		return session.Worktree != nil && *session.Worktree == *task.Worktree
	}) {
		fmt.Fprintf(&out, "\nWorktree\n  %s\n", *task.Worktree)
	}
	if detail.Attempt != nil {
		fmt.Fprintf(&out, "\nCurrent attempt\n  %s%s\n", issueTime(detail.Attempt.CreatedAt), detail.Attempt.ID)
	}
	if len(detail.Sessions) > 0 {
		fmt.Fprintln(&out, "\nSessions")
		for _, session := range detail.Sessions {
			fmt.Fprintf(&out, "  %s%s · %s\n", issueTime(session.CreatedAt), sessionState(session.State), session.ID)
			if session.Worktree != nil {
				fmt.Fprintf(&out, "    Worktree: %s\n", *session.Worktree)
			}
			if session.URL != "" {
				fmt.Fprintf(&out, "    %s\n", session.URL)
			}
		}
	}
	writeIssueActivity(&out, detail.Activity)
	_, err = io.WriteString(w, out.String())
	return err
}

// parentLabels name the top-level task states.
var parentLabels = map[store.Status]string{
	store.StatusBacklog:    "Backlog",
	store.StatusTodo:       "Todo",
	store.StatusInProgress: "In progress",
	store.StatusWaiting:    "Waiting",
	store.StatusBlocked:    "Blocked",
	store.StatusFailed:     "Failed",
	store.StatusInReview:   "In review",
	store.StatusDone:       "Done",
}

// substateLabels describe the leaf inside a parent state when it tells the
// reader something; the default leaves (todo.queued, blocked.manual) are
// implied by the parent.
var substateLabels = map[store.Status]string{
	store.StatusTodoChangesRequested: "changes requested",
	store.StatusTodoUnblocked:        "unblocked",
	store.StatusInProgressStarting:   "starting",
	store.StatusInProgressRunning:    "running",
	store.StatusInProgressSettling:   "settling",
	store.StatusWaitingInput:         "needs input",
	store.StatusWaitingIdle:          "idle",
	store.StatusBlockedTimeoutInput:  "timed out · input",
	store.StatusBlockedTimeoutIdle:   "timed out · idle",
}

// statusLabel renders a leaf state as its parent with an informative
// substate, such as "Blocked (timed out · input)" or "Todo (changes
// requested)".
func statusLabel(status store.Status) string {
	label, ok := parentLabels[status.Parent()]
	if !ok {
		return issueLabel(string(status))
	}
	if sub := substateLabels[status]; sub != "" {
		label += " (" + sub + ")"
	}
	return label
}

func statusDetailHeading(status store.Status) string {
	switch status.Parent() {
	case store.StatusWaiting:
		return "Waiting for"
	case store.StatusBlocked:
		return "Blocked because"
	case store.StatusFailed:
		return "Failure"
	default:
		return "Status detail"
	}
}

func indentText(text string) string {
	lines := strings.Split(strings.TrimRight(text, "\n"), "\n")
	for i, line := range lines {
		if line != "" {
			lines[i] = "  " + line
		}
	}
	return strings.Join(lines, "\n")
}

func issueLabel(value string) string {
	label := []rune(strings.NewReplacer("-", " ", "_", " ", ".", " ").Replace(value))
	if len(label) > 0 {
		label[0] = unicode.ToUpper(label[0])
	}
	return string(label)
}

func issueTime(value time.Time) string {
	if value.IsZero() {
		return ""
	}
	return value.UTC().Format("02 Jan 2006 15:04 UTC") + " · "
}

func sessionState(state string) string {
	switch store.AttemptOutcome(state) {
	case store.OutcomeSuccess:
		return "Succeeded"
	case store.OutcomeFailure:
		return "Failed"
	default:
		return issueLabel(state)
	}
}

func writeIssueActivity(out *strings.Builder, events []store.Activity) {
	heading := "\nActivity"
	for _, event := range events {
		label, body := issueActivity(event)
		if label == "" {
			continue
		}
		if heading != "" {
			fmt.Fprintln(out, heading)
			heading = ""
		}
		fmt.Fprintf(out, "  %s%s · %s\n", issueTime(event.Timestamp), label, event.Actor)
		if body != "" {
			fmt.Fprintln(out)
			writeText(out, body)
			fmt.Fprintln(out)
		}
	}
}

func issueActivity(event store.Activity) (label, body string) {
	text := func(key string) string {
		value, _ := event.Data[key].(string)
		return value
	}
	switch event.Type {
	case store.ActivityTaskClaimed, store.ActivityTaskWorktree, store.ActivitySessionLinked:
		// The dispatch attempt and sessions already have their own sections.
		return "", ""
	case store.ActivityTaskCreated:
		return "Created task", ""
	case store.ActivityTaskUpdated:
		return "Updated task", ""
	case store.ActivityTaskStatusChanged:
		return statusChange(store.Status(text("old")), store.Status(text("new")), text("reason"), text("detail"))
	case store.ActivityTaskCommented:
		return fmt.Sprintf("Comment #%d", event.ID), text("message")
	case store.ActivityTaskCommentEdited:
		return fmt.Sprintf("Edited comment #%v", event.Data["comment_id"]), text("message")
	case store.ActivityTaskCommentRemoved:
		return fmt.Sprintf("Removed comment #%v", event.Data["comment_id"]), ""
	case store.ActivityDependencyAdded:
		return "Added blocker " + text("depends_on_id"), ""
	case store.ActivityDependencyRemoved:
		return "Removed blocker " + text("depends_on_id"), ""
	case store.ActivitySessionOutcome:
		return "Session: " + sessionState(text("outcome")), text("detail")
	default:
		return issueLabel(event.Type), ""
	}
}

// statusChange renders a task.status_changed event. The scheduler's own
// bookkeeping inside in-progress (prompt accepted, the settle debounce) is
// left out: the task is simply in progress throughout.
func statusChange(old, next store.Status, reason, detail string) (label, body string) {
	if old.In(store.StatusInProgress) && next.In(store.StatusInProgress) {
		return "", ""
	}
	status := statusLabel(next)
	switch reason {
	case store.ReasonBlocked:
		return "Blocked", ""
	case store.ReasonUnblocked:
		return "Unblocked; moved to " + status, ""
	case store.ReasonAutoUnblocked, store.ReasonSessionResumed:
		return "OpenCode session resumed; moved to " + status, ""
	case store.ReasonWaitTimeout:
		return "Timed out waiting; moved to " + status, detail
	case store.ReasonPendingInput, store.ReasonSettleElapsed:
		return "Moved to " + status, detail
	case store.ReasonSessionFailed:
		return "Session failed; moved to " + status, detail
	case store.ReasonChangesRequested:
		return "Changes requested; moved to " + status, ""
	case store.ReasonReviewApproved:
		return "Approved; moved to " + status, ""
	case store.ReasonReserve:
		return "Dispatched; moved to " + status, ""
	}
	return "Moved to " + status, ""
}
