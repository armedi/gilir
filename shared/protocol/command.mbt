///|
/// Strongly typed command surface shared by the server, CLI and web client.
/// The JSON codec is the only wire contract.
using @domain {
  type Project,
  type Repo,
  type RepoSettings,
  type RepoSettingsPatch,
  type EnvFile,
  type Task,
  type TaskId,
  type TaskStatus,
  type Priority,
  type TaskDetail,
  type TaskListPage,
  type Comment,
  type Activity,
  type Session,
  project_json,
  repo_json,
  repo_settings_json,
  task_json,
  task_list_page_json,
  comment_json,
  activity_json,
  session_json,
  exact_int64,
  exact_int,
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
/// A failed command that still has a result to show. A self-update refusal is
/// the reason it exists: the outcome (and its hint) is meaningful, but the
/// command did not do what was asked, so it exits non-zero while the result
/// keeps its documented shape.
pub(all) suberror Refused {
  Refused(result~ : @json.Json, message~ : String)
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
  RepoGetSettings(repo_id~ : Int64)
  RepoUpdateSettings(repo_id~ : Int64, patch~ : RepoSettingsPatch)
  TaskList(
    project_id~ : Int64?,
    repo_id~ : Int64?,
    statuses~ : Array[TaskStatus],
    include_all~ : Bool,
    ready~ : Bool,
    priority~ : Priority?,
    search~ : String?,
    limit~ : Int32,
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
    status~ : TaskStatus?,
    message~ : String?,
  )
  /// Atomically start a ready `todo` task, optionally recording where it runs.
  TaskClaim(
    id~ : TaskId,
    session_id~ : String?,
    worktree~ : String?,
    url~ : String?,
  )
  TaskSessionAdd(
    id~ : TaskId,
    session_id~ : String,
    worktree~ : String?,
    url~ : String?,
  )
  TaskBlock(id~ : TaskId, message~ : String)
  TaskUnblock(id~ : TaskId, message~ : String?)
  TaskDepend(id~ : TaskId, blocker_id~ : TaskId, present~ : Bool)
  TaskComment(id~ : TaskId, message~ : String)
  TaskCommentEdit(id~ : TaskId, comment_id~ : Int64, message~ : String)
  TaskCommentRemove(id~ : TaskId, comment_id~ : Int64)
  TaskReview(id~ : TaskId, approve~ : Bool, message~ : String?)
  ServiceStatus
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
    RepoGetSettings(..) => "repo.settings"
    RepoUpdateSettings(..) => "repo.settings.update"
    TaskList(..) => "task.list"
    TaskCreate(..) => "task.create"
    TaskShow(..) => "task.show"
    TaskDelete(..) => "task.delete"
    TaskUpdate(..) => "task.update"
    TaskClaim(..) => "task.claim"
    TaskSessionAdd(..) => "task.session.add"
    TaskBlock(..) => "task.block"
    TaskUnblock(..) => "task.unblock"
    TaskDepend(..) => "task.depend"
    TaskComment(..) => "task.comment"
    TaskCommentEdit(..) => "task.comment.edit"
    TaskCommentRemove(..) => "task.comment.remove"
    TaskReview(..) => "task.review"
    ServiceStatus => "service.status"
  }
}

///|
pub(all) struct ServiceStatus {
  running : Bool
  /// The managed worker's per-launch token, empty for a foreground `serve`.
  instance : String
}

