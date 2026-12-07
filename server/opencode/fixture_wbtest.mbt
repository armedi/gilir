/// An in-process OpenCode stand-in for the client tests.
///
/// It records what the client sent (method, path, query, auth, body headers)
/// and replies from a canned route table, so a test asserts the wire shape
/// rather than the client's internals.

///|
/// One request the client made, as the fixture saw it.
pub(all) struct Seen {
  verb : String
  path : String
  query : String
  host : String
  auth : String
  content_type : String
  content_length : String
  body : String
}

///|
/// One canned reply.
pub(all) struct Reply {
  status : Int32
  body : String
  delay_ms : Int32
}

///|
pub fn Reply::ok(body : String) -> Reply {
  { status: 200, body, delay_ms: 0 }
}

///|
pub fn Reply::status(status : Int32, body : String) -> Reply {
  { status, body, delay_ms: 0 }
}

///|
fn split_target(target : String) -> (String, String) {
  match target.find("?") {
    Some(index) =>
      (target[:index].to_owned(), target[index + 1:].to_owned())
    None => (target, "")
  }
}

///|
/// Run `body` against a fixture that serves `routes` (keyed `"GET /api/info"`)
/// and records every request in order.
pub async fn with_fixture(
  password : String,
  routes : Map[String, Reply],
  body : async (Client, Array[Seen], String) -> Unit,
) -> Unit {
  let server = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let port = server.addr.port()
  let seen : Array[Seen] = []
  let base = "http://127.0.0.1:" + port.to_string()
  let client = Client::new(base, password) catch {
    _ => fail("fixture client construction failed")
  }
  ignore(client)
  @async.with_task_group(async fn(group) {
    group.spawn_bg(no_wait=true, async fn() {
      server.run_forever(async fn(request, request_body, connection) {
        let verb = method_name(request.meth)
        let (path, query) = split_target(request.path)
        let key = verb + " " + path
        let bytes = request_body.read_all() catch { _ => b"" }
        let text = @utf8.decode_lossy(bytes.binary())
        seen.push({
          verb,
          path,
          query,
          host: request.headers.get(@http.CaseInsensitiveString("host")).unwrap_or(""),
          auth: request.headers
            .get(@http.CaseInsensitiveString("authorization"))
            .unwrap_or(""),
          content_type: request.headers
            .get(@http.CaseInsensitiveString("content-type"))
            .unwrap_or(""),
          content_length: request.headers
            .get(@http.CaseInsensitiveString("content-length"))
            .unwrap_or(""),
          body: text,
        })
        let reply = match routes.get(key) {
          Some(reply) => reply
          None =>
            Reply::status(404, "{\"_tag\":\"RouteNotFound\",\"message\":\"no fixture\"}")
        }
        if reply.delay_ms > 0 {
          @async.sleep(reply.delay_ms)
        }
        let headers : Map[@http.CaseInsensitiveString, String] = Map([])
        headers[@http.CaseInsensitiveString("content-type")] = "application/json"
        if reply.status >= 300 && reply.status < 400 {
          headers[@http.CaseInsensitiveString("location")] = "/api/elsewhere"
        }
        connection.send_response(reply.status, "X", extra_headers=headers)
        connection..write(reply.body).end_response() catch { _ => () }
      }) catch { _ => () }
    })
    body(client, seen, base)
    server.close()
  })
}

///|
/// A compact reply table from `(key, body)` pairs.
pub fn replies(entries : Array[(String, String)]) -> Map[String, Reply] {
  let table : Map[String, Reply] = Map([])
  for entry in entries {
    table[entry.0] = Reply::ok(entry.1)
  }
  table
}

///|
/// A `sessionJSON` fixture as main's tests build it.
pub fn session_json(id : String, parent : String, outcome : String) -> String {
  let parent_field = if parent.length() > 0 {
    "\"parentID\":" + quote(parent) + ","
  } else {
    ""
  }
  let outcome_field = if outcome.length() > 0 {
    "\"outcome\":" + quote(outcome) + ","
  } else {
    ""
  }
  "{\"data\":{\"id\":" +
  quote(id) +
  "," +
  parent_field +
  outcome_field +
  "\"projectID\":\"prj_1\",\"title\":\"T\",\"cost\":0," +
  "\"tokens\":{},\"time\":{\"created\":1700000000000,\"updated\":1700000000500,\"busy\":1700000000100,\"idle\":1700000000400.7}," +
  "\"location\":{\"directory\":\"/work/repo\"}}}"
}
