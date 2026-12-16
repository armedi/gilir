///|
/// The queue sidebar's filter, sort and group rules, ported from main's
/// `Filters.jsx`, `TaskList.jsx`, `utils.js` and `tone.js`.
///
/// The port keeps its typed `@domain.Task` for the detail pane, but the queue
/// rows are decoded leniently: main renders an unknown status or priority in a
/// neutral tone instead of dropping the row, and that is only possible when the
/// raw strings survive decoding.
///|
/// The four queue filters. An empty string means "no filter", matching main's
/// `EMPTY_FILTERS`.
#derive(Eq, @debug.Debug)
pub(all) struct QueueFilters {
  project : String
  repo : String
  status : String
  priority : String
}

///|
pub fn empty_filters() -> QueueFilters {
  { project: "", repo: "", status: "", priority: "" }
}

///|
pub fn QueueFilters::has_filters(self : QueueFilters) -> Bool {
  self.project.length() > 0 ||
  self.repo.length() > 0 ||
  self.status.length() > 0 ||
  self.priority.length() > 0
}

///|
/// How many of the "More filters" controls are set. main counts only the repo
/// and priority, because project and status have their own selects.
pub fn QueueFilters::extra_count(self : QueueFilters) -> Int32 {
  let mut count = 0
  if self.repo.length() > 0 {
    count = count + 1
  }
  if self.priority.length() > 0 {
    count = count + 1
  }
  count
}

///|
/// The `task.list` arguments for these filters. Ids are sent as numbers and an
/// unset value is omitted, so the server sees the filter main would send.
pub fn QueueFilters::args(self : QueueFilters) -> Json {
  let args : Map[String, Json] = Map([])
  if self.project.length() > 0 {
    let id = @string.parse_int64(self.project) catch { _ => 0L }
    if id > 0L {
      args.set("project_id", Json::number(id.to_double()))
    }
  }
  if self.repo.length() > 0 {
    let id = @string.parse_int64(self.repo) catch { _ => 0L }
    if id > 0L {
      args.set("repo_id", Json::number(id.to_double()))
    }
  }
  if self.status.length() > 0 {
    args.set("statuses", Json::array([Json::string(self.status)]))
  }
  if self.priority.length() > 0 {
    args.set("priority", Json::string(self.priority))
  }
  // The dashboard always wants the full list: every status group and no cap.
  args.set("include_all", Json::boolean(true))
  args.set("limit", Json::number(0.0))
  Json::object(args)
}

///|
/// The largest epoch-millisecond value a browser `Date` can represent (year
/// 275760); anything beyond renders `-` on main.
const MAX_TIME_MS : Int64 = 8_640_000_000_000_000L

///|
/// One queue row, decoded without raising. Only a non-object entry is dropped.
#derive(@debug.Debug)
pub(all) struct QueueTask {
  /// The canonical `GILIR-<n>` id when it parses, else the raw value.
  id : String
  project_id : Int64?
  repo_id : Int64?
  title : String
  /// The raw leaf status, kept as text so an unknown value is not dropped.
  status : String
  status_detail : String
  status_since : Int64?
  /// The raw priority, kept as text for the same reason.
  priority : String
  /// The update time, or `None` when the payload had none. Main shows `-` for
  /// an invalid timestamp; the port treats a missing, zero or negative
  /// epoch-millisecond value as unknown rather than rendering 1970.
  updated_at : Int64?
  worktree : String?
}

///|
fn json_text_field(fields : Map[String, Json], name : String) -> String? {
  match fields.get(name) {
    Some(Json::String(value)) => Some(value)
    _ => None
  }
}

///|
fn json_number_field(fields : Map[String, Json], name : String) -> Int64? {
  match fields.get(name) {
    Some(Json::Number(value, ..)) => Some(value.to_int64())
    _ => None
  }
}

///|
/// main renders `-` for any `updated_at` `Date.parse` turns into NaN, which
/// includes a value outside the browser's date range. An epoch-ms timestamp
/// beyond `MAX_TIME_MS` (year 275760, `8.64e15`) is treated as unknown, and so
/// is a non-positive one.
fn json_time_field(fields : Map[String, Json], name : String) -> Int64? {
  match json_number_field(fields, name) {
    Some(value) => if value > 0L && value <= MAX_TIME_MS { Some(value) } else { None }
    None => None
  }
}