///|
pub(all) enum CommandResult {
  Projects(Array[Project])
  Project(Project)
  Repos(Array[Repo])
  Repo(Repo)
  Settings(RepoSettings)
  TaskSummaries(TaskListPage)
  Task(Task)
  Detail(TaskDetail)
  CommentResult(Comment)
  Activity(Activity)
  Session(Session)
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
/// Decode an RPC request body. The body is the port's own envelope
/// (`{id,command,actor,args}`), but the acceptance rules match main's command
/// API: the body must be a single JSON object, unknown top-level fields are
/// rejected, `actor` must be a non-blank string when present, and a missing
/// `args` member means `{}` while an explicit `null` is not an object.
pub fn RpcRequest::parse(text : StringView) -> RpcRequest raise AppError {
  let trimmed = text.trim()
  if trimmed.length() == 0 {
    raise Invalid("request body is empty")
  }
  let value = @json.parse(trimmed, preserve_number_repr=true) catch {
    _ => raise Invalid("request body must be valid JSON")
  }
  match value {
    @json.Json::Object(fields) => RpcRequest::from_fields(fields)
    _ => raise Invalid("request body must be a JSON object")
  }
}

///|
pub fn RpcRequest::from_json(value : @json.Json) -> RpcRequest raise AppError {
  match value {
    @json.Json::Object(fields) => RpcRequest::from_fields(fields)
    _ => raise Invalid("request body must be a JSON object")
  }
}

///|
fn RpcRequest::from_fields(
  fields : Map[String, @json.Json],
) -> RpcRequest raise AppError {
  let unknown : Array[String] = []
  for key in fields.keys() {
    match key {
      "id" | "command" | "actor" | "args" => ()
      _ => unknown.push(key)
    }
  }
  if unknown.length() > 0 {
    // main sorts the unknown keys and names the first.
    let mut first = unknown[0]
    for key in unknown {
      if compare_ascii(key, first) < 0 {
        first = key
      }
    }
    raise Invalid("unknown field \{quote(first)}")
  }
  let id = match fields.get("id") {
    None => ""
    Some(@json.Json::String(value)) => value
    Some(_) => raise Invalid("id must be a string")
  }
  let command = match fields.get("command") {
    None | Some(@json.Json::Null) => raise Invalid("command is required")
    Some(@json.Json::String(value)) =>
      if @domain.is_blank(value) {
        raise Invalid("command must be a non-empty string")
      } else {
        value
      }
    Some(_) => raise Invalid("command must be a non-empty string")
  }
  let actor = match fields.get("actor") {
    None => "user"
    Some(@json.Json::String(value)) =>
      if @domain.is_blank(value) {
        raise Invalid("actor must be a non-empty string")
      } else {
        value
      }
    Some(_) => raise Invalid("actor must be a non-empty string")
  }
  let args = match fields.get("args") {
    None => @json.Json::object({})
    Some(@json.Json::Object(_) as value) => value
    Some(_) => raise Invalid("args must be a JSON object")
  }
  { id, command, actor, args, }
}

///|
fn compare_ascii(left : String, right : String) -> Int32 {
  let length = if left.length() < right.length() {
    left.length()
  } else {
    right.length()
  }
  for i = 0; i < length; i = i + 1 {
    let l = left.get_char(i)
    let r = right.get_char(i)
    // A surrogate half yields `None`; compare those as equal so the code point
    // they belong to is judged by its lead half.
    match (l, r) {
      (Some(l), Some(r)) =>
        if l < r {
          return -1
        } else if l > r {
          return 1
        }
      _ => ()
    }
  }
  left.length() - right.length()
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
/// Decode a command name and its args object. Unknown commands are rejected by
/// name before any arg is read, and each command reads exactly the keys main's
/// arg struct accepts: `ArgReader::finish` rejects anything else.
pub fn Command::from_wire(
  command : String,
  args : @json.Json,
) -> Command raise AppError {
  let reader = ArgReader::new(args)
  let decoded = match command {
    "project.list" => ProjectList
    "project.create" => ProjectCreate(name=reader.nonblank("name", "name is required"))
    "project.rename" =>
      ProjectRename(
        id=reader.id("id"),
        name=reader.nonblank("name", "name is required"),
      )
    "project.remove" => ProjectRemove(id=reader.id("id"))
    "repo.list" => RepoList(project_id=reader.opt_id("project_id"))
    "repo.add" =>
      RepoAdd(
        path=reader.nonblank("path", "path is required"),
        project_id=reader.opt_id("project_id"),
      )
    "repo.link" =>
      RepoLink(repo_id=reader.id("repo_id"), project_id=reader.id("project_id"))
    "repo.unlink" =>
      RepoUnlink(
        repo_id=reader.id("repo_id"),
        project_id=reader.id("project_id"),
      )
    "repo.remove" => RepoRemove(id=reader.id("id"))
    "repo.settings" => RepoGetSettings(repo_id=reader.id("repo_id"))
    "repo.settings.update" => {
      let repo_id = reader.id("repo_id")
      let patch : RepoSettingsPatch = {
        setup: reader.text_change("setup"),
        cpu: reader.number_change("cpu"),
        memory: reader.number_change("memory"),
        disk: reader.number_change("disk"),
        env_files: reader.env_files("env_files"),
        remove_env_files: reader.path_list("remove_env_files"),
      }
      RepoUpdateSettings(repo_id~, patch~)
    }
    "task.list" => {
      let project_id = reader.opt_id("project_id")
      let repo_id = reader.opt_positive_int("repo_id")
      let statuses = reader.statuses("statuses")
      let include_all = reader.opt_bool("include_all").unwrap_or(false)
      let ready = reader.opt_bool("ready").unwrap_or(false)
      if ready && (include_all || !statuses.is_empty()) {
        reader.fail_value("ready cannot be combined with statuses or include_all")
      }
      TaskList(
        project_id~,
        repo_id~,
        statuses~,
        include_all~,
        ready~,
        priority=reader.priority("priority"),
        search=reader.opt_text("search"),
        limit=reader.task_list_limit("limit"),
      )
    }
    "task.create" => {
      // Main's command layer validates the ids before the title, and the title
      // before the store sees the status.
      let project_id = reader.opt_id("project_id")
      let repo_id = reader.id("repo_id")
      let title = reader.nonblank("title", "title is required")
      TaskCreate(
        project_id~,
        repo_id~,
        title~,
        body=reader.string("body"),
        status=reader.creation_status("status"),
        priority=reader.priority("priority"),
      )
    }
    "task.show" => TaskShow(id=reader.task_id("id"))
    "task.delete" => TaskDelete(id=reader.task_id("id"))
    "task.update" => {
      // Main validates a patch in this order: title, priority, status, then the
      // repository id. Doing the value checks here keeps that order; the store
      // re-checks each one before it writes.
      let id = reader.task_id("id")
      let title = match reader.opt_string("title") {
        Some(value) => {
          let trimmed = @domain.trim_unicode_space(value)
          if trimmed.length() == 0 {
            reader.fail_value("task title is required")
          }
          Some(trimmed)
        }
        None => None
      }
      let priority = reader.priority("priority", empty_absent=false)
      let status = reader.status("status")
      let repo_id = reader.opt_int64("repo_id")
      if repo_id is Some(id) && id <= 0L {
        reader.fail_value("repository must be a positive ID")
      }
      TaskUpdate(
        id~,
        title~,
        body=reader.opt_string("body"),
        priority~,
        repo_id~,
        status~,
        message=reader.opt_string("message"),
      )
    }
    "task.claim" =>
      TaskClaim(
        id=reader.task_id("id"),
        session_id=reader.opt_text("session_id"),
        worktree=reader.opt_text("worktree"),
        url=reader.opt_text("url"),
      )
    "task.session.add" =>
      TaskSessionAdd(
        id=reader.task_id("id"),
        session_id=reader.nonblank("session_id", "session_id is required"),
        worktree=reader.opt_text("worktree"),
        url=reader.opt_text("url"),
      )
    "task.block" =>
      TaskBlock(
        id=reader.task_id("id"),
        message=reader.nonblank("message", "message is required when blocking a task"),
      )
    "task.unblock" =>
      TaskUnblock(
        id=reader.task_id("id"),
        message=reader.opt_string("message"),
      )
    "task.depend" =>
      TaskDepend(
        id=reader.task_id("id"),
        blocker_id=reader.task_id("blocker_id"),
        present=reader.required_bool("present"),
      )
    "task.comment" =>
      TaskComment(
        id=reader.task_id("id"),
        message=reader.nonblank("message", "message is required"),
      )
    "task.comment.edit" =>
      TaskCommentEdit(
        id=reader.task_id("id"),
        comment_id=reader.id("comment_id"),
        message=reader.nonblank("message", "message is required"),
      )
    "task.comment.remove" =>
      TaskCommentRemove(
        id=reader.task_id("id"),
        comment_id=reader.id("comment_id"),
      )
    "task.review" => {
      let id = reader.task_id("id")
      let approve = reader.required_bool("approve")
      let message = reader.opt_string("message")
      if !approve {
        let blank = match message {
          Some(value) => @domain.is_blank(value)
          None => true
        }
        if blank {
          reader.fail_value("message is required when requesting changes")
        }
      }
      TaskReview(id~, approve~, message~)
    }
    "service.status" => ServiceStatus
    _ => raise Invalid("unknown command \{quote(command)}")
  }
  reader.finish()
  match decoded {
    RepoUpdateSettings(repo_id~, patch~) =>
      match @domain.normalize_repo_settings_patch(patch) {
        Ok(normalized) => RepoUpdateSettings(repo_id~, patch=normalized)
        Err(message) => raise Invalid(message)
      }
    _ => decoded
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
    Settings(settings) => repo_settings_json(settings)
    TaskSummaries(page) => task_list_page_json(page)
    Task(task) => task_json(task)
    Detail(detail) => task_detail_json(detail)
    CommentResult(comment) => comment_json(comment)
    Activity(activity) => activity_json(activity)
    Session(session) => session_json(session)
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
  @json.Json::object({
    "task": task_json(detail.task),
    "repo_path": @json.Json::string(detail.repo_path),
    "blockers": @json.Json::array(blockers),
    "sessions": @json.Json::array(sessions),
    "activity": @json.Json::array(activity),
    "comments": @json.Json::array(comments),
  })
}

///|
pub fn status_json(status : ServiceStatus) -> @json.Json {
  @json.Json::object({
    "running": @json.Json::boolean(status.running),
    "instance": @json.Json::string(status.instance),
  })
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
        match exact_int64(item) {
          Some(id) => project_ids.push(id)
          None => ()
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
pub fn repo_settings_from_json(value : @json.Json) -> RepoSettings raise AppError {
  let fields = json_object(value)
  let env_files : Array[EnvFile] = []
  for item in json_items(fields, "env_files") {
    let env_fields = json_object(item)
    let file : EnvFile = {
      path: required_string(env_fields, "path"),
      content: required_string(env_fields, "content"),
    }
    env_files.push(file)
  }
  {
    repo_id: required_int64(fields, "repo_id"),
    setup: optional_string(fields, "setup").unwrap_or(""),
    cpu: optional_double(fields, "cpu"),
    memory: optional_double(fields, "memory"),
    disk: optional_double(fields, "disk"),
    env_files,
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
  }
}

///|
pub fn session_from_json(value : @json.Json) -> Session raise AppError {
  let fields = json_object(value)
  {
    id: required_string(fields, "id"),
    url: optional_string(fields, "url"),
    worktree: optional_string(fields, "worktree"),
    created_at: optional_int64(fields, "created_at").unwrap_or(0L),
  }
}

///|
/// Decode a `task.show` or `task.claim` result.
pub fn task_detail_from_json(
  value : @json.Json,
) -> TaskDetail raise AppError {
  let fields = json_object(value)
  let task = match fields.get("task") {
    Some(json) => task_from_json(json)
    None => raise Invalid("task is required")
  }
  let blockers : Array[TaskId] = []
  for item in json_items(fields, "blockers") {
    match item {
      @json.Json::String(text) if TaskId::parse(text) is Some(id) =>
        blockers.push(id)
      _ => raise Invalid("invalid blocker id")
    }
  }
  {
    task,
    repo_path: optional_string(fields, "repo_path").unwrap_or(""),
    blockers,
    sessions: json_items(fields, "sessions").map(session_from_json),
    activity: json_items(fields, "activity").map(activity_from_json),
    comments: json_items(fields, "comments").map(comment_from_json),
  }
}

///|
/// The members of an array field, or none when it is absent.
fn json_items(
  fields : Map[String, @json.Json],
  key : String,
) -> Array[@json.Json] raise AppError {
  match fields.get(key) {
    Some(@json.Json::Array(items)) => items
    None => []
    Some(_) => raise Invalid("\{key} must be an array")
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
/// Exact integer decoding. IDs and counts must be integers: a fractional,
/// exponent or out-of-range number is invalid rather than silently truncated,
/// and a value above 2^53 keeps its exact source digits.
pub fn required_int64(
  fields : Map[String, @json.Json],
  key : String,
) -> Int64 raise AppError {
  match fields.get(key) {
    Some(value) =>
      if value is @json.Json::Number(_) {
        match exact_int64(value) {
          Some(number) => number
          None => raise Invalid("\{key} must be an integer")
        }
      } else {
        raise Invalid("\{key} must be a number")
      }
    None => raise Invalid("\{key} is required")
  }
}

///|
pub fn optional_int64(fields : Map[String, @json.Json], key : String) -> Int64? {
  match fields.get(key) {
    Some(value) => exact_int64(value)
    None => None
  }
}

///|
pub fn required_int(
  fields : Map[String, @json.Json],
  key : String,
) -> Int32 raise AppError {
  match fields.get(key) {
    Some(value) =>
      if value is @json.Json::Number(_) {
        match exact_int(value) {
          Some(number) => number
          None => raise Invalid("\{key} must be an integer")
        }
      } else {
        raise Invalid("\{key} must be a number")
      }
    None => raise Invalid("\{key} is required")
  }
}

///|
pub fn optional_int(fields : Map[String, @json.Json], key : String) -> Int32? {
  match fields.get(key) {
    Some(value) => exact_int(value)
    None => None
  }
}

///|
pub fn optional_double(
  fields : Map[String, @json.Json],
  key : String,
) -> Double? {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => Some(value)
    _ => None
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
