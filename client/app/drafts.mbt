///|
/// Dashboard drafts, matching the original dashboard's `drafts.js`.
///
/// The key namespace carries a version because a draft payload is tied to the
/// stored task shape. After a schema reset task IDs can be reused, so a draft
/// saved for an old task must not resurface on a new task that carries the same
/// ID. Bumping the version orphans every earlier draft.
///
/// Keys are `gilir:draft:v2:<part>:<part>…` with every part percent-encoded the
/// way JavaScript's `encodeURIComponent` does it (the five sub-delimiters
/// `!*'()` stay literal). A draft written by the original dashboard therefore
/// restores here and vice versa.
///
/// Values are JSON: the new-task form and the add-repository form store objects,
/// the project name and the task body/comment drafts store bare strings.
let draft_prefix : String = "gilir:draft:v2:"

///|
/// Storage the drafts live in. The browser implementation wraps `localStorage`;
/// tests capture a map instead. Every operation is total: a storage that throws
/// (private mode, a full quota) behaves like an empty, read-only one.
pub struct DraftStore {
  get : (String) -> String?
  set : (String, String) -> Unit
  remove : (String) -> Unit
}

///|
pub fn DraftStore::browser() -> DraftStore {
  {
    get: fn(key) { storage_get_opt(key) },
    set: fn(key, value) { storage_set(key, value) },
    remove: fn(key) { storage_remove(key) },
  }
}

///|
pub fn DraftStore::memory() -> DraftStore {
  let data : Map[String, String] = Map([])
  {
    get: fn(key) { data.get(key) },
    set: fn(key, value) { data[key] = value },
    remove: fn(key) {
      let _ = data.remove(key)
    },
  }
}

///|
pub fn DraftStore::read(self : DraftStore, key : String) -> String? {
  (self.get)(key)
}

///|
pub fn DraftStore::write(self : DraftStore, key : String, value : String) -> Unit {
  (self.set)(key, value)
}

///|
fn percent_encode_part(text : String) -> String {
  let bytes = @utf8.encode(text)
  let buf = StringBuilder()
  for index in 0..<bytes.length() {
    let byte = bytes[index].to_int()
    let literal = (byte >= 65 && byte <= 90) ||
      (byte >= 97 && byte <= 122) ||
      (byte >= 48 && byte <= 57) ||
      byte == 45 ||
      byte == 95 ||
      byte == 46 ||
      byte == 33 ||
      byte == 126 ||
      byte == 42 ||
      byte == 39 ||
      byte == 40 ||
      byte == 41
    if literal {
      buf.write_char(byte.unsafe_to_char())
    } else {
      buf.write_char('%')
      buf.write_char(hex_digit((byte >> 4) & 15))
      buf.write_char(hex_digit(byte & 15))
    }
  }
  buf.to_string()
}

///|
fn hex_digit(value : Int) -> Char {
  let digits : String = "0123456789ABCDEF"
  match digits.get_char(value) {
    Some(ch) => ch
    None => '0'
  }
}

///|
/// The storage key for a draft, e.g. `draft_key(["task-body", "GILIR-3"])`.
pub fn draft_key(parts : Array[String]) -> String {
  draft_prefix + parts.map(percent_encode_part).join(":")
}

///|
pub fn new_task_draft_key() -> String {
  draft_key(["new-task"])
}

///|
pub fn task_body_draft_key(id : TaskId) -> String {
  draft_key(["task-body", id.to_string()])
}

///|
pub fn comment_draft_key(id : TaskId) -> String {
  draft_key(["comment", id.to_string()])
}

///|
pub fn add_repo_draft_key() -> String {
  draft_key(["add-repo"])
}

///|
pub fn new_project_draft_key() -> String {
  draft_key(["new-project"])
}

///|
/// Read a draft. A missing key, unparsable JSON, or a `null` payload all read as
/// absent: a corrupt draft never resurrects as an empty form.
pub fn DraftStore::load_draft(self : DraftStore, key : String) -> @json.Json? {
  match (self.get)(key) {
    None => None
    Some(raw) => {
      let parsed = @json.parse(raw) catch { _ => return None }
      match parsed {
        @json.Json::Null => None
        value => Some(value)
      }
    }
  }
}

///|
pub fn DraftStore::save_draft(
  self : DraftStore,
  key : String,
  value : @json.Json,
) -> Unit {
  (self.set)(key, value.stringify())
}

///|
pub fn DraftStore::clear_draft(self : DraftStore, key : String) -> Unit {
  (self.remove)(key)
}

///|
/// A string draft, or `None` when the stored value is absent or not a string.
/// This is the original's `typeof stored === 'string'` check.
pub fn DraftStore::load_text(self : DraftStore, key : String) -> String? {
  match self.load_draft(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
pub fn DraftStore::save_text(
  self : DraftStore,
  key : String,
  value : String,
) -> Unit {
  self.save_draft(key, @json.Json::string(value))
}

///|
/// The new-task form as it is persisted: the whole form, with ids as the
/// strings a `<select>` yields. Every field is optional on read because the
/// original validates each one when it restores.
pub(all) struct NewTaskDraft {
  title : String?
  body : String?
  status : String?
  priority : String?
  repo_id : String?
  project_id : String?
}

///|
pub fn NewTaskDraft::from_json(value : @json.Json) -> NewTaskDraft? {
  match value {
    @json.Json::Object(fields) =>
      Some({
        title: json_string(fields.get("title")),
        body: json_string(fields.get("body")),
        status: json_string(fields.get("status")),
        priority: json_string(fields.get("priority")),
        // The original stores a number for a project chosen this session and a
        // string for anything restored from an older draft, so accept both.
        repo_id: json_id_text(fields.get("repo_id")),
        project_id: json_id_text(fields.get("project_id")),
      })
    _ => None
  }
}

///|
fn json_string(value : @json.Json?) -> String? {
  match value {
    Some(@json.Json::String(text)) => Some(text)
    _ => None
  }
}

///|
fn json_id_text(value : @json.Json?) -> String? {
  match value {
    Some(@json.Json::String(text)) => Some(text)
    Some(@json.Json::Number(number, ..)) =>
      // Ids are whole numbers well inside the exactly-representable range.
      Some(number.to_int64().to_string())
    _ => None
  }
}

///|
pub fn NewTaskDraft::to_json(self : NewTaskDraft) -> @json.Json {
  // The original snapshots the whole form, so every key is present and an
  // unchosen id is the empty string its selects hold.
  @json.Json::object({
    "title": @json.Json::string(self.title.unwrap_or("")),
    "body": @json.Json::string(self.body.unwrap_or("")),
    "status": @json.Json::string(self.status.unwrap_or("todo")),
    "priority": @json.Json::string(self.priority.unwrap_or("medium")),
    "repo_id": @json.Json::string(self.repo_id.unwrap_or("")),
    "project_id": @json.Json::string(self.project_id.unwrap_or("")),
  })
}

///|
/// The add-repository form draft: `{path, project_id}`, both strings.
pub(all) struct AddRepoDraft {
  path : String
  project_id : String
}

///|
pub fn AddRepoDraft::from_json(value : @json.Json) -> AddRepoDraft {
  match value {
    @json.Json::Object(fields) =>
      {
        path: json_string(fields.get("path")).unwrap_or(""),
        project_id: json_string(fields.get("project_id")).unwrap_or(""),
      }
    _ => { path: "", project_id: "" }
  }
}

///|
pub fn AddRepoDraft::to_json(self : AddRepoDraft) -> @json.Json {
  @json.Json::object({
    "path": @json.Json::string(self.path),
    "project_id": @json.Json::string(self.project_id),
  })
}
