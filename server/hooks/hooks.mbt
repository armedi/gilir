///|
/// Audit-event hooks: command executables and HTTP(S) webhooks with durable
/// per-hook cursors and at-least-once retry.
using @domain {type Activity, activity_json}

///|
/// A hook that has not finished in this long is abandoned; the pump retries it
/// on the next pass rather than blocking every other hook forever.
pub const HOOK_TIMEOUT_MS : Int32 = 30_000

///|
pub struct HookConfig {
  name : String
  events : Array[String]
  command : Array[String]
  url : String?
}

///|
pub async fn load_configs(
  path : String,
) -> Array[HookConfig] raise @protocol.AppError {
  let text = @fs.read_file(path).text() catch {
    _ => raise @protocol.Internal("cannot read hooks file \{path}")
  }
  let value = @json.parse(text) catch {
    _ => raise @protocol.Invalid("hooks file must be a JSON array")
  }
  let items : Array[HookConfig] = []
  match value {
    @json.Json::Array(entries) =>
      for entry in entries {
        match entry {
          @json.Json::Object(fields) => {
            let name = match fields.get("name") {
              Some(@json.Json::String(value)) => value
              _ => raise @protocol.Invalid("hook name is required")
            }
            let events : Array[String] = []
            match fields.get("events") {
              Some(@json.Json::Array(values)) =>
                for value in values {
                  match value {
                    @json.Json::String(event) => events.push(event)
                    _ => raise @protocol.Invalid("hook events must be strings")
                  }
                }
              _ => ()
            }
            let command : Array[String] = []
            match fields.get("command") {
              Some(@json.Json::Array(values)) =>
                for value in values {
                  match value {
                    @json.Json::String(part) => command.push(part)
                    _ =>
                      raise @protocol.Invalid(
                        "hook command must be an argv array",
                      )
                  }
                }
              _ => ()
            }
            let url = match fields.get("url") {
              Some(@json.Json::String(value)) => Some(value)
              _ => None
            }
            let has_command = command.length() > 0
            let has_url = match url {
              Some(value) => value.length() > 0
              None => false
            }
            if has_command == has_url {
              raise @protocol.Invalid(
                "hook \{name}: exactly one of command or url is required",
              )
            }
            // The cursor key is the trimmed name, so `" deploy "` and
            // `"deploy"` must be the same hook for the duplicate check too.
            let name = @store.trim_unicode_space(name)
            if name.length() == 0 || name.length() > 64 {
              raise @protocol.Invalid("hook name must be 1-64 characters")
            }
            items.push({ name, events, command, url, })
          }
          _ => raise @protocol.Invalid("hook entries must be objects")
        }
      }
    _ => raise @protocol.Invalid("hooks file must be a JSON array")
  }
  // Two configs sharing a name would share one cursor, so a failure in the
  // first could be skipped by the second.
  for i = 0; i < items.length(); i = i + 1 {
    for j = i + 1; j < items.length(); j = j + 1 {
      if items[i].name == items[j].name {
        raise @protocol.Invalid("duplicate hook name \{items[i].name}")
      }
    }
  }
  items
}

///|
/// Variables that must never leak into a child hook process.
fn is_secret_env(name : String) -> Bool {
  name == "OPENCODE_PASSWORD" ||
  name == "OPENCODE_SERVER_PASSWORD" ||
  name == "GILIR_PASSWORD" ||
  name.contains("TOKEN") ||
  name.contains("SECRET") ||
  name.contains("API_KEY")
}

///|
/// The environment for a command hook: the service environment minus secrets,
/// plus the two variables hooks rely on.
fn hook_environment(service_url : String, hook : String) -> Map[String, String] {
  let env : Map[String, String] = Map([])
  for entry in @env.get_env_vars() {
    if !is_secret_env(entry.0) {
      env[entry.0] = entry.1
    }
  }
  env["GILIR_URL"] = service_url
  env["GILIR_HOOK"] = hook
  env
}

///|
fn default_events() -> Array[String] {
  [
    "task.created", "task.updated", "task.deleted", "task.status_changed", "task.commented",
    "task.claimed", "task.worktree_recorded", "dependency.added", "dependency.removed",
    "session.linked", "session.outcome",
  ]
}

///|
fn event_selected(config : HookConfig, kind : String) -> Bool {
  let events = if config.events.length() == 0 {
    default_events()
  } else {
    config.events
  }
  for event in events {
    if event == kind {
      return true
    }
  }
  false
}

