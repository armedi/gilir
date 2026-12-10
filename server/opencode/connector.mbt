/// Resolve, cache and refresh the client for one OpenCode server.
///
/// Discovered values are re-resolved only after a failure and with backoff, so
/// a stopped service cannot spawn a CLI process on every watcher tick. Explicit
/// overrides are never replaced. A 401 with a discovered password is answered
/// with one immediate re-read of the managed credentials; repeated 401s fall
/// back to the backoff so the CLI is not run twice per tick.
///
/// The connector is only called sequentially: the startup resolve finishes
/// before the watcher starts, and every later call comes from the watcher's one
/// tick loop, so it needs no lock.

///|
pub const INITIAL_RETRY_DELAY_MS : Int64 = 2_000L

///|
pub const MAX_RETRY_DELAY_MS : Int64 = 10_000L

///|
const MAX_SECRETS : Int = 8

///|
/// Explicitly configured connection values. `None` is discovered from the
/// managed service; `Some("")` is a deliberate empty override.
pub(all) struct Overrides {
  url : String?
  password : String?
}

///|
/// Where a missing connection value comes from. The CLI implements it; tests
/// substitute closures.
pub(all) struct Discovery {
  url : async () -> String raise Error
  password : async () -> String raise Error
}

///|
/// A discovery backed by the `opencode` executable.
pub fn Discovery::cli(cli? : Cli = Cli::default()) -> Discovery {
  {
    url: async fn() -> String raise Error { cli.url() },
    password: async fn() -> String raise Error { cli.password() },
  }
}

///|
pub struct Connector {
  discovery : Discovery?
  url_override : String?
  password_override : String?
  now : () -> Int64
  mut cached : Client?
  mut last_url : String
  mut last_password : String
  secrets : Array[String]
  mut stale : Bool
  mut delay_ms : Int64
  mut retry_at : Int64
  mut last_error : Error?
  mut auth_failures : Int
}

///|
/// A connector for one OpenCode server. An explicit URL is validated
/// immediately so a bad `GILIR_OPENCODE_URL` fails startup instead of every
/// tick.
pub fn Connector::new(
  discovery : Discovery?,
  overrides : Overrides,
  now? : () -> Int64 = @async.now,
) -> Connector raise Error {
  let url_override = match overrides.url {
    Some(value) => {
      let _ = Client::new(value, "")
      Some(value)
    }
    None => None
  }
  let password_override = overrides.password
  let secrets : Array[String] = []
  match password_override {
    Some(value) => add_secret(secrets, value)
    None => ()
  }
  let has_discovery = match discovery {
    Some(_) => true
    None => false
  }
  if !has_discovery && (url_override == None || password_override == None) {
    raise Failure(
      "opencode: discovery is required when the server URL or password is not set",
    )
  }
  {
    discovery,
    url_override,
    password_override,
    now,
    cached: None,
    last_url: "",
    last_password: "",
    secrets,
    stale: true,
    delay_ms: 0L,
    retry_at: 0L,
    last_error: None,
    auth_failures: 0,
  }
}

///|
/// The current client. Discovery runs when a value is missing or stale,
/// honoring the retry backoff after a failure. While backing off it keeps
/// returning the last client, so a keep-alive connection can recover without
/// another CLI invocation.
pub async fn Connector::client(self : Connector) -> Client raise Error {
  if !self.stale {
    match self.cached {
      Some(cached) => return cached
      None => ()
    }
  }
  if (self.now)() < self.retry_at {
    match self.cached {
      Some(cached) => return cached
      None =>
        match self.last_error {
          Some(error) => raise error
          None =>
            raise Failure("opencode: the managed service is not available")
        }
    }
  }
  let mut failure : Error? = None
  let resolved : Client? = (() => {
    Some(self.resolve())
  })() catch {
    // Cancellation is not an error and is never caught here, so every arm is a
    // real resolution failure the connector backs off from.
    e => {
      failure = Some(e)
      None
    }
  }
  match resolved {
    None => {
      let error = match failure {
        Some(e) => e
        None => Failure("opencode: the managed service is not available")
      }
      self.last_error = Some(error)
      self.cached = None
      self.backoff()
      self.retry_at = (self.now)() + self.delay_ms
      raise error
    }
    Some(client) => {
      self.cached = Some(client)
      self.stale = false
      self.retry_at = 0L
      self.last_error = None
      client
    }
  }
}