///|
/// Decode one row, keeping unknown status and priority strings. Returns `None`
/// only for a non-object entry, which main's `normalizeTask` also drops.
pub fn queue_task_from_json(value : Json) -> QueueTask? {
  let fields = match value {
    Json::Object(fields) => fields
    _ => return None
  }
  let id = match fields.get("id") {
    Some(Json::String(text)) =>
      match canonical_task_id(text) {
        Some(canonical) => canonical
        None => text
      }
    Some(Json::Number(number, ..)) => "GILIR-" + number.to_int64().to_string()
    _ => ""
  }
  Some({
    id,
    project_id: json_number_field(fields, "project_id"),
    repo_id: json_number_field(fields, "repo_id"),
    title: json_text_field(fields, "title").unwrap_or(""),
    status: json_text_field(fields, "status").unwrap_or(""),
    status_detail: json_text_field(fields, "status_detail").unwrap_or(""),
    status_since: json_time_field(fields, "status_since"),
    priority: json_text_field(fields, "priority").unwrap_or(""),
    updated_at: json_time_field(fields, "updated_at"),
    worktree: json_text_field(fields, "worktree"),
  })
}

///|
/// Decode a `task.list` envelope and sort its rows for display, dropping
/// tombstoned ids. A payload without a `tasks` array yields an empty list.
pub fn queue_tasks(value : Json, deleted : Array[String]) -> Array[QueueTask] {
  let items : Array[QueueTask] = []
  let entries = match value {
    Json::Object(fields) =>
      match fields.get("tasks") {
        Some(Json::Array(entries)) => entries
        _ => []
      }
    _ => []
  }
  for entry in entries {
    match queue_task_from_json(entry) {
      Some(task) =>
        if !deleted.contains(task.id) {
          items.push(task)
        }
      None => ()
    }
  }
  sort_queue_tasks(items)
}

///|
/// The top-level state of a leaf status: `todo.changes_requested` is `todo`.
pub fn parent_status_text(status : String) -> String {
  match status.find(".") {
    Some(index) => status[:index].to_owned()
    None => status
  }
}

///|
fn known_statuses() -> Array[String] {
  [
    "backlog",
    "todo",
    "in-progress",
    "waiting",
    "blocked",
    "failed",
    "in-review",
    "done",
  ]
}

///|
fn known_priorities() -> Array[String] {
  ["urgent", "high", "medium", "low"]
}

///|
/// The tone class for a status: its parent when known, else `neutral`.
pub fn known_status(status : String) -> String {
  let parent = parent_status_text(status)
  if known_statuses().contains(parent) {
    parent
  } else {
    "neutral"
  }
}

///|
/// The tone class for a priority: itself when known, else `neutral`.
pub fn known_priority(priority : String) -> String {
  if known_priorities().contains(priority) {
    priority
  } else {
    "neutral"
  }
}

///|
/// A humanised fallback label, matching main's `humanize`.
pub fn humanize(value : String) -> String {
  let buffer = StringBuilder()
  // main's `/[._-]+/g` collapses a run of separators into one space, so
  // `changes__requested` reads `Changes requested`. `iter2` yields a surrogate
  // pair as one char, so any Unicode never hits a half-pair offset.
  let mut last_space = false
  for _, ch in value.iter2() {
    if ch == '.' || ch == '_' || ch == '-' {
      if !last_space {
        buffer.write_char(' ')
        last_space = true
      }
    } else {
      buffer.write_char(ch)
      last_space = ch == ' '
    }
  }
  let text = buffer.to_string().trim().to_owned()
  if text.length() == 0 {
    return "Unknown"
  }
  let first = text.get_char(0).unwrap()
  let upper = if first >= 'a' && first <= 'z' {
    (first.to_int() - 32).unsafe_to_char()
  } else {
    first
  }
  let head = StringBuilder()
  head.write_char(upper)
  head.to_string() + text[1:].to_owned()
}

///|
/// The label of the parent state, matching main's `statusLabel`.
pub fn status_label_text(status : String) -> String {
  match parent_status_text(status) {
    "backlog" => "Backlog"
    "todo" => "Todo"
    "in-progress" => "In progress"
    "waiting" => "Waiting"
    "blocked" => "Blocked"
    "failed" => "Failed"
    "in-review" => "In review"
    "done" => "Done"
    _ => humanize(if status.length() > 0 { status } else { "unknown" })
  }
}

///|
/// The informative substate label, or `""` when the parent says everything.
pub fn substate_label_text(status : String) -> String {
  match status {
    "todo.changes_requested" => "Changes requested"
    "todo.unblocked" => "Unblocked"
    "in-progress.starting" => "Starting"
    "in-progress.running" => "Running"
    "in-progress.settling" => "Settling"
    "waiting.input" => "Needs input"
    "waiting.idle" => "Idle"
    "blocked.timeout_input" => "Timed out (input)"
    "blocked.timeout_idle" => "Timed out (idle)"
    _ => ""
  }
}

