///|
/// Bootstrap one attempt with no accepted prompt: create or reuse its worktree,
/// create and link its session, and send the first prompt.
///
/// Every step is idempotent (the worktree name, session id and message id are
/// deterministic), so a retry after a crash or an uncertain send repeats the
/// same work instead of duplicating it.
async fn Watcher::bootstrap(
  self : Watcher,
  store : @store.Store,
  client : @opencode.Client,
  attempt : DispatchAttempt,
  observation : OpenCodeObservation,
) -> Unit {
  let session_id = @domain.attempt_session_id(attempt.id)
  let message_id = @domain.attempt_message_id(attempt.id)
  // Gate 1: a task that left the run is abandoned, and a paused or full queue
  // holds without sending.
  if ready(store, attempt.id, observation) is None {
    return
  }
  let resolved_worktree = self.worktree(store, client, attempt) catch {
    @protocol.AppError::_ as error =>
      if closed_meanwhile(store, attempt, error) {
        return
      } else {
        raise error
      }
    error => raise error
  }
  guard resolved_worktree is Some(worktree) else { return }
  let task_id = attempt.task_id
  let title = "Gilir task " + task_id.to_string()
  let session = client.create_session(session_id, title, worktree) catch {
    @opencode.OpenCodeError::_ as error =>
      match error {
        DirectoryMismatch(got~, ..) => {
          self.fail_bootstrap(
            store,
            attempt,
            "OpenCode session " +
            session_id +
            " exists in \"" +
            got +
            "\", not the task worktree \"" +
            worktree +
            "\"; delete the session or recreate the task",
          )
          return
        }
        _ => {
          if self.rejected(store, attempt, "create session", error) {
            return
          }
          raise error
        }
      }
    error => raise error
  }
  let _ = session
  store.link_session(attempt.id, session_id, client.link(session_id), worktree) catch {
    (error : @protocol.AppError) =>
      if closed_meanwhile(store, attempt, error) {
        return
      } else {
        raise error
      }
  }
  // Re-read the server just before sending: minutes may have passed and the
  // session may have started on its own.
  if running(client, session_id) {
    return
  }
  // Gate 2 runs after the last network read. A person may have moved the
  // task, changed capacity or paused during any of the calls above.
  guard ready(store, attempt.id, observation) is Some(current) else { return }
  // Read the linked task before claiming so a read failure leaves no claim.
  let text = dispatch_prompt(store.show(task_id), attempt.id)
  // A stale claim can be retried by the database's sole watcher. Otherwise,
  // claim atomically with checking that the task still owns the bootstrap.
  let send = current.prompt_claimed ||
    (store.claim_prompt_for_starting(attempt.id) catch {
      (error : @protocol.AppError) =>
        match error {
          NotFound(_) | Conflict(_) => false
          _ => raise error
        }
    })
  if !send {
    return
  }
  client.prompt(session_id, message_id, text) catch {
    @opencode.OpenCodeError::_ as error => {
      if self.rejected(store, attempt, "send prompt", error) {
        return
      }
      // A retry uses the same deterministic id. Keep the claim if the prompt
      // could have landed: a concurrent human move must leave that attempt
      // open for observation. A first auth or rate-limit refusal proves this
      // request did not run, so only the watcher's uncertainty holds its slot.
      self.uncertain.insert(attempt.id)
      if !current.prompt_claimed && error is Status(code=401 | 403 | 429, ..) {
        store.release_prompt(attempt.id)
      }
      raise error
    }
    error => raise error
  }
  self.uncertain.remove(attempt.id)
  // A move racing the acknowledgement wins. The observer will settle the
  // attempt after its tree stops.
  let _ = try {
    let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
    Some(())
  } catch {
    (error : @protocol.AppError) =>
      match error {
        Conflict(_) | NotFound(_) => None
        _ => raise error
      }
  }
}

///|
/// Re-gate a bootstrap: abandon an attempt whose task left the run, hold while
/// paused or full, and otherwise proceed.
fn ready(
  store : @store.Store,
  attempt_id : String,
  observation : OpenCodeObservation,
) -> DispatchAttempt? raise @protocol.AppError {
  let abandoned = store.abandon_attempt_before_prompt(attempt_id) catch {
    (error : @protocol.AppError) =>
      match error {
        NotFound(_) => true
        _ => raise error
      }
  }
  if abandoned {
    return None
  }
  guard store.open_attempt_by_id(attempt_id) is Some(attempt) &&
    attempt.state == @domain.AttemptState::Reserved &&
    attempt.task_status == @domain.InProgress(@domain.Starting) else {
    return None
  }
  let settings = store.queue_settings()
  let occupied = store.open_slot_count(observation)
  let own = if @domain.attempt_holds_slot(
      attempt,
      observation.attempt(attempt.id),
    ) {
    1
  } else {
    0
  }
  if settings.paused || occupied - own >= settings.max_concurrency {
    None
  } else {
    Some(attempt)
  }
}

///|
/// Whether a session tree runs right now. A failed read prevents sending and
/// reaches the connector so it can refresh credentials or schedule discovery.
async fn running(client : @opencode.Client, session_id : String) -> Bool {
  let trees = client.active_trees()
  match trees.trees.get(session_id) {
    Some(members) => members.length() > 0
    None => false
  }
}

