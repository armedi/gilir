///|
fn review_decision(args : Array[String]) -> String {
  let options = parse_options(args)
  try review_approves(options.positionals[0], options) catch {
    _ => "error"
  } noraise {
    true => "approve"
    false => "changes"
  }
}

///|
test "review approves only on an explicit --approve" {
  inspect(review_decision(["review", "1", "--approve"]), content="approve")
  inspect(
    review_decision(["review", "1", "--approve", "--message", "looks good"]),
    content="approve",
  )
  inspect(
    review_decision(["review", "1", "--message", "needs tests"]),
    content="changes",
  )
  inspect(review_decision(["review", "1", "--changes"]), content="changes")
  inspect(review_decision(["review", "1"]), content="error")
  inspect(
    review_decision(["review", "1", "--approve", "--changes"]),
    content="error",
  )
  inspect(review_decision(["approve", "1"]), content="approve")
  inspect(review_decision(["changes", "1", "needs tests"]), content="changes")
}
