///|
/// Strongly typed command surface shared by the server, CLI and web client.
/// The JSON codec is the only wire contract.
using @domain {
  type Project,
  type Repo,
  type Task,
  type TaskId,
  type TaskStatus,
  type StatusFilter,
  type Priority,
  type QueueSettings,
  type TaskDetail,
  type Comment,
  type Activity,
  type Session,
  type DispatchAttempt,
  type AttemptState,
  project_json,
  repo_json,
  task_json,
  comment_json,
  activity_json,
  session_json,
}

///|
pub(all) suberror AppError {
  NotFound(String)
  Invalid(String)
  Conflict(String)
  Internal(String)
}

///|
pub fn AppError::code(self : AppError) -> String {
  match self {
    NotFound(_) => "not_found"
    Invalid(_) => "invalid"
    Conflict(_) => "conflict"
    Internal(_) => "internal_error"
  }
}

///|
pub fn AppError::message(self : AppError) -> String {
  match self {
    NotFound(message)
    | Invalid(message)
    | Conflict(message)
    | Internal(message) => message
  }
}

///|
pub fn AppError::http_status(self : AppError) -> Int32 {
  match self {
    NotFound(_) => 404
    Invalid(_) => 400
    Conflict(_) => 409
    Internal(_) => 500
  }
}

///|
pub fn AppError::to_json(self : AppError) -> @json.Json {
  @json.Json::object({
    "code": @json.Json::string(self.code()),
    "message": @json.Json::string(self.message()),
  })
}

///|
pub(all) enum Command {
  ProjectList
  ProjectCreate(name~ : String)
  ProjectRename(id~ : Int64, name~ : String)
  ProjectRemove(id~ : Int64)
  RepoList(project_id~ : Int64?)
  RepoAdd(path~ : String, project_id~ : Int64?)
  RepoLink(repo_id~ : Int64, project_id~ : Int64)
  RepoUnlink(repo_id~ : Int64, project_id~ : Int64)
  RepoRemove(id~ : Int64)
  TaskList(
    project_id~ : Int64?,
    repo_id~ : Int64?,
    status~ : StatusFilter?,
    priority~ : Priority?,
  )
  TaskCreate(
    project_id~ : Int64?,
    repo_id~ : Int64,
    title~ : String,
    body~ : String,
    status~ : TaskStatus?,
    priority~ : Priority?,
  )
  TaskShow(id~ : TaskId)
  TaskDelete(id~ : TaskId)
  TaskUpdate(
    id~ : TaskId,
    title~ : String?,
    body~ : String?,
    priority~ : Priority?,
    repo_id~ : Int64?,
    status~ : StatusFilter?,
    message~ : String?,
  )
  TaskBlock(id~ : TaskId, message~ : String)
  TaskUnblock(id~ : TaskId, message~ : String?)
  TaskDepend(id~ : TaskId, blocker_id~ : TaskId, present~ : Bool)
  TaskComment(id~ : TaskId, message~ : String)
  TaskCommentEdit(id~ : TaskId, comment_id~ : Int64, message~ : String)
  TaskCommentRemove(id~ : TaskId, comment_id~ : Int64)
  TaskReview(id~ : TaskId, approve~ : Bool, message~ : String?)
  ServiceStatus
  ServiceUpdate(paused~ : Bool?, max_concurrency~ : Int32?)
}

///|
pub fn Command::name(self : Command) -> String {
  match self {
    ProjectList => "project.list"
    ProjectCreate(..) => "project.create"
    ProjectRename(..) => "project.rename"
    ProjectRemove(..) => "project.remove"
    RepoList(..) => "repo.list"
    RepoAdd(..) => "repo.add"
    RepoLink(..) => "repo.link"
    RepoUnlink(..) => "repo.unlink"
    RepoRemove(..) => "repo.remove"
    TaskList(..) => "task.list"
    TaskCreate(..) => "task.create"
    TaskShow(..) => "task.show"
    TaskDelete(..) => "task.delete"
    TaskUpdate(..) => "task.update"
    TaskBlock(..) => "task.block"
    TaskUnblock(..) => "task.unblock"
    TaskDepend(..) => "task.depend"
    TaskComment(..) => "task.comment"
    TaskCommentEdit(..) => "task.comment.edit"
    TaskCommentRemove(..) => "task.comment.remove"
    TaskReview(..) => "task.review"
    ServiceStatus => "service.status"
    ServiceUpdate(..) => "service.update"
  }
}

