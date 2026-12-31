///|
/// The management screen's state: the add-repository form, the new-project
/// form, and one transient state per repository row and per project row.
///
/// Everything lives in `Model` and changes only through `update`, so every rule
/// below is testable without a browser. Rabbita has no signals, so main's
/// component-local signals become keyed maps: `repo_rows[id]` is that row's
/// `busy`/`error`/`confirming`/`linkChoice`, and a missing key is the idle
/// state. Keying matters because a list of N rows each has its own confirm and
/// link-choice state, and a poll re-render must not shuffle it.
///
/// Port-only note: main holds these in `createSignal` inside each row
/// component and throws them away when the row unmounts. The port prunes the
/// map on every list load for the same effect (see `Model::prune_manage_rows`).

///|
/// How far a list request has got. `Ready` never goes back to `Pending` on a
/// later poll: main only shows a loading line when it has no rows yet, and a
/// 5 s poll flipping the state would flicker the empty state in and out.
#derive(Eq, @debug.Debug)
pub(all) enum ListLoad {
  Pending
  Ready
  Failed
}

///|
/// What a row is doing. A busy row ignores every new action, matching main's
/// `if (busy() !== null) return` guards.
#derive(Eq, @debug.Debug)
pub(all) enum RowBusy {
  /// `repo.link` in flight.
  Linking
  /// `repo.unlink` in flight, carrying the project being detached.
  Unlinking(Int64)
  /// `repo.remove` or `project.remove` in flight.
  Removing
  /// `project.rename` in flight.
  Renaming
}

///|
/// The add-repository form. `project` is the `<select>` value: the empty string
/// is main's "Auto-create from repository name".
#derive(Eq, @debug.Debug)
pub(all) struct AddRepoForm {
  path : String
  project : String
  busy : Bool
  error : String
}

///|
pub fn empty_add_repo_form() -> AddRepoForm {
  { path: "", project: "", busy: false, error: "" }
}

///|
/// The create-project form. `open` is the card header's toggle; main keeps it
/// component-local, but a poll must not close a form the user is typing in, so
/// it lives here.
#derive(Eq, @debug.Debug)
pub(all) struct NewProjectForm {
  open : Bool
  name : String
  busy : Bool
  error : String
}

///|
pub fn empty_new_project_form() -> NewProjectForm {
  { open: false, name: "", busy: false, error: "" }
}

///|
/// One repository row's transient state.
#derive(Eq, @debug.Debug)
pub(all) struct RepoRowState {
  busy : RowBusy?
  error : String
  confirming : Bool
  /// The `Link to project…` select's value, as a string like every other select.
  link_choice : String
}

///|
pub fn idle_repo_row() -> RepoRowState {
  { busy: None, error: "", confirming: false, link_choice: "" }
}

///|
/// One env file row in the dashboard editor.
#derive(Eq, @debug.Debug)
pub(all) struct RepoEnvDraft {
  path : String
  content : String
}

