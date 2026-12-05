///|
/// Passive observation: turn raw OpenCode state into the domain's
/// `OpenCodeObservation`. This module never writes; the watcher decides what,
/// if anything, to do with the result.
using @domain {
  type DispatchAttempt,
  type OpenCodeObservation,
  type AttemptObservation,
  type SessionLink,
}

///|
/// Observe every open attempt as a whole session tree: the root Gilir created
/// plus its descendants (found by walking `parentID`), the background shells in
/// the attempt's worktree, and the forms and permissions its sessions wait on.
pub async fn observe(
  client : Client,
  attempts : Array[DispatchAttempt],
) -> OpenCodeObservation raise @protocol.AppError {
  let pid = client.server_pid()
  let active = client.active_trees()
  observe_active(client, active, attempts, pid)
}

///|
/// What an attempt's session tree is doing now: its running sessions, whether
/// that work is busy (not waiting on a person), and the detail of what it waits
/// on, if anything.
pub(all) struct TreeWork {
  active : Array[String]
  busy : Bool
  waiting_for : String?
}

///|
/// Observe attempts against trees the caller already read and the pid it
/// already resolved. Reading them once per tick lets a resumed session the
/// watcher just re-attached be observed in the same tick without a second round
/// trip, and keeps the pid one value for the whole tick.
pub async fn observe_active(
  client : Client,
  active : ActiveTrees,
  attempts : Array[DispatchAttempt],
  server_pid : Int64,
  now~ : (() -> Int64) = @async.now,
) -> OpenCodeObservation raise @protocol.AppError {
  let observations : Array[AttemptObservation] = []
  let clock = now()
  // One session cache for the whole tick, so walking several trees does not
  // refetch a shared ancestor.
  let cache = active.sessions
  for attempt in attempts {
    observations.push(
      observe_attempt(client, active, attempt, server_pid, clock, cache),
    )
  }
  {
    health: @domain.Available,
    attempts: observations,
    server_pid: Some(server_pid),
  }
}

///|
/// Classify one open attempt against the tick's server state. Throws only when
/// the server answer is one it cannot interpret; a vanished session, an
/// undelivered prompt and a quiet tree are observations, not errors.
async fn observe_attempt(
  client : Client,
  active : ActiveTrees,
  attempt : DispatchAttempt,
  server_pid : Int64,
  now : Int64,
  cache : Map[String, SessionInfo],
) -> AttemptObservation raise @protocol.AppError {
  let mut observation = @domain.AttemptObservation::new(attempt.id)
  let elapsed = now - attempt.task_status_since
  observation = {
    ..observation,
    settle_elapsed: elapsed >= SETTLE_TIMEOUT_MS,
    wait_elapsed: elapsed >= WAIT_TIMEOUT_MS,
  }
  // An attempt whose prompt was never confirmed can already have its own
  // deterministic session running: the session is created and started before
  // the link is persisted, so there is no `session_id` to look up yet. The slot
  // must be counted from that tree, otherwise `max_concurrency` admits another
  // task while this one works.
  let deterministic_running = tree_running(active, @domain.attempt_session_id(attempt.id))
  let sid = match attempt.session_id {
    None => {
      // Bootstrap order is create, link, prompt: unlinked means unprompted.
      return { ..observation, link: Unlinked, own_tree_active: deterministic_running, }
    }
    Some(value) => value
  }
  // A linked session id must be an OpenCode session id. A corrupted row fails
  // the tick loudly instead of surfacing later as a client error.
  if !sid.has_prefix("ses") {
    raise @protocol.Internal(
      "watcher: attempt " +
      attempt.id +
      " is linked to unexpected session " +
      sid,
    )
  }
  let members = active.trees.get(sid).unwrap_or([])
  // The deterministic session can be running even when the link was persisted
  // to it, and can run *before* a link is persisted. Either way the attempt's
  // own tree is active; the second case only matters for an unclaimed prompt.
  let own_tree_active = members.length() > 0 ||
    (!attempt.prompt_claimed && deterministic_running)
  observation = { ..observation, own_tree_active, }

  let missing = client.inbox(sid) catch {
    (error : @protocol.AppError) =>
      match error {
        NotFound(_) => return vanished(client, attempt, observation)
        _ => raise error
      }
  }
  // A resumed attempt is linked to a session a person continued by hand, not
  // to the deterministic session Gilir would have created for it, so it has no
  // bootstrap prompt to look for.
  let resumed = sid != @domain.attempt_session_id(attempt.id)
  let message_id = @domain.attempt_message_id(attempt.id)
  let mut link : SessionLink = Resumed
  if !resumed {
    if missing.contains(message_id) {
      // Still queued: OpenCode has not delivered it, so the run is the server's
      // to start.
      link = Queued
    } else {
      let delivered : Int64? = try {
        client.message_created_at(sid, message_id)
      } catch {
        (error : @protocol.AppError) =>
          match error {
            NotFound(_) => return vanished(client, attempt, observation)
            _ => raise error
          }
      }
      // Neither queued nor delivered: the session never received the task.
      link = match delivered {
        Some(at) => Delivered(at~)
        None => Undelivered
      }
    }
  }
  observation = { ..observation, link, }

  let info = match cache.get(sid) {
    Some(cached) => cached
    None => {
      let fetched : SessionInfo = try {
        client.session(sid)
      } catch {
        (error : @protocol.AppError) =>
          match error {
            NotFound(_) => return vanished(client, attempt, observation)
            _ => raise error
          }
      }
      fetched
    }
  }
  cache[sid] = info
  observation = {
    ..observation,
    idle_at: info.idle_at,
    outcome: info.outcome,
    active: members.length() > 0,
  }

  // A run the session shows before our prompt was delivered is somebody else's
  // turn, and a pending form in it does not belong to this attempt. Main reads
  // the session and stops here, so a queued prompt is never classified from the
  // tree it will eventually run in.
  match link {
    Undelivered => return observation
    _ => ()
  }

  let directory = match attempt.worktree {
    Some(value) => value
    None => info.directory
  }
  let work = tree_work(client, directory, sid, members, cache)
  // A queued item is work the server will deliver, unless the server restarted
  // under it: then only a running tree proves the run goes on.
  let busy = work.busy || (missing.length() > 0 && attempt.server_pid == server_pid)
  {
    ..observation,
    busy,
    waiting_for: work.waiting_for,
  }
}