///|
pub(all) struct ServiceStatus {
  running : Bool
  paused : Bool
  max_concurrency : Int32
  /// Slots held by this database's open attempts, the value `max_concurrency`
  /// is compared with. `None` means watcher health is unknown.
  occupied : Int32?
  watcher_error : String
  instance : String
}

///|
pub(all) enum CommandResult {
  Projects(Array[Project])
  Project(Project)
  Repos(Array[Repo])
  Repo(Repo)
  Tasks(Array[Task])
  Task(Task)
  Detail(TaskDetail)
  CommentResult(Comment)
  Activity(Activity)
  Queue(QueueSettings)
  Status(ServiceStatus)
  Ok
}

///|
pub(all) struct RpcRequest {
  id : String
  command : String
  actor : String
  args : @json.Json
}

///|
pub(all) struct RpcResponse {
  id : String
  result : CommandResult?
  error : AppError?
}

///|
pub fn RpcRequest::from_json(value : @json.Json) -> RpcRequest raise AppError {
  let fields = json_object(value)
  let id = optional_string(fields, "id").unwrap_or("")
  let command = required_string(fields, "command")
  let actor = optional_string(fields, "actor").unwrap_or("user")
  let args = fields.get("args").unwrap_or(@json.null)
  { id, command, actor, args, }
}