///|
/// The single active repository-settings editor. Kept independent of
/// repository rows so a list poll cannot clear an in-progress save. The
/// `loaded_*` fields hold the last known server settings, which a save is
/// compared with.
#derive(Eq, @debug.Debug)
pub(all) struct RepoSettingsEditor {
  repo_id : Int64
  seq : Int32
  loading : Bool
  saving : Bool
  loaded : Bool
  error : String
  setup : String
  cpu : String
  memory : String
  disk : String
  env_files : Array[RepoEnvDraft]
  loaded_setup : String
  loaded_cpu : String
  loaded_memory : String
  loaded_disk : String
  loaded_env_files : Array[RepoEnvDraft]
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum MinimumField {
  Cpu
  Memory
  Disk
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum RepoSettingsMsg {
  Open(Int64)
  Loaded(Int64, Int32, RepoSettings)
  LoadFailed(Int64, Int32, String)
  SetupChanged(String)
  MinimumChanged(MinimumField, String)
  FileAdded
  FilePathChanged(Int, String)
  FileContentChanged(Int, String)
  FileRemoved(Int)
  Save
  Saved(Int64, Int32)
  SaveFailed(Int64, Int32, String)
  Close
}

///|
/// One project row's transient state.
#derive(Eq, @debug.Debug)
pub(all) struct ProjectRowState {
  busy : RowBusy?
  error : String
  editing : Bool
  draft : String
  confirming : Bool
}

///|
pub fn idle_project_row() -> ProjectRowState {
  {
    busy: None,
    error: "",
    editing: false,
    draft: "",
    confirming: false,
  }
}

///|
/// Messages for the add-repository form. Names avoid the `Msg` constructors
/// they would otherwise shadow (`Failed`, `Created`), so a reader never has to
/// guess which enum a bare name belongs to.
#derive(Eq, @debug.Debug)
pub(all) enum AddRepoMsg {
  /// The card header's toggle, or a link into `/projects/repos/new`.
  Toggled(Bool)
  PathChanged(String)
  ProjectChanged(String)
  Submitted
  /// `repo.add` succeeded; the reply is not needed, only the reload is.
  Added
  AddFailed(String)
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum NewProjectMsg {
  Toggled(Bool)
  NameChanged(String)
  Submitted
  CreateOk
  CreateFailed(String)
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum RepoRowMsg {
  LinkChoiceChanged(String)
  LinkSubmitted
  /// The chip's × button.
  UnlinkRequested(Int64)
  RemoveAsked
  RemoveCancelled
  RemoveConfirmed
  /// The command finished; reload the list and keep the row busy until it
  /// lands.
  Done
  RowFailed(String)
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum ProjectRowMsg {
  RenameStarted
  DraftChanged(String)
  RenameCancelled
  RenameSubmitted
  RemoveAsked
  RemoveCancelled
  RemoveConfirmed
  Done
  RowFailed(String)
}

///|
/// main's `Enter a local repository path.`
pub const ADD_REPO_PATH_REQUIRED : String = "Enter a local repository path."

///|
/// main's `Enter a project name.`
pub const PROJECT_NAME_REQUIRED : String = "Enter a project name."

///|
fn trim(text : String) -> String {
  text.trim().to_owned()
}

///|
/// The draft payload for the add-repository form. Both fields are stored
/// untrimmed, exactly as the inputs hold them; an entirely empty form clears
/// the draft rather than storing `{path:"",project_id:""}`.
pub fn persist_add_repo_draft(
  store : DraftStore,
  form : AddRepoForm,
) -> Unit {
  let key = add_repo_draft_key()
  if form.path.length() == 0 && form.project.length() == 0 {
    store.clear_draft(key)
  } else {
    store.save_draft(key, AddRepoDraft::{ path: form.path, project_id: form.project }.to_json())
  }
}

///|
/// Restore the add-repository draft. A corrupt or absent draft reads as an empty
/// form, matching main's per-field `typeof` checks.
pub fn restore_add_repo_form(store : DraftStore) -> AddRepoForm {
  restore_add_repo_form_keeping(store, busy=false)
}

///|
/// Restore the draft but keep an in-flight submit: pressing Back mid-request
/// must not re-enable Submit and allow a duplicate `repo.add`.
pub fn restore_add_repo_form_keeping(
  store : DraftStore,
  busy~ : Bool,
) -> AddRepoForm {
  let draft = match store.load_draft(add_repo_draft_key()) {
    Some(value) => AddRepoDraft::from_json(value)
    None => AddRepoDraft::{ path: "", project_id: "" }
  }
  { path: draft.path, project: draft.project_id, busy, error: "" }
}

///|
/// The project name draft is a bare JSON string, so an empty name clears it.
pub fn persist_new_project_draft(
  store : DraftStore,
  name : String,
) -> Unit {
  let key = new_project_draft_key()
  if name.length() == 0 {
    store.clear_draft(key)
  } else {
    store.save_text(key, name)
  }
}

///|
pub fn restore_new_project_name(store : DraftStore) -> String {
  store.load_text(new_project_draft_key()).unwrap_or("")
}

///|
/// main's `repoProjectIds`: the ids a repository is linked to. The port's
/// `Repo.project_ids` is already normalised, so this is only a guard against a
/// hand-built value.
pub fn repo_project_ids(project_ids : Array[Int64]) -> Array[Int64] {
  project_ids
}

///|
/// main's `repoLinkedTo`.
pub fn repo_linked_to(repo : Repo, project_id : Int64) -> Bool {
  repo.project_ids.contains(project_id)
}

///|
/// main's `repoProjectIds(repo).length <= 1`: a repository linked to one project
/// (or, defensively, none) cannot lose its last link.
pub fn sole_project(repo : Repo) -> Bool {
  repo.project_ids.length() <= 1
}

///|
/// The projects a repository is not yet linked to, in list order: main's
/// `availableProjects`.
pub fn available_projects(
  repo : Repo,
  projects : Array[Project],
) -> Array[Project] {
  projects.filter(fn(project) { !repo_linked_to(repo, project.id) })
}

///|
/// Find one repository by id. `Array` has no `find_first` here, and a `for`
/// loop keeps the lookup obvious.
pub fn find_repo(repos : Array[Repo], id : Int64) -> Repo? {
  for repo in repos {
    if repo.id == id {
      return Some(repo)
    }
  }
  None
}

///|
pub fn find_project(projects : Array[Project], id : Int64) -> Project? {
  for project in projects {
    if project.id == id {
      return Some(project)
    }
  }
  None
}

///|
/// The display name for a linked project id: its name, or main's
/// `Project #<id>` fallback when the project list has not caught up.
pub fn project_display_name(
  projects : Array[Project],
  project_id : Int64,
) -> String {
  for project in projects {
    if project.id == project_id {
      return project.name
    }
  }
  "Project #" + project_id.to_string()
}

///|
/// The text under the chips when the repository has only one project. Main picks
/// between two sentences: with somewhere else to link, the fix is to link first;
/// with nowhere to link, the repository is simply pinned.
pub fn unlink_hint(has_available : Bool) -> String {
  if has_available {
    "Link another project before unlinking this one."
  } else {
    "Must stay linked to at least one project."
  }
}

///|
/// The count of repositories linked to each project, for the Projects card
/// metric.
pub fn repos_per_project(repos : Array[Repo]) -> Map[Int64, Int] {
  let counts : Map[Int64, Int] = Map([])
  for repo in repos {
    for project_id in repo.project_ids {
      counts[project_id] = counts.get(project_id).unwrap_or(0) + 1
    }
  }
  counts
}

///|
///|
/// main's `taskCountFor`: tasks per project, ignoring tasks with no project.
/// The counts come from `model.project_tasks`, the unfiltered `task.list` the
/// screen fetches for itself, because the queue's own list is filtered
/// server-side (GILIR-31) and a metric must not follow a filter.
pub fn tasks_per_project(tasks : Array[QueueTask]) -> Map[Int64, Int] {
  let counts : Map[Int64, Int] = Map([])
  for task in tasks {
    match task.project_id {
      Some(project_id) =>
        counts[project_id] = counts.get(project_id).unwrap_or(0) + 1
      None => ()
    }
  }
  counts
}

///|
/// Pluralise main-style: `1 repository`, `2 repositories`.
pub fn count_label(count : Int, singular : String, plural : String) -> String {
  count.to_string() + " " + (if count == 1 { singular } else { plural })
}

///|
/// Read a row's state, defaulting to idle.
pub fn Model::repo_row(self : Model, id : Int64) -> RepoRowState {
  match self.repo_rows.get(id) {
    Some(state) => state
    None => idle_repo_row()
  }
}

///|
pub fn Model::project_row(self : Model, id : Int64) -> ProjectRowState {
  match self.project_rows.get(id) {
    Some(state) => state
    None => idle_project_row()
  }
}

///|
/// Apply a change to one repository row. The key is removed when the result is
/// idle, so a late `Done` for a row that a poll already pruned cannot
/// resurrect it as a live busy row.
pub fn Model::with_repo_row(
  self : Model,
  id : Int64,
  f : (RepoRowState) -> RepoRowState,
) -> Model {
  let rows = self.repo_rows.copy()
  let next = f(self.repo_row(id))
  if next == idle_repo_row() {
    let _ = rows.remove(id)
  } else {
    rows[id] = next
  }
  { ..self, repo_rows: rows }
}

///|
pub fn Model::with_project_row(
  self : Model,
  id : Int64,
  f : (ProjectRowState) -> ProjectRowState,
) -> Model {
  let rows = self.project_rows.copy()
  let next = f(self.project_row(id))
  if next == idle_project_row() {
    let _ = rows.remove(id)
  } else {
    rows[id] = next
  }
  { ..self, project_rows: rows }
}

///|
/// Drop row state for rows that are gone, and clear a link choice that is no
/// longer available. Main gets the first for free (a keyed `<For>` unmounts the
/// row) and the second from a `createEffect` on the available list.
pub fn Model::prune_manage_rows(self : Model) -> Model {
  let repo_rows : Map[Int64, RepoRowState] = Map([])
  for repo in self.repos {
    let state = self.repo_row(repo.id)
    // A choice that is no longer on offer would submit a link that is already
    // there, so main resets it to the placeholder.
    let available = available_projects(repo, self.projects)
    let keep_choice = state.link_choice.length() > 0 &&
      available.any(fn(project) { project.id.to_string() == state.link_choice })
    let next = {
      ..state,
      link_choice: if keep_choice { state.link_choice } else { "" },
    }
    if next != idle_repo_row() {
      repo_rows[repo.id] = next
    }
  }
  let project_rows : Map[Int64, ProjectRowState] = Map([])
  for project in self.projects {
    let state = self.project_row(project.id)
    if state != idle_project_row() {
      project_rows[project.id] = state
    }
  }
  let settings_editor = match self.settings_editor {
    Some(editor) =>
      if self.repos.any(fn(repo) { repo.id == editor.repo_id }) {
        Some(editor)
      } else {
        None
      }
    None => None
  }
  { ..self, repo_rows, project_rows, settings_editor }
}

///|
/// Bring every management row to a settled state after its command and reload.
/// `done` is whatever the row's own `Done` means: main clears the link choice
/// after a link and closes the confirm strip after a remove.
pub fn settled_repo_row(state : RepoRowState) -> RepoRowState {
  let link_choice = match state.busy {
    Some(Linking) => ""
    _ => state.link_choice
  }
  let confirming = match state.busy {
    Some(Removing) => false
    _ => state.confirming
  }
  { busy: None, error: state.error, link_choice, confirming }
}

///|
pub fn settled_project_row(state : ProjectRowState) -> ProjectRowState {
  match state.busy {
    Some(Renaming) => { ..state, busy: None, editing: false, draft: "" }
    Some(Removing) => { ..state, busy: None, confirming: false }
    _ => { ..state, busy: None }
  }
}

///|
/// True when the row was mid-rename, so the settle can hand focus back to its
/// Rename button the way main's `createEffect` does.
pub fn was_renaming(state : ProjectRowState) -> Bool {
  state.busy == Some(Renaming)
}

///|
/// Push the add-repository form as a forward destination that remembers it was
/// opened from the management screen. Main does the same so closing the form
/// pops back to `/projects` instead of stacking a second `/projects` entry.
pub fn push_add_repo_cmd(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(scheduler) {
    history_push_from_projects("/projects/repos/new")
    scheduler.add(emit(UrlChanged(current_path())))
  })
}

///|
/// Close the add-repository form the way main's `setAddingRepo(false)` does:
/// pop the entry when this form was opened from the management screen, otherwise
/// replace it with `/projects` so a direct load does not leave the app with no
/// history entry of its own.
pub fn close_add_repo_cmd(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(scheduler) {
    if history_from_projects() {
      history_back()
    } else {
      history_go("/projects", true)
      scheduler.add(emit(UrlChanged(current_path())))
    }
  })
}

///|
/// Focus the add-repository path input after the form mounts: entering the
/// route, and the first run once the empty repo list has rendered the form.
pub fn focus_add_repo_path_cmd() -> @cmd.Cmd {
  manage_focus_cmd("[data-add-repo-path]")
}

///|
/// Focus a selector once the tree that mounts it has rendered.
fn manage_focus_cmd(selector : String) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(_scheduler) { focus_selector(selector) }, kind=@cmd.after_render)
}

///|
fn focus_and_select_cmd(selector : String) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(_scheduler) { focus_select_selector(selector) }, kind=@cmd.after_render)
}

