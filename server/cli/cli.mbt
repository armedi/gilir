///|
/// Command-line surface. Mutating commands speak the same typed JSON RPC as
/// the web client, so the CLI needs no database access of its own.

///|
/// Consume the npm launcher marker at startup, before any command runs. The
/// marker says this process was started by npm's wrapper, whose binary the
/// wrapper owns. Removing it here means the managed service and the agents it
/// spawns never inherit it and misread their own standalone install.
pub fn consume_launch_env() -> Bool {
  @updater.launched_by_npm()
}

///|
/// The version this binary reports. A build that did not run
/// `scripts/stamp_version.sh` reports `dev`, so a local binary never looks
/// like a published release.
pub fn display_version() -> String {
  @version.build_version().0
}

///|
/// The service URL an ordinary command posts to. `GILIR_URL` names the
/// process; nothing else overrides it.
fn base_url() -> String {
  @env.get_env_var("GILIR_URL").unwrap_or("http://127.0.0.1:44547")
}

///|
/// Send one typed command to the service at `GILIR_URL`.
async fn rpc(
  actor : String,
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  rpc_at(base_url(), actor, command, args)
}

///|
/// Send one typed command to an explicit service URL and unwrap its envelope.
/// A failure envelope's code decides the error class, so a caller sees the
/// same kind of failure the service reported.
async fn rpc_at(
  base : String,
  actor : String,
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  let request = @json.Json::object({
    "id": @json.Json::string(@store.Store::now().to_string()),
    "command": @json.Json::string(command),
    "actor": @json.Json::string(actor),
    "args": args,
  })
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  let (_, body) = @http.post(
    base + "/api/v1/rpc",
    request.stringify(),
    headers~,
  ) catch {
    _ => raise @protocol.Internal("cannot reach Gilir at \{base}")
  }
  let text = body.text() catch { _ => "{}" }
  let value = @json.parse(text) catch {
    _ => raise @protocol.Internal("Gilir returned invalid JSON")
  }
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => raise @protocol.Internal("Gilir returned an unexpected response")
  }
  let ok = match fields.get("ok") {
    Some(@json.Json::True) => true
    _ => false
  }
  if ok {
    fields
    .get("result")
    .unwrap_or(@json.Json::object({ "ok": @json.Json::boolean(true) }))
  } else {
    let error = fields.get("error").unwrap_or(@json.null)
    let code = match error {
      @json.Json::Object(fields) =>
        match fields.get("code") {
          Some(@json.Json::String(value)) => value
          _ => "internal_error"
        }
      _ => "internal_error"
    }
    let message = match error {
      @json.Json::Object(fields) =>
        match fields.get("message") {
          Some(@json.Json::String(value)) => value
          _ => "command failed"
        }
      _ => "command failed"
    }
    match code {
      "not_found" => raise @protocol.NotFound(message)
      "invalid" => raise @protocol.Invalid(message)
      "conflict" => raise @protocol.Conflict(message)
      _ => raise @protocol.Internal(message)
    }
  }
}

///|
/// The managed instance's URL from the recorded service, if one is alive. The
/// queue belongs to that singleton, so `GILIR_URL` must not redirect
/// `service pause`/`concurrency` at an unrelated foreground server.
async fn managed_service_url() -> String? noraise {
  let record = read_service_record() catch { _ => return None }
  match record {
    Some(record) => if is_service(record) { Some(record.url) } else { None }
    None => None
  }
}

///|
/// The trimmed default actor for `GILIR_ACTOR`. The executable reads the
/// environment; keeping the trim here means the run loop and a test see one
/// rule.
pub fn trim_actor(value : String) -> String {
  go_trim_space(value)
}
