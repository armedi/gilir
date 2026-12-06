///|
/// The production executor: routes one wire command to the foreground server,
/// the managed service, or the local updater.
///
/// Ordinary commands are one POST to `GILIR_URL`, so a failure to reach the
/// service is reported before any local state is touched. The managed service
/// lifecycle and queue controls run against the recorded instance, never a
/// `GILIR_URL` that might point somewhere else.

///|
pub async fn execute(
  command : String,
  actor : String,
  args : @json.Json,
) -> @json.Json raise {
  let fields = match args {
    @json.Json::Object(fields) => fields
    _ => Map([])
  }
  match command {
    "serve" => {
      serve_foreground(
        string_argument(fields, "host"),
        int_argument(fields, "port"),
        string_argument(fields, "db"),
      )
      @json.Json::null()
    }
    "service.start" =>
      launch_lifecycle(async fn() {
        start_service(
          string_argument(fields, "host"),
          int_argument(fields, "port"),
          string_argument(fields, "db"),
        )
      })
    "service.restart" =>
      launch_lifecycle(async fn() {
        restart_service(
          string_argument(fields, "host"),
          int_argument(fields, "port"),
          string_argument(fields, "db"),
        )
      })
    "service.stop" => stop_service()
    "service.status" => query_service_status()
    "service.pause" =>
      update_service_queue(
        actor,
        @json.Json::object({ "paused": @json.Json::boolean(true) }),
      )
    "service.resume" =>
      update_service_queue(
        actor,
        @json.Json::object({ "paused": @json.Json::boolean(false) }),
      )
    "service.concurrency" => {
      let limit = int_argument(fields, "max_concurrency").unwrap_or(1)
      update_service_queue(
        actor,
        @json.Json::object({
          "max_concurrency": @json.Json::number(limit.to_double()),
        }),
      )
    }
    "self.update" => {
      let check = match fields.get("check") {
        Some(@json.Json::True) => true
        _ => false
      }
      @updater.self_update(check, probe_service=managed_service_running)
    }
    _ => rpc(actor, command, args)
  }
}

///|
/// Run a `service start`/`restart`. A requested stop of the launcher is a
/// cancelled attempt, not a usage failure: main reports `context canceled`
/// and exits 1, and the worker the attempt spawned is killed by its own
/// launch path before it can bind.
async fn launch_lifecycle(
  run : async () -> @json.Json raise,
) -> @json.Json raise {
  let result : Ref[@json.Json?] = { val: None }
  let completed = @async.handle_cancellation(async fn() {
    let value = run()
    result.val = Some(value)
    true
  })
  match result.val {
    Some(value) => value
    None =>
      if completed is Some(_) {
        @json.Json::null()
      } else {
        // The launcher was stopped before the worker became ready.
        raise @protocol.Internal("context canceled")
      }
  }
}

///|
/// Whether the managed service is running, for the self-update reminder. It
/// is `service status` itself, so a stale record never counts; a probe
/// failure is "not running", since a finished update must not look failed.
async fn managed_service_running() -> Bool noraise {
  let status = query_service_status() catch { _ => return false }
  match status {
    @json.Json::Object(fields) => fields.get("running") is Some(@json.Json::True)
    _ => false
  }
}

///|
/// An integer argument of a built payload, when present.
fn int_argument(fields : Map[String, @json.Json], key : String) -> Int? {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => Some(value.to_int())
    _ => None
  }
}

///|
/// A string argument of a built payload, when present.
fn string_argument(fields : Map[String, @json.Json], key : String) -> String? {
  match fields.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}
