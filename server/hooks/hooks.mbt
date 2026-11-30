///|
/// Audit-event hooks: command executables and HTTP(S) webhooks with durable
/// per-hook cursors and at-least-once retry.
using @domain {type Activity, activity_json}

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
  items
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
/// Initialize a missing cursor to the latest event so a freshly added hook
/// does not replay history.
pub fn initialize_cursor(
  store : @store.Store,
  config : HookConfig,
) -> Unit raise @protocol.AppError {
  let (_, initialized) = store.hook_cursor(config.name)
  if !initialized {
    store.save_hook_cursor(config.name, store.latest_event_id())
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
      let headers : Map[@http.CaseInsensitiveString, String] = Map::new()
      headers[@http.CaseInsensitiveString("content-type")] = "application/json"
      headers[@http.CaseInsensitiveString("x-gilir-event")] = activity.kind
      let (response, _) = @http.post(url, payload, headers~) catch {
        _ =>
          raise @protocol.Internal("hook \{config.name}: webhook unreachable")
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
      let extra : Map[String, String] = Map::new()
      extra["GILIR_URL"] = service_url
      extra["GILIR_HOOK"] = config.name
      let (code, _, stderr) = @process.collect_output(
        argv[0],
        argv[1:],
        extra_env=extra,
        inherit_env=true,
      ) catch {
        _ =>
          raise @protocol.Internal(
            "hook \{config.name}: command could not start",
          )
      }
      if code != 0 {
        let detail = stderr.text() catch { _ => "" }
        raise @protocol.Internal(
          "hook \{config.name}: command exited \{code}: \{detail}",
        )
      }
    }
  }
  store.save_hook_cursor(config.name, activity.id)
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
