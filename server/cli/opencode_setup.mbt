/// Startup wiring for the OpenCode connection: read the two overrides, build
/// the connector, resolve it once so a stopped service is reported immediately,
/// and report a discovery failure without stopping the service.
///
/// Discovery failure never stops the service — the watcher keeps retrying with
/// backoff once OpenCode is available — but it is surfaced as a warning line so
/// the operator sees *why* nothing dispatches.

///|
/// The explicitly configured connection values. An unset variable means
/// "discover it from the managed service"; a set but empty one is a deliberate
/// empty override, not a request to discover.
pub fn opencode_overrides(
  lookup : (String) -> String?,
) -> @opencode.Overrides {
  { url: lookup("GILIR_OPENCODE_URL"), password: lookup("OPENCODE_PASSWORD") }
}

///|
/// Where the service looked for OpenCode, for the startup line. It never
/// contains the password.
pub fn opencode_endpoint(overrides : @opencode.Overrides) -> String {
  match overrides.url {
    Some(value) => value
    None => "auto-discovered from the managed opencode service"
  }
}

///|
/// What startup learned about OpenCode: the connector, and one warning line to
/// print when the first resolve failed.
pub(all) struct OpenCodeStartup {
  connector : @opencode.Connector
  warning : String?
}

///|
/// Build and resolve the connector. A bad explicit URL fails startup; a
/// discovery failure becomes a warning line and the service keeps running.
pub async fn connect_opencode(
  overrides : @opencode.Overrides,
  discovery : @opencode.Discovery,
) -> OpenCodeStartup raise @protocol.AppError {
  let connector = @opencode.Connector::new(Some(discovery), overrides) catch {
    e =>
      raise @protocol.Invalid(
        "GILIR_OPENCODE_URL: " + @opencode.error_message(e),
      )
  }
  let mut warning : String? = None
  let resolved : @opencode.Client? = (() => {
    Some(connector.client())
  })() catch {
    e => {
      warning = Some("gilir: warning: " + connector.redact(@opencode.describe(e)))
      None
    }
  }
  ignore(resolved)
  { connector, warning }
}
