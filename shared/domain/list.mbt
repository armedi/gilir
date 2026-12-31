///|
/// Compact task listing: scoped summaries, urgency ordering, search and the
/// default active queue. Everything here is pure; the store supplies the full
/// task/dependency snapshot and the protocol encodes the resulting page.
#derive(Eq, @debug.Debug)
pub(all) struct TaskListQuery {
  project_id : Int64?
  repo_id : Int64?
  statuses : Array[TaskStatus]
  include_all : Bool
  /// Only tasks that can be claimed now, in the order to claim them.
  ready : Bool
  priority : Priority?
  /// Already trimmed by the caller; blank is treated as absent here too.
  search : String?
  /// 0 means unlimited. The protocol resolves an omitted limit to
  /// `DEFAULT_TASK_LIST_LIMIT` before a query reaches this module.
  limit : Int32
}

///|
/// The default cap applied when a caller omits `limit`.
pub const DEFAULT_TASK_LIST_LIMIT : Int32 = 30

///|
/// One compact row in a task list page.
pub(all) struct TaskSummary {
  id : TaskId
  project_id : Int64
  project : String
  repo_id : Int64
  repo : String
  title : String
  status : TaskStatus
  status_detail : String
  priority : Priority
  /// Every direct blocker, including ones already done.
  depends_on : Array[TaskId]
  /// Direct blockers that are not done yet.
  blocked_by : Array[TaskId]
  status_since : Int64
  updated_at : Int64
}

///|
/// One `task.list` envelope: the rows after scoping/sorting/limit, the total
/// matched before the limit, hidden active-filter counts and per-group totals.
pub(all) struct TaskListPage {
  tasks : Array[TaskSummary]
  total : Int32
  hidden : Map[String, Int32]
  truncated : Int32
  group_totals : Map[String, Int32]
}

///|
/// Collapse every whitespace run into one ASCII space and trim the ends, so a
/// multi-line failure trace stays a single compact line.
pub fn collapse_whitespace(text : String) -> String {
  let out = StringBuilder()
  let mut started = false
  let mut pending_space = false
  for ch in text {
    if ch.is_whitespace() {
      if started {
        pending_space = true
      }
    } else {
      if pending_space {
        out.write_char(' ')
        pending_space = false
      }
      out.write_char(ch)
      started = true
    }
  }
  out.to_string()
}

///|
/// Truncate to at most `max` characters (counting Unicode characters, not
/// UTF-16 units), appending `…` inside that budget when the text is cut.
pub fn truncate_with_ellipsis(text : String, max : Int32) -> String {
  if max <= 0 {
    return ""
  }
  let chars = text.iter().collect()
  if chars.length() <= max {
    return text
  }
  let out = StringBuilder()
  let keep = if max > 0 { max - 1 } else { 0 }
  for i = 0; i < keep; i = i + 1 {
    out.write_char(chars[i])
  }
  out.write_char('…')
  out.to_string()
}

///|
/// The repository basename: trim trailing `/` and take the last segment.
pub fn repo_basename(path : String) -> String {
  let trimmed = path.trim_end(chars="/")
  if trimmed.length() == 0 {
    if path.length() == 0 {
      return ""
    } else {
      return "/"
    }
  }
  match trimmed.rev_find("/") {
    Some(index) => trimmed[index + 1:].to_owned()
    None => trimmed.to_owned()
  }
}

///|
/// Urgency order of the status groups: work waiting on a person first, then
/// live work, then what is queued, parked or finished.
pub fn TaskStatus::list_group_rank(self : TaskStatus) -> Int32 {
  match self {
    InReview => 0
    InProgress => 1
    Blocked => 2
    Todo => 3
    Backlog => 4
    Done => 5
  }
}

///|
/// Status names in urgency order, for deterministic JSON and CLI output.
pub fn task_list_group_order() -> Array[String] {
  let statuses = all_statuses()
  statuses.sort_by(fn(left, right) {
    left.list_group_rank() - right.list_group_rank()
  })
  statuses.map(fn(status) { status.to_string() })
}

