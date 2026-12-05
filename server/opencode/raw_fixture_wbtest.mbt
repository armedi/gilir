/// A raw-socket stand-in for the wire tests.
///
/// `with_fixture` goes through a stock HTTP server, which always frames its
/// reply with `Content-Length`. These helpers accept raw connections,
/// record the exact request bytes, and let the test write exact response bytes,
/// so chunked, close-delimited, interim, bodiless and truncated replies can be
/// exercised.

///|
/// Read one request from `conn`: the head up to the blank line, then as many
/// body bytes as its `Content-Length` names. Returns the exact bytes received.
async fn read_raw_request(conn : @socket.Tcp) -> String {
  let head = match conn.read_until("\r\n\r\n") {
    Some(text) => text + "\r\n\r\n"
    None => return ""
  }
  let mut length = 0
  for line in head.split("\r\n") {
    let lower = ascii_lower(line.to_owned())
    if lower.has_prefix("content-length:") {
      length = parse_decimal(lower[15:].trim().to_owned()).unwrap_or(0)
    }
  }
  if length == 0 {
    return head
  }
  let body = conn.read_exactly(length) catch { _ => return head }
  head + @utf8.decode_lossy(body)
}

///|
/// Serve every connection with `respond`, recording each request's exact
/// bytes, and run `body` with the base URL. The listener is closed afterwards.
/// With `read_request=false` the reply is sent without waiting for a request,
/// for peers (such as a TLS client) that never send a plain HTTP head.
async fn with_raw_server(
  respond : async (@socket.Tcp) -> Unit,
  body : async (String, Array[String]) -> Unit,
  read_request~ : Bool = true,
) -> Unit {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  let base = "http://127.0.0.1:" + server.addr.port().to_string()
  let requests : Array[String] = []
  @async.with_task_group(async fn(group) {
    group.spawn_bg(no_wait=true, async fn() {
      server.run_forever(allow_failure=true, async fn(conn, _peer) {
        if read_request {
          requests.push(read_raw_request(conn))
        }
        respond(conn)
      }) catch {
        _ => ()
      }
    })
    body(base, requests)
    server.close()
  })
}

///|
/// Reply with `parts` in order, pausing between them so each lands in its own
/// read, then close the connection.
fn raw_reply(parts : Array[String]) -> async (@socket.Tcp) -> Unit {
  async fn(conn) {
    for i, part in parts {
      if i > 0 {
        @async.sleep(20)
      }
      conn.write(part) catch {
        _ => ()
      }
    }
    conn.close()
  }
}

///|
/// The client for `base`, failing the test if the URL is refused.
fn raw_client(base : String) -> Client {
  Client::new(base, "") catch {
    _ => abort("raw fixture URL refused")
  }
}

///|
/// The error text a `server_pid` call fails with, or `""` if it succeeds.
async fn pid_failure(client : Client) -> String {
  (() => {
    let _ = client.server_pid()
    ""
  })() catch {
    e => error_message(e)
  }
}

///|
/// Whether a `server_pid` call fails as unreachable.
async fn pid_unreachable(client : Client) -> Bool {
  (() => {
    let _ = client.server_pid()
    false
  })() catch {
    e => is_unreachable(e)
  }
}