///|
/// Initialize a missing cursor to the latest activity id so a freshly added hook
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
pub async fn deliver(
  store : @store.Store,
  config : HookConfig,
  service_url : String,
  activity : Activity,
) -> Unit raise @protocol.AppError {
  let payload = activity_json(activity).stringify()
  match config.url {
    Some(url) => {
      let headers : Map[@http.CaseInsensitiveString, String] = Map([])
      headers[@http.CaseInsensitiveString("content-type")] = "application/json"
      headers[@http.CaseInsensitiveString("x-gilir-event")] = activity.kind
      // A stalled webhook must not block every other hook behind it.
      let response = @async.with_timeout(HOOK_TIMEOUT_MS, async fn() {
        let (response, _) = @http.post(url, payload, headers~)
        response
      }) catch {
        _ =>
          raise @protocol.Internal(
            "hook \{config.name}: webhook timed out or is unreachable",
          )
      }
      if response.code < 200 || response.code >= 300 {
        raise @protocol.Internal(
          "hook \{config.name}: webhook returned HTTP \{response.code}",
        )
      }
    }
    None => {
      let argv = config.command
      if argv.length() == 0 {
        return
      }
      // Inherit the caller's environment, but never hand a hook the OpenCode
      // credential Gilir itself uses.
      let extra = hook_environment(service_url, config.name)
      // Command hooks receive the audit payload on stdin, exactly like a
      // webhook body. A temp file backs stdin so a large payload cannot
      // deadlock against a full pipe buffer.
      let dir = @fs.tmpdir(prefix="gilir-hook-") catch {
        _ =>
          raise @protocol.Internal(
            "hook \{config.name}: cannot create a staging directory",
          )
      }
      // `defer` runs on return, error and cancellation alike, so a timed-out
      // or killed hook cannot leave the payload behind.
      defer (@fs.rmdir(dir, recursive=true, allow_missing=true) catch {
        _ => ()
      })
      run_command_hook(config, payload, argv, extra, dir)
    }
  }
  store.save_hook_cursor(config.name, activity.id)
}

///|
/// Run one command hook with the payload on stdin and return its exit status.
/// Output is bounded so a chatty hook cannot exhaust memory.
async fn run_command_hook(
  config : HookConfig,
  payload : String,
  argv : Array[String],
  extra : Map[String, String],
  dir : String,
) -> Unit raise @protocol.AppError {
  let payload_path = dir + "/payload.json"
  @fs.write_file(payload_path, payload) catch {
    _ =>
      raise @protocol.Internal("hook \{config.name}: cannot stage the payload")
  }
  let stdin = @process.redirect_from_file(payload_path) catch {
    _ =>
      raise @protocol.Internal("hook \{config.name}: cannot open the payload")
  }
  let (code, _, stderr) = @async.with_timeout(HOOK_TIMEOUT_MS, async fn() {
    @process.collect_output(
      argv[0],
      argv[1:],
      extra_env=extra,
      inherit_env=false,
      stdin~,
    )
  }) catch {
    _ =>
      raise @protocol.Internal(
        "hook \{config.name}: command timed out or could not start",
      )
  }
  if code != 0 {
    let detail = truncate(stderr.text() catch { _ => "" }, 500)
    raise @protocol.Internal(
      "hook \{config.name}: command exited \{code}: \{detail}",
    )
  }
}

///|
fn truncate(text : String, limit : Int32) -> String {
  if text.length() <= limit {
    text
  } else {
    text[:limit].to_owned() + "…"
  }
}

///|
/// One polling pass over every hook. Returns the number of delivered events.
pub async fn pump(
  store : @store.Store,
  configs : Array[HookConfig],
  service_url : String,
) -> Int32 raise @protocol.AppError {
  let mut delivered = 0
  for config in configs {
    let (cursor, _) = store.hook_cursor(config.name)
    let events = store.activity_after(cursor, 100)
    for activity in events {
      if event_selected(config, activity.kind) {
        deliver(store, config, service_url, activity) catch {
          _ =>
            // Retry on the next pump; the cursor stays at the last acked id.
            break
        }
        delivered = delivered + 1
      } else {
        store.save_hook_cursor(config.name, activity.id)
      }
    }
  }
  delivered
}

///|
pub async fn run(
  store : @store.Store,
  configs : Array[HookConfig],
  service_url : String,
) -> Unit {
  while true {
    let _ = try {
      let _count = pump(store, configs, service_url)
      ()
    } catch {
      _ => ()
    }
    @async.sleep(500)
  }
}