///|
/// `data-*` selectors carry the row id, so N rows each get a unique target that
/// survives a re-render.
fn selector_for(attribute : String, id : Int64) -> String {
  "[" + attribute + "=\"" + id.to_string() + "\"]"
}

///|
/// The add-repository form's update rules, from main's `AddRepoForm`.
pub fn update_add_repo(
  model : Model,
  msg : AddRepoMsg,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  match msg {
    Toggled(open) =>
      if open {
        (model, push_add_repo_cmd(emit))
      } else {
        (model, close_add_repo_cmd(emit))
      }
    PathChanged(value) => {
      // A busy form is disabled; accepting an edit here would let `Added` wipe
      // text the user never saw submitted.
      if model.add_repo.busy {
        (model, @rabbita.none)
      } else {
        let form = { ..model.add_repo, path: value, error: "" }
        persist_add_repo_draft(model.store, form)
        ({ ..model, add_repo: form }, @rabbita.none)
      }
    }
    ProjectChanged(value) => {
      if model.add_repo.busy {
        (model, @rabbita.none)
      } else {
        let form = { ..model.add_repo, project: value, error: "" }
        persist_add_repo_draft(model.store, form)
        ({ ..model, add_repo: form }, @rabbita.none)
      }
    }
    Submitted => {
      let form = model.add_repo
      if form.busy {
        (model, @rabbita.none)
      } else {
        let path = trim(form.path)
        if path.length() == 0 {
          (
            { ..model, add_repo: { ..form, error: ADD_REPO_PATH_REQUIRED } },
            manage_focus_cmd("[data-add-repo-path]"),
          )
        } else {
          let args = if form.project.length() > 0 {
            match (@string.parse_int64(form.project) catch { _ => -1L }) {
              id if id > 0L =>
                @json.Json::object({
                  "path": @json.Json::string(path),
                  "project_id": @json.Json::number(id.to_double()),
                })
              _ => @json.Json::object({ "path": @json.Json::string(path) })
            }
          } else {
            @json.Json::object({ "path": @json.Json::string(path) })
          }
          (
            { ..model, add_repo: { ..form, busy: true, error: "" } },
            rpc_cmd(
              "repo.add",
              args,
              fn(result) {
                match result {
                  Ok(_) => emit(AddRepo(Added))
                  Err(error) => emit(AddRepo(AddFailed(error.message)))
                }
              },
            ),
          )
        }
      }
    }
    Added => {
      // The form is cleared and keeps its busy state until the reload settles,
      // so the old row cannot flash back with a stale list.
      let store = model.store
      store.clear_draft(add_repo_draft_key())
      let form = empty_add_repo_form()
      let cleared = { ..model, add_repo: { ..form, busy: true } }
      let reload = reload_lists(emit, repos=true, projects=true)
      if model.route == AddRepo {
        (cleared, @rabbita.batch([close_add_repo_cmd(emit), reload]))
      } else {
        (cleared, reload)
      }
    }
    AddFailed(message) =>
      (
        {
          ..model,
          add_repo: {
            ..model.add_repo,
            busy: false,
            error: error_text(message),
          },
        },
        @rabbita.none,
      )
  }
}

