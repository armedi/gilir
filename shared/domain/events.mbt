///|
/// The fields `task.updated` says changed. main records a `{old, new}` delta so
/// the feed can name them; the port keeps the whole task too. The keys go in
/// alphabetically because main's feed prints them in the order Go's encoder
/// sorts a map, so the two say "Changed body, priority, title".
pub(all) struct TaskPatch {
  title : String?
  body : String?
  priority : Priority?
  repo_id : Int64?
}

///|
/// The previous value of each field the patch names, read from `old`.
pub fn TaskPatch::old_json(self : TaskPatch, old : Task) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  match self.body {
    Some(_) => fields["body"] = @json.Json::string(old.body)
    None => ()
  }
  match self.priority {
    Some(_) => fields["priority"] = @json.Json::string(old.priority.to_string())
    None => ()
  }
  match self.repo_id {
    Some(_) => fields["repo_id"] = int64_json(old.repo_id)
    None => ()
  }
  match self.title {
    Some(_) => fields["title"] = @json.Json::string(old.title)
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn TaskPatch::new_json(self : TaskPatch) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  match self.body {
    Some(value) => fields["body"] = @json.Json::string(value)
    None => ()
  }
  match self.priority {
    Some(value) => fields["priority"] = @json.Json::string(value.to_string())
    None => ()
  }
  match self.repo_id {
    Some(value) => fields["repo_id"] = int64_json(value)
    None => ()
  }
  match self.title {
    Some(value) => fields["title"] = @json.Json::string(value)
    None => ()
  }
  @json.Json::object(fields)
}

///|
/// Immutable domain events. The server persists the JSON encoding in an
/// append-only `events` table with a monotonically increasing integer id and
/// replays it to SSE clients after `Last-Event-ID`.
pub(all) enum DomainEvent {
  ProjectCreated(project~ : Project)
  ProjectRenamed(id~ : Int64, old_name~ : String, name~ : String)
  ProjectDeleted(id~ : Int64)
  RepoAdded(repo~ : Repo)
  RepoLinked(repo_id~ : Int64, project_id~ : Int64)
  RepoUnlinked(repo_id~ : Int64, project_id~ : Int64)
  RepoRemoved(repo_id~ : Int64)
  /// Settings changed: names the changed fields and env paths, never contents.
  RepoSettingsChanged(
    repo_id~ : Int64,
    fields~ : Array[String],
    env_paths~ : Array[String],
  )
  TaskCreated(task~ : Task)
  TaskUpdated(task~ : Task, old~ : Task, patch~ : TaskPatch)
  TaskDeleted(task~ : Task)
  TaskStatusChanged(
    task_id~ : TaskId,
    old_status~ : TaskStatus,
    new_status~ : TaskStatus,
    reason~ : String,
    detail~ : String,
  )
  TaskCommented(comment~ : Comment)
  TaskCommentEdited(comment~ : Comment)
  TaskCommentRemoved(task_id~ : TaskId, comment_id~ : Int64)
  TaskWorktreeRecorded(task_id~ : TaskId, worktree~ : String)
  DependencyAdded(task_id~ : TaskId, depends_on~ : TaskId)
  DependencyRemoved(task_id~ : TaskId, depends_on~ : TaskId)
  SessionLinked(task_id~ : TaskId, session~ : Session)
}

///|
pub(all) struct EventEnvelope {
  id : Int64
  timestamp : Int64
  actor : String
  event : DomainEvent
}

///|
pub fn DomainEvent::kind(self : DomainEvent) -> String {
  match self {
    ProjectCreated(..) => "project.created"
    ProjectRenamed(..) => "project.renamed"
    ProjectDeleted(..) => "project.deleted"
    RepoAdded(..) => "repo.added"
    RepoLinked(..) => "repo.linked"
    RepoUnlinked(..) => "repo.unlinked"
    RepoRemoved(..) => "repo.removed"
    RepoSettingsChanged(..) => "repo.settings_changed"
    TaskCreated(..) => "task.created"
    TaskUpdated(..) => "task.updated"
    TaskDeleted(..) => "task.deleted"
    TaskStatusChanged(..) => "task.status_changed"
    TaskCommented(..) => "task.commented"
    TaskCommentEdited(..) => "task.comment_edited"
    TaskCommentRemoved(..) => "task.comment_removed"
    TaskWorktreeRecorded(..) => "task.worktree_recorded"
    DependencyAdded(..) => "dependency.added"
    DependencyRemoved(..) => "dependency.removed"
    SessionLinked(..) => "session.linked"
  }
}

