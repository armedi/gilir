///|
/// The `gilir` executable. Signal handling is installed here, before any
/// command runs, so every ordinary command (including one that stages files
/// such as self-update) unwinds and cleans up on Ctrl-C. `serve` owns its own
/// shutdown inside the same cancellation scope.
async fn main {
  let args = @env.args()
  let rest : Array[String] = if args.length() > 0 {
    args[1:].to_owned()
  } else {
    []
  }
  // Only SIGINT and SIGTERM are a requested stop; the runtime's default set
  // includes SIGHUP, which main leaves to its default disposition.
  let signals : ReadOnlyArray[@signal.Signal] = [
    @signal.SIGINT,
    @signal.SIGTERM,
  ]
  @signal.set_global_cancellation_signals(signals)
  let outcome = @async.handle_cancellation(async fn() {
    try {
      Ok(@cli.run(rest))
    } catch {
      (error : @protocol.AppError) => Err(error)
    }
  })
  match outcome {
    Some(Ok(_)) => ()
    Some(Err(error)) => {
      println("gilir: \{error.message()}")
      @env.exit(1)
    }
    // The process was interrupted before the command finished. Exiting
    // explicitly reports a normal failure status instead of the runtime's
    // "killed by signal", which is what a CI script expects from a cancelled
    // command.
    None => {
      println("gilir: interrupted")
      @env.exit(1)
    }
  }
}
