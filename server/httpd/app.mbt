///|
/// Application service: maps typed commands to store operations and reports
/// dynamic service state alongside persisted queue settings.

///|
/// The snapshot before the first watcher tick. main's watcher starts with
/// `Error: "not yet polled"`, so the header shows the unknown state, not a
/// healthy service that simply has no data yet.
pub const NOT_YET_POLLED : String = "not yet polled"

///|
/// One observable service state, the port's counterpart of main's
/// `commands.Snapshot` plus the queue settings that ride with it. Two
/// snapshots are equal exactly when a dashboard would render them the same,
/// so the SSE feed emits one only when the values differ.
#derive(Eq, @debug.Debug)
pub(all) struct ServiceView {
  instance : String
  started_at : Int64
  revision : Int64
  occupied : Int32?
  watcher_error : String
  paused : Bool
  max_concurrency : Int32
}

///|
pub struct App {
  store : @store.Store
  instance : String
  /// When this process started serving, in epoch milliseconds. A reconnecting
  /// dashboard compares it with the value it last saw to tell a restart from a
  /// normal reconnect.
  started_at : Int64
  mut occupied : Int32?
  mut watcher_error : String
  /// Advances only when `occupied`/`watcher_error` change, like main's
  /// `Snapshot.Revision`.
  mut revision : Int64
  /// Advances whenever open streams should re-read the service state. It lets a
  /// stream notice a change that landed while it was writing, exactly as
  /// `event_generation` does for events.
  mut wake_generation : Int64
  /// Wakes open SSE streams when the service state changes, so a watcher tick
  /// reaches the dashboard immediately instead of at the next poll.
  changed : @cond_var.Cond
}

///|
pub fn App::new(store : @store.Store) -> App raise @protocol.AppError {
  {
    store,
    instance: store.database_id(),
    started_at: @store.Store::now(),
    occupied: None,
    watcher_error: NOT_YET_POLLED,
    revision: 0L,
    wake_generation: 0L,
    changed: @cond_var.Cond::Cond(),
  }
}

///|
pub fn App::execute(
  self : App,
  actor : String,
  command : @protocol.Command,
) -> @protocol.CommandResult raise @protocol.AppError {
  match command {
    @protocol.ProjectList => @protocol.Projects(self.store.list_projects())
    @protocol.ProjectCreate(name~) =>
      @protocol.Project(self.store.create_project(actor, name))
    @protocol.ProjectRename(id~, name~) =>
      @protocol.Project(self.store.rename_project(actor, id, name))
    @protocol.ProjectRemove(id~) => {
      self.store.delete_project(actor, id)
      @protocol.Ok
    }
    @protocol.RepoList(project_id~) =>
      @protocol.Repos(self.store.list_repos(project_id))
    @protocol.RepoAdd(path~, project_id~) =>
      @protocol.Repo(self.store.add_repo(actor, project_id, path))
    @protocol.RepoLink(repo_id~, project_id~) =>
      @protocol.Repo(self.store.link_repo(actor, repo_id, project_id))
    @protocol.RepoUnlink(repo_id~, project_id~) =>
      @protocol.Repo(self.store.unlink_repo(actor, repo_id, project_id))
    @protocol.RepoRemove(id~) => {
      self.store.remove_repo(actor, id)
      @protocol.Ok
    }
    @protocol.TaskList(project_id~, repo_id~, status~, priority~) =>
      @protocol.Tasks(
        self.store.list_tasks({ project_id, repo_id, status, priority, }),
      )
    @protocol.TaskCreate(
      project_id~,
      repo_id~,
      title~,
      body~,
      status~,
      priority~,
    ) => {
      let params : @store.CreateTaskParams = {
        project_id,
        repo_id,
        title,
        body,
        status,
        priority,
      }
      @protocol.Task(self.store.create_task(actor, params))
    }
    @protocol.TaskShow(id~) => @protocol.Detail(self.store.show(id))
    @protocol.TaskDelete(id~) => {
      self.store.delete_task(actor, id)
      @protocol.Ok
    }
    @protocol.TaskUpdate(
      id~,
      title~,
      body~,
      priority~,
      repo_id~,
      status~,
      message~,
    ) => {
      let patch : @store.TaskPatch = {
        title,
        body,
        priority,
        repo_id,
        status,
        message,
      }
      @protocol.Task(self.store.update_task(actor, id, patch))
    }
    @protocol.TaskBlock(id~, message~) =>
      @protocol.Task(self.store.block(actor, id, message))
    @protocol.TaskUnblock(id~, message~) =>
      @protocol.Task(self.store.unblock(actor, id, message))
    @protocol.TaskDepend(id~, blocker_id~, present~) => {
      self.store.set_dependency(actor, id, blocker_id, present)
      @protocol.Ok
    }
    @protocol.TaskComment(id~, message~) =>
      @protocol.CommentResult(self.store.comment(actor, id, message))
    @protocol.TaskCommentEdit(id~, comment_id~, message~) =>
      @protocol.CommentResult(
        self.store.edit_comment(actor, id, comment_id, message),
      )
    @protocol.TaskCommentRemove(id~, comment_id~) => {
      self.store.remove_comment(actor, id, comment_id)
      @protocol.Ok
    }
    @protocol.TaskReview(id~, approve~, message~) =>
      @protocol.Task(self.store.review(actor, id, approve, message))
    @protocol.ServiceStatus => @protocol.Status(self.service_view().to_status())
    @protocol.ServiceUpdate(paused~, max_concurrency~) => {
      let settings = self.store.update_queue_settings(
        actor,
        paused,
        max_concurrency,
      )
      // A pause or concurrency edit changes the header, so wake open streams
      // instead of waiting for the next watcher tick.
      self.notify_service()
      @protocol.Queue(settings)
    }
  }
}

