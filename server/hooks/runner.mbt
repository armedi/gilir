///|
/// Hook dispatch: one worker per hook, each with its own cursor over the
/// activity feed, its own filter, and per-event delivery retries.
const BATCH_SIZE : Int32 = 100
const POLL_INTERVAL_MS : Int32 = 500
const RETRY_BASE_MS : Int32 = 500
const RETRY_MAX_MS : Int32 = 30_000

///|
fn default_events() -> Array[String] {
  [
    "task.created", "task.updated", "task.deleted", "task.status_changed", "task.commented",
    "task.claimed", "task.worktree_recorded", "dependency.added", "dependency.removed",
    "session.linked", "session.outcome",
  ]
}

///|
fn event_set(events : Array[String]) -> Map[String, Bool] {
  let list = if events.length() == 0 {
    default_events()
  } else {
    events
  }
  let set : Map[String, Bool] = Map([])
  for event in list {
    set[event] = true
  }
  set
}

///|
/// A hook never receives the events it wrote itself: a hook that runs
/// `gilir comment` carries `GILIR_ACTOR=hook:<name>` and must not loop.
fn wants(
  config : HookConfig,
  selected : Map[String, Bool],
  activity : @domain.Activity,
) -> Bool {
  activity.actor != "hook:" + config.name &&
  selected.get(activity.kind).unwrap_or(false)
}

///|
/// Initialize a missing cursor to the latest activity so a freshly added hook
/// does not replay history.
pub fn initialize_cursor(
  store : @store.Store,
  config : HookConfig,
) -> Unit raise @protocol.AppError {
  let (_, initialized) = store.hook_cursor(config.name)
  if !initialized {
    store.save_hook_cursor(config.name, store.latest_activity_id())
  }
}

///|
fn format_delay(milliseconds : Int32) -> String {
  if milliseconds % 1000 == 0 {
    "\{milliseconds / 1000}s"
  } else {
    "\{milliseconds}ms"
  }
}

///|
fn retry_message(message : Error) -> String {
  match message {
    @protocol.AppError::Internal(message) => message
    @protocol.AppError::Invalid(message) => message
    @protocol.AppError::NotFound(message) => message
    @protocol.AppError::Conflict(message) => message
    _ => message.to_string()
  }
}

///|
/// Run `attempt` until it succeeds, reporting every failure and backing off
/// exponentially. Returns `None` only when the enclosing task is cancelled.
async fn[T] retry(
  config : HookConfig,
  report : (String) -> Unit,
  action : String,
  attempt : async () -> T raise,
) -> T? {
  let mut delay = RETRY_BASE_MS
  while true {
    let outcome : Result[T, String] = try {
      Ok(attempt())
    } catch {
      error => Err(retry_message(error))
    }
    match outcome {
      Ok(value) => return Some(value)
      Err(message) => {
        if @async.is_being_cancelled() {
          return None
        }
        report(
          "hook \"\{config.name}\": \{action}: \{message} (retrying in \{format_delay(delay)})",
        )
      }
    }
    @async.sleep(delay)
    if @async.is_being_cancelled() {
      return None
    }
    delay = if delay * 2 > RETRY_MAX_MS {
      RETRY_MAX_MS
    } else {
      delay * 2
    }
  }
  None
}

///|
/// Load the hook's cursor, starting a newly configured hook at the latest
/// activity so it does not replay history.
async fn initial_cursor(
  store : @store.Store,
  config : HookConfig,
  report : (String) -> Unit,
) -> Int64? {
  let loaded = retry(config, report, "load cursor", () => {
    store.hook_cursor(config.name)
  })
  match loaded {
    None => None
    Some((cursor, true)) => Some(cursor)
    Some((_, false)) =>
      retry(config, report, "initialize cursor", () => {
        let latest = store.latest_activity_id()
        store.save_hook_cursor(config.name, latest)
        latest
      })
  }
}

///|
/// One hook's delivery loop: read a batch after the cursor, deliver what the
/// hook selects, and checkpoint the cursor after every event so a restart
/// resumes exactly after the last delivered row.
async fn worker(
  store : @store.Store,
  config : HookConfig,
  service_url : String,
  report : (String) -> Unit,
) -> Unit {
  let selected = event_set(config.events)
  let mut cursor = match initial_cursor(store, config, report) {
    Some(cursor) => cursor
    None => return
  }
  while true {
    let batch = retry(config, report, "read events", () => {
      store.activity_after(cursor, BATCH_SIZE)
    })
    let events = match batch {
      None => return
      Some(events) => events
    }
    if events.length() == 0 {
      @async.sleep(POLL_INTERVAL_MS)
      continue
    }
    for activity in events {
      if activity.id <= cursor {
        report(
          "hook \"\{config.name}\": ignoring out-of-order event \{activity.id} after \{cursor}",
        )
        continue
      }
      if wants(config, selected, activity) {
        let delivered = retry(
          config,
          report,
          "deliver event \{activity.id}",
          () => {
            deliver(config, service_url, activity)
          },
        )
        match delivered {
          None => return
          Some(_) => ()
        }
      }
      let saved = retry(config, report, "save cursor", () => {
        store.save_hook_cursor(config.name, activity.id)
      })
      match saved {
        None => return
        Some(_) => ()
      }
      cursor = activity.id
    }
  }
}