///|
/// The create-project form's update rules, from main's `ProjectForm`.
pub fn update_new_project(
  model : Model,
  msg : NewProjectMsg,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  match msg {
    Toggled(open) => {
      let form = { ..model.new_project, open, error: "" }
      (
        { ..model, new_project: form },
        if open {
          manage_focus_cmd("[data-new-project-name]")
        } else {
          @rabbita.none
        },
      )
    }
    NameChanged(value) => {
      if model.new_project.busy {
        (model, @rabbita.none)
      } else {
        let form = { ..model.new_project, name: value, error: "" }
        persist_new_project_draft(model.store, value)
        ({ ..model, new_project: form }, @rabbita.none)
      }
    }
    Submitted => {
      let form = model.new_project
      if form.busy {
        (model, @rabbita.none)
      } else {
        let name = trim(form.name)
        if name.length() == 0 {
          (
            { ..model, new_project: { ..form, error: PROJECT_NAME_REQUIRED } },
            manage_focus_cmd("[data-new-project-name]"),
          )
        } else {
          (
            { ..model, new_project: { ..form, busy: true, error: "" } },
            rpc_cmd(
              "project.create",
              @json.Json::object({ "name": @json.Json::string(name) }),
              fn(result) {
                match result {
                  Ok(_) => emit(NewProject(CreateOk))
                  Err(error) => emit(NewProject(CreateFailed(error.message)))
                }
              },
            ),
          )
        }
      }
    }
    CreateOk => {
      model.store.clear_draft(new_project_draft_key())
      let cleared = {
        ..model,
        new_project: { ..empty_new_project_form(), busy: true },
      }
      (cleared, reload_lists(emit, projects=true))
    }
    CreateFailed(message) =>
      (
        {
          ..model,
          new_project: {
            ..model.new_project,
            busy: false,
            error: error_text(message),
          },
        },
        @rabbita.none,
      )
  }
}