///|
pub fn EventEnvelope::to_json(self : EventEnvelope) -> @json.Json {
  let data = match self.event {
    ProjectCreated(project~) =>
      @json.Json::object({
        "id": int64_json(project.id),
        "name": @json.Json::string(project.name),
      })
    ProjectRenamed(id~, old_name~, name~) =>
      @json.Json::object({
        "id": int64_json(id),
        "old": @json.Json::object({ "name": @json.Json::string(old_name) }),
        "new": @json.Json::object({ "name": @json.Json::string(name) }),
      })
    ProjectDeleted(id~) =>
      @json.Json::object({ "id": int64_json(id) })
    RepoAdded(repo~) =>
      @json.Json::object({
        "id": int64_json(repo.id),
        "path": @json.Json::string(repo.path),
        "project_ids": ids_json(repo.project_ids),
      })
    RepoLinked(repo_id~, project_id~) =>
      @json.Json::object({
        "repo_id": int64_json(repo_id),
        "project_id": int64_json(project_id),
      })
    RepoUnlinked(repo_id~, project_id~) =>
      @json.Json::object({
        "repo_id": int64_json(repo_id),
        "project_id": int64_json(project_id),
      })
    RepoRemoved(repo_id~) =>
      @json.Json::object({ "repo_id": int64_json(repo_id) })
    RepoSettingsChanged(repo_id~, fields~, env_paths~) =>
      @json.Json::object({
        "repo_id": int64_json(repo_id),
        "fields": strings_json(fields),
        "env_paths": strings_json(env_paths),
      })
    // The whole task stays (the port's own shape); main's summary fields are
    // duplicated alongside it so the dashboard can say "Todo, High priority"
    // and list the changed fields from the payload alone.
    TaskCreated(task~) =>
      @json.Json::object({
        "task": task_json(task),
        "status": @json.Json::string(task.status.to_string()),
        "priority": @json.Json::string(task.priority.to_string()),
      })
    TaskUpdated(task~, old~, patch~) =>
      @json.Json::object({
        "task": task_json(task),
        "old": patch.old_json(old),
        "new": patch.new_json(),
      })
    // The task can no longer be looked up, so the event says where it was.
    TaskDeleted(task~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task.id.to_string()),
        "project_id": int64_json(task.project_id),
        "repo_id": int64_json(task.repo_id),
      })
    TaskStatusChanged(task_id~, old_status~, new_status~, reason~, detail~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "old": @json.Json::string(old_status.to_string()),
        "new": @json.Json::string(new_status.to_string()),
        "reason": @json.Json::string(reason),
        "detail": @json.Json::string(detail),
      })
    TaskCommented(comment~) =>
      @json.Json::object({ "comment": comment_json(comment) })
    TaskCommentEdited(comment~) =>
      @json.Json::object({ "comment": comment_json(comment) })
    TaskCommentRemoved(task_id~, comment_id~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "comment_id": int64_json(comment_id),
      })
    TaskWorktreeRecorded(task_id~, worktree~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "worktree": @json.Json::string(worktree),
      })
    DependencyAdded(task_id~, depends_on~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "depends_on": @json.Json::string(depends_on.to_string()),
      })
    DependencyRemoved(task_id~, depends_on~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "depends_on": @json.Json::string(depends_on.to_string()),
      })
    SessionLinked(task_id~, session~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "session": session_json(session),
      })
  }
  @json.Json::object({
    "id": int64_json(self.id),
    "timestamp": int64_json(self.timestamp),
    "actor": @json.Json::string(self.actor),
    "type": @json.Json::string(self.event.kind()),
    "data": data,
  })
}

///|
/// Decode only the envelope fields the web client needs. Events are rendered
/// from their `data` payload, so the client keeps the payload as `Json`
/// instead of duplicating every server-side constructor.
pub(all) struct WireEvent {
  id : Int64
  timestamp : Int64
  actor : String
  kind : String
  data : @json.Json
}

///|
pub fn WireEvent::from_json(value : @json.Json) -> WireEvent? {
  guard value is Object(fields) else { return None }
  let id = match fields.get("id") {
    Some(value) =>
      match exact_int64(value) {
        Some(number) => number
        None => return None
      }
    _ => return None
  }
  let timestamp = match fields.get("timestamp") {
    Some(value) => exact_int64(value).unwrap_or(0L)
    _ => 0L
  }
  let actor = match fields.get("actor") {
    Some(String(s)) => s
    _ => ""
  }
  let kind = match fields.get("type") {
    Some(String(s)) => s
    _ => return None
  }
  let data = fields.get("data").unwrap_or(@json.null)
  Some({ id, timestamp, actor, kind, data, })
}

