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
    Some(_) => fields["repo_id"] = @json.Json::number(old.repo_id.to_double())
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
    Some(value) => fields["repo_id"] = @json.Json::number(value.to_double())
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
  QueueUpdated(paused~ : Bool, max_concurrency~ : Int32)
  TaskCreated(task~ : Task)
  TaskUpdated(task~ : Task, old~ : Task, patch~ : TaskPatch)
  TaskDeleted(task_id~ : TaskId)
  TaskStatusChanged(
    task_id~ : TaskId,
    old_status~ : TaskStatus,
    new_status~ : TaskStatus,
    reason~ : String,
    detail~ : String,
  )
  TaskCommented(comment~ : Comment, purpose~ : String?)
  TaskCommentEdited(comment~ : Comment)
  TaskCommentRemoved(task_id~ : TaskId, comment_id~ : Int64)
  TaskClaimed(task_id~ : TaskId, attempt_id~ : String, repo_path~ : String)
  TaskWorktreeRecorded(task_id~ : TaskId, worktree~ : String)
  DependencyAdded(task_id~ : TaskId, depends_on~ : TaskId)
  DependencyRemoved(task_id~ : TaskId, depends_on~ : TaskId)
  SessionLinked(
    task_id~ : TaskId,
    session_id~ : String,
    url~ : String,
    attempt_id~ : String,
  )
  SessionOutcome(
    task_id~ : TaskId,
    attempt_id~ : String,
    session_ids~ : Array[String],
    outcome~ : String,
    detail~ : String,
  )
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
    QueueUpdated(..) => "queue.updated"
    TaskCreated(..) => "task.created"
    TaskUpdated(..) => "task.updated"
    TaskDeleted(..) => "task.deleted"
    TaskStatusChanged(..) => "task.status_changed"
    TaskCommented(..) => "task.commented"
    TaskCommentEdited(..) => "task.comment_edited"
    TaskCommentRemoved(..) => "task.comment_removed"
    TaskClaimed(..) => "task.claimed"
    TaskWorktreeRecorded(..) => "task.worktree_recorded"
    DependencyAdded(..) => "dependency.added"
    DependencyRemoved(..) => "dependency.removed"
    SessionLinked(..) => "session.linked"
    SessionOutcome(..) => "session.outcome"
  }
}

///|
pub fn EventEnvelope::to_json(self : EventEnvelope) -> @json.Json {
  let data = match self.event {
    ProjectCreated(project~) =>
      @json.Json::object({
        "id": @json.Json::number(project.id.to_double()),
        "name": @json.Json::string(project.name),
      })
    ProjectRenamed(id~, old_name~, name~) =>
      @json.Json::object({
        "id": @json.Json::number(id.to_double()),
        "old": @json.Json::object({ "name": @json.Json::string(old_name) }),
        "new": @json.Json::object({ "name": @json.Json::string(name) }),
      })
    ProjectDeleted(id~) =>
      @json.Json::object({ "id": @json.Json::number(id.to_double()) })
    RepoAdded(repo~) =>
      @json.Json::object({
        "id": @json.Json::number(repo.id.to_double()),
        "path": @json.Json::string(repo.path),
        "project_ids": ids_json(repo.project_ids),
      })
    RepoLinked(repo_id~, project_id~) =>
      @json.Json::object({
        "repo_id": @json.Json::number(repo_id.to_double()),
        "project_id": @json.Json::number(project_id.to_double()),
      })
    RepoUnlinked(repo_id~, project_id~) =>
      @json.Json::object({
        "repo_id": @json.Json::number(repo_id.to_double()),
        "project_id": @json.Json::number(project_id.to_double()),
      })
    RepoRemoved(repo_id~) =>
      @json.Json::object({ "repo_id": @json.Json::number(repo_id.to_double()) })
    QueueUpdated(paused~, max_concurrency~) =>
      @json.Json::object({
        "paused": @json.Json::boolean(paused),
        "max_concurrency": @json.Json::number(max_concurrency.to_double()),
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
    TaskDeleted(task_id~) =>
      @json.Json::object({ "task_id": @json.Json::string(task_id.to_string()) })
    TaskStatusChanged(task_id~, old_status~, new_status~, reason~, detail~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "old": @json.Json::string(old_status.to_string()),
        "new": @json.Json::string(new_status.to_string()),
        "reason": @json.Json::string(reason),
        "detail": @json.Json::string(detail),
      })
    TaskCommented(comment~, purpose~) => {
      let fields = {
        "comment": comment_json(comment),
      }
      // Main tags an unblock note in the event payload, not only in storage, so
      // a reader of the feed can tell it from an ordinary comment.
      match purpose {
        Some(value) => fields["purpose"] = @json.Json::string(value)
        None => ()
      }
      @json.Json::object(fields)
    }
    TaskCommentEdited(comment~) =>
      @json.Json::object({ "comment": comment_json(comment) })
    TaskCommentRemoved(task_id~, comment_id~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "comment_id": @json.Json::number(comment_id.to_double()),
      })
    TaskClaimed(task_id~, attempt_id~, repo_path~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "attempt_id": @json.Json::string(attempt_id),
        "repo_path": @json.Json::string(repo_path),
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
    SessionLinked(task_id~, session_id~, url~, attempt_id~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "session_id": @json.Json::string(session_id),
        "url": @json.Json::string(url),
        "attempt_id": @json.Json::string(attempt_id),
      })
    SessionOutcome(task_id~, attempt_id~, session_ids~, outcome~, detail~) =>
      @json.Json::object({
        "task_id": @json.Json::string(task_id.to_string()),
        "attempt_id": @json.Json::string(attempt_id),
        "session_ids": @json.Json::array(session_ids.map(@json.Json::string)),
        "outcome": @json.Json::string(outcome),
        "detail": @json.Json::string(detail),
      })
  }
  @json.Json::object({
    "id": @json.Json::number(self.id.to_double()),
    "timestamp": @json.Json::number(self.timestamp.to_double()),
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
    Some(@json.Json::Number(n, ..)) => n.to_int64()
    _ => return None
  }
  let timestamp = match fields.get("timestamp") {
    Some(@json.Json::Number(n, ..)) => n.to_int64()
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
    "id": @json.Json::number(self.id.to_double()),
    "timestamp": @json.Json::number(self.timestamp.to_double()),
    "actor": @json.Json::string(self.actor),
    "type": @json.Json::string(self.kind),
    "data": self.data,
  })
}

