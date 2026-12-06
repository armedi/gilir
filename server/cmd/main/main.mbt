///|
/// The `gilir` executable.
///
/// The CLI returns the exact bytes for each stream and an exit code; this
/// writes them and exits. `serve` installs its own SIGINT/SIGTERM
/// cancellation, so a requested stop is a clean exit 0; other commands keep
/// the runtime's default disposition.
async fn main {
  // Read and clear the npm marker before anything else: the whole process
  // tree inherits the environment, and a marker left behind would make the
  // service misread its own install.
  let _ = @cli.consume_launch_env()
  let args = @env.args()
  let rest : Array[String] = if args.length() > 0 {
    args[1:].to_owned()
  } else {
    []
  }
  let default_actor = match @env.get_env_var("GILIR_ACTOR") {
    Some(value) => @cli.trim_actor(value)
    None => ""
  }
  let result = @cli.run(rest, default_actor~, execute=@cli.execute)
  if result.stdout.length() > 0 {
    @stdio.stdout.write(result.stdout)
  }
  if result.stderr.length() > 0 {
    @stdio.stderr.write(result.stderr)
  }
  // Exit explicitly rather than returning: `serve` was interrupted by a
  // requested signal, and returning through the runtime's normal teardown let
  // a pending SIGTERM be re-delivered, so the process reported 143 instead of
  // the clean status the command asked for.
  @env.exit(result.code)
}
