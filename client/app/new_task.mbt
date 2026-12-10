///|
/// The new-task composer: a pure model of the original's `NewTaskPane`.
///
/// Every derivation the pane makes — the scoped repository list, the project
/// inference, the draft validation and the create arguments — lives here so it
/// can be tested without a browser.

///|
/// The statuses a person may create a task in. Every runtime state is reached
/// through dispatch, blocking or review, so the form only offers these four.
#derive(Eq, @debug.Debug)
pub(all) enum CreatableStatus {
  CreateTodo
  CreateBacklog
  CreateInReview
  CreateDone
}

///|
/// The form offers the creatable statuses in the original's order.
pub fn creatable_statuses() -> Array[CreatableStatus] {
  [CreateTodo, CreateBacklog, CreateInReview, CreateDone]
}

///|
pub fn CreatableStatus::wire(self : CreatableStatus) -> String {
  match self {
    CreateTodo => "todo"
    CreateBacklog => "backlog"
    CreateInReview => "in-review"
    CreateDone => "done"
  }
}

///|
pub fn CreatableStatus::label(self : CreatableStatus) -> String {
  match self {
    CreateTodo => "Todo"
    CreateBacklog => "Backlog"
    CreateInReview => "In review"
    CreateDone => "Done"
  }
}

///|
/// Exact, like `CREATABLE_STATUSES.includes(value)`: a substate such as
/// `todo.queued` is not one of the four the form offers.
pub fn CreatableStatus::parse(text : String) -> CreatableStatus? {
  match text {
    "todo" => Some(CreateTodo)
    "backlog" => Some(CreateBacklog)
    "in-review" => Some(CreateInReview)
    "done" => Some(CreateDone)
    _ => None
  }
}

///|
/// The priorities the form offers, most urgent first.
pub fn creatable_priorities() -> Array[Priority] {
  [@domain.Urgent, @domain.High, @domain.Medium, @domain.Low]
}

///|
/// The new-task form's state.
#derive(Eq, @debug.Debug)
pub(all) struct NewTaskForm {
  title : String
  body : String
  status : CreatableStatus
  priority : Priority
  repo_id : Int64?
  project_id : Int64?
}

///|
/// The original's `EMPTY_FORM`: a todo, medium-priority task with nothing
/// chosen. The repository is filled by the defaults on open.
pub fn empty_new_task_form() -> NewTaskForm {
  {
    title: "",
    body: "",
    status: CreateTodo,
    priority: @domain.Medium,
    repo_id: None,
    project_id: None,
  }
}

///|
/// The composer's local state: the form, the body mode, the request state and
/// the form-local error. The error is deliberately local so a failed poll never
/// surfaces inside the form (the original keeps it in the pane).
pub(all) struct Composer {
  form : NewTaskForm
  mode : BodyMode
  busy : Bool
  error : String
  /// Repositories had not arrived when the composer opened, so the draft and
  /// the repo fallback must re-run once they do.
  awaiting_repos : Bool
}

///|
pub fn empty_composer() -> Composer {
  {
    form: empty_new_task_form(),
    mode: Write,
    busy: false,
    error: "",
    awaiting_repos: false,
  }
}

///|
/// Where the composer's defaults come from. The original derives them from the
/// queue filters: the project's scoped repositories, its first (or selected)
/// repository, a creatable status filter and the priority filter.
///
/// The port has no project/repo/priority filter yet; the filter task fills
/// those fields in. Until then every repository is in scope and only the status
/// filter contributes.
pub(all) struct NewTaskScope {
  project : Int64?
  repo : Int64?
  status : TaskStatus?
  priority : Priority?
}

///|
pub fn default_scope() -> NewTaskScope {
  { project: None, repo: None, status: None, priority: None }
}

///|
/// A repository's linked project ids, in the original's string form.
fn repo_links_project(repo : Repo, project_id : Int64) -> Bool {
  for linked in repo.project_ids {
    if linked == project_id {
      return true
    }
  }
  false
}