///|
/// A linked session OpenCode reports as gone. A worktree shell can outlive its
/// session: if one still runs under the attempt, the work is not over, so the
/// observation reports it busy so the planner keeps the slot instead of failing
/// the task out from under a live command.
async fn vanished(
  client : Client,
  attempt : DispatchAttempt,
  observation : AttemptObservation,
) -> AttemptObservation noraise {
  let busy = shells_running(client, attempt.worktree)
  { ..observation, link: Vanished, own_tree_active: false, active: false, busy, }
}

///|
/// Whether any session of the tree rooted at `root` runs.
fn tree_running(active : ActiveTrees, root : String) -> Bool {
  match active.trees.get(root) {
    Some(members) => members.length() > 0
    None => false
  }
}

///|
/// Whether a background shell still runs in the attempt's worktree. It is a
/// cheap, conservative probe used when the root session has vanished: an
/// unreadable directory with shells unknown counts as running so a live command
/// is never cut off by a task failure.
async fn shells_running(
  client : Client,
  worktree : String?,
) -> Bool noraise {
  match worktree {
    None | Some("") => false
    Some(directory) => {
      // An unreadable location is not proof the shells stopped, so any error
      // reads as "might still run".
      let running = try {
        Some(client.running_shells(directory))
      } catch {
        _ => None
      }
      match running {
        Some(shells) => shells.length() > 0
        None => true
      }
    }
  }
}

///|
/// Read what the attempt's session tree is doing in its worktree: running
/// shells, and the pending forms and permissions owned by sessions of this
/// tree. Items owned by other trees in the same directory are ignored.
async fn tree_work(
  client : Client,
  directory : String,
  root : String,
  members : Array[String],
  cache : Map[String, SessionInfo],
) -> TreeWork raise @protocol.AppError {
  let shells = client.running_shells(directory)
  let forms = client.location_forms(directory)
  let permissions = client.location_permissions(directory)

  let waiting : Array[String] = []
  let asking : Array[String] = []
  for form in forms {
    if in_tree(client, form.session_id, root, cache) {
      waiting.push("question: " + or_untitled(form.title))
      push_unique(asking, form.session_id)
    }
  }
  for permission in permissions {
    if in_tree(client, permission.session_id, root, cache) {
      let mut what = permission.action
      if permission.resources.length() > 0 {
        what = what + " " + permission.resources.join(", ")
      }
      waiting.push("permission: " + what)
      push_unique(asking, permission.session_id)
    }
  }
  let waiting_for = waiting_on(waiting)
  // A session asking for input, and every ancestor waiting on it, is not
  // working; anything else active in the tree is.
  let blocked = blocked_sessions(asking, cache)
  let mut busy = shells.length() > 0
  for id in members {
    if !blocked.contains(id) {
      busy = true
    }
  }
  { active: members, busy, waiting_for, }
}

///|
/// Whether `session_id` belongs to the tree rooted at `root`. A session that no
/// longer exists is not in the tree, so a stale form or permission owned by it
/// cannot make an unrelated task wait.
async fn in_tree(
  client : Client,
  session_id : String,
  root : String,
  cache : Map[String, SessionInfo],
) -> Bool raise @protocol.AppError {
  let owner = client.session_root(session_id, cache) catch {
    (error : @protocol.AppError) =>
      match error {
        NotFound(_) => return false
        _ => raise error
      }
  }
  owner == root
}

///|
/// Mark every asking session and its ancestors as blocked. A depth bound keeps
/// malformed data from looping.
fn blocked_sessions(
  asking : Array[String],
  cache : Map[String, SessionInfo],
) -> Map[String, Bool] {
  let blocked : Map[String, Bool] = Map([])
  for id in asking {
    let mut current = id
    let mut depth = 0
    while current.length() > 0 && depth < 64 && !blocked.contains(current) {
      blocked[current] = true
      current = match cache.get(current) {
        Some(info) =>
          match info.parent_id {
            Some(parent) => parent
            None => ""
          }
        None => ""
      }
      depth = depth + 1
    }
  }
  blocked
}

///|
/// Main's waiting detail: `Waiting on <first>` with `(and N more)` when several
/// items wait, or `None` when nothing does.
fn waiting_on(waiting : Array[String]) -> String? {
  match waiting.length() {
    0 => None
    1 => Some("Waiting on " + waiting[0])
    count =>
      Some(
        "Waiting on " + waiting[0] + " (and " + (count - 1).to_string() + " more)",
      )
  }
}

///|
/// Main's fallback for a form with no title.
fn or_untitled(title : String) -> String {
  // Main keeps the title exactly as reported; only an all-whitespace title is
  // replaced. Trimming a real title would change the detail text.
  if title.trim().length() == 0 {
    "untitled"
  } else {
    title
  }
}

///|
fn push_unique(items : Array[String], value : String) -> Unit {
  if !items.contains(value) {
    items.push(value)
  }
}