///|
async fn Connector::resolve(self : Connector) -> Client raise Error {
  let server_url = match self.url_override {
    Some(value) => value
    None =>
      match self.discovery {
        Some(discovery) => (discovery.url)()
        None =>
          raise Failure(
            "opencode: discovery is required when the server URL or password is not set",
          )
      }
  }
  let password = match self.password_override {
    Some(value) => value
    None =>
      match self.discovery {
        Some(discovery) =>
          (discovery.password)() catch {
            e =>
              raise Failure(
                "opencode: reading the managed service password: " +
                error_message(e),
              )
          }
        None =>
          raise Failure(
            "opencode: discovery is required when the server URL or password is not set",
          )
      }
  }
  let client = Client::new(server_url, password) catch {
    e =>
      raise Failure("opencode: resolved server address: " + error_message(e))
  }
  if server_url != self.last_url || password != self.last_password {
    // A new endpoint or password (the service started, or rotated its
    // password): start the retry cycle over so recovery is prompt.
    self.last_url = server_url
    self.last_password = password
    self.auth_failures = 0
    self.delay_ms = 0L
  }
  add_secret(self.secrets, password)
  client
}

///|
/// Report that `err` came from the client returned by `client` and apply the
/// refresh policy. Returns true when new credentials were made available, so
/// the caller should retry at once.
pub fn Connector::failed(self : Connector, err : Error) -> Bool {
  if self.stale {
    // This error came from a refresh that is already scheduled, so re-arming
    // the policy would push the retry window forward on every tick.
    return false
  }
  if is_unauthorized(err) {
    match self.password_override {
      Some(_) => return false // explicit password; re-discovery cannot help
      None => ()
    }
    self.cached = None
    self.stale = true
    self.last_error = Some(err)
    self.auth_failures = self.auth_failures + 1
    if self.auth_failures > 1 {
      // The re-discovered password was refused too. Fall back to the backoff
      // so a stuck service cannot run the CLI twice per tick.
      self.backoff()
      self.retry_at = (self.now)() + self.delay_ms
      return false
    }
    self.retry_at = 0L
    return true
  }
  if is_unreachable(err) {
    if self.url_override != None && self.password_override != None {
      return false // fixed endpoint; the client recovers on its own
    }
    self.stale = true
    self.last_error = Some(err)
    self.backoff()
    self.retry_at = (self.now)() + self.delay_ms
    return false
  }
  false
}

///|
/// Remove every password this connector has seen from `text`.
pub fn Connector::redact(self : Connector, text : String) -> String {
  let mut out = text
  for secret in self.secrets {
    if secret.length() > 0 {
      out = out.replace_all(old=secret, new="[redacted]")
    }
  }
  out
}

///|
fn Connector::backoff(self : Connector) -> Unit {
  if self.delay_ms <= 0L {
    self.delay_ms = INITIAL_RETRY_DELAY_MS
  } else if self.delay_ms < MAX_RETRY_DELAY_MS {
    let doubled = self.delay_ms * 2L
    self.delay_ms = if doubled > MAX_RETRY_DELAY_MS {
      MAX_RETRY_DELAY_MS
    } else {
      doubled
    }
  }
}

///|
fn add_secret(secrets : Array[String], secret : String) -> Unit {
  if secret.length() == 0 {
    return
  }
  for known in secrets {
    if known == secret {
      return
    }
  }
  if secrets.length() == MAX_SECRETS {
    let kept : Array[String] = []
    for i = 1; i < secrets.length(); i = i + 1 {
      kept.push(secrets[i])
    }
    secrets.clear()
    for value in kept {
      secrets.push(value)
    }
  }
  secrets.push(secret)
}
