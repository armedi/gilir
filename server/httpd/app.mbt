///|
/// Application service: maps typed commands to store operations.

///|
pub struct App {
  store : @store.Store
  instance : String
}

///|
/// `instance` is what `service.status` reports as this process's identity: the
/// managed worker's per-launch token, or empty for a foreground `serve`, which
/// nothing identifies by instance.
pub fn App::new(store : @store.Store, instance? : String = "") -> App {
  { store, instance, }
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
    @protocol.RepoGetSettings(repo_id~) =>
      @protocol.Settings(self.store.repo_settings(repo_id))
    @protocol.RepoUpdateSettings(repo_id~, patch~) => {
      self.store.update_repo_settings(actor, repo_id, patch)
      @protocol.Ok
    }
    @protocol.TaskList(
      project_id~,
      repo_id~,
      statuses~,
      include_all~,
      ready~,
      priority~,
      search~,
      limit~,
    ) => {
      let query : @domain.TaskListQuery = {
        project_id,
        repo_id,
        statuses,
        include_all,
        ready,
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
    @protocol.TaskClaim(id~, session_id~, worktree~, url~) =>
      @protocol.Detail(
        self.store.claim_task(actor, id, session_id~, worktree~, url~),
      )
    @protocol.TaskSessionAdd(id~, session_id~, worktree~, url~) =>
      @protocol.Session(
        self.store.add_session(actor, id, session_id~, worktree~, url~),
      )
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
    @protocol.ServiceStatus =>
      @protocol.Status({ running: true, instance: self.instance, })
  }
}