///|
/// One repository row's update rules, from main's `RepoRow`.
pub fn update_repo_row(
  model : Model,
  id : Int64,
  msg : RepoRowMsg,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  let state = model.repo_row(id)
  // A busy row ignores every action, matching main's early return.
  let busy = state.busy is Some(_)
  match msg {
    LinkChoiceChanged(value) =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_repo_row(id, fn(row) {
            { ..row, link_choice: value, error: "" }
          }),
          @rabbita.none,
        )
      }
    LinkSubmitted =>
      if busy || state.link_choice.length() == 0 {
        (model, @rabbita.none)
      } else {
        match (@string.parse_int64(state.link_choice) catch { _ => -1L }) {
          project_id if project_id <= 0L => (model, @rabbita.none)
          project_id =>
            (
              model.with_repo_row(id, fn(row) {
                { ..row, busy: Some(Linking), error: "" }
              }),
              rpc_cmd(
                "repo.link",
                @json.Json::object({
                  "repo_id": @json.Json::number(id.to_double()),
                  "project_id": @json.Json::number(project_id.to_double()),
                }),
                fn(result) {
                  match result {
                    Ok(_) =>
                      emit(
                        RepoRow(
                          id,
                          Done,
                        ),
                      )
                    Err(error) => emit(RepoRow(id, RowFailed(error.message)))
                  }
                },
              ),
            )
        }
      }
    UnlinkRequested(project_id) => {
      let repo = find_repo(model.repos, id)
      let sole = match repo {
        Some(repo) => sole_project(repo)
        None => true
      }
      if busy || sole {
        (model, @rabbita.none)
      } else {
        (
          model.with_repo_row(id, fn(row) {
            { ..row, busy: Some(Unlinking(project_id)), error: "" }
          }),
          rpc_cmd(
            "repo.unlink",
            @json.Json::object({
              "repo_id": @json.Json::number(id.to_double()),
              "project_id": @json.Json::number(project_id.to_double()),
            }),
            fn(result) {
              match result {
                Ok(_) => emit(RepoRow(id, Done))
                Err(error) => emit(RepoRow(id, RowFailed(error.message)))
              }
            },
          ),
        )
      }
    }
    RemoveAsked =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_repo_row(id, fn(row) {
            { ..row, confirming: true, error: "" }
          }),
          manage_focus_cmd(selector_for("data-repo-confirm", id)),
        )
      }
    RemoveCancelled =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_repo_row(id, fn(row) {
            { ..row, confirming: false, error: "" }
          }),
          manage_focus_cmd(selector_for("data-repo-remove", id)),
        )
      }
    RemoveConfirmed =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_repo_row(id, fn(row) {
            { ..row, busy: Some(Removing), error: "" }
          }),
          rpc_cmd(
            "repo.remove",
            @json.Json::object({ "id": @json.Json::number(id.to_double()) }),
            fn(result) {
              match result {
                Ok(_) => emit(RepoRow(id, Done))
                Err(error) => emit(RepoRow(id, RowFailed(error.message)))
              }
            },
          ),
        )
      }
    Done =>
      // The command succeeded but the row keeps its busy state until the reload
      // lands, so a removed repo cannot flash back as removable. `ReposLoaded`
      // settles it.
      (model, reload_lists(emit, repos=true))
    RowFailed(message) =>
      (
        model.with_repo_row(id, fn(row) {
          { ..row, busy: None, error: error_text(message) }
        }),
        @rabbita.none,
      )
  }
}