///|
pub fn WireEvent::to_json(self : WireEvent) -> @json.Json {
  @json.Json::object({
    "id": int64_json(self.id),
    "timestamp": int64_json(self.timestamp),
    "actor": @json.Json::string(self.actor),
    "type": @json.Json::string(self.kind),
    "data": self.data,
  })
}

///|
fn ids_json(ids : Array[Int64]) -> @json.Json {
  let items : Array[@json.Json] = []
  for id in ids {
    items.push(int64_json(id))
  }
  @json.Json::array(items)
}

///|
fn strings_json(values : Array[String]) -> @json.Json {
  let items : Array[@json.Json] = []
  for value in values {
    items.push(@json.Json::string(value))
  }
  @json.Json::array(items)
}

///|
pub fn env_file_json(file : EnvFile) -> @json.Json {
  @json.Json::object({
    "path": @json.Json::string(file.path),
    "content": @json.Json::string(file.content),
  })
}

///|
/// The one settings shape that carries env file contents. Only `repo.settings`
/// returns it; lists, tasks, events, activity and hooks never include it.
pub fn repo_settings_json(settings : RepoSettings) -> @json.Json {
  let fields = {
    "repo_id": int64_json(settings.repo_id),
    "env_files": @json.Json::array(
      settings.env_files.map(fn(file) { env_file_json(file) }),
    ),
  }
  if settings.setup.length() > 0 {
    fields["setup"] = @json.Json::string(settings.setup)
  }
  match settings.cpu {
    Some(value) => fields["cpu"] = @json.Json::number(value)
    None => ()
  }
  match settings.memory {
    Some(value) => fields["memory"] = @json.Json::number(value)
    None => ()
  }
  match settings.disk {
    Some(value) => fields["disk"] = @json.Json::number(value)
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn project_json(project : Project) -> @json.Json {
  @json.Json::object({
    "id": int64_json(project.id),
    "name": @json.Json::string(project.name),
  })
}

///|
pub fn repo_json(repo : Repo) -> @json.Json {
  @json.Json::object({
    "id": int64_json(repo.id),
    "path": @json.Json::string(repo.path),
    "project_ids": ids_json(repo.project_ids),
  })
}

///|
pub fn task_json(task : Task) -> @json.Json {
  let fields = {
    "id": @json.Json::string(task.id.to_string()),
    "project_id": int64_json(task.project_id),
    "repo_id": int64_json(task.repo_id),
    "title": @json.Json::string(task.title),
    "body": @json.Json::string(task.body),
    "status": @json.Json::string(task.status.to_string()),
    "status_detail": @json.Json::string(task.status_detail),
    "status_since": int64_json(task.status_since),
    "priority": @json.Json::string(task.priority.to_string()),
    "created_at": int64_json(task.created_at),
    "updated_at": int64_json(task.updated_at),
  }
  match task.worktree {
    Some(path) => fields["worktree"] = @json.Json::string(path)
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn session_json(session : Session) -> @json.Json {
  let fields = {
    "id": @json.Json::string(session.id),
    "created_at": int64_json(session.created_at),
  }
  match session.url {
    Some(url) => fields["url"] = @json.Json::string(url)
    None => ()
  }
  match session.worktree {
    Some(path) => fields["worktree"] = @json.Json::string(path)
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn comment_json(comment : Comment) -> @json.Json {
  let fields = {
    "id": int64_json(comment.id),
    "task_id": @json.Json::string(comment.task_id.to_string()),
    "actor": @json.Json::string(comment.actor),
    "message": @json.Json::string(comment.message),
    "created_at": int64_json(comment.created_at),
  }
  match comment.edited_at {
    Some(ts) => fields["edited_at"] = int64_json(ts)
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn activity_json(activity : Activity) -> @json.Json {
  let fields = {
    "id": int64_json(activity.id),
    "type": @json.Json::string(activity.kind),
    "actor": @json.Json::string(activity.actor),
    "timestamp": int64_json(activity.timestamp),
    "data": activity.data,
  }
  match activity.task_id {
    Some(id) => fields["task_id"] = @json.Json::string(id.to_string())
    None => ()
  }
  match activity.project_id {
    Some(id) => fields["project_id"] = int64_json(id)
    None => ()
  }
  @json.Json::object(fields)
}

///|
/// The event payload without the envelope fields. Activity rows store the
/// same object in their `data` column.
pub fn DomainEvent::data_json(self : DomainEvent) -> @json.Json {
  match
    EventEnvelope::{ id: 0L, timestamp: 0L, actor: "", event: self, }.to_json() {
    @json.Json::Object(fields) => fields.get("data").unwrap_or(@json.null)
    _ => @json.null
  }
}