///|
pub fn RpcResponse::to_json(self : RpcResponse) -> @json.Json {
  let fields = { "id": @json.Json::string(self.id) }
  match self.result {
    Some(result) => {
      fields["ok"] = @json.Json::boolean(true)
      fields["result"] = result.to_json()
    }
    None => fields["ok"] = @json.Json::boolean(false)
  }
  match self.error {
    Some(error) => {
      fields["ok"] = @json.Json::boolean(false)
      fields["error"] = error.to_json()
    }
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn Command::from_wire(
  command : String,
  args : @json.Json,
) -> Command raise AppError {
  let fields = json_object(args)
  match command {
    "project.list" => ProjectList
    "project.create" => ProjectCreate(name=required_string(fields, "name"))
    "project.rename" =>
      ProjectRename(
        id=required_id(fields, "id"),
        name=required_string(fields, "name"),
      )
    "project.remove" => ProjectRemove(id=required_id(fields, "id"))
    "repo.list" => RepoList(project_id=optional_id(fields, "project_id"))
    "repo.add" =>
      RepoAdd(
        path=required_string(fields, "path"),
        project_id=optional_id(fields, "project_id"),
      )
    "repo.link" =>
      RepoLink(
        repo_id=required_id(fields, "repo_id"),
        project_id=required_id(fields, "project_id"),
      )
    "repo.unlink" =>
      RepoUnlink(
        repo_id=required_id(fields, "repo_id"),
        project_id=required_id(fields, "project_id"),
      )
    "repo.remove" => RepoRemove(id=required_id(fields, "id"))
    "task.list" =>
      TaskList(
        project_id=optional_id(fields, "project_id"),
        repo_id=optional_id(fields, "repo_id"),
        status=optional_status(fields, "status"),
        priority=optional_priority(fields, "priority"),
      )
    "task.create" => {
      // Main's command layer validates the ids before the title, and the title
      // before the store sees the status.
      let project_id = optional_id(fields, "project_id")
      let repo_id = required_id(fields, "repo_id")
      let title = required_string(fields, "title")
      if @domain.is_blank(title) {
        raise Invalid("title is required")
      }
      TaskCreate(
        project_id~,
        repo_id~,
        title~,
        body=optional_string(fields, "body").unwrap_or(""),
        status=creation_status(fields, "status"),
        priority=create_priority(fields, "priority"),
      )
    }
    "task.block" => {
      let id = required_task_id(fields, "id")
      // Main decodes the message as a plain string, so an absent key is the
      // same as a blank one and both get the block-specific wording.
      let message = optional_string(fields, "message").unwrap_or("")
      if @domain.is_blank(message) {
        raise Invalid("message is required when blocking a task")
      }
      TaskBlock(id~, message~)
    }
    "task.show" => TaskShow(id=required_task_id(fields, "id"))
    "task.delete" => TaskDelete(id=required_task_id(fields, "id"))
    "task.update" => {
      // Main validates a patch in this order: title, priority, status, then the
      // repository id. Doing the value checks here keeps that order; the store
      // re-checks each one before it writes.
      let id = required_task_id(fields, "id")
      let title = match optional_string(fields, "title") {
        Some(value) => {
          if @domain.is_blank(value) {
            raise Invalid("task title is required")
          }
          Some(@domain.trim_unicode_space(value))
        }
        None => None
      }
      let priority = patch_priority(fields, "priority")
      let status = patch_status(fields, "status")
      // The repository id is type-checked here but its sign is validated last,
      // in the store, so a bad status still wins as it does in main.
      let repo_id = optional_int64(fields, "repo_id")
      TaskUpdate(
        id~,
        title~,
        body=optional_string(fields, "body"),
        priority~,
        repo_id~,
        status~,
        message=optional_string(fields, "message"),
      )
    }
    "task.unblock" =>
      TaskUnblock(
        id=required_task_id(fields, "id"),
        message=optional_string(fields, "message"),
      )
    "task.depend" =>
      TaskDepend(
        id=required_task_id(fields, "id"),
        blocker_id=required_task_id(fields, "blocker_id"),
        present=required_bool(fields, "present"),
      )
    "task.comment" =>
      TaskComment(
        id=required_task_id(fields, "id"),
        message=required_string(fields, "message"),
      )
    "task.comment.edit" =>
      TaskCommentEdit(
        id=required_task_id(fields, "id"),
        comment_id=required_id(fields, "comment_id"),
        message=required_string(fields, "message"),
      )
    "task.comment.remove" =>
      TaskCommentRemove(
        id=required_task_id(fields, "id"),
        comment_id=required_id(fields, "comment_id"),
      )
    "task.review" =>
      TaskReview(
        id=required_task_id(fields, "id"),
        approve=required_bool(fields, "approve"),
        message=optional_string(fields, "message"),
      )
    "service.status" => ServiceStatus
    "service.update" =>
      ServiceUpdate(
        paused=optional_bool(fields, "paused"),
        max_concurrency=optional_int(fields, "max_concurrency"),
      )
    _ => raise Invalid("unknown command \{command}")
  }
}

///|
pub fn CommandResult::to_json(self : CommandResult) -> @json.Json {
  match self {
    Projects(items) =>
      @json.Json::array(items.map(fn(project) { project_json(project) }))
    Project(project) => project_json(project)
    Repos(items) => @json.Json::array(items.map(fn(repo) { repo_json(repo) }))
    Repo(repo) => repo_json(repo)
    Tasks(items) => @json.Json::array(items.map(fn(task) { task_json(task) }))
    Task(task) => task_json(task)
    Detail(detail) => task_detail_json(detail)
    CommentResult(comment) => comment_json(comment)
    Activity(activity) => activity_json(activity)
    Queue(settings) => queue_json(settings)
    Status(status) => status_json(status)
    Ok => @json.Json::object({ "ok": @json.Json::boolean(true) })
  }
}

///|
pub fn task_detail_json(detail : TaskDetail) -> @json.Json {
  let blockers : Array[@json.Json] = []
  for blocker in detail.blockers {
    blockers.push(@json.Json::string(blocker.to_string()))
  }
  let sessions : Array[@json.Json] = []
  for session in detail.sessions {
    sessions.push(session_json(session))
  }
  let activity : Array[@json.Json] = []
  for item in detail.activity {
    activity.push(activity_json(item))
  }
  let comments : Array[@json.Json] = []
  for item in detail.comments {
    comments.push(comment_json(item))
  }
  let fields = {
    "task": task_json(detail.task),
    "blockers": @json.Json::array(blockers),
    "sessions": @json.Json::array(sessions),
    "activity": @json.Json::array(activity),
    "comments": @json.Json::array(comments),
  }
  match detail.attempt {
    Some(attempt) => fields["attempt"] = attempt_json(attempt)
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn attempt_json(attempt : DispatchAttempt) -> @json.Json {
  let fields = {
    "id": @json.Json::string(attempt.id),
    "task_id": @json.Json::string(attempt.task_id.to_string()),
    "repo_path": @json.Json::string(attempt.repo_path),
    "server_url": @json.Json::string(attempt.server_url),
    "server_pid": @json.Json::number(attempt.server_pid.to_double()),
    "state": @json.Json::string(attempt.state.to_string()),
    "detail": @json.Json::string(attempt.detail),
    "created_at": @json.Json::number(attempt.created_at.to_double()),
    "prompt_claimed": @json.Json::boolean(attempt.prompt_claimed),
    "task_status": @json.Json::string(attempt.task_status.to_string()),
    "task_status_detail": @json.Json::string(attempt.task_status_detail),
    "task_status_since": @json.Json::number(
      attempt.task_status_since.to_double(),
    ),
  }
  match attempt.worktree {
    Some(path) => fields["worktree"] = @json.Json::string(path)
    None => ()
  }
  match attempt.session_id {
    Some(id) => fields["session_id"] = @json.Json::string(id)
    None => ()
  }
  match attempt.outcome {
    Some(outcome) => fields["outcome"] = @json.Json::string(outcome)
    None => ()
  }
  match attempt.finished_at {
    Some(ts) => fields["finished_at"] = @json.Json::number(ts.to_double())
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn queue_json(settings : QueueSettings) -> @json.Json {
  @json.Json::object({
    "paused": @json.Json::boolean(settings.paused),
    "max_concurrency": @json.Json::number(settings.max_concurrency.to_double()),
    "updated_at": @json.Json::number(settings.updated_at.to_double()),
  })
}

///|
pub fn status_json(status : ServiceStatus) -> @json.Json {
  let fields = {
    "running": @json.Json::boolean(status.running),
    "paused": @json.Json::boolean(status.paused),
    "max_concurrency": @json.Json::number(status.max_concurrency.to_double()),
    // Always present: `null` says watcher health is unknown, which is different
    // from a healthy worker with no slots in use.
    "occupied": match status.occupied {
      Some(n) => @json.Json::number(n.to_double())
      None => @json.Json::null()
    },
    "watcher_error": @json.Json::string(status.watcher_error),
    "instance": @json.Json::string(status.instance),
  }
  @json.Json::object(fields)
}

// ---------------------------------------------------------------------------
// Decoders shared by the server (CLI payloads) and the web client (results and
// SSE events). They are deliberately strict about required fields.

///|
pub fn task_from_json(value : @json.Json) -> Task raise AppError {
  let fields = json_object(value)
  let id_text = required_string(fields, "id")
  let id = match TaskId::parse(id_text) {
    Some(id) => id
    None => raise Invalid("invalid task id")
  }
  let status = match TaskStatus::parse(required_string(fields, "status")) {
    Some(status) => status
    None => raise Invalid("invalid task status")
  }
  let priority = match
    Priority::parse(optional_string(fields, "priority").unwrap_or("medium")) {
    Some(priority) => priority
    None => raise Invalid("invalid task priority")
  }
  {
    id,
    project_id: required_int64(fields, "project_id"),
    repo_id: required_int64(fields, "repo_id"),
    title: required_string(fields, "title"),
    body: optional_string(fields, "body").unwrap_or(""),
    status,
    status_detail: optional_string(fields, "status_detail").unwrap_or(""),
    status_since: optional_int64(fields, "status_since").unwrap_or(0L),
    priority,
    worktree: optional_string(fields, "worktree"),
    created_at: optional_int64(fields, "created_at").unwrap_or(0L),
    updated_at: optional_int64(fields, "updated_at").unwrap_or(0L),
  }
}

///|
pub fn project_from_json(value : @json.Json) -> Project raise AppError {
  let fields = json_object(value)
  { id: required_int64(fields, "id"), name: required_string(fields, "name"), }
}

///|
pub fn repo_from_json(value : @json.Json) -> Repo raise AppError {
  let fields = json_object(value)
  let project_ids : Array[Int64] = []
  match fields.get("project_ids") {
    Some(@json.Json::Array(items)) =>
      for item in items {
        match item {
          @json.Json::Number(n, ..) => project_ids.push(n.to_int64())
          _ => ()
        }
      }
    _ => ()
  }
  {
    id: required_int64(fields, "id"),
    path: required_string(fields, "path"),
    project_ids,
  }
}

///|
pub fn comment_from_json(value : @json.Json) -> Comment raise AppError {
  let fields = json_object(value)
  let task_id = match TaskId::parse(required_string(fields, "task_id")) {
    Some(id) => id
    None => raise Invalid("invalid comment task_id")
  }
  {
    id: required_int64(fields, "id"),
    task_id,
    actor: required_string(fields, "actor"),
    message: required_string(fields, "message"),
    created_at: optional_int64(fields, "created_at").unwrap_or(0L),
    edited_at: optional_int64(fields, "edited_at"),
    purpose: optional_string(fields, "purpose").unwrap_or("comment"),
  }
}

///|
pub fn session_from_json(value : @json.Json) -> Session raise AppError {
  let fields = json_object(value)
  let worktree = optional_string(fields, "worktree")
  {
    id: required_string(fields, "id"),
    url: optional_string(fields, "url").unwrap_or(""),
    state: optional_string(fields, "state").unwrap_or(""),
    attempt_id: optional_string(fields, "attempt_id").unwrap_or(""),
    worktree,
    created_at: optional_int64(fields, "created_at").unwrap_or(0L),
  }
}

///|
/// The wire spelling of an attempt's lifecycle state. An unknown value is
/// rejected rather than read as a live attempt, so a decoder bug can never make
/// the pane claim a running session (and offer "Unblock").
fn attempt_state_from_text(text : String) -> AttemptState raise AppError {
  match text {
    "reserved" => @domain.Reserved
    "success" => @domain.Success
    "failure" => @domain.Failure
    "abandoned" => @domain.Abandoned
    _ => raise Invalid("invalid attempt state \{text}")
  }
}

///|
pub fn attempt_from_json(value : @json.Json) -> DispatchAttempt raise AppError {
  let fields = json_object(value)
  let task_id = match TaskId::parse(required_string(fields, "task_id")) {
    Some(id) => id
    None => raise Invalid("invalid attempt task_id")
  }
  {
    id: required_string(fields, "id"),
    task_id,
    repo_path: optional_string(fields, "repo_path").unwrap_or(""),
    worktree: optional_string(fields, "worktree"),
    server_url: optional_string(fields, "server_url").unwrap_or(""),
    server_pid: optional_int64(fields, "server_pid").unwrap_or(0L),
    // `attempt_json` always writes the state, so it is required: a decoder bug
    // must not silently turn a finished attempt into a live one.
    state: attempt_state_from_text(required_string(fields, "state")),
    outcome: optional_string(fields, "outcome"),
    detail: optional_string(fields, "detail").unwrap_or(""),
    session_id: optional_string(fields, "session_id"),
    created_at: optional_int64(fields, "created_at").unwrap_or(0L),
    finished_at: optional_int64(fields, "finished_at"),
    prompt_claimed: optional_bool(fields, "prompt_claimed").unwrap_or(false),
    task_status: match
      TaskStatus::parse(optional_string(fields, "task_status").unwrap_or("")) {
      Some(status) => status
      None => raise Invalid("invalid attempt task_status")
    },
    task_status_detail: optional_string(fields, "task_status_detail").unwrap_or(
      "",
    ),
    task_status_since: optional_int64(fields, "task_status_since").unwrap_or(0L),
  }
}

///|
pub fn activity_from_json(value : @json.Json) -> Activity raise AppError {
  let fields = json_object(value)
  let task_id = match optional_string(fields, "task_id") {
    Some(text) => TaskId::parse(text)
    None => None
  }
  {
    id: required_int64(fields, "id"),
    kind: required_string(fields, "type"),
    actor: optional_string(fields, "actor").unwrap_or(""),
    task_id,
    project_id: optional_int64(fields, "project_id"),
    timestamp: optional_int64(fields, "timestamp").unwrap_or(0L),
    data: fields.get("data").unwrap_or(@json.null),
  }
}

// ---------------------------------------------------------------------------
// JSON helpers

///|
pub fn json_object(
  value : @json.Json,
) -> Map[String, @json.Json] raise AppError {
  match value {
    @json.Json::Object(fields) => fields
    _ => raise Invalid("args must be a JSON object")
  }
}

///|
pub fn required_string(
  fields : Map[String, @json.Json],
  key : String,
) -> String raise AppError {
  match fields.get(key) {
    Some(@json.Json::String(value)) => value
    Some(_) => raise Invalid("\{key} must be a string")
    None => raise Invalid("\{key} is required")
  }
}

///|
pub fn optional_string(
  fields : Map[String, @json.Json],
  key : String,
) -> String? {
  match fields.get(key) {
    Some(@json.Json::String(value)) => Some(value)
    _ => None
  }
}

///|
pub fn required_bool(
  fields : Map[String, @json.Json],
  key : String,
) -> Bool raise AppError {
  match fields.get(key) {
    Some(@json.Json::True) => true
    Some(@json.Json::False) => false
    Some(_) => raise Invalid("\{key} must be a boolean")
    None => raise Invalid("\{key} is required")
  }
}

///|
pub fn optional_bool(fields : Map[String, @json.Json], key : String) -> Bool? {
  match fields.get(key) {
    Some(@json.Json::True) => Some(true)
    Some(@json.Json::False) => Some(false)
    _ => None
  }
}

///|
pub fn required_int64(
  fields : Map[String, @json.Json],
  key : String,
) -> Int64 raise AppError {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => value.to_int64()
    Some(_) => raise Invalid("\{key} must be a number")
    None => raise Invalid("\{key} is required")
  }
}

///|
pub fn optional_int64(fields : Map[String, @json.Json], key : String) -> Int64? {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => Some(value.to_int64())
    _ => None
  }
}

///|
pub fn required_int(
  fields : Map[String, @json.Json],
  key : String,
) -> Int32 raise AppError {
  required_int64(fields, key).to_int()
}

///|
pub fn optional_int(fields : Map[String, @json.Json], key : String) -> Int32? {
  match optional_int64(fields, key) {
    Some(value) => Some(value.to_int())
    None => None
  }
}

///|
pub fn required_id(
  fields : Map[String, @json.Json],
  key : String,
) -> Int64 raise AppError {
  let value = required_int64(fields, key)
  if value <= 0L {
    raise Invalid("\{key} must be a positive ID")
  }
  value
}

///|
pub fn optional_id(
  fields : Map[String, @json.Json],
  key : String,
) -> Int64? raise AppError {
  match fields.get(key) {
    None => None
    Some(@json.Json::Null) => None
    Some(_) => Some(required_id(fields, key))
  }
}

///|
pub fn required_task_id(
  fields : Map[String, @json.Json],
  key : String,
) -> TaskId raise AppError {
  match TaskId::parse(required_string(fields, key)) {
    Some(id) => id
    None => raise Invalid("\{key} must look like GILIR-42")
  }
}

///|
/// Format a value the way Go's `%q` does, because main echoes the offending
/// value back inside its validation errors.
pub fn quote(text : String) -> String {
  let buf = StringBuilder()
  buf.write_char('"')
  for ch in text {
    match ch {
      '"' => buf.write_string("\\\"")
      '\\' => buf.write_string("\\\\")
      '\n' => buf.write_string("\\n")
      '\r' => buf.write_string("\\r")
      '\t' => buf.write_string("\\t")
      '\u{08}' => buf.write_string("\\b")
      '\u{0c}' => buf.write_string("\\f")
      _ => buf.write_char(ch)
    }
  }
  buf.write_char('"')
  buf.to_string()
}

///|
/// The error main reports for a status a task cannot be created in. It names
/// the value exactly as the caller typed it.
pub fn uncreatable_status(text : String) -> AppError {
  Invalid("a task cannot be created as \{quote(text)}; use backlog, todo, in-review or done")
}

///|
/// `task.create` status: absent or empty defaults to backlog, and anything but
/// the human entry states is refused with main's echoed-value message.
pub fn creation_status(
  fields : Map[String, @json.Json],
  key : String,
) -> TaskStatus? raise AppError {
  match optional_string(fields, key) {
    None | Some("") => None
    Some(text) =>
      match TaskStatus::parse(text) {
        Some(status) =>
          match @domain.creatable_status(status) {
            Some(leaf) => Some(leaf)
            None => raise uncreatable_status(text)
          }
        None => raise uncreatable_status(text)
      }
  }
}

///|
/// `task.create` priority: empty means the default, and an invalid value is
/// quoted the way main's store reports it.
pub fn create_priority(
  fields : Map[String, @json.Json],
  key : String,
) -> Priority? raise AppError {
  match optional_string(fields, key) {
    None | Some("") => None
    Some(text) =>
      match Priority::parse(text) {
        Some(priority) => Some(priority)
        None => raise Invalid("unsupported task priority \{quote(text)}")
      }
  }
}

///|
/// `task.update` status: a patch field, so an empty string is a value to
/// validate rather than an absent field. A group name stays a `Group` so an
/// already-held superstate is a no-op.
pub fn patch_status(
  fields : Map[String, @json.Json],
  key : String,
) -> StatusFilter? raise AppError {
  match optional_string(fields, key) {
    None => None
    Some(text) =>
      match StatusFilter::parse(text) {
        Some(status) => Some(status)
        None => raise Invalid("unsupported task status \{quote(text)}")
      }
  }
}

///|
/// `task.update` priority: like status, `""` is rejected rather than ignored.
pub fn patch_priority(
  fields : Map[String, @json.Json],
  key : String,
) -> Priority? raise AppError {
  match optional_string(fields, key) {
    None => None
    Some(text) =>
      match Priority::parse(text) {
        Some(priority) => Some(priority)
        None => raise Invalid("unsupported task priority \{quote(text)}")
      }
  }
}

///|
pub fn optional_status(
  fields : Map[String, @json.Json],
  key : String,
) -> StatusFilter? raise AppError {
  match optional_string(fields, key) {
    None => None
    Some("") => None
    Some(text) =>
      match StatusFilter::parse(text) {
        Some(status) => Some(status)
        None => raise Invalid("unsupported task status \{text}")
      }
  }
}

///|
pub fn optional_priority(
  fields : Map[String, @json.Json],
  key : String,
) -> Priority? raise AppError {
  match optional_string(fields, key) {
    None => None
    Some("") => None
    Some(text) =>
      match Priority::parse(text) {
        Some(priority) => Some(priority)
        None => raise Invalid("unsupported task priority \{text}")
      }
  }
}