///|
/// One project row's update rules, from main's `ProjectRow`.
pub fn update_project_row(
  model : Model,
  id : Int64,
  msg : ProjectRowMsg,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  let state = model.project_row(id)
  let busy = state.busy is Some(_)
  let current_name = match find_project(model.projects, id) {
    Some(project) => project.name
    None => ""
  }
  match msg {
    RenameStarted =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_project_row(id, fn(row) {
            {
              ..row,
              editing: true,
              draft: current_name,
              confirming: false,
              error: "",
            }
          }),
          focus_and_select_cmd(selector_for("data-rename-input", id)),
        )
      }
    DraftChanged(value) =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_project_row(id, fn(row) {
            { ..row, draft: value, error: "" }
          }),
          @rabbita.none,
        )
      }
    RenameCancelled =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_project_row(id, fn(row) {
            { ..row, editing: false, draft: "", error: "" }
          }),
          manage_focus_cmd(selector_for("data-project-rename", id)),
        )
      }
    RenameSubmitted => {
      let next = trim(state.draft)
      if busy {
        (model, @rabbita.none)
      } else if next.length() == 0 {
        (
          model.with_project_row(id, fn(row) {
            { ..row, error: PROJECT_NAME_REQUIRED }
          }),
          manage_focus_cmd(selector_for("data-rename-input", id)),
        )
      } else if next == current_name {
        // main cancels instead of sending a no-op rename.
        (
          model.with_project_row(id, fn(row) {
            { ..row, editing: false, draft: "", error: "" }
          }),
          manage_focus_cmd(selector_for("data-project-rename", id)),
        )
      } else {
        (
          model.with_project_row(id, fn(row) {
            { ..row, busy: Some(Renaming), error: "" }
          }),
          rpc_cmd(
            "project.rename",
            @json.Json::object({
              "id": @json.Json::number(id.to_double()),
              "name": @json.Json::string(next),
            }),
            fn(result) {
              match result {
                Ok(_) => emit(ProjectRow(id, Done))
                Err(error) => emit(ProjectRow(id, RowFailed(error.message)))
              }
            },
          ),
        )
      }
    }
    RemoveAsked =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_project_row(id, fn(row) {
            {
              ..row,
              editing: false,
              draft: "",
              confirming: true,
              error: "",
            }
          }),
          manage_focus_cmd(selector_for("data-project-confirm", id)),
        )
      }
    RemoveCancelled =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_project_row(id, fn(row) {
            { ..row, confirming: false, error: "" }
          }),
          manage_focus_cmd(selector_for("data-project-remove", id)),
        )
      }
    RemoveConfirmed =>
      if busy {
        (model, @rabbita.none)
      } else {
        (
          model.with_project_row(id, fn(row) {
            { ..row, busy: Some(Removing), error: "" }
          }),
          rpc_cmd(
            "project.remove",
            @json.Json::object({ "id": @json.Json::number(id.to_double()) }),
            fn(result) {
              match result {
                Ok(_) => emit(ProjectRow(id, Done))
                Err(error) => emit(ProjectRow(id, RowFailed(error.message)))
              }
            },
          ),
        )
      }
    Done =>
      // A removed project can own repository links, so reload both lists.
      // `ProjectsLoaded` settles the row.
      (model, reload_lists(emit, repos=true, projects=true))
    RowFailed(message) =>
      (
        model.with_project_row(id, fn(row) {
          { ..row, busy: None, error: error_text(message) }
        }),
        @rabbita.none,
      )
  }
}

///|
pub fn empty_repo_settings_editor(
  repo_id : Int64,
  seq : Int32,
) -> RepoSettingsEditor {
  {
    repo_id,
    seq,
    loading: true,
    saving: false,
    loaded: false,
    error: "",
    setup: "",
    cpu: "",
    memory: "",
    disk: "",
    env_files: [],
    loaded_setup: "",
    loaded_cpu: "",
    loaded_memory: "",
    loaded_disk: "",
    loaded_env_files: [],
  }
}

///|
fn format_minimum(value : Double?) -> String {
  match value {
    None => ""
    Some(number) => @json.Json::number(number).stringify()
  }
}

///|
/// Replace the editor's fields with the server's settings, keeping its request
/// identity and clearing loading/error state.
pub fn editor_from_settings(
  editor : RepoSettingsEditor,
  settings : RepoSettings,
) -> RepoSettingsEditor {
  let drafts : Array[RepoEnvDraft] = []
  for file in settings.env_files {
    drafts.push({ path: file.path, content: file.content })
  }
  let editor = {
    ..editor,
    loading: false,
    loaded: true,
    error: "",
    setup: settings.setup,
    cpu: format_minimum(settings.cpu),
    memory: format_minimum(settings.memory),
    disk: format_minimum(settings.disk),
    env_files: drafts,
  }
  editor.with_loaded_fields()
}

///|
/// Make the current fields the ones that the next save is compared with.
fn RepoSettingsEditor::with_loaded_fields(
  self : RepoSettingsEditor,
) -> RepoSettingsEditor {
  let files : Array[RepoEnvDraft] = []
  for draft in self.env_files {
    match @domain.normalize_env_path(draft.path) {
      Some(path) => files.push({ path, content: draft.content })
      None => ()
    }
  }
  {
    ..self,
    loaded_setup: self.setup,
    loaded_cpu: self.cpu,
    loaded_memory: self.memory,
    loaded_disk: self.disk,
    loaded_env_files: files,
  }
}

