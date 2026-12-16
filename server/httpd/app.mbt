///|
/// Application service: maps typed commands to store operations and reports
/// dynamic service state alongside persisted queue settings.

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
  /// Wakes open SSE streams when the service state changes, so a watcher tick
  /// reaches the dashboard immediately instead of at the next poll.
  changed : @cond_var.Cond
}

///|
/// `instance` is what `service.status` reports as this process's identity: the
/// managed worker's per-launch token, or empty for a foreground `serve`, which
/// nothing identifies by instance.
pub fn App::new(
  store : @store.Store,
  instance? : String = "",
) -> App {
  {
    store,
    instance,
    started_at: @store.Store::now(),
    occupied: None,
    watcher_error: @protocol.NOT_YET_POLLED,
    revision: 0L,
    changed: @cond_var.Cond::Cond(),
  }
}

///|
pub async fn App::execute(
  self : App,
  actor : String,
  command : @protocol.Command,
) -> @protocol.CommandResult raise @protocol.AppError {
  match command {
    @protocol.ProjectList => @protocol.Projects(self.store.list_projects())
    @protocol.ProjectCreate(name~) => {
      // The command layer rejects a blank name with its own short wording, so
      // the RPC text stays `name is required` as on main.
      if @store.trim_unicode_space(name).length() == 0 {
        raise @protocol.Invalid("name is required")
      }
      @protocol.Project(self.store.create_project(actor, name))
    }
    @protocol.ProjectRename(id~, name~) => {
      if @store.trim_unicode_space(name).length() == 0 {
        raise @protocol.Invalid("name is required")
      }
      @protocol.Project(self.store.rename_project(actor, id, name))
    }
    @protocol.ProjectRemove(id~) => {
      self.store.delete_project(actor, id)
      @protocol.Ok
    }
    @protocol.RepoList(project_id~) =>
      @protocol.Repos(self.store.list_repos(project_id))
    @protocol.RepoAdd(path~, project_id~) => {
      if @store.trim_unicode_space(path).length() == 0 {
        raise @protocol.Invalid("path is required")
      }
      @protocol.Repo(self.store.add_repo(actor, project_id, path))
    }
    @protocol.RepoLink(repo_id~, project_id~) =>
      @protocol.Repo(self.store.link_repo(actor, repo_id, project_id))
    @protocol.RepoUnlink(repo_id~, project_id~) =>
      @protocol.Repo(self.store.unlink_repo(actor, repo_id, project_id))
    @protocol.RepoRemove(id~) => {
      self.store.remove_repo(actor, id)
      @protocol.Ok
    }
    @protocol.TaskList(
      project_id~,
      repo_id~,
      statuses~,
      include_all~,
      priority~,
      search~,
      limit~,
    ) => {
      let query : @domain.TaskListQuery = {
        project_id,
        repo_id,
        statuses,
        include_all,
        priority,
        search,
        limit,
      }
      @protocol.TaskSummaries(self.store.list_task_summaries(query))
    }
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
    // Changing queue settings appends activity in the same transaction, which
    // already wakes every stream. No-op writes wake neither signal.
    @protocol.ServiceUpdate(paused~, max_concurrency~) =>
      @protocol.Queue(self.store.update_queue_settings(actor, paused, max_concurrency))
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
  self.changed.broadcast()
}

///|
/// A counter that changes whenever the service state does. A stream reads it
/// before writing and compares afterwards, so a change that lands mid-write is
/// drained on the next iteration instead of waiting for the next wakeup.
pub fn App::service_generation(self : App) -> Int64 {
  self.revision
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
