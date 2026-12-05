///|
async fn main {
  let args = @env.args()
  let rest : Array[String] = if args.length() > 0 {
    args[1:].to_array()
  } else {
    []
  }
  let _ = @cli.run(rest) catch {
    (error : @protocol.AppError) => {
      println("gilir: \{error.message()}")
      @env.exit(1)
    }
  }
}