///|
/// The repositories in the scope's project, matching `reposForProject`.
pub fn scoped_repos(
  repos : Array[Repo],
  project : Int64?,
) -> Array[Repo] {
  match project {
    None => repos
    Some(id) => repos.filter(fn(repo) { repo_links_project(repo, id) })
  }
}

///|
/// The projects linked to a repository, in the project list's order.
pub fn linked_projects(
  repos : Array[Repo],
  projects : Array[Project],
  repo_id : Int64?,
) -> Array[Project] {
  let id = match repo_id {
    Some(id) => id
    None => return []
  }
  let mut selected : Repo? = None
  for candidate in repos {
    if candidate.id == id {
      selected = Some(candidate)
    }
  }
  match selected {
    Some(repo) => projects.filter(fn(project) { repo_links_project(repo, project.id) })
    None => []
  }
}

///|
/// The defaults for a freshly opened composer: the scope's repository, else the
/// first scoped one; the scope's status when it is creatable, else todo; the
/// scope's priority, else medium.
pub fn new_task_defaults(
  scope : NewTaskScope,
  repos : Array[Repo],
) -> NewTaskForm {
  let scoped = scoped_repos(repos, scope.project)
  let chosen = match scope.repo {
    Some(wanted) => {
      let mut found : Int64? = None
      for repo in scoped {
        if repo.id == wanted {
          found = Some(repo.id)
        }
      }
      match found {
        Some(id) => Some(id)
        None =>
          match scoped {
            [first, ..] => Some(first.id)
            [] => None
          }
      }
    }
    None =>
      match scoped {
        [first, ..] => Some(first.id)
        [] => None
      }
  }
  {
    title: "",
    body: "",
    status: match scope.status {
      Some(status) =>
        match CreatableStatus::parse(parent_status(status)) {
          Some(creatable) => creatable
          None => CreateTodo
        }
      None => CreateTodo
    },
    priority: match scope.priority {
      Some(priority) => priority
      None => @domain.Medium
    },
    repo_id: chosen,
    project_id: None,
  }
}

///|
/// Clear a chosen project the repository is not linked to. The original runs
/// this whenever the repository changes.
fn normalize_project(
  form : NewTaskForm,
  repos : Array[Repo],
  projects : Array[Project],
) -> NewTaskForm {
  match form.project_id {
    None => form
    Some(chosen) => {
      let linked = linked_projects(repos, projects, form.repo_id)
      let mut found = false
      for project in linked {
        if project.id == chosen {
          found = true
        }
      }
      if found {
        form
      } else {
        { ..form, project_id: None }
      }
    }
  }
}

///|
/// Pick a project when the repository is linked to several and none is chosen.
/// The preferred project (the queue's project filter) wins when it is linked,
/// otherwise the first linked project does.
fn auto_select_project(
  form : NewTaskForm,
  repos : Array[Repo],
  projects : Array[Project],
  preferred : Int64?,
) -> NewTaskForm {
  let linked = linked_projects(repos, projects, form.repo_id)
  if linked.length() <= 1 || form.project_id is Some(_) {
    return form
  }
  match preferred {
    Some(wanted) => {
      for project in linked {
        if project.id == wanted {
          return { ..form, project_id: Some(wanted) }
        }
      }
    }
    None => ()
  }
  match linked {
    [first, ..] => { ..form, project_id: Some(first.id) }
    [] => form
  }
}

///|
/// Resolve a select value to a repository id by the string form the original
/// compares. `"03"` must not alias repository 3.
fn repo_from_value(repos : Array[Repo], value : String) -> Int64? {
  for repo in repos {
    if repo.id.to_string() == value {
      return Some(repo.id)
    }
  }
  None
}

///|
fn project_from_value(linked : Array[Project], value : String) -> Int64? {
  for project in linked {
    if project.id.to_string() == value {
      return Some(project.id)
    }
  }
  None
}

