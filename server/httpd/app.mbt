///|
/// Application service: maps typed commands to store operations and reports
/// dynamic service state alongside persisted queue settings.
using @domain {type TaskStatus, type StatusFilter}

///|
pub struct App {
  store : @store.Store
  instance : String
  started_at : Int64
  mut active_parents : Int32?
  mut occupied : Int32?
  mut watcher_error : String
}

///|
pub fn App::new(store : @store.Store) -> App raise @protocol.AppError {
  {
    store,
    instance: store.database_id(),
    started_at: @store.Store::now(),
    active_parents: None,
    occupied: None,
    watcher_error: "",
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
    @protocol.ServiceStatus => {
      let settings = self.store.queue_settings()
      @protocol.Status({
        running: true,
        paused: settings.paused,
        max_concurrency: settings.max_concurrency,
        active_parents: self.active_parents,
        occupied: self.occupied,
        watcher_error: self.watcher_error,
        instance: self.instance,
      })
    }
    @protocol.ServiceUpdate(paused~, max_concurrency~) =>
      @protocol.Queue(
        self.store.update_queue_settings(actor, paused, max_concurrency),
      )
  }
}

///|
/// Recompute the dynamic counters reported by `service.status`.
pub fn App::refresh_runtime(self : App) -> Unit raise @protocol.AppError {
  let attempts = self.store.list_open_attempts()
  let mut occupied = 0
  for attempt in attempts {
    if attempt.task_status.holds_slot() {
      occupied = occupied + 1
    } else if attempt.task_status == @domain.InProgress(@domain.Starting) &&
      attempt.prompt_claimed {
      occupied = occupied + 1
    }
  }
  self.occupied = Some(occupied)
  self.active_parents = None
}

///|
pub fn App::set_watcher_error(self : App, message : String) -> Unit {
  self.watcher_error = message
}
