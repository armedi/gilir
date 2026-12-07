///|
/// The `gilir` executable.
///
/// Signal handling is installed here, before any command runs, so every
/// ordinary command (including one that stages files, such as self-update)
/// unwinds and cleans up on Ctrl-C. `serve` owns its own shutdown inside the
/// same cancellation scope, so a requested stop is a clean exit 0.
///
/// The CLI returns the exact bytes for each stream and an exit code; this
/// writes them and exits.
async fn main {
  // Read and clear the npm marker before anything else: the whole process
  // tree inherits the environment, and a marker left behind would make the
  // service misread its own install.
  let _ = @cli.consume_launch_env()
  let args = @env.args()
  // `service start` re-execs this binary as the detached worker. The marker
  // is checked before CLI parsing, so the worker path is private: it is not
  // a command, is not in help, and cannot recurse into another launcher.
  if args.length() == 2 && args[1] == @cli.SERVICE_WORKER_COMMAND {
    @env.exit(@cli.service_worker())
  }
  // Only SIGINT and SIGTERM are a requested stop; the runtime's default set
  // includes SIGHUP, which main leaves to its default disposition. Installing
  // them once here covers every command, matching main's `signal.NotifyContext`
  // before `cli.Run`; the serve paths re-install the same set.
  let signals : ReadOnlyArray[@signal.Signal] = [
    @signal.SIGINT,
    @signal.SIGTERM,
  ]
  @signal.set_global_cancellation_signals(signals)
  let rest : Array[String] = if args.length() > 0 {
    args[1:].to_owned()
  } else {
    []
  }
  let default_actor = match @env.get_env_var("GILIR_ACTOR") {
    Some(value) => @cli.trim_actor(value)
    None => ""
  }
  // A command that owns its own shutdown (`serve`) consumes the cancellation
  // and returns its clean status. Anything else that is interrupted before it
  // finishes reports a normal failure status, instead of vanishing with an
  // empty stderr or the runtime's "killed by signal" status.
  let run : @cli.Outcome? = @async.handle_cancellation(async fn() {
    @cli.run(rest, default_actor~, execute=@cli.execute)
  })
  let result = match run {
    Some(result) => result
    None => { code: 1, stdout: "", stderr: "gilir: interrupted\n" }
  }
  // A requested stop can cancel the run while a command is still reporting.
  // Deliver the outcome anyway: `serve` returns a clean 0, and an interrupted
  // `service start` reports its cancelled launch like main.
  @async.protect_from_cancel(async fn() noraise {
    if result.stdout.length() > 0 {
      @stdio.stdout.write(result.stdout) catch { _ => () }
    }
    if result.stderr.length() > 0 {
      @stdio.stderr.write(result.stderr) catch { _ => () }
    }
  })
  // Exit explicitly rather than returning: `serve` was interrupted by a
  // requested signal, and returning through the runtime's normal teardown let
  // a pending SIGTERM be re-delivered, so the process reported 143 instead of
  // the clean status the command asked for.
  @env.exit(result.code)
}