///|
/// Restore the form on open: the stored draft on top of the defaults, the
/// first-repository fallback, then the two project effects in the original's
/// order.
pub fn restore_new_task_form(
  stored : NewTaskDraft?,
  defaults : NewTaskForm,
  repos : Array[Repo],
  projects : Array[Project],
  preferred_project : Int64?,
) -> NewTaskForm {
  // Resolve the repository first, exactly like the original: it validates the
  // draft's fields, then falls back to the first repository, and only after
  // that do the project effects run. Resolving the project against the draft's
  // repository would discard a project the fallback repository links.
  let scoped = match stored {
    None => defaults
    Some(draft) => {
      let mut form = defaults
      match draft.title {
        Some(value) => form = { ..form, title: value }
        None => ()
      }
      match draft.body {
        Some(value) => form = { ..form, body: value }
        None => ()
      }
      match draft.status {
        Some(value) =>
          match CreatableStatus::parse(value) {
            Some(status) => form = { ..form, status }
            None => ()
          }
        None => ()
      }
      match draft.priority {
        Some(value) =>
          match Priority::parse(value) {
            Some(priority) => form = { ..form, priority }
            None => ()
          }
        None => ()
      }
      match draft.repo_id {
        Some(value) => form = { ..form, repo_id: repo_from_value(repos, value) }
        None => ()
      }
      form
    }
  }
  // A repository that no longer exists (or was never chosen) falls back to the
  // scope's first repository, exactly like the original's restore.
  let form = match scoped.repo_id {
    Some(id) => {
      let mut present = false
      for repo in repos {
        if repo.id == id {
          present = true
        }
      }
      if present {
        scoped
      } else {
        match new_task_defaults(default_scope(), repos).repo_id {
          Some(id) => { ..scoped, repo_id: Some(id), project_id: None }
          None => { ..scoped, repo_id: None, project_id: None }
        }
      }
    }
    None =>
      match new_task_defaults(default_scope(), repos).repo_id {
        Some(id) => { ..scoped, repo_id: Some(id), project_id: None }
        None => scoped
      }
  }
  // Now the stored project is meaningful: claim it only when the (possibly
  // fallen-back) repository links it, then clear and auto-select as the
  // original's effects do.
  let form = match stored {
    None => form
    Some(draft) =>
      match draft.project_id {
        Some(value) =>
          {
            ..form,
            project_id: project_from_value(
              linked_projects(repos, projects, form.repo_id),
              value,
            ),
          }
        None => form
      }
  }
  let form = normalize_project(form, repos, projects)
  auto_select_project(form, repos, projects, preferred_project)
}

///|
/// A field change from the form. Selects carry their raw string value, so the
/// resolution (and the rejection of an unknown option) is pure and testable.
pub(all) enum FormField {
  FormTitle(String)
  FormBody(String)
  FormRepo(String)
  FormProject(String)
  FormStatus(String)
  FormPriority(String)
}

///|
/// Apply one field change. A repository change clears a project it no longer
/// links to and auto-selects when the new repository is ambiguous, exactly like
/// the original's two effects.
pub fn apply_form_field(
  form : NewTaskForm,
  field : FormField,
  repos : Array[Repo],
  projects : Array[Project],
  preferred_project : Int64?,
) -> NewTaskForm {
  let next = match field {
    FormTitle(value) => { ..form, title: value }
    FormBody(value) => { ..form, body: value }
    FormRepo(value) => {
      let linked = match repo_from_value(repos, value) {
        Some(id) => linked_projects(repos, projects, Some(id))
        None => []
      }
      let project_id = match form.project_id {
        Some(chosen) => project_from_value(linked, chosen.to_string())
        None => None
      }
      { ..form, repo_id: repo_from_value(repos, value), project_id }
    }
    FormProject(value) =>
      {
        ..form,
        project_id: project_from_value(
          linked_projects(repos, projects, form.repo_id),
          value,
        ),
      }
    FormStatus(value) =>
      match CreatableStatus::parse(value) {
        Some(status) => { ..form, status }
        None => form
      }
    FormPriority(value) =>
      match Priority::parse(value) {
        Some(priority) => { ..form, priority }
        None => form
      }
  }
  auto_select_project(
    normalize_project(next, repos, projects),
    repos,
    projects,
    preferred_project,
  )
}