///|
fn parse_minimum_input(
  label : String,
  raw : String,
) -> Result[Double?, String] {
  let text = raw.trim().to_owned()
  if text.length() == 0 {
    return Ok(None)
  }
  let value = @string.parse_double(text) catch {
    _ => return Err(label + " must be a positive number.")
  }
  if !@domain.valid_minimum(value) {
    return Err(label + " must be a positive number.")
  }
  Ok(Some(value))
}

///|
/// Build the `repo.settings.update` args for the editor. Only fields and env
/// files that differ from the loaded settings are sent, so a stale form cannot
/// overwrite someone else's change to the rest. Cleared scalars become explicit
/// nulls, and any loaded path no longer present is named in `remove_env_files`.
pub fn build_repo_settings_args(
  editor : RepoSettingsEditor,
) -> Result[@json.Json, String] {
  let cpu = match parse_minimum_input("CPU", editor.cpu) {
    Ok(value) => value
    Err(message) => return Err(message)
  }
  let memory = match parse_minimum_input("Memory", editor.memory) {
    Ok(value) => value
    Err(message) => return Err(message)
  }
  let disk = match parse_minimum_input("Disk", editor.disk) {
    Ok(value) => value
    Err(message) => return Err(message)
  }
  let normalized_paths : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  let files : Array[@json.Json] = []
  for draft in editor.env_files {
    let path = match @domain.normalize_env_path(draft.path) {
      Some(path) => path
      None =>
        return Err(
          "Env file paths must be relative to the repository root and stay inside it.",
        )
    }
    if seen.contains(path) {
      return Err("Duplicate env file path \"" + path + "\".")
    }
    seen[path] = true
    normalized_paths.push(path)
    if !editor.loaded_env_files.contains({ path, content: draft.content }) {
      files.push(
        @json.Json::object({
          "path": @json.Json::string(path),
          "content": @json.Json::string(draft.content),
        }),
      )
    }
  }
  let fields : Map[String, @json.Json] = Map([
    ("repo_id", @json.Json::number(editor.repo_id.to_double())),
  ])
  if editor.setup != editor.loaded_setup {
    fields["setup"] = if @domain.is_blank(editor.setup) {
      @json.null
    } else {
      @json.Json::string(editor.setup)
    }
  }
  let set_minimum = fn(name : String, value : Double?) {
    fields[name] = match value {
      None => @json.null
      Some(number) => @json.Json::number(number)
    }
  }
  if editor.cpu != editor.loaded_cpu {
    set_minimum("cpu", cpu)
  }
  if editor.memory != editor.loaded_memory {
    set_minimum("memory", memory)
  }
  if editor.disk != editor.loaded_disk {
    set_minimum("disk", disk)
  }
  if files.length() > 0 {
    fields["env_files"] = @json.Json::array(files)
  }
  let removed : Array[@json.Json] = []
  for file in editor.loaded_env_files {
    if !normalized_paths.contains(file.path) {
      removed.push(@json.Json::string(file.path))
    }
  }
  if removed.length() > 0 {
    fields["remove_env_files"] = @json.Json::array(removed)
  }
  Ok(@json.Json::object(fields))
}

///|
fn cmd_repo_settings_load(
  repo_id : Int64,
  seq : Int32,
  emit : @cmd.Emit[Msg],
) -> @cmd.Cmd {
  rpc_cmd(
    "repo.settings",
    @json.Json::object({
      "repo_id": @json.Json::number(repo_id.to_double()),
    }),
    slot="repo.settings." + repo_id.to_string(),
    fn(result) {
      match result {
        Ok(value) => {
          let settings = @protocol.repo_settings_from_json(value) catch {
            error =>
              return emit(
                RepoSettings(LoadFailed(repo_id, seq, error.message())),
              )
          }
          emit(RepoSettings(Loaded(repo_id, seq, settings)))
        }
        Err(error) =>
          emit(
            RepoSettings(
              LoadFailed(repo_id, seq, error_text(error.message)),
            ),
          )
      }
    },
  )
}

