///|
test "wildcard binds in any spelling map to a loopback service URL" {
  inspect(service_url("0.0.0.0", 44547), content="http://127.0.0.1:44547")
  inspect(service_url("[::]", 44547), content="http://[::1]:44547")
  inspect(
    service_url("[0:0:0:0:0:0:0:0]", 44547),
    content="http://[::1]:44547",
  )
  inspect(service_url("127.0.0.1", 44547), content="http://127.0.0.1:44547")
  inspect(service_url("[::1]", 44547), content="http://[::1]:44547")
}