///|
/// Split a search query on whitespace into non-empty, case-folded tokens.
fn search_tokens(search : String?) -> Array[String] {
  match search {
    None => []
    Some(text) => {
      let tokens : Array[String] = []
      let mut current = ""
      for ch in text {
        if ch.is_whitespace() {
          if current.length() > 0 {
            tokens.push(@casefold.case_fold(current))
            current = ""
          }
        } else {
          current = current + ch.to_string()
        }
      }
      if current.length() > 0 {
        tokens.push(@casefold.case_fold(current))
      }
      tokens
    }
  }
}

///|
/// Every token must appear (case-folded) in at least one of title, body or the
/// raw status detail; different tokens may match different fields.
fn matches_search(task : Task, tokens : Array[String]) -> Bool {
  if tokens.length() == 0 {
    return true
  }
  let title = @casefold.case_fold(task.title)
  let body = @casefold.case_fold(task.body)
  let detail = @casefold.case_fold(task.status_detail)
  for token in tokens {
    if !title.contains(token) && !body.contains(token) &&
      !detail.contains(token) {
      return false
    }
  }
  true
}

///|
/// Compare two matched tasks in task-list order. Within `done` the priority is
/// ignored; every other group orders by priority first.
fn compare_list_tasks(left : Task, right : Task) -> Int32 {
  let left_rank = left.status.list_group_rank()
  let right_rank = right.status.list_group_rank()
  if left_rank != right_rank {
    return left_rank - right_rank
  }
  if left.status != Done {
    let priority = left.priority.rank() - right.priority.rank()
    if priority != 0 {
      return priority
    }
  }
  if left.updated_at != right.updated_at {
    return if left.updated_at > right.updated_at { -1 } else { 1 }
  }
  right.id.compare(left.id)
}

///|
/// Build the task-list page from the complete snapshot. Filtering by project,
/// repo and priority happens before the default active scope, so `hidden`
/// counts only tasks excluded by that default scope.
pub fn build_task_list_page(
  tasks : Array[Task],
  projects : Array[Project],
  repos : Array[Repo],
  dependencies : Array[Dependency],
  query : TaskListQuery,
) -> TaskListPage {
  let project_names : Map[Int64, String] = Map([])
  for project in projects {
    project_names[project.id] = project.name
  }
  let repo_names : Map[Int64, String] = Map([])
  for repo in repos {
    repo_names[repo.id] = repo_basename(repo.path)
  }
  // Blocker status comes from the complete task set, even for tasks filtered
  // out of this page.
  let unresolved_by_task = unresolved_blockers(tasks, dependencies)
  let dependencies_by_task = direct_dependencies(dependencies)
  let tokens = search_tokens(query.search)
  let has_statuses = query.statuses.length() > 0
  let has_search = tokens.length() > 0
  let default_active = !has_statuses &&
    !query.include_all &&
    !has_search &&
    !query.ready
  let mut hidden_backlog = 0
  let mut hidden_done = 0
  let matched : Array[Task] = []
  for task in tasks {
    let project_ok = match query.project_id {
      Some(id) => task.project_id == id
      None => true
    }
    let repo_ok = match query.repo_id {
      Some(id) => task.repo_id == id
      None => true
    }
    let priority_ok = match query.priority {
      Some(priority) => task.priority == priority
      None => true
    }
    if !project_ok || !repo_ok || !priority_ok {
      continue
    }
    if default_active {
      match task.status {
        Backlog => {
          hidden_backlog = hidden_backlog + 1
          continue
        }
        Done => {
          hidden_done = hidden_done + 1
          continue
        }
        _ => ()
      }
    } else if has_statuses && !query.statuses.contains(task.status) {
      continue
    }
    let unresolved = unresolved_by_task.get(task.id.value).unwrap_or([])
    if query.ready && !is_ready(task.status, unresolved) {
      continue
    }
    if has_search && !matches_search(task, tokens) {
      continue
    }
    matched.push(task)
  }
  let group_totals : Map[String, Int32] = Map([])
  for task in matched {
    let key = task.status.to_string()
    group_totals[key] = group_totals.get(key).unwrap_or(0) + 1
  }
  let total = matched.length()
  matched.sort_by(if query.ready { compare_ready } else { compare_list_tasks })
  let limit = query.limit
  let shown = if limit > 0 && limit < total { limit } else { total }
  let summaries : Array[TaskSummary] = []
  for i = 0; i < shown; i = i + 1 {
    let task = matched[i]
    let detail = truncate_with_ellipsis(
      collapse_whitespace(task.status_detail),
      200,
    )
    summaries.push({
      id: task.id,
      project_id: task.project_id,
      project: project_names.get(task.project_id).unwrap_or(""),
      repo_id: task.repo_id,
      repo: repo_names.get(task.repo_id).unwrap_or(""),
      title: task.title,
      status: task.status,
      status_detail: detail,
      priority: task.priority,
      depends_on: dependencies_by_task.get(task.id.value).unwrap_or([]),
      blocked_by: unresolved_by_task.get(task.id.value).unwrap_or([]),
      status_since: task.status_since,
      updated_at: task.updated_at,
    })
  }
  let hidden : Map[String, Int32] = Map([])
  if hidden_backlog > 0 {
    hidden["backlog"] = hidden_backlog
  }
  if hidden_done > 0 {
    hidden["done"] = hidden_done
  }
  {
    tasks: summaries,
    total: total,
    hidden,
    truncated: total - shown,
    group_totals,
  }
}

