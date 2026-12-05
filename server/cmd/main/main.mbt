///|
async fn main {
  let args = @env.args()
  let rest : Array[String] = if args.length() > 0 {
    args[1:].to_owned()
  } else {
    []
  }
  let _ = @cli.run(rest) catch {
    (error : @protocol.AppError) => {
      // Diagnostics go to stderr, as main does, so a script capturing stdout
      // for a command's result never sees an error line mixed in.
      @stdio.stderr.write("gilir: \{error.message()}\n") catch { _ => () }
      @env.exit(1)
    }
  }
}
