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
      send_serve(fields)
      @json.Json::null()
    }
    "service.start" | "service.restart" | "service.stop" =>
      service_lifecycle(command, fields)
    "service.status" => service_status(actor)
    "service.pause" =>
      service_update(actor, [("paused", @json.Json::boolean(true))])
    "service.resume" =>
      service_update(actor, [("paused", @json.Json::boolean(false))])
    "service.concurrency" => {
      let limit = match fields.get("max_concurrency") {
        Some(@json.Json::Number(value, ..)) => value.to_int()
        _ => 1
      }
      service_update(actor, [
        ("max_concurrency", @json.Json::number(limit.to_double())),
      ])
    }
    "self.update" => {
      let check = match fields.get("check") {
        Some(@json.Json::True) => true
        _ => false
      }
      let requested = match fields.get("version") {
        Some(@json.Json::String(value)) => Some(value)
        _ => None
      }
      // The gate and the service probe both live here: the updater decides on
      // install state alone, and the CLI knows whether this machine's managed
      // singleton is up.
      let deps : @updater.Deps = {
        env: @updater.current_install_env(),
        origin: @updater.origin_from(
          @env.get_env_var("GILIR_RELEASE_BASE"),
          @env.get_env_var("GILIR_RELEASE_ALLOW_HTTP"),
        ),
        asset_override: match @env.get_env_var("GILIR_ASSET") {
          Some(value) if value.trim().length() > 0 => Some(value.trim().to_owned())
          _ => None
        },
        lock_dir: @updater.lock_directory(),
        smoke_test: async fn(path) { @updater.run_version(path, @updater.SMOKE_TIMEOUT_MS) },
        dir_writable: async fn(dir) { @fs.can_write(dir) catch { _ => false } },
        probe_service: async fn() {
          match managed_service_url() {
            Some(_) => true
            None => false
          }
        },
      }
      @updater.self_update(check, requested, deps)
    }
    _ => rpc(actor, command, args)
  }
}

///|
/// Run the foreground server. A clean signal shutdown returns normally; a
/// component failure raises.
async fn send_serve(fields : Map[String, @json.Json]) -> Unit raise {
  let host = string_argument(fields, "host")
  let port = match fields.get("port") {
    Some(@json.Json::Number(value, ..)) => Some(value.to_int())
    _ => None
  }
  let db = string_argument(fields, "db")
  serve_run(host~, port~, db~)
}

///|
/// A string argument of a built payload, when present.
fn string_argument(fields : Map[String, @json.Json], key : String) -> String? {
  match fields.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
/// Run one managed-service lifecycle command and return its result.
async fn service_lifecycle(
  command : String,
  fields : Map[String, @json.Json],
) -> @json.Json raise @protocol.AppError {
  let action = match command.split_once(".") {
    Some((_, action)) => action.to_owned()
    None => command
  }
  let host = string_argument(fields, "host")
  let port = match fields.get("port") {
    Some(@json.Json::Number(value, ..)) => Some(value.to_int())
    _ => None
  }
  let db = string_argument(fields, "db")
  let record = lifecycle_run(action, host~, port~, db~)
  match record {
    Some(record) => record_json(record)
    None => @json.Json::object({ "stopped": @json.Json::boolean(true) })
  }
}

///|
/// The managed service's status: a stopped service is reported locally, since
/// there is no process to ask and that is a normal state, not an error.
async fn service_status(actor : String) -> @json.Json raise @protocol.AppError {
  match managed_service_url() {
    Some(url) => rpc_at(url, actor, "service.status", @json.Json::object(Map([])))
    None =>
      @json.Json::object({
        "running": @json.Json::boolean(false),
        "paused": @json.Json::boolean(false),
        "max_concurrency": @json.Json::number(1.0),
      })
  }
}

///|
/// Send a queue-control update to the managed service.
async fn service_update(
  actor : String,
  entries : Array[(String, @json.Json)],
) -> @json.Json raise @protocol.AppError {
  let fields : Map[String, @json.Json] = Map([])
  for entry in entries {
    fields[entry.0] = entry.1
  }
  match managed_service_url() {
    Some(url) => rpc_at(url, actor, "service.update", @json.Json::object(fields))
    None =>
      raise @protocol.Conflict(
        "the managed service is not running; start it with `gilir service start`",
      )
  }
}