///|
/// The full label with its substate, such as `Blocked · Timed out (input)`.
pub fn full_status_label_text(status : String) -> String {
  let sub = substate_label_text(status)
  if sub.length() > 0 {
    status_label_text(status) + " · " + sub
  } else {
    status_label_text(status)
  }
}

///|
/// The label of a priority, matching main's `priorityLabel`.
pub fn priority_label_text(priority : String) -> String {
  match priority {
    "urgent" => "Urgent"
    "high" => "High"
    "medium" => "Medium"
    "low" => "Low"
    _ => humanize(if priority.length() > 0 { priority } else { "unknown" })
  }
}

///|
/// Urgency order, with an unknown priority last, matching main's `PRIORITY_RANK`.
pub fn priority_rank_text(priority : String) -> Int32 {
  match priority {
    "urgent" => 0
    "high" => 1
    "medium" => 2
    "low" => 3
    _ => 4
  }
}

///|
/// The filled bars on a row's priority mark; an unknown priority fills none.
pub fn priority_bars_text(priority : String) -> Int32 {
  match priority {
    "urgent" => 4
    "high" => 3
    "medium" => 2
    "low" => 1
    _ => 0
  }
}

///|
/// The tag tone for the informative substates. The in-progress substates are
/// scheduler bookkeeping and stay untagged.
pub fn substate_tone_text(status : String) -> String {
  match status {
    "todo.changes_requested" => "changes"
    "todo.unblocked" => "custom"
    "waiting.input" | "waiting.idle" => "waiting"
    "blocked.timeout_input" | "blocked.timeout_idle" => "blocked"
    _ => ""
  }
}

///|
/// Whether the task is in any blocked state, keeping it out of dispatch.
pub fn is_blocked_text(status : String) -> Bool {
  parent_status_text(status) == "blocked"
}

///|
/// The numeric suffix of a canonical `GILIR-<n>` id, or `None` for any other
/// spelling.
fn task_sequence(id : String) -> Int64? {
  match canonical_task_id(id) {
    Some(canonical) => {
      let digits = canonical[6:].to_owned()
      let value = @string.parse_int64(digits) catch { _ => return None }
      Some(value)
    }
    None => None
  }
}

///|
/// Compare two ids the way main's `localeCompare(..., {numeric: true})` does.
fn compare_ids(left : String, right : String) -> Int32 {
  match (task_sequence(left), task_sequence(right)) {
    (Some(a), Some(b)) =>
      if a < b {
        -1
      } else if a > b {
        1
      } else {
        0
      }
    _ => left.compare(right)
  }
}

///|
/// Display order: priority, then `updated_at` descending, then id descending.
/// An unknown priority sorts last and a missing time sorts as zero, matching
/// main's `compareGroupTasks`.
pub fn compare_queue_tasks(left : QueueTask, right : QueueTask) -> Int32 {
  let rank = priority_rank_text(left.priority) - priority_rank_text(right.priority)
  if rank != 0 {
    return rank
  }
  let left_time = left.updated_at.unwrap_or(0L)
  let right_time = right.updated_at.unwrap_or(0L)
  if left_time != right_time {
    // Newest first.
    return if right_time > left_time { 1 } else { -1 }
  }
  compare_ids(right.id, left.id)
}

///|
pub fn sort_queue_tasks(tasks : Array[QueueTask]) -> Array[QueueTask] {
  tasks.sort_by(compare_queue_tasks)
  tasks
}

///|
/// The queue groups, most urgent first, matching main's `TASK_GROUPS`.
///|
/// Projects in creation order (by id), the order main's store and its option
/// lists use. The port's store returns them by name, which would reorder the
/// Project filter options.
pub fn projects_in_id_order(projects : Array[Project]) -> Array[Project] {
  let copy = projects.copy()
  copy.sort_by(fn(left, right) {
    if left.id < right.id {
      -1
    } else if left.id > right.id {
      1
    } else {
      0
    }
  })
  copy
}

///|
/// Repositories in creation order (by id), for the same reason as above: the
/// port's store returns them by path.
pub fn repos_in_id_order(repos : Array[Repo]) -> Array[Repo] {
  let copy = repos.copy()
  copy.sort_by(fn(left, right) {
    if left.id < right.id {
      -1
    } else if left.id > right.id {
      1
    } else {
      0
    }
  })
  copy
}

///|
pub fn queue_groups() -> Array[(String, String)] {
  [
    ("waiting", "Waiting"),
    ("in-review", "In review"),
    ("in-progress", "In progress"),
    ("blocked", "Blocked"),
    ("failed", "Failed"),
    ("todo", "Todo"),
    ("backlog", "Backlog"),
    ("done", "Done"),
  ]
}

