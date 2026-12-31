///|
/// Help prose that no single command owns. A rule of one command lives in that
/// command's `notes` instead, next to its flags.

///|
/// Appended to `gilir --help`: what a caller has to know before it can tell
/// which command to run.
fn workflow_guide() -> String {
  (
    #|IDs:
    #|  Task IDs carry the GILIR- prefix, for example GILIR-42. Project, repository
    #|  and comment IDs are positive integers. Session IDs are whatever your harness
    #|  calls its sessions; Gilir stores them as given.
    #|
    #|Task states:
    #|  backlog      written down, not queued
    #|  todo         queued; ready once every direct blocker is done
    #|  in-progress  claimed; someone is working on it
    #|  blocked      cannot proceed; status_detail says why
    #|  in-review    finished, waiting for a verdict
    #|  done         accepted; the only state that clears a dependency
    #|
    #|Working a task:
    #|  gilir list --ready                      what can be claimed now, in pick-up order
    #|  gilir claim <task-id>                   take it; prints the whole brief
    #|  gilir comment <task-id> <markdown>      leave a note for later readers
    #|  gilir update <task-id> --status in-review             hand over finished work
    #|  gilir block <task-id> --message <markdown>            stop until a person acts
    #|
    #|  Gilir never starts, watches or stops an agent. Whoever works a task moves it
    #|  through its states; nothing else will. To give up a claim, move the task back
    #|  to todo. Plan, delete or review tasks only when asked to.
    #|
    #|Repository settings:
    #|  gilir repo settings <repo-id> --json    env files, setup command, minimum
    #|                                          CPU, memory and disk for the checkout
    #|  Settings belong to the repository and are never applied by Gilir. Env file
    #|  contents are returned only by that settings read, never by lists, tasks,
    #|  events, activity or hooks.
    #|
    #|Actor:
    #|  Every write records who made it. Agents identify themselves with
    #|  --actor "agent:<session-id>" or GILIR_ACTOR. An export lasts only as long as
    #|  its shell, so pass --actor on every write if your harness starts a new shell
    #|  per command. A write with neither is recorded as "user".
  ) +
  "\n"
}

///|
/// Appended to `gilir service --help`: the managed service loads the hooks.
fn hooks_guide() -> String {
  (
    #|Hooks:
    #|  Hooks run a command or call a URL when something changes in Gilir. The managed
    #|  service loads one hook object per *.json file in $XDG_DATA_HOME/gilir/hooks/
    #|  (default ~/.local/share/gilir/hooks/). After adding, editing or removing a
    #|  file, run `gilir service reload`. GILIR_HOOKS names a JSON array file to use
    #|  instead of the folder; `gilir serve` loads hooks only from there.
    #|
    #|  {"name": "notify", "events": ["task.status_changed"], "command": ["/path/to/hook.sh"]}
    #|
    #|  - Fields: name (cursor key, unique across files), optional events (defaults to
    #|    task, dependency and session events), and exactly one of command (argv
    #|    array, no shell, event JSON on stdin) or url (HTTP POST).
    #|  - Envelope: {"id", "timestamp", "actor", "type", "data"}. For
    #|    task.status_changed, data has task_id, old, new, reason and detail. Other key
    #|    events: task.created, task.commented, session.linked.
    #|  - A hook has 30 seconds. A command runs in its own process group, which gets
    #|    SIGKILL when the command exits, so backgrounded children die with it. Hand
    #|    long work to another service before exiting 0.
    #|  - A new hook starts at the latest event, without replay. Delivery is
    #|    at-least-once; a failure is retried with backoff and holds up only that hook.
    #|  - Command hooks receive GILIR_ACTOR=hook:<name>, GILIR_EVENT_ID and the
    #|    service's own GILIR_URL, and never receive their own writes back.
  ) +
  "\n"
}