///|
/// The whole observable service state: dynamic watcher state from the last
/// tick plus the persisted queue settings. This is what `service.status`
/// returns and what the SSE feed publishes as `service.changed`, so the header
/// never has to poll for it.
pub fn App::service_view(self : App) -> ServiceView raise @protocol.AppError {
  let settings = self.store.queue_settings()
  {
    instance: self.instance,
    started_at: self.started_at,
    revision: self.revision,
    occupied: self.occupied,
    watcher_error: self.watcher_error,
    paused: settings.paused,
    max_concurrency: settings.max_concurrency,
  }
}

///|
/// The RPC result for a service view. Used by `service.status` and by the
/// client to decode a `service.changed` frame.
pub fn ServiceView::to_status(self : ServiceView) -> @protocol.ServiceStatus {
  {
    running: true,
    paused: self.paused,
    max_concurrency: self.max_concurrency,
    occupied: self.occupied,
    watcher_error: self.watcher_error,
    instance: self.instance,
  }
}

///|
/// Publish one watcher tick: the slots in use and, when the tick could not
/// read OpenCode, why the count is unknown. `None` means watcher health is
/// unknown; zero is a known count of no slots in use. The revision advances
/// only on a real change (the watcher already suppresses identical ticks), and
/// only then are open streams woken.
pub fn App::set_runtime(
  self : App,
  occupied : Int32?,
  error : String,
  revision : Int64,
) -> Unit {
  if self.occupied == occupied && self.watcher_error == error {
    return
  }
  self.occupied = occupied
  self.watcher_error = error
  self.revision = revision
  self.wake_generation = self.wake_generation + 1L
  self.changed.broadcast()
}

///|
/// Wake open streams for a change that is not a watcher tick (a pause, a
/// concurrency edit). The revision is not bumped: main's cursor advances on
/// watcher state, and the queue settings themselves are read fresh per frame.
pub fn App::notify_service(self : App) -> Unit {
  self.wake_generation = self.wake_generation + 1L
  self.changed.broadcast()
}

///|
/// A counter that changes whenever the service state does. A stream reads it
/// before writing and compares afterwards, so a change that lands mid-write is
/// drained on the next iteration instead of waiting for the next wakeup.
pub fn App::service_generation(self : App) -> Int64 {
  self.wake_generation
}

///|
/// Wait until the service state changes after `seen` (the generation read
/// before the caller's last emit). As with the event feed, the re-check inside
/// the waiter closes the race between a change and the wait.
pub async fn App::wait_service_change_after(
  self : App,
  seen : Int64,
) -> Unit noraise {
  while self.service_generation() == seen {
    self.changed.wait()
  }
}