///|
/// Each task's direct dependencies, keyed by task number and in ascending id
/// order. Dependencies are permanent, so this includes blockers that are done.
fn direct_dependencies(edges : Array[Dependency]) -> Map[Int64, Array[TaskId]] {
  let dependencies : Map[Int64, Array[TaskId]] = Map([])
  for edge in edges {
    let blockers = dependencies.get(edge.task_id.value).unwrap_or([])
    if !blockers.contains(edge.depends_on) {
      blockers.push(edge.depends_on)
    }
    dependencies[edge.task_id.value] = blockers
  }
  for _, blockers in dependencies {
    blockers.sort_by(fn(left, right) { left.compare(right) })
  }
  dependencies
}

///|
/// Wire JSON for one compact task row. `status_detail`, `depends_on` and
/// `blocked_by` are omitted when empty.
pub fn task_summary_json(summary : TaskSummary) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["id"] = @json.Json::string(summary.id.to_string())
  fields["project_id"] = int64_json(summary.project_id)
  fields["project"] = @json.Json::string(summary.project)
  fields["repo_id"] = int64_json(summary.repo_id)
  fields["repo"] = @json.Json::string(summary.repo)
  fields["title"] = @json.Json::string(summary.title)
  fields["status"] = @json.Json::string(summary.status.to_string())
  if summary.status_detail.length() > 0 {
    fields["status_detail"] = @json.Json::string(summary.status_detail)
  }
  fields["priority"] = @json.Json::string(summary.priority.to_string())
  if summary.depends_on.length() > 0 {
    let dependencies : Array[@json.Json] = []
    for id in summary.depends_on {
      dependencies.push(@json.Json::string(id.to_string()))
    }
    fields["depends_on"] = @json.Json::array(dependencies)
  }
  if summary.blocked_by.length() > 0 {
    let blockers : Array[@json.Json] = []
    for id in summary.blocked_by {
      blockers.push(@json.Json::string(id.to_string()))
    }
    fields["blocked_by"] = @json.Json::array(blockers)
  }
  fields["status_since"] = int64_json(summary.status_since)
  fields["updated_at"] = int64_json(summary.updated_at)
  @json.Json::object(fields)
}

///|
/// Wire JSON for the whole `task.list` envelope. `group_totals` is omitted when
/// nothing was truncated.
pub fn task_list_page_json(page : TaskListPage) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  let tasks : Array[@json.Json] = []
  for summary in page.tasks {
    tasks.push(task_summary_json(summary))
  }
  fields["tasks"] = @json.Json::array(tasks)
  fields["total"] = int_json(page.total)
  let hidden_fields : Map[String, @json.Json] = Map([])
  match page.hidden.get("backlog") {
    Some(count) if count > 0 => hidden_fields["backlog"] = int_json(count)
    _ => ()
  }
  match page.hidden.get("done") {
    Some(count) if count > 0 => hidden_fields["done"] = int_json(count)
    _ => ()
  }
  fields["hidden"] = @json.Json::object(hidden_fields)
  fields["truncated"] = int_json(page.truncated)
  if page.truncated > 0 {
    let totals : Map[String, @json.Json] = Map([])
    for key in task_list_group_order() {
      match page.group_totals.get(key) {
        Some(count) if count > 0 => totals[key] = int_json(count)
        _ => ()
      }
    }
    fields["group_totals"] = @json.Json::object(totals)
  }
  @json.Json::object(fields)
}