///|
fn ids_json(ids : Array[Int64]) -> @json.Json {
  let items : Array[@json.Json] = []
  for id in ids {
    items.push(@json.Json::number(id.to_double()))
  }
  @json.Json::array(items)
}

///|
pub fn project_json(project : Project) -> @json.Json {
  @json.Json::object({
    "id": @json.Json::number(project.id.to_double()),
    "name": @json.Json::string(project.name),
  })
}

///|
pub fn repo_json(repo : Repo) -> @json.Json {
  @json.Json::object({
    "id": @json.Json::number(repo.id.to_double()),
    "path": @json.Json::string(repo.path),
    "project_ids": ids_json(repo.project_ids),
  })
}

///|
pub fn task_json(task : Task) -> @json.Json {
  let fields = {
    "id": @json.Json::string(task.id.to_string()),
    "project_id": @json.Json::number(task.project_id.to_double()),
    "repo_id": @json.Json::number(task.repo_id.to_double()),
    "title": @json.Json::string(task.title),
    "body": @json.Json::string(task.body),
    "status": @json.Json::string(task.status.to_string()),
    "status_detail": @json.Json::string(task.status_detail),
    "status_since": @json.Json::number(task.status_since.to_double()),
    "priority": @json.Json::string(task.priority.to_string()),
    "created_at": @json.Json::number(task.created_at.to_double()),
    "updated_at": @json.Json::number(task.updated_at.to_double()),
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
    "url": @json.Json::string(session.url),
    "state": @json.Json::string(session.state),
    "attempt_id": @json.Json::string(session.attempt_id),
    "created_at": @json.Json::number(session.created_at.to_double()),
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
    "id": @json.Json::number(comment.id.to_double()),
    "task_id": @json.Json::string(comment.task_id.to_string()),
    "actor": @json.Json::string(comment.actor),
    "message": @json.Json::string(comment.message),
    "created_at": @json.Json::number(comment.created_at.to_double()),
  }
  match comment.edited_at {
    Some(ts) => fields["edited_at"] = @json.Json::number(ts.to_double())
    None => ()
  }
  @json.Json::object(fields)
}

///|
pub fn activity_json(activity : Activity) -> @json.Json {
  let fields = {
    "id": @json.Json::number(activity.id.to_double()),
    "type": @json.Json::string(activity.kind),
    "actor": @json.Json::string(activity.actor),
    "timestamp": @json.Json::number(activity.timestamp.to_double()),
    "data": activity.data,
  }
  match activity.task_id {
    Some(id) => fields["task_id"] = @json.Json::string(id.to_string())
    None => ()
  }
  match activity.project_id {
    Some(id) => fields["project_id"] = @json.Json::number(id.to_double())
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
