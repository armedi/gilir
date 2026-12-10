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
/// The trimmed default actor for `GILIR_ACTOR`. The executable reads the
/// environment; keeping the trim here means the run loop and a test see one
/// rule.
pub fn trim_actor(value : String) -> String {
  go_trim_space(value)
}