///|
/// The draft payload for the current form. Ids are the strings a `<select>`
/// yields, which is what the original snapshots.
pub fn encode_new_task_draft(form : NewTaskForm) -> NewTaskDraft {
  {
    title: Some(form.title),
    body: Some(form.body),
    status: Some(form.status.wire()),
    priority: Some(form.priority.to_string()),
    repo_id: Some(match form.repo_id {
      Some(id) => id.to_string()
      None => ""
    }),
    project_id: Some(match form.project_id {
      Some(id) => id.to_string()
      None => ""
    }),
  }
}

///|
/// `String.prototype.trim` whitespace, which is what main tests a blank title
/// and body against. MoonBit's `trim` follows Unicode `White_Space` and misses
/// the BOM, so a title of only U+FEFF would look blank there but not here, and
/// an NBSP-only title would look blank here but not there. Both sides now use
/// the same set.
fn js_trim(text : String) -> String {
  let mut start = 0
  let mut end = text.length()
  while start < end && is_js_whitespace(text.get_char(start).unwrap()) {
    start = start + 1
  }
  while end > start && is_js_whitespace(text.get_char(end - 1).unwrap()) {
    end = end - 1
  }
  text[start:end].to_owned()
}

///|
fn is_js_whitespace(ch : Char) -> Bool {
  match ch {
    ' ' | '\t' | '\n' | '\r' | '\u{000B}' | '\u{000C}' | '\u{00A0}'
    | '\u{1680}' | '\u{2000}'..='\u{200A}' | '\u{2028}' | '\u{2029}'
    | '\u{202F}' | '\u{205F}' | '\u{3000}' | '\u{FEFF}' => true
    _ => false
  }
}

///|
/// The `task.create` arguments, or the validation message the original shows
/// when the form cannot be submitted.
pub fn NewTaskForm::submission(
  self : NewTaskForm,
  repos : Array[Repo],
  projects : Array[Project],
) -> Result[@json.Json, String] {
  let title = js_trim(self.title)
  if title.length() == 0 {
    return Err("Enter a task title.")
  }
  let repo = match self.repo_id {
    Some(id) => {
      let mut found : Int64? = None
      for candidate in repos {
        if candidate.id == id {
          found = Some(candidate.id)
        }
      }
      match found {
        Some(found) => found
        None => return Err("Choose a repository.")
      }
    }
    None => return Err("Choose a repository.")
  }
  let linked = linked_projects(repos, projects, Some(repo))
  let ambiguous = linked.length() > 1
  if ambiguous && self.project_id is None {
    return Err("Choose a project for this repository.")
  }
  let fields : Map[String, @json.Json] = Map([])
  fields["repo_id"] = @json.Json::number(repo.to_double())
  fields["title"] = @json.Json::string(title)
  fields["status"] = @json.Json::string(self.status.wire())
  fields["priority"] = @json.Json::string(self.priority.to_string())
  if ambiguous {
    match self.project_id {
      Some(id) => fields["project_id"] = @json.Json::number(id.to_double())
      None => ()
    }
  }
  // `if (form.body.trim()) args.body` — a blank body is simply omitted.
  if js_trim(self.body).length() > 0 {
    fields["body"] = @json.Json::string(self.body)
  }
  Ok(@json.Json::object(fields))
}

///|
/// The project name shown in the inferred line, when the repository links
/// exactly one project.
pub fn inferred_project(
  repos : Array[Repo],
  projects : Array[Project],
  repo_id : Int64?,
) -> Project? {
  let linked = linked_projects(repos, projects, repo_id)
  match linked {
    [only] => Some(only)
    _ => None
  }
}
