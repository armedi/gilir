///|
test "an unstamped build reports dev, never a stale release" {
  inspect(DEV, content="dev")
  inspect(display_for(""), content="dev")
  let (display, stamped) = build_version()
  inspect(display, content="dev")
  inspect(stamped, content="")
}

///|
test "a stamped build strips exactly one leading v" {
  inspect(display_for("0.6.0"), content="0.6.0")
  inspect(display_for("v0.6.0"), content="0.6.0")
  inspect(display_for("vv0.6.0"), content="v0.6.0")
  // A pseudo-version and a dirty stamp stay verbatim: they are what tells a
  // local build apart from its release.
  inspect(
    display_for("0.3.3-0.20261128120000-803e23255e1a"),
    content="0.3.3-0.20261128120000-803e23255e1a",
  )
  inspect(display_for("0.3.5+dirty"), content="0.3.5+dirty")
}