///|
/// Whether an attempt was finished while it was being bootstrapped, as when a
/// person moves a task back to the queue and the store abandons its attempt.
fn closed_meanwhile(
  store : @store.Store,
  attempt : DispatchAttempt,
  error : @protocol.AppError,
) -> Bool raise @protocol.AppError {
  match error {
    Conflict(_) =>
      match store.open_attempt_by_id(attempt.id) {
        Some(open) => open.state != @domain.AttemptState::Reserved
        None => true
      }
    NotFound(_) => store.open_attempt_by_id(attempt.id) is None
    _ => false
  }
}

///|
/// Fail an attempt when OpenCode definitively refused a request with a 4xx
/// response. A 401/403 (bad or rotated password), 408 (timeout) and 429 (rate
/// limit) are left to retry; a 5xx or a lost response is left uncertain.
fn Watcher::rejected(
  self : Watcher,
  store : @store.Store,
  attempt : DispatchAttempt,
  op : String,
  error : @opencode.OpenCodeError,
) -> Bool raise @protocol.AppError {
  match error {
    Status(code~, ..) =>
      if definitive(code) {
        self.fail_bootstrap(
          store,
          attempt,
          "OpenCode rejected " + op + ": " + error.message(),
        )
        true
      } else {
        false
      }
    _ => false
  }
}

///|
/// Whether a status code is a permanent refusal. Auth, timeout and rate-limit
/// 4xx are retryable; every other 4xx is definitive.
fn definitive(code : Int32) -> Bool {
  code >= 400 &&
  code < 500 &&
  code != 401 &&
  code != 403 &&
  code != 408 &&
  code != 429
}

///|
/// Close an attempt with an outcome, swallowing a race that already closed it.
fn Watcher::fail_bootstrap(
  self : Watcher,
  store : @store.Store,
  attempt : DispatchAttempt,
  detail : String,
) -> Unit raise @protocol.AppError {
  self.uncertain.remove(attempt.id)
  // A failure to close a race-lost attempt is not something this tick can act
  // on; the attempt's outcome is already decided by whichever write won.
  store.finish_attempt(attempt.id, @domain.AttemptOutcome::Failure, detail) catch {
    @protocol.Conflict(_) | @protocol.NotFound(_) => ()
    error => raise error
  }
}

///|
/// Resolve the attempt's worktree. A recorded directory is reused and fails
/// closed when it disappeared; otherwise a named worktree is reserved and
/// created from the task's repository, and its directory is persisted before
/// any session exists.
async fn Watcher::worktree(
  self : Watcher,
  store : @store.Store,
  client : @opencode.Client,
  attempt : DispatchAttempt,
) -> String? {
  match store.task_worktree(attempt.task_id) {
    Some(existing) => {
      let kind = @fs.kind(existing) catch {
        error => {
          self.fail_bootstrap(
            store,
            attempt,
            "task worktree " +
            existing +
            " is not accessible (" +
            error.to_string() +
            "); restore it with `git -C " +
            attempt.repo_path +
            " worktree add --detach " +
            existing +
            "` or recreate the task",
          )
          return None
        }
      }
      if kind == @fs.FileKind::Directory {
        return Some(existing)
      }
      self.fail_bootstrap(
        store,
        attempt,
        "task worktree " +
        existing +
        " is no longer a directory; restore it or recreate the task",
      )
      return None
    }
    None => {
      let project = client.project_id(attempt.repo_path) catch {
        error =>
          if @opencode.is_location_not_found(error) {
            self.fail_bootstrap(
              store,
              attempt,
              "OpenCode does not know repository " +
              attempt.repo_path +
              "; re-add it to a running OpenCode server",
            )
            return None
          } else {
            raise error
          }
      }
      let directories : Array[String] = []
      for worktree in client.list_worktrees(project) {
        directories.push(worktree.directory)
      }
      let (name, reserved) = store.reserve_worktree_name(
        attempt.id,
        project,
        directories,
      )
      let mut recovered : String? = None
      if reserved {
        // An earlier tick reserved this exact name and may already have sent
        // the create request. Adopt the directory it made instead of asking for
        // a second worktree with the same name.
        for candidate in directories {
          if candidate == attempt.repo_path || basename(candidate) != name {
            continue
          }
          match recovered {
            Some(previous) =>
              if previous != candidate {
                self.fail_bootstrap(
                  store,
                  attempt,
                  "multiple OpenCode worktrees are named \"" +
                  name +
                  "\"; resolve the duplicate before retrying",
                )
                return None
              }
            None => recovered = Some(candidate)
          }
        }
      }
      let directory = match recovered {
        Some(path) => path
        None => {
          let created = client.create_worktree(
            project,
            name,
            from=attempt.repo_path,
          ) catch {
            @opencode.OpenCodeError::_ as error => {
              if self.rejected(store, attempt, "create worktree", error) {
                return None
              }
              raise error
            }
            error => raise error
          }
          created.directory
        }
      }
      Some(store.set_task_worktree(attempt.id, directory))
    }
  }
}

///|
/// The last path component, ignoring trailing separators. Matching whole
/// components is what keeps `GILIR-1` from reusing `GILIR-10`'s worktree.
fn basename(path : String) -> String {
  if path.length() == 0 {
    return "."
  }
  let segments : Array[String] = []
  for part in path.split("/") {
    if part.length() > 0 {
      segments.push(part.to_owned())
    }
  }
  match segments.length() {
    0 => "/"
    _ => segments[segments.length() - 1]
  }
}