///|
/// Handle for hot-reloading a running set of hook workers without restarting
/// the service.
pub struct Reloader {
  priv requests : @async.Queue[
    (Array[HookConfig], @async.Queue[Result[Array[String], @protocol.AppError]]),
  ]
}

///|
pub fn Reloader::new() -> Reloader {
  { requests: @async.Queue(kind=Unbounded) }
}

///|
/// Replace the running hook set with `configs`. New hooks start at the latest
/// activity; removed hooks are cancelled; changed hooks are restarted while
/// keeping their persisted cursor; unchanged hooks keep running undisturbed.
pub async fn Reloader::reload(
  self : Reloader,
  configs : Array[HookConfig],
) -> Array[String] raise @protocol.AppError {
  let reply : @async.Queue[Result[Array[String], @protocol.AppError]] = @async.Queue(
    kind=Unbounded,
  )
  self.requests.put((configs, reply)) catch {
    _ => raise @protocol.Internal("hook runner is not active")
  }
  let outcome = reply.get() catch {
    _ => raise @protocol.Internal("hook runner is not active")
  }
  match outcome {
    Ok(names) => names
    Err(error) => raise error
  }
}

///|
/// Run one worker per hook and process live reload requests until cancelled.
pub async fn run_reloadable(
  store : @store.Store,
  initial : Array[HookConfig],
  service_url : String,
  reloader : Reloader,
  report : (String) -> Unit,
) -> Unit {
  @async.with_task_group(async fn(group) {
    let active : Map[String, (HookConfig, @async.Task[Unit])] = Map([])
    let apply = fn(
      configs : Array[HookConfig],
    ) -> Result[Array[String], @protocol.AppError] {
      for config in configs {
        let init : Result[Unit, @protocol.AppError] = try {
          initialize_cursor(store, config)
          Ok(())
        } catch {
          error => Err(error)
        }
        match init {
          Ok(_) => ()
          Err(error) => return Err(error)
        }
      }
      let desired : Map[String, HookConfig] = Map([])
      for config in configs {
        desired[config.name] = config
      }
      let to_stop : Array[String] = []
      for name, entry in active {
        match desired.get(name) {
          Some(next) if next == entry.0 => ()
          _ => to_stop.push(name)
        }
      }
      for name in to_stop {
        match active.get(name) {
          Some((_, task)) => {
            task.cancel()
            active.remove(name)
          }
          None => ()
        }
      }
      let names : Array[String] = []
      for config in configs {
        names.push(config.name)
        if !active.contains(config.name) {
          let task = group.spawn(no_wait=true, async fn() {
            worker(store, config, service_url, report)
          })
          active[config.name] = (config, task)
        }
      }
      Ok(names)
    }
    let _ = apply(initial)
    while true {
      let (next_configs, reply) = reloader.requests.get()
      reply.put(apply(next_configs))
    }
  })
}

///|
/// `run_reloadable` with the service's stderr reporting.
pub async fn run_reloadable_to_stderr(
  store : @store.Store,
  initial : Array[HookConfig],
  service_url : String,
  reloader : Reloader,
) -> Unit {
  run_reloadable(store, initial, service_url, reloader, fn(message) {
    eprintln("gilir: \{message}")
  })
}

///|
/// Run one worker per hook until cancelled. A failure is reported on stderr
/// through `report` and retried rather than dropping the event.
pub async fn run(
  store : @store.Store,
  configs : Array[HookConfig],
  service_url : String,
  report : (String) -> Unit,
) -> Unit {
  if configs.length() == 0 {
    return
  }
  @async.with_task_group(fn(group) {
    for config in configs {
      group.spawn_bg(async fn() {
        worker(store, config, service_url, report)
      })
    }
  })
}

///|
/// `run` with the service's stderr reporting.
pub async fn run_to_stderr(
  store : @store.Store,
  configs : Array[HookConfig],
  service_url : String,
) -> Unit {
  run(store, configs, service_url, fn(message) {
    eprintln("gilir: \{message}")
  })
}
