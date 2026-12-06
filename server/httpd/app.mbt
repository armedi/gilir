///|
/// Application service: maps typed commands to store operations and reports
/// dynamic service state alongside persisted queue settings.

///|
pub struct App {
  store : @store.Store
  instance : String
  started_at : Int64
  mut occupied : Int32?
  mut watcher_error : String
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
/// Publish one watcher tick for `service.status`: the slots in use and, when
/// the tick could not read OpenCode, why the count is unknown. `None` means
/// watcher health is unknown; zero is a known count of no slots in use.
pub fn App::set_runtime(self : App, occupied : Int32?, error : String) -> Unit {
  self.occupied = occupied
  self.watcher_error = error
}
