///|
/// Passive observation: turn raw OpenCode state into the domain's
/// `OpenCodeObservation`. This module never writes; the watcher decides what,
/// if anything, to do with the result.
using @domain {
  type DispatchAttempt,
  type OpenCodeObservation,
  type AttemptObservation,
}

///|
/// Observe every open attempt as a whole session tree: the root Gilir created
/// plus its descendants (found by walking `parentID`), the background shells in
/// the attempt's worktree, and the forms and permissions its sessions wait on.
pub async fn observe(
  client : Client,
  attempts : Array[DispatchAttempt],
) -> OpenCodeObservation raise Error {
  let pid = client.server_pid()
  let active = client.active_trees()
  observe_active(client, active, attempts, pid)
}

///|
/// Observe attempts against trees the caller already read. The watcher reads
/// them once per tick so a resumed session it just re-attached is observed in
/// the same tick without a second round trip, and it passes the pid it already
/// resolved so the tick does not ask `/api/info` again.
pub async fn observe_active(
  client : Client,
  active : ActiveTrees,
  attempts : Array[DispatchAttempt],
  server_pid : Int64,
) -> OpenCodeObservation raise Error {
  let observations : Array[AttemptObservation] = []
  let now = @async.now()
  for attempt in attempts {
    let directory = attempt.worktree.unwrap_or(attempt.repo_path)
    // Pending work is only meaningful while the task is scheduler-owned.
    let watch_pending = attempt.task_status.scheduler_owned()
    // An unreadable location is not the same as an idle one: treating a failed
    // read as "no pending work" would settle or time out a task that is
    // actually waiting on a person. Propagate and let the tick fail closed.
    let forms = if watch_pending {
      client.location_forms(directory)
    } else {
      []
    }
    let permissions = if watch_pending {
      client.location_permissions(directory)
    } else {
      []
    }
    let shells = client.running_shells(directory)
    let sessions = attempt.session_id.unwrap_or("")
    // A tree is active while any of its sessions runs.
    let tree_running = if sessions.length() > 0 {
      match active.trees.get(sessions) {
        Some(members) => members.length() > 0
        None => false
      }
    } else {
      false
    }
    // An attempt whose prompt was never confirmed can already have its own
    // deterministic session running: the session is created and started before
    // the link is persisted, so there is no `session_id` to look up yet. The
    // slot must be counted from that tree, otherwise `max_concurrency` admits
    // another task while this one works.
    let deterministic_running = match
      active.trees.get(@domain.attempt_session_id(attempt.id)) {
      Some(members) => members.length() > 0
      None => false
    }
    let own_tree_active = tree_running ||
      (!attempt.prompt_claimed && deterministic_running)
    let tree_active = tree_running || shells.length() > 0
    // A quiet, failed or deleted root is absent from the active map, so fetch
    // it directly instead of assuming "not active" means "no information". A
    // tagged session-not-found means the row is gone; any other error fails the
    // tick closed.
    let session_info : SessionInfo? = if sessions.length() > 0 {
      match active.sessions.get(sessions) {
        Some(info) => Some(info)
        None =>
          Some(client.session(sessions)) catch {
            e =>
              if is_session_not_found(e) {
                None
              } else {
                raise e
              }
          }
      }
    } else {
      None
    }
    let idle_at = match session_info {
      Some(info) => info.idle_at
      None => None
    }
    let outcome = match session_info {
      Some(info) => info.outcome
      None => None
    }
    let failed = match outcome {
      Some("failed") | Some("interrupted") => true
      _ => false
    }
    let pending_input = forms.length() > 0 || permissions.length() > 0
    let elapsed = now - attempt.task_status_since
    observations.push({
      attempt_id: attempt.id,
      tree_active,
      own_tree_active,
      pending_input,
      quiet: !tree_active && !pending_input,
      failed,
      session_id: if sessions.length() > 0 {
        Some(sessions)
      } else {
        None
      },
      session_url: if sessions.length() > 0 {
        Some(client.link(sessions))
      } else {
        None
      },
      failure_detail: match outcome {
        Some(value) => Some("OpenCode session " + value)
        None => None
      },
      settle_elapsed: elapsed >= SETTLE_TIMEOUT_MS,
      wait_elapsed: elapsed >= WAIT_TIMEOUT_MS,
      idle_at,
      outcome,
    })
  }
  {
    health: @domain.Available,
    attempts: observations,
    server_pid: Some(server_pid),
  }
}