///|
/// Apply one repository-settings message. Opening issues exactly one read;
/// list refreshes leave this editor untouched; saving posts the patch and
/// refreshes the editor on acknowledgement.
pub fn update_repo_settings(
  model : Model,
  msg : RepoSettingsMsg,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  match msg {
    Open(repo_id) => {
      let seq = model.settings_seq + 1
      let editor = empty_repo_settings_editor(repo_id, seq)
      (
        {
          ..model,
          settings_seq: seq,
          settings_editor: Some(editor),
        },
        cmd_repo_settings_load(repo_id, seq, emit),
      )
    }
    Loaded(repo_id, seq, settings) =>
      match model.settings_editor {
        Some(editor) if editor.repo_id == repo_id && editor.seq == seq =>
          (
            {
              ..model,
              settings_editor: Some(editor_from_settings(editor, settings)),
            },
            @rabbita.none,
          )
        _ => (model, @rabbita.none)
      }
    LoadFailed(repo_id, seq, message) =>
      match model.settings_editor {
        Some(editor) if editor.repo_id == repo_id && editor.seq == seq =>
          (
            {
              ..model,
              settings_editor: Some({
                ..editor,
                loading: false,
                saving: false,
                error: error_text(message),
              }),
            },
            @rabbita.none,
          )
        _ => (model, @rabbita.none)
      }
    SetupChanged(value) =>
      match model.settings_editor {
        Some(editor) if !editor.loading && !editor.saving =>
          (
            {
              ..model,
              settings_editor: Some({
                ..editor,
                setup: value,
                error: "",
              }),
            },
            @rabbita.none,
          )
        _ => (model, @rabbita.none)
      }
    MinimumChanged(field, value) =>
      match model.settings_editor {
        Some(editor) if !editor.loading && !editor.saving =>
          (
            {
              ..model,
              settings_editor: Some(
                match field {
                  Cpu => { ..editor, cpu: value, error: "" }
                  Memory => { ..editor, memory: value, error: "" }
                  Disk => { ..editor, disk: value, error: "" }
                },
              ),
            },
            @rabbita.none,
          )
        _ => (model, @rabbita.none)
      }
    FileAdded =>
      match model.settings_editor {
        Some(editor) if !editor.loading && !editor.saving => {
          let files = editor.env_files.copy()
          files.push({ path: "", content: "" })
          (
            {
              ..model,
              settings_editor: Some({ ..editor, env_files: files, error: "" }),
            },
            @rabbita.none,
          )
        }
        _ => (model, @rabbita.none)
      }
    FilePathChanged(index, value) =>
      match model.settings_editor {
        Some(editor) if !editor.loading && !editor.saving =>
          if index < 0 || index >= editor.env_files.length() {
            (model, @rabbita.none)
          } else {
            let files = editor.env_files.copy()
            let current = files[index]
            files[index] = { path: value, content: current.content }
            (
              {
                ..model,
                settings_editor: Some({
                  ..editor,
                  env_files: files,
                  error: "",
                }),
              },
              @rabbita.none,
            )
          }
        _ => (model, @rabbita.none)
      }
    FileContentChanged(index, value) =>
      match model.settings_editor {
        Some(editor) if !editor.loading && !editor.saving =>
          if index < 0 || index >= editor.env_files.length() {
            (model, @rabbita.none)
          } else {
            let files = editor.env_files.copy()
            let current = files[index]
            files[index] = { path: current.path, content: value }
            (
              {
                ..model,
                settings_editor: Some({
                  ..editor,
                  env_files: files,
                  error: "",
                }),
              },
              @rabbita.none,
            )
          }
        _ => (model, @rabbita.none)
      }
    FileRemoved(index) =>
      match model.settings_editor {
        Some(editor) if !editor.loading && !editor.saving =>
          if index < 0 || index >= editor.env_files.length() {
            (model, @rabbita.none)
          } else {
            let files : Array[RepoEnvDraft] = []
            for i, draft in editor.env_files {
              if i != index {
                files.push(draft)
              }
            }
            (
              {
                ..model,
                settings_editor: Some({
                  ..editor,
                  env_files: files,
                  error: "",
                }),
              },
              @rabbita.none,
            )
          }
        _ => (model, @rabbita.none)
      }
    Save =>
      match model.settings_editor {
        Some(editor) if editor.loaded && !editor.loading && !editor.saving =>
          match build_repo_settings_args(editor) {
            Err(message) =>
              (
                {
                  ..model,
                  settings_editor: Some({ ..editor, error: message }),
                },
                @rabbita.none,
              )
            Ok(args) => {
              let repo_id = editor.repo_id
              let seq = editor.seq
              (
                {
                  ..model,
                  settings_editor: Some({
                    ..editor,
                    saving: true,
                    error: "",
                  }),
                },
                rpc_cmd("repo.settings.update", args, fn(result) {
                  match result {
                    Ok(_) => emit(RepoSettings(Saved(repo_id, seq)))
                    Err(error) =>
                      emit(
                        RepoSettings(
                          SaveFailed(repo_id, seq, error_text(error.message)),
                        ),
                      )
                  }
                }),
              )
            }
          }
        _ => (model, @rabbita.none)
      }
    Saved(repo_id, seq) =>
      match model.settings_editor {
        Some(editor) if editor.repo_id == repo_id &&
          editor.seq == seq &&
          editor.saving => {
          let next_seq = model.settings_seq + 1
          let refreshing = {
            ..editor.with_loaded_fields(),
            seq: next_seq,
            saving: false,
            loading: true,
            error: "",
          }
          (
            {
              ..model,
              settings_seq: next_seq,
              settings_editor: Some(refreshing),
            },
            cmd_repo_settings_load(repo_id, next_seq, emit),
          )
        }
        _ => (model, @rabbita.none)
      }
    SaveFailed(repo_id, seq, message) =>
      match model.settings_editor {
        Some(editor) if editor.repo_id == repo_id && editor.seq == seq =>
          (
            {
              ..model,
              settings_editor: Some({
                ..editor,
                saving: false,
                error: error_text(message),
              }),
            },
            @rabbita.none,
          )
        _ => (model, @rabbita.none)
      }
    Close =>
      (
        {
          ..model,
          settings_editor: None,
        },
        @rabbita.none,
      )
  }
}