///|
/// One group section: its parent status, its label and its sorted rows.
pub(all) struct QueueGroup {
  status : String
  label : String
  tasks : Array[QueueTask]
}

///|
/// Bucket rows into urgency-ordered parent-status sections, dropping empty
/// ones. A row whose parent status is unknown belongs to no group, matching
/// main's `groupTasks`.
pub fn group_queue_tasks(tasks : Array[QueueTask]) -> Array[QueueGroup] {
  let groups : Array[QueueGroup] = []
  for (status, label) in queue_groups() {
    let members : Array[QueueTask] = []
    for task in tasks {
      if parent_status_text(task.status) == status {
        members.push(task)
      }
    }
    if members.length() > 0 {
      groups.push({ status, label, tasks: sort_queue_tasks(members) })
    }
  }
  groups
}

///|
/// Whether a group is collapsed. An explicit override wins; otherwise only
/// Done starts collapsed, and filtering to Done expands it, matching main's
/// `isCollapsed`.
pub fn group_collapsed(
  overrides : Map[String, Bool],
  status : String,
  status_filter : String,
) -> Bool {
  match overrides.get(status) {
    Some(value) => value
    None => status == "done" && status_filter != "done"
  }
}

///|
/// A repository belongs to a project when its `project_ids` contain it. This is
/// the string-form of the same rule `manage.mbt`'s `repo_linked_to` applies to a
/// typed id, so the queue filter and the management screen agree.
fn filter_repo_linked(repo : Repo, project_id : String) -> Bool {
  if project_id.length() == 0 {
    return true
  }
  let wanted = @string.parse_int64(project_id) catch { _ => return false }
  repo.project_ids.contains(wanted)
}

///|
/// The repositories linked to a project, or every repository when no project
/// is selected, matching main's `reposForProject`.
pub fn repos_for_project(repos : Array[Repo], project_id : String) -> Array[Repo] {
  if project_id.length() == 0 {
    return repos
  }
  repos.filter(fn(repo) { filter_repo_linked(repo, project_id) })
}

///|
/// One option group in the repository filter.
pub(all) struct RepoGroup {
  key : String
  label : String
  repos : Array[Repo]
}

///|
/// The repository filter options. A selected project scopes the list to its
/// linked repositories with no grouping; with no project, repositories are
/// grouped by project so a multi-project repository appears once under each,
/// plus an `Unlinked repositories` group. Mirrors main's `repoGroups`.
pub fn repo_groups(
  projects : Array[Project],
  repos : Array[Repo],
  project_id : String,
) -> (Bool, Array[RepoGroup]) {
  if project_id.length() > 0 {
    let groups : Array[RepoGroup] = [
      { key: project_id, label: "", repos: repos_for_project(repos, project_id) },
    ]
    return (false, groups)
  }
  let groups : Array[RepoGroup] = []
  let seen : Array[Int64] = []
  for project in projects {
    let linked = repos_for_project(repos, project.id.to_string())
    if linked.length() == 0 {
      continue
    }
    for repo in linked {
      if !seen.contains(repo.id) {
        seen.push(repo.id)
      }
    }
    groups.push({
      key: "project-" + project.id.to_string(),
      label: project.name,
      repos: linked,
    })
  }
  let orphans = repos.filter(fn(repo) { !seen.contains(repo.id) })
  if orphans.length() > 0 {
    groups.push({ key: "unlinked", label: "Unlinked repositories", repos: orphans })
  }
  (true, groups)
}

///|
/// Apply main's filter hygiene: a repository that is not linked to the
/// selected project is cleared, and a project or repository that disappeared
/// from the loaded lists is cleared. The list checks only run once their list
/// has loaded, so an empty first paint cannot wipe a chosen filter.
pub fn sanitize_filters(
  filters : QueueFilters,
  projects : Array[Project],
  repos : Array[Repo],
  projects_loaded : Bool,
  repos_loaded : Bool,
) -> QueueFilters {
  let mut next = filters
  if filters.project.length() > 0 && filters.repo.length() > 0 {
    let linked = match repos.search_by(fn(repo) {
      repo.id.to_string() == filters.repo
    }) {
      Some(index) => filter_repo_linked(repos[index], filters.project)
      None => false
    }
    if !linked {
      next = { ..next, repo: "" }
    }
  }
  if projects_loaded && next.project.length() > 0 {
    let present = projects.any(fn(project) {
      project.id.to_string() == next.project
    })
    if !present {
      next = { ..next, project: "" }
    }
  }
  if repos_loaded && next.repo.length() > 0 {
    let present = repos.any(fn(repo) { repo.id.to_string() == next.repo })
    if !present {
      next = { ..next, repo: "" }
    }
  }
  next
}
