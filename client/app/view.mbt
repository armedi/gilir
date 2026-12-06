///|
/// Status label helpers mirroring the original dashboard's `utils.js`/`tone.js`.
/// The HTML classes and their CSS live in the untouched original stylesheet, so
/// the view must emit exactly the same class names the SolidJS app did.
fn parent_status(status : TaskStatus) -> String {
  match status {
    @domain.Backlog => "backlog"
    @domain.Todo(_) => "todo"
    @domain.InProgress(_) => "in-progress"
    @domain.Waiting(_) => "waiting"
    @domain.Blocked(_) => "blocked"
    @domain.Failed => "failed"
    @domain.InReview => "in-review"
    @domain.Done => "done"
  }
}

///|
fn status_label(status : TaskStatus) -> String {
  match status {
    @domain.Backlog => "Backlog"
    @domain.Todo(_) => "Todo"
    @domain.InProgress(_) => "In progress"
    @domain.Waiting(_) => "Waiting"
    @domain.Blocked(_) => "Blocked"
    @domain.Failed => "Failed"
    @domain.InReview => "In review"
    @domain.Done => "Done"
  }
}

///|
fn substate_label(status : TaskStatus) -> String {
  match status {
    @domain.Todo(@domain.ChangesRequested) => "Changes requested"
    @domain.Todo(@domain.Unblocked) => "Unblocked"
    @domain.InProgress(@domain.Starting) => "Starting"
    @domain.InProgress(@domain.Running) => "Running"
    @domain.InProgress(@domain.Settling) => "Settling"
    @domain.Waiting(@domain.Input) => "Needs input"
    @domain.Waiting(@domain.Idle) => "Idle"
    @domain.Blocked(@domain.Timeout(@domain.Input)) => "Timed out (input)"
    @domain.Blocked(@domain.Timeout(@domain.Idle)) => "Timed out (idle)"
    _ => ""
  }
}

///|
fn full_status_label(status : TaskStatus) -> String {
  let sub = substate_label(status)
  if sub.length() > 0 {
    status_label(status) + " · " + sub
  } else {
    status_label(status)
  }
}

///|
fn is_blocked(status : TaskStatus) -> Bool {
  match status {
    @domain.Blocked(_) => true
    _ => false
  }
}

///|
fn priority_label(priority : Priority) -> String {
  match priority {
    @domain.Urgent => "Urgent"
    @domain.High => "High"
    @domain.Medium => "Medium"
    @domain.Low => "Low"
  }
}

///|
fn priority_bars(priority : Priority) -> Int32 {
  match priority {
    @domain.Urgent => 4
    @domain.High => 3
    @domain.Medium => 2
    @domain.Low => 1
  }
}

///|
/// The status badge: a parent-status dot plus its leaf label, matching
/// `Badges.jsx`.
fn status_badge(status : TaskStatus) -> Html {
  let tone = match status {
    @domain.Backlog => "backlog"
    @domain.Todo(_) => "todo"
    @domain.InProgress(_) => "in-progress"
    @domain.Waiting(_) => "waiting"
    @domain.Blocked(_) => "blocked"
    @domain.Failed => "failed"
    @domain.InReview => "in-review"
    @domain.Done => "done"
  }
  span(class="semantic-tag semantic-status-" + tone, [
    span(class="semantic-dot", ""),
    text(full_status_label(status)),
  ])
}

///|
fn priority_badge(priority : Priority) -> Html {
  span(
    class="semantic-tag semantic-priority-" + priority.to_string(),
    priority_label(priority),
  )
}

///|
/// The four-bar priority mark that leads a queue row.
fn priority_mark(priority : Priority) -> Html {
  let bars = priority_bars(priority)
  let cells : Array[Html] = []
  for index in 0..<4 {
    let on = index < bars
    cells.push(
      span(
        class=if on { "priority-bar on" } else { "priority-bar" },
        attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
        "",
      ),
    )
  }
  span(
    class="priority-mark priority-" + priority.to_string(),
    attrs=@html.Attrs::build().attribute(
      "title",
      "Priority: " + priority_label(priority),
    ),
    [..cells, span(class="sr-only", "Priority: " + priority_label(priority))],
  )
}

///|
fn basename(path : String) -> String {
  let text = path.trim().to_owned()
  let mut end = text.length()
  while end > 0 {
    let ch = text.get_char(end - 1).unwrap()
    if ch == '/' || ch == '\\' {
      end = end - 1
    } else {
      break
    }
  }
  let trimmed = text[:end].to_owned()
  let mut start = 0
  for i = 0; i < trimmed.length(); i = i + 1 {
    let ch = trimmed.get_char(i).unwrap()
    if ch == '/' || ch == '\\' {
      start = i + 1
    }
  }
  trimmed[start:].to_owned()
}

///|
fn repo_of(repos : Array[Repo], id : Int64) -> Repo? {
  for repo in repos {
    if repo.id == id {
      return Some(repo)
    }
  }
  None
}

///|
fn project_of(projects : Array[Project], id : Int64) -> Project? {
  for project in projects {
    if project.id == id {
      return Some(project)
    }
  }
  None
}

///|
fn repo_name(repos : Array[Repo], id : Int64) -> String {
  match repo_of(repos, id) {
    Some(repo) =>
      match basename(repo.path) {
        "" => "Repo #" + id.to_string()
        name => name
      }
    None => "Repo #" + id.to_string()
  }
}

///|
fn substate_tone(status : TaskStatus) -> String {
  match status {
    @domain.Todo(@domain.ChangesRequested) => "changes"
    @domain.Todo(@domain.Unblocked) => "custom"
    @domain.Waiting(@domain.Input) => "waiting"
    @domain.Waiting(@domain.Idle) => "waiting"
    @domain.Blocked(@domain.Timeout(@domain.Input)) => "blocked"
    @domain.Blocked(@domain.Timeout(@domain.Idle)) => "blocked"
    _ => ""
  }
}

///|
/// An in-app link: a real href (refresh, copy, middle-click and open-in-new-tab
/// all work) whose plain click becomes a `pushState` navigation. Rabbita's
/// captured-link listener prevents the default unless Ctrl/Meta is held, so a
/// Ctrl/Meta-click is left to the browser and the handler steps aside.
fn route_link(
  class : String,
  href : String,
  emit : @cmd.Emit[Msg],
  children : Array[Html],
) -> Html {
  a(
    class~,
    href~,
    attrs=@html.Attrs::build().on_click(fn(event) {
      if event.get_meta_key() || event.get_ctrl_key() {
        @rabbita.none
      } else {
        emit(Navigate(href))
      }
    }),
    children,
  )
}

///|
/// Like `route_link`, but the link's content is trusted raw HTML. The icon and
/// label are fixed strings and only integers are interpolated, so this is safe.
fn route_link_html(
  class : String,
  href : String,
  emit : @cmd.Emit[Msg],
  html : String,
) -> Html {
  a(
    class~,
    href~,
    attrs=icon_into(
      @html.Attrs::build().on_click(fn(event) {
        if event.get_meta_key() || event.get_ctrl_key() {
          @rabbita.none
        } else {
          emit(Navigate(href))
        }
      }),
      html,
    ),
    "",
  )
}

///|
/// The header call to action: main points it at the new-task composer when a
/// repository exists and at the add-repository form when none does.
fn primary_href(model : Model) -> String {
  if model.repos.length() > 0 {
    "/tasks/new"
  } else {
    "/projects/repos/new"
  }
}

///|
fn primary_label(model : Model) -> String {
  if model.repos.length() > 0 {
    "New task"
  } else {
    "Add repository"
  }
}

///|
/// The queue footer link toggles between the queue and the management screen.
fn footer_href(route : Route) -> String {
  match route {
    Projects | AddRepo => "/"
    _ => "/projects"
  }
}

///|
fn task_row(
  task : Task,
  selected : TaskId?,
  projects : Array[Project],
  repos : Array[Repo],
  emit : @cmd.Emit[Msg],
) -> Html {
  let active = match selected {
    Some(id) => id == task.id
    None => false
  }
  let mut classes = "task-row"
  if active {
    classes = classes + " selected"
  }
  if is_blocked(task.status) {
    classes = classes + " is-blocked"
  }
  let repo = repo_of(repos, task.repo_id)
  let repo_label = repo_name(repos, task.repo_id)
  let project_name = match project_of(projects, task.project_id) {
    Some(project) => project.name
    None => ""
  }
  let name = if task.title.trim().length() > 0 {
    task.title
  } else {
    "Untitled task"
  }
  let tone = substate_tone(task.status)
  li(class=classes, [
    route_link("task-row-open", task_path(task.id.to_string()), emit, [
      span(class="task-row-top", [
        priority_mark(task.priority),
        span(class="task-id", task.id.to_string()),
        span(class="task-title", name),
      ]),
      span(class="task-row-meta", [
        span(class="task-row-sub", [
          if project_name.length() > 0 {
            span(project_name)
          } else {
            text("")
          },
          if project_name.length() > 0 && project_name != repo_label {
            span(
              attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
              "/",
            )
          } else {
            text("")
          },
          span(
            class="task-repo-mono",
            attrs=@html.Attrs::build().attribute(
              "title",
              match repo {
                Some(found) => found.path
                None => ""
              },
            ),
            repo_label,
          ),
          if tone.length() > 0 {
            span(
              class="substate-inline tone-" + tone,
              attrs=@html.Attrs::build().attribute("title", task.status_detail),
              substate_label(task.status),
            )
          } else {
            text("")
          },
        ]),
        time(
          class="task-time",
          attrs=@html.Attrs::build()
            .attribute("datetime", format_time(task.updated_at))
            .attribute("title", format_time(task.updated_at)),
          relative_time(task.updated_at),
        ),
      ]),
    ]),
  ])
}

///|
fn task_groups() -> Array[(String, String)] {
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
fn group_tasks(tasks : Array[Task]) -> Array[(String, String, Array[Task])] {
  let groups : Array[(String, String, Array[Task])] = []
  for (status, label) in task_groups() {
    let members : Array[Task] = []
    for task in tasks {
      if parent_status(task.status) == status {
        members.push(task)
      }
    }
    if members.length() > 0 {
      groups.push((status, label, members))
    }
  }
  groups
}

///|
fn task_list(
  model : Model,
  visible : Array[Task],
  emit : @cmd.Emit[Msg],
) -> Html {
  div(
    class="task-list",
    [
      ..group_tasks(visible).map(fn(group) {
        let (status, label, members) = group
        section(class="task-group", [
          h3(class="task-group-heading", [
            button(
              class="task-group-toggle",
              attrs=@html.Attrs::build().attribute("aria-expanded", "true"),
              [
                span(
                  class="task-group-chevron",
                  attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
                  "",
                ),
                span(
                  class="task-group-dot status-" + status,
                  attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
                  "",
                ),
                span(class="task-group-label", label),
                span(class="task-group-count", members.length().to_string()),
              ],
            ),
          ]),
          div([
            ul(
              class="task-rows",
              members.map(fn(task) {
                task_row(
                  task,
                  model.selected(),
                  model.projects,
                  model.repos,
                  emit,
                )
              }),
            ),
          ]),
        ])
      }),
    ],
  )
}

///|
#warnings("-alert_xss_vulnerable")
fn markdown_html(source : String, interactive : Bool) -> Html {
  // The renderer escapes text, drops images and shows raw HTML as text, so the
  // fragment is safe by construction. Rabbita writes an `inner_html` attribute
  // as raw HTML, which is why the sanitizing happens before this point.
  let attrs = @html.Attrs::build().inner_html(
    @markdown.render(source, interactive~),
  )
  div(class="markdown", attrs~, "")
}

///|
fn comment_text(message : String) -> Html {
  markdown_html(message, false)
}

///|
/// The task body: a Markdown view with an explicit Edit button, matching the
/// original `TaskDetailPane`. The composer and its unsaved bar reuse the
/// original class names so the untouched stylesheet applies.
fn body_block(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let editor = model.body_editor
  let unsaved = editor.dirty()
  if !editor.editing {
    section(class="task-body-block", [
      div(class="task-body-view-wrap", [
        div(class="task-body-head", [
          if !unsaved {
            button(
              class="btn btn-ghost btn-sm",
              attrs=@html.Attrs::build().attribute(
                "aria-label", "Edit task body",
              ),
              on_click=emit(BodyEditRequested),
              "Edit",
            )
          } else {
            text("")
          },
        ]),
        if unsaved {
          div(
            class="task-body-unsaved",
            attrs=@html.Attrs::build()
              .attribute("role", "group")
              .attribute("aria-label", "Unsaved body changes"),
            [
              span(class="task-body-unsaved-label", "Unsaved changes"),
              div(class="action-group", [
                button(
                  class="btn btn-primary btn-sm",
                  on_click=emit(BodySaveRequested),
                  if editor.busy {
                    "Saving…"
                  } else {
                    "Save"
                  },
                ),
                button(
                  class="btn btn-secondary btn-sm",
                  on_click=emit(BodyEditRequested),
                  "Edit",
                ),
                button(
                  class="btn btn-ghost btn-sm",
                  on_click=emit(BodyDiscardRequested),
                  "Discard",
                ),
              ]),
            ],
          )
        } else {
          text("")
        },
        if editor.draft.trim().length() == 0 {
          button(
            class="task-body-placeholder",
            on_click=emit(BodyEditRequested),
            "Add a body…",
          )
        } else {
          div(
            class="task-body-view",
            attrs=@html.Attrs::build().attribute("data-body-host", ""),
            [markdown_html(editor.draft, true)],
          )
        },
        if editor.error.length() > 0 {
          p(
            class="field-error",
            attrs=@html.Attrs::build().attribute("role", "alert"),
            editor.error,
          )
        } else {
          text("")
        },
      ]),
    ])
  } else {
    section(class="task-body-block", [
      div(class="composer-box task-body-editor", [
        div(class="task-body-editor-tabs", [
          div(
            class="segmented segmented-compact",
            attrs=@html.Attrs::build()
              .attribute("role", "group")
              .attribute("aria-label", "Body mode"),
            [
              button(
                class=if editor.mode == Write {
                  "segmented-item active"
                } else {
                  "segmented-item"
                },
                attrs=@html.Attrs::build().attribute(
                  "aria-pressed",
                  if editor.mode == Write {
                    "true"
                  } else {
                    "false"
                  },
                ),
                on_click=emit(BodyModeChanged(Write)),
                "Write",
              ),
              button(
                class=if editor.mode == Preview {
                  "segmented-item active"
                } else {
                  "segmented-item"
                },
                attrs=@html.Attrs::build().attribute(
                  "aria-pressed",
                  if editor.mode == Preview {
                    "true"
                  } else {
                    "false"
                  },
                ),
                on_click=emit(BodyModeChanged(Preview)),
                "Preview",
              ),
            ],
          ),
        ]),
        if editor.mode == Write {
          textarea(
            class="composer-textarea task-body-textarea",
            placeholder="Add a body…",
            value=editor.draft,
            disabled=editor.busy,
            attrs=@html.Attrs::build()
              .attribute("rows", "8")
              .attribute("data-body-editor", ""),
            on_input=@cmd.Emit(fn(value) { emit(BodyDraftChanged(value)) }),
            "",
          )
        } else {
          div(class="markdown-preview-well task-body-preview", [
            if editor.draft.trim().length() == 0 {
              p(class="muted-small", "Nothing to preview yet.")
            } else {
              markdown_html(editor.draft, false)
            },
          ])
        },
        div(class="composer-toolbar", [
          span(
            class="composer-hint",
            "Markdown supported · ⌘↵ to save · Esc to cancel",
          ),
          div(class="action-group", [
            button(
              class="btn btn-ghost btn-sm",
              on_click=emit(BodyDiscardRequested),
              "Cancel",
            ),
            button(
              class="btn btn-primary btn-sm",
              on_click=emit(BodySaveRequested),
              if editor.busy {
                "Saving…"
              } else {
                "Save"
              },
            ),
          ]),
        ]),
        if editor.error.length() > 0 {
          p(
            class="field-error",
            attrs=@html.Attrs::build().attribute("role", "alert"),
            editor.error,
          )
        } else {
          text("")
        },
      ]),
    ])
  }
}

///|
fn json_text(data : @json.Json, name : String) -> String {
  match data {
    @json.Json::Object(fields) =>
      match fields.get(name) {
        Some(@json.Json::String(value)) => value
        _ => ""
      }
    _ => ""
  }
}

///|
fn event_title(kind : String) -> String {
  match kind {
    "task.created" => "Created task"
    "task.updated" => "Updated task"
    "task.claimed" => "Dispatched to agent"
    "task.status_changed" => "Status"
    "task.priority_changed" => "Priority"
    "task.worktree_recorded" => "Worktree prepared"
    "task.commented" => "Comment"
    "task.dependency_added" | "dependency.added" => "Added blocker"
    "task.dependency_removed" | "dependency.removed" => "Removed blocker"
    "task.review_approved" => "Approved"
    "task.review_changes_requested" => "Requested changes"
    "session.linked" => "OpenCode session"
    "session.outcome" => "Session finished"
    _ => kind
  }
}

///|
fn status_reason_label(reason : String) -> String {
  match reason {
    "auto_unblocked" | "session_resumed" => "OpenCode session resumed"
    "wait_timeout" => "Timed out waiting"
    "session_failed" => "Session failed"
    "blocked" => "Blocked"
    "unblocked" => "Unblocked"
    "changes_requested" => "Changes requested"
    "review_approved" => "Approved"
    _ => ""
  }
}

///|
fn status_from_text(text : String) -> String {
  match @domain.TaskStatus::parse(text) {
    Some(status) => full_status_label(status)
    None => if text.length() > 0 { text } else { "Unknown" }
  }
}

///|
fn activity_tone(activity : Activity) -> String {
  match activity.kind {
    "task.review_approved" => "accent"
    "task.review_changes_requested" => "review"
    "session.outcome" => {
      let outcome = json_text(activity.data, "outcome")
      match outcome {
        "success" | "succeeded" => "accent"
        "error" | "failed" => "danger"
        _ => "neutral"
      }
    }
    "task.status_changed" => {
      let next = json_text(activity.data, "new")
      if next.has_prefix("in-review") {
        "review"
      } else if next == "done" {
        "accent"
      } else if next == "failed" || next.has_prefix("blocked") {
        "danger"
      } else {
        "neutral"
      }
    }
    _ => "neutral"
  }
}

///|
/// The human-readable summary line for an activity event, mirroring
/// `renderSummary` in the original `ActivityFeed`.
fn activity_summary(activity : Activity) -> Html {
  match activity.kind {
    "task.status_changed" => {
      let old = json_text(activity.data, "old")
      let new = json_text(activity.data, "new")
      let reason = status_reason_label(json_text(activity.data, "reason"))
      let detail = json_text(activity.data, "detail").trim().to_owned()
      span([
        if reason.length() > 0 {
          span(reason + ": ")
        } else {
          text("")
        },
        text(status_from_text(old) + " → "),
        strong(status_from_text(new)),
        if detail.length() > 0 {
          span(class="activity-status-detail", " — " + detail)
        } else {
          text("")
        },
      ])
    }
    "task.priority_changed" => {
      let old = json_text(activity.data, "old")
      let new = json_text(activity.data, "new")
      let label = fn(value : String) -> String {
        match @domain.Priority::parse(value) {
          Some(priority) => priority_label(priority)
          None => value
        }
      }
      span([text(label(old) + " → "), strong(label(new))])
    }
    "session.linked" => {
      let url = json_text(activity.data, "url")
      let id = json_text(activity.data, "session_id")
      if url.has_prefix("http://") || url.has_prefix("https://") {
        a(
          class="activity-inline-mono",
          href=url,
          target=Blank,
          rel="noopener noreferrer",
          escape=true,
          id + " ↗",
        )
      } else if id.length() > 0 {
        span(class="activity-inline-mono", id)
      } else {
        span("OpenCode session")
      }
    }
    "session.outcome" => {
      let detail = json_text(activity.data, "detail")
      let outcome = json_text(activity.data, "outcome")
      span(if detail.length() > 0 { detail } else { outcome })
    }
    "task.claimed" => {
      let attempt = json_text(activity.data, "attempt_id")
      span(class="activity-inline-mono", "attempt " + attempt)
    }
    "task.worktree_recorded" => {
      let worktree = json_text(activity.data, "worktree")
      span(class="activity-inline-mono", worktree)
    }
    _ => text("")
  }
}

///|
fn activity_item(activity : Activity) -> Html {
  let message = json_text(activity.data, "message")
  if activity.kind == "task.commented" && message.length() > 0 {
    li(class="activity-comment-item", [
      div(class="activity-comment-head", [
        span(class="activity-comment-actor", activity.actor),
        span(class="activity-comment-meta", [
          time(
            class="activity-comment-time",
            format_datetime(activity.timestamp),
          ),
        ]),
      ]),
      comment_text(message),
    ])
  } else {
    li(class="activity-event tone-" + activity_tone(activity), [
      span(
        class="activity-event-dot",
        attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
        "",
      ),
      div(class="activity-event-body", [
        span(class="activity-event-label", event_title(activity.kind)),
        span(class="activity-event-summary", [activity_summary(activity)]),
        span(class="activity-event-meta", activity.actor),
      ]),
    ])
  }
}

///|
fn banner_for(task : Task) -> (String, String, String)? {
  match task.status {
    @domain.Waiting(@domain.Input) =>
      Some(
        (
          "Waiting for input", "The OpenCode session is waiting for an answer. After 15 minutes Gilir frees its slot; answering resumes it.",
          "",
        ),
      )
    @domain.Waiting(@domain.Idle) =>
      Some(
        (
          "Idle", "The session stopped without moving the task to review. After 15 minutes Gilir frees its slot.",
          "",
        ),
      )
    @domain.Blocked(@domain.Timeout(@domain.Input)) =>
      Some(
        (
          "Timed out waiting for input", "Answer it in OpenCode and the task resumes by itself. It cannot be unblocked or reviewed meanwhile.",
          "blocked",
        ),
      )
    @domain.Blocked(@domain.Timeout(@domain.Idle)) =>
      Some(
        (
          "Timed out idle", "Move it to review if the work is done, or unblock it for a fresh attempt.",
          "blocked",
        ),
      )
    @domain.Failed =>
      Some(
        (
          "Failed", "Retry to queue a fresh attempt in the same worktree.", "blocked",
        ),
      )
    _ => None
  }
}

///|
fn can_block(status : TaskStatus) -> Bool {
  match status {
    @domain.Todo(_) | @domain.InProgress(_) | @domain.Waiting(_) => true
    _ => false
  }
}

///|

///|
/// The phone-only bar above a task: back to the queue, and the inspector
/// overlay switch. Hidden at desktop widths by the stylesheet.
fn task_mobile_bar(emit : @cmd.Emit[Msg]) -> Html {
  div(class="mobile-back-bar", [
    button(
      class="btn btn-ghost btn-sm",
      attrs=@html.Attrs::build().attribute("type", "button"),
      on_click=emit(Navigate("/")),
      "← Queue",
    ),
    button(
      class="btn btn-secondary btn-sm",
      attrs=@html.Attrs::build().attribute("type", "button"),
      on_click=emit(OpenMobileInspector),
      "Inspector",
    ),
  ])
}

///|
fn detail_pane(model : Model, key : String, emit : @cmd.Emit[Msg]) -> Html {
  // A detail is only rendered for the task the URL names; a snapshot for another
  // task (or none yet) shows the loading state instead.
  let current = match model.detail {
    Some(detail) =>
      if detail.task.id.to_string() == key {
        Some(detail)
      } else {
        None
      }
    None => None
  }
  match current {
    None =>
      // A task URL with no snapshot yet: the first detail request is in flight.
      section(
        class="center-panel",
        attrs=@html.Attrs::build().attribute("aria-label", "Task stream"),
        [
          task_mobile_bar(emit),
          div(
            class="pane-empty",
            attrs=@html.Attrs::build().attribute("role", "status"),
            [p("Loading task…")],
          ),
        ],
      )
    Some(detail) => {
      let task = detail.task
      let in_review = task.status == @domain.InReview
      let blocked = is_blocked(task.status)
      let failed = task.status == @domain.Failed
      let project_name = match project_of(model.projects, task.project_id) {
        Some(project) => project.name
        None => ""
      }
      let banner = banner_for(task)
      section(
        class="center-panel",
        attrs=@html.Attrs::build().attribute("aria-label", "Task stream"),
        [
          task_mobile_bar(emit),
          header(class="center-header", [
            div(class="center-header-inner", [
              div(class="center-head-main", [
                h2(class="center-title", task.title),
                div(class="center-meta", [
                  span(class="center-id", task.id.to_string()),
                  status_badge(task.status),
                  priority_badge(task.priority),
                  if project_name.length() > 0 {
                    span(class="center-project", project_name)
                  } else {
                    text("")
                  },
                  span([
                    text("Updated "),
                    time(
                      attrs=@html.Attrs::build()
                        .attribute("datetime", format_time(task.updated_at))
                        .attribute(
                          "title",
                          format_full_datetime(task.updated_at),
                        ),
                      format_datetime(task.updated_at),
                    ),
                  ]),
                ]),
              ]),
              div(class="center-head-actions", [
                button(
                  class="panel-icon-btn",
                  attrs=@html.Attrs::build().attribute(
                    "aria-label", "Close task",
                  ),
                  on_click=emit(CloseTask),
                  "×",
                ),
              ]),
            ]),
          ]),
          div(class="center-scroll", [
            div(class="stream-column", [
              body_block(model, emit),
              section(
                class=if blocked || failed {
                  "composer-section is-blocked"
                } else if in_review {
                  "composer-section is-review"
                } else {
                  "composer-section"
                },
                [
                  match banner {
                    Some((title, sub, tone)) =>
                      div(class="composer-review-head", [
                        span(
                          class=if tone == "blocked" {
                            "composer-review-title is-blocked"
                          } else {
                            "composer-review-title"
                          },
                          title,
                        ),
                        span(class="composer-review-sub", [
                          if task.status_detail.length() > 0 {
                            span(
                              class="composer-status-detail",
                              task.status_detail,
                            )
                          } else {
                            text("")
                          },
                          text(sub),
                        ]),
                      ])
                    None =>
                      if blocked {
                        div(class="composer-review-head", [
                          span(
                            class="composer-review-title is-blocked",
                            "Blocked",
                          ),
                          span(
                            class="composer-review-sub",
                            if detail.attempt is Some(_) {
                              "Unblock it to let the running session continue, or add a comment."
                            } else {
                              "This task is not dispatched until it is unblocked. Add a comment or unblock it."
                            },
                          ),
                        ])
                      } else if in_review {
                        div(class="composer-review-head", [
                          span(
                            class="composer-review-title",
                            "Ready for review",
                          ),
                          span(
                            class="composer-review-sub",
                            "Approve as-is, or describe what needs to change to re-queue for dispatch.",
                          ),
                        ])
                      } else {
                        text("")
                      }
                  },
                  form(class="composer-form", [
                    div(
                      class=if in_review {
                        "composer-box is-review"
                      } else if blocked {
                        "composer-box is-blocked"
                      } else {
                        "composer-box"
                      },
                      [
                        textarea(
                          class="composer-textarea",
                          placeholder=if blocked {
                            "Explain what is blocked, or what unblocked this task…"
                          } else if in_review {
                            "Write review notes or explain what needs to change…"
                          } else {
                            "Add a comment or instructions for the next agent run…"
                          },
                          value=model.comment,
                          on_input=@cmd.Emit(fn(value) {
                            emit(CommentChanged(value))
                          }),
                          "",
                        ),
                        div(class="composer-toolbar", [
                          span(
                            class="composer-hint",
                            "Markdown supported · ⌘↵ to comment",
                          ),
                          div(class="action-group", [
                            button(
                              class="btn btn-ghost btn-sm",
                              on_click=emit(CommentRequested),
                              "Comment",
                            ),
                            if can_block(task.status) {
                              button(
                                class="btn btn-secondary btn-sm",
                                on_click=emit(BlockRequested),
                                "Block",
                              )
                            } else {
                              text("")
                            },
                            if in_review {
                              button(
                                class="btn btn-secondary btn-sm",
                                on_click=emit(ChangesRequested),
                                "Request changes",
                              )
                            } else {
                              text("")
                            },
                            if in_review {
                              button(
                                class="btn btn-primary btn-sm",
                                on_click=emit(ApproveRequested),
                                "Approve",
                              )
                            } else {
                              text("")
                            },
                            if failed {
                              button(
                                class="btn btn-primary btn-sm",
                                on_click=emit(RetryRequested),
                                "Retry",
                              )
                            } else {
                              text("")
                            },
                            if blocked {
                              button(
                                class="btn btn-primary btn-sm",
                                on_click=emit(UnblockRequested),
                                if detail.attempt is Some(_) {
                                  "Unblock"
                                } else {
                                  "Unblock & re-queue"
                                },
                              )
                            } else {
                              text("")
                            },
                          ]),
                        ]),
                      ],
                    ),
                  ]),
                ],
              ),
              section(class="stream-section", [
                div(class="stream-section-head", [
                  h3(class="stream-heading", "Activity & comments"),
                  span(
                    class="muted-small",
                    detail.activity.length().to_string() +
                    (if detail.activity.length() == 1 {
                      " event"
                    } else {
                      " events"
                    }),
                  ),
                ]),
                ul(
                  class="activity-list",
                  detail.activity.map(fn(item) { activity_item(item) }),
                ),
              ]),
            ]),
          ]),
        ],
      )
    }
  }
}

///|
/// "Task not found": a direct link to a deleted or never-existing task. The
/// address is kept and the queue is one click away, matching main's
/// `TaskNotFound`.
fn task_not_found(key : String, emit : @cmd.Emit[Msg]) -> Html {
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "Task not found"),
    [
      div(class="mobile-back-bar", [
        route_link("btn btn-ghost btn-sm", "/", emit, [text("← Queue")]),
      ]),
      div(class="pane-empty", [
        h2("Task not found"),
        p(key + " does not exist or was deleted."),
        route_link("btn btn-secondary", "/", emit, [text("Back to queue")]),
      ]),
    ],
  )
}

///|
/// The 404 page for an address that is not part of the dashboard (main's
/// `NotFoundPage`).
fn not_found_page(emit : @cmd.Emit[Msg]) -> Html {
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "Page not found"),
    [
      div(class="mobile-back-bar", [
        route_link("btn btn-ghost btn-sm", "/", emit, [text("← Queue")]),
      ]),
      div(class="pane-empty", [
        h2("Page not found"),
        p("That address is not part of the Gilir dashboard."),
        route_link("btn btn-secondary", "/", emit, [text("Back to queue")]),
      ]),
    ],
  )
}

///|
fn new_task_pane(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "New task composer"),
    [
      div(class="mobile-back-bar", [
        button(
          class="btn btn-ghost btn-sm",
          attrs=@html.Attrs::build().attribute("type", "button"),
          on_click=emit(Navigate("/")),
          "← Queue",
        ),
      ]),
      header(class="center-header", [
        div(class="center-header-inner", [
          div(class="center-head-main", [
            h2(class="center-title", "New task"),
            div(class="center-meta", [span("Queue work for OpenCode dispatch")]),
          ]),
          button(
            class="btn btn-secondary btn-sm",
            attrs=@html.Attrs::build().attribute("type", "button"),
            on_click=emit(Navigate("/")),
            "Cancel",
          ),
        ]),
      ]),
      div(class="center-scroll", [
        div(class="stream-column", [
          // Submitting the form (Enter or the Create button) must not reload the
          // page: Rabbita calls preventDefault, and Create is the submit action.
          form(class="stack", on_submit=emit(CreateRequested), [
            div(class="field", [
              label(class="field-label", "Title"),
              input(
                class="input",
                value=model.title,
                placeholder="Implement retry handling",
                on_input=@cmd.Emit(fn(value) { emit(TitleChanged(value)) }),
              ),
            ]),
            div(class="field", [
              div(class="field-label-row", [
                label(class="field-label", "Body"),
                div(
                  class="segmented segmented-compact",
                  attrs=@html.Attrs::build()
                    .attribute("role", "group")
                    .attribute("aria-label", "Body mode"),
                  [
                    button(
                      class="segmented-item active",
                      attrs=@html.Attrs::build().attribute("type", "button"),
                      "Write",
                    ),
                  ],
                ),
              ]),
              textarea(
                class="textarea",
                value=model.body,
                placeholder="Describe the goal, constraints, and acceptance criteria…",
                attrs=@html.Attrs::build().attribute("rows", "6"),
                on_input=@cmd.Emit(fn(value) { emit(BodyChanged(value)) }),
                "",
              ),
              p(class="field-hint", "Markdown is supported."),
            ]),
            div(class="field", [
              label(class="field-label", "Repository"),
              if model.repos.length() == 0 {
                p(
                  class="field-hint",
                  "Add a repository before creating a task.",
                )
              } else {
                select(
                  class="select",
                  on_change=@cmd.Emit(fn(value) { emit(RepoChanged(value)) }),
                  model.repos.map(fn(repo) {
                    option(
                      value=repo.id.to_string(),
                      match basename(repo.path) {
                        "" => repo.path
                        name => name
                      },
                    )
                  }),
                )
              },
            ]),
            if model.error.length() > 0 {
              p(
                class="field-error",
                attrs=@html.Attrs::build().attribute("role", "alert"),
                model.error,
              )
            } else {
              text("")
            },
            div(class="form-actions", [
              button(
                class="btn btn-secondary",
                attrs=@html.Attrs::build().attribute("type", "button"),
                on_click=emit(Navigate("/")),
                "Cancel",
              ),
              button(
                class="btn btn-primary",
                attrs=@html.Attrs::build().attribute("type", "submit"),
                "Create task",
              ),
            ]),
          ]),
        ]),
      ]),
    ],
  )
}

///|
fn projects_view(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute(
      "aria-label", "Projects and repositories",
    ),
    [
      div(class="mobile-back-bar", [
        button(
          class="btn btn-ghost btn-sm",
          attrs=@html.Attrs::build().attribute("type", "button"),
          on_click=emit(Navigate("/")),
          "← Back to queue",
        ),
      ]),
      header(class="center-header", [
        div(class="center-header-inner", [
          div(class="center-head-main", [
            h2(class="center-title", "Projects & Repos"),
            div(class="center-meta", [
              span("Manage projects and their linked repositories"),
            ]),
          ]),
        ]),
      ]),
      div(class="center-scroll", [
        div(class="manage-view", [
          section(class="manage-section", [
            div(class="manage-head", [
              h3("Projects"),
              span(class="manage-count", model.projects.length().to_string()),
            ]),
            if model.projects.length() == 0 {
              div(class="manage-empty", "No projects yet.")
            } else {
              ul(
                class="manage-rows",
                model.projects.map(fn(project) {
                  li(class="project-row", [
                    div(class="project-main", [
                      span(class="project-name", project.name),
                      span(class="project-metric", [
                        span(class="project-metric-label", "ID"),
                        span(project.id.to_string()),
                      ]),
                    ]),
                  ])
                }),
              )
            },
          ]),
          section(class="manage-section", [
            div(class="manage-head", [
              h3("Repositories"),
              span(class="manage-count", model.repos.length().to_string()),
            ]),
            if model.repos.length() == 0 {
              div(class="manage-empty", "No repositories connected yet.")
            } else {
              ul(
                class="manage-rows",
                model.repos.map(fn(repo) {
                  li(class="repo-row", [
                    div(class="repo-main", [
                      span(class="repo-name", basename(repo.path)),
                      span(class="repo-path", repo.path),
                    ]),
                    div(
                      class="repo-links",
                      span(
                        class="muted-small",
                        "Projects " +
                        repo.project_ids
                        .map(fn(id) { id.to_string() })
                        .join(", "),
                      ),
                    ),
                  ])
                }),
              )
            },
          ]),
        ]),
      ]),
    ],
  )
}

///|
/// The header service state main shows: `unknown` with no status, `warning` when
/// the watcher reports an OpenCode error, else paused or running.
fn service_state(service : ServiceView?) -> String {
  match service {
    Some(view) => view.state()
    None => "unknown"
  }
}

///|
fn service_state_label(state : String) -> String {
  match state {
    "warning" => "Warning"
    "paused" => "Paused"
    "running" => "Running"
    _ => "Unknown"
  }
}

///|
/// `"-"` when a count is unknown, matching main's `activeCount`/`maxCount`.
fn count_text(value : Int32?) -> String {
  match value {
    Some(number) => number.to_string()
    None => "-"
  }
}

///|
/// The app header: brand, service strip and the call to action. Split out so a
/// test can check the CTA without the queue's own "New task" link matching.
fn view_header(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let service = model.service
  let state = service_state(service)
  let state_label = service_state_label(state)
  let max = match service {
    Some(view) => view.max_concurrency
    None => None
  }
  let occupied = match service {
    Some(view) => view.occupied
    None => None
  }
  let paused = match service {
    Some(view) => view.paused
    None => false
  }
  // Main draws slot dots only for a sane, bounded concurrency; the filled count
  // never exceeds the number of dots.
  let slots : Array[Html] = match max {
    Some(limit) if limit >= 1 && limit <= 8 => {
      let filled = match occupied {
        Some(used) => if used > limit { limit } else { used }
        None => 0
      }
      let cells : Array[Html] = []
      for index in 0..<limit {
        // The group carries `aria-hidden`; the dots themselves need none.
        cells.push(
          span(
            class=if index < filled {
              "service-slot busy"
            } else {
              "service-slot"
            },
            "",
          ),
        )
      }
      cells
    }
    _ => []
  }
  let slot_row = if slots.length() > 0 {
    span(
      class="service-slots",
      attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
      slots,
    )
  } else {
    text("")
  }
  let can_decrease = match max {
    Some(limit) => limit > 1 && !model.concurrency_busy
    None => false
  }
  let can_increase = match max {
    _ => max is Some(_) && !model.concurrency_busy
  }
  header(class="app-header", [
    div(class="header-inner", [
      div(class="header-left", [
        // The queue-panel toggle sits at the header's left edge.
        button(
          class=if model.left_open {
            "panel-icon-btn desktop-panel-toggle active"
          } else {
            "panel-icon-btn desktop-panel-toggle"
          },
          attrs=icon_into(
            @html.Attrs::build()
            .attribute("type", "button")
            .attribute(
              "aria-label",
              if model.left_open {
                "Hide queue panel"
              } else {
                "Show queue panel"
              },
            )
            .attribute(
              "aria-pressed",
              if model.left_open {
                "true"
              } else {
                "false"
              },
            )
            .attribute(
              "title",
              if model.left_open {
                "Hide queue panel"
              } else {
                "Show queue panel"
              },
            ),
            left_panel_icon_svg,
          ),
          on_click=emit(ToggleLeftPanel),
          "",
        ),
        span(
          class="header-divider",
          attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
          "",
        ),
        div(class="brand", [
          span(
            class="brand-mark",
            attrs=icon_into(
              @html.Attrs::build().attribute("aria-hidden", "true"),
              brand_mark_svg,
            ),
            "",
          ),
          h1(class="brand-name", "Gilir"),
        ]),
      ]),
      div(class="header-actions", [
        if model.notice.length() > 0 {
          div(
            class="header-notice",
            attrs=@html.Attrs::build()
              .attribute("role", "status")
              .attribute("aria-live", "polite"),
            [
              span(
                class="header-notice-dot",
                attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
                "",
              ),
              span(model.notice),
            ],
          )
        } else {
          text("")
        },
        div(
          class="service-strip " + state,
          attrs=@html.Attrs::build()
            .attribute("role", "group")
            .attribute("aria-label", "Dispatch service controls"),
          [
            span(class="service-segment service-state", [
              span(
                class="service-dot",
                attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
                "",
              ),
              span(state_label),
            ]),
            span(
              class="service-segment service-meter",
              attrs=@html.Attrs::build().attribute(
                "title", "Dispatch slots in use / max concurrency",
              ),
              [
                slot_row,
                span(count_text(occupied) + "/" + count_text(max)),
                span(
                  class="sr-only",
                  count_text(occupied) +
                  " of " +
                  count_text(max) +
                  " dispatch slots in use",
                ),
              ],
            ),
            div(
              class="stepper-group",
              attrs=@html.Attrs::build()
                .attribute("role", "group")
                .attribute("aria-label", "Max concurrency"),
              [
                button(
                  class="stepper-btn",
                  attrs=icon_into(
                    @html.Attrs::build()
                    .attribute("type", "button")
                    .attribute("aria-label", "Decrease max concurrency")
                    .attribute("title", "Decrease max concurrency"),
                    stepper_minus_svg,
                  ),
                  on_click=emit(ConcurrencyStepped(-1)),
                  disabled=!can_decrease,
                  "",
                ),
                button(
                  class="stepper-btn",
                  attrs=icon_into(
                    @html.Attrs::build()
                    .attribute("type", "button")
                    .attribute("aria-label", "Increase max concurrency")
                    .attribute("title", "Increase max concurrency"),
                    stepper_plus_svg,
                  ),
                  on_click=emit(ConcurrencyStepped(1)),
                  disabled=!can_increase,
                  "",
                ),
              ],
            ),
            button(
              class="service-toggle-btn",
              attrs=@html.Attrs::build().attribute("type", "button"),
              on_click=emit(PauseToggled),
              disabled=service is None || model.pause_busy,
              if model.pause_busy {
                "…"
              } else if paused {
                "Resume"
              } else {
                "Pause"
              },
            ),
          ],
        ),
        route_link("btn btn-primary header-cta", primary_href(model), emit, [
          text(primary_label(model)),
        ]),
        // The inspector toggle sits at the header's right edge, only on a task
        // page where there is an inspector to toggle.
        if show_inspector(model) {
          span(
            class="header-divider",
            attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
            "",
          )
        } else {
          text("")
        },
        if show_inspector(model) {
          button(
            class=if model.right_open {
              "panel-icon-btn desktop-panel-toggle active"
            } else {
              "panel-icon-btn desktop-panel-toggle"
            },
            attrs=icon_into(
              @html.Attrs::build()
              .attribute("type", "button")
              .attribute(
                "aria-label",
                if model.right_open {
                  "Hide inspector panel"
                } else {
                  "Show inspector panel"
                },
              )
              .attribute(
                "aria-pressed",
                if model.right_open {
                  "true"
                } else {
                  "false"
                },
              )
              .attribute(
                "title",
                if model.right_open {
                  "Hide inspector panel"
                } else {
                  "Show inspector panel"
                },
              ),
              right_panel_icon_svg,
            ),
            on_click=emit(ToggleRightPanel),
            "",
          )
        } else {
          text("")
        },
      ]),
    ]),
  ])
}

///|
/// The warning main shows above the workbench, highest precedence first: a
/// dropped live-update stream, then an OpenCode watcher error, then a failed
/// queue-status read. The title and body are separate so the title renders bold.
fn watcher_warning(model : Model) -> (String, String)? {
  // main's nested ternary: liveError, then a non-empty watcher_error, then the
  // status error — which applies whether or not an earlier snapshot survived.
  match model.live_error {
    Some(error) => Some(("Live updates unavailable.", error))
    None =>
      match model.service {
        Some(view) if view.watcher_error.length() > 0 =>
          Some(("OpenCode warning.", view.watcher_error))
        _ =>
          match model.service_error {
            Some(error) => Some(("Queue status unavailable.", error))
            None => None
          }
      }
  }
}

///|
/// Whether the inspector belongs on screen: a task page whose task exists.
fn show_inspector(model : Model) -> Bool {
  match model.selected_key() {
    Some(key) => model.missing != Some(key)
    None => false
  }
}

///|
/// Which layer a phone shows: the queue route, the inspector overlay for the
/// task it was opened on, or the center panel. Mirrors main's `mobileLayer`.
fn mobile_layer(model : Model) -> String {
  // A layer is only chosen when its panel actually renders. Otherwise a phone
  // would hide the queue and center for an inspector that `right_open == false`
  // (or a now-missing task) keeps off screen, leaving a blank workbench.
  match model.route {
    Queue => "queue"
    _ =>
      match (model.selected_key(), model.mobile_inspector_for) {
        (Some(key), Some(open)) =>
          if key == open && show_inspector(model) && model.right_open {
            "inspector"
          } else {
            "center"
          }
        _ => "center"
      }
  }
}

///|
/// A resizer between two panels. The drag itself lives in JS; the model only
/// tracks the `dragging` class and the released width.
fn panel_resizer(
  side : PanelSide,
  dragging : Bool,
  class : String,
  label : String,
  emit : @cmd.Emit[Msg],
) -> Html {
  div(
    class=if dragging { class + " dragging" } else { class },
    attrs=@html.Attrs::build()
      .attribute("role", "separator")
      .attribute("aria-orientation", "vertical")
      .attribute("aria-label", label)
      .on_pointerdown(fn(event) {
        event.prevent_default()
        emit(ResizeStarted(side, event.get_client_x()))
      }),
    "",
  )
}

///|
fn main_view(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let visible = match model.filter {
    None => model.tasks
    Some(filter) =>
      model.tasks.filter(fn(task) {
        task.status == filter || task.status.is_within(filter)
      })
  }
  let warning = watcher_warning(model)
  let inspector = show_inspector(model)
  let layer = mobile_layer(model)
  let workbench_class = match layer {
    "queue" => "workbench"
    "inspector" => "workbench mobile-inspector-open"
    _ => "workbench mobile-center-open"
  }
  div(class="app", [
    // A fragment link must reach the browser: the captured-link listener would
    // otherwise swallow it.
    a(class="skip-link", href="#main", escape=true, "Skip to content"),
    view_header(model, emit),
    match warning {
      Some((title, body)) =>
        div(
          class="watcher-banner",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          [
            span(
              class="watcher-banner-dot",
              attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
              "",
            ),
            span(class="watcher-banner-text", [strong(title), text(" " + body)]),
            button(
              class="btn btn-ghost btn-sm",
              attrs=@html.Attrs::build().attribute("type", "button"),
              on_click=emit(
                if model.live_error is Some(_) {
                  RetryLive
                } else {
                  RetryService
                },
              ),
              "Retry",
            ),
          ],
        )
      None => text("")
    },
    match model.projects_error {
      Some(error) =>
        div(
          class="banner warning",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          [
            span("Project list refresh failed. " + error),
            button(
              class="btn btn-ghost btn-sm",
              attrs=@html.Attrs::build().attribute("type", "button"),
              on_click=emit(RetryProjects),
              "Retry",
            ),
          ],
        )
      None => text("")
    },
    match model.repos_error {
      Some(error) =>
        div(
          class="banner warning",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          [
            span("Repository list refresh failed. " + error),
            button(
              class="btn btn-ghost btn-sm",
              attrs=@html.Attrs::build().attribute("type", "button"),
              on_click=emit(RetryRepos),
              "Retry",
            ),
          ],
        )
      None => text("")
    },
    main_(
      class=workbench_class,
      attrs=@html.Attrs::build().attribute("id", "main"),
      [
        // Every slot stays in place with an empty `text("")` when its panel is
        // hidden: Rabbita diffs children by position, so removing one would let
        // the center panel be diffed against the old `<aside>` and recreated,
        // losing its scroll and focus.
        if model.left_open {
          aside(
            class="queue-panel",
            attrs=@html.Attrs::build()
              .attribute("aria-label", "Queue sidebar")
              .style("width", model.left_width.to_string() + "px"),
            [
              div(class="queue-panel-top", [
                div(class="queue-panel-bar", [
                  select(
                    class="select queue-scope-select",
                    on_change=@cmd.Emit(fn(value) {
                      emit(SetFilter(filter_from_text(value)))
                    }),
                    [
                      option(value="", "All statuses"),
                      option(value="waiting", "Waiting"),
                      option(value="in-review", "In review"),
                      option(value="in-progress", "In progress"),
                      option(value="blocked", "Blocked"),
                      option(value="failed", "Failed"),
                      option(value="todo", "Todo"),
                      option(value="backlog", "Backlog"),
                      option(value="done", "Done"),
                    ],
                  ),
                  button(
                    class="filter-icon-btn",
                    attrs=@html.Attrs::build().attribute(
                      "aria-label", "More filters",
                    ),
                    "≡",
                  ),
                ]),
              ]),
              div(
                class="queue-scroll",
                attrs=@html.Attrs::build().attribute(
                  "aria-labelledby", "tasks-title",
                ),
                [
                  if model.tasks.length() == 0 {
                    div(class="queue-empty", [
                      h3("Queue is clear"),
                      p(
                        "Create a task to place work in the local dispatch queue.",
                      ),
                    ])
                  } else {
                    task_list(model, visible, emit)
                  },
                ],
              ),
              footer(class="queue-panel-foot", [
                route_link_html(
                  match model.route {
                    Projects | AddRepo => "panel-foot-link active"
                    _ => "panel-foot-link"
                  },
                  footer_href(model.route),
                  emit,
                  folder_icon_svg +
                  "<span>Projects &amp; Repos</span>" +
                  "<span class=\"panel-foot-meta\">" +
                  model.repos.length().to_string() +
                  " · " +
                  model.projects.length().to_string() +
                  "</span>",
                ),
              ]),
            ],
          )
        } else {
          text("")
        },
        if model.left_open {
          panel_resizer(
            QueueSide,
            model.dragging == Some(QueueSide),
            "panel-resizer",
            "Resize queue panel",
            emit,
          )
        } else {
          text("")
        },
        // The URL decides the center pane. A task route always shows the task,
        // whichever page was open when its row was clicked.
        match model.route {
          Queue => queue_overview(model, emit)
          NewTask => new_task_pane(model, emit)
          TaskPage(key) =>
            if model.missing == Some(key) {
              task_not_found(key, emit)
            } else {
              detail_pane(model, key, emit)
            }
          // The add-repository form is a separate finding; both management URLs
          // currently render the same Projects view.
          Projects | AddRepo => projects_view(model, emit)
          NotFound => not_found_page(emit)
        },
        if inspector && model.right_open {
          panel_resizer(
            InspectorSide,
            model.dragging == Some(InspectorSide),
            "panel-resizer inspector-resizer",
            "Resize inspector panel",
            emit,
          )
        } else {
          text("")
        },
        if inspector && model.right_open {
          inspector_panel(model, emit)
        } else {
          text("")
        },
      ],
    ),
  ])
}

///|
fn filter_from_text(text : String) -> TaskStatus? {
  match text {
    "" => None
    value =>
      match @domain.StatusFilter::parse(value) {
        Some(filter) => Some(filter.leaf())
        None => None
      }
  }
}

///|
fn queue_overview(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let reviews = model.tasks.filter(fn(task) { task.status == @domain.InReview })
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "Workspace overview"),
    [
      div(class="center-scroll", [
        div(class="overview-shell", [
          div(class="overview-head", [
            h2("Dispatch queue"),
            p(
              "Select a task from the queue panel to inspect its body, OpenCode sessions, and activity, or queue new work.",
            ),
            div(class="overview-actions", [
              route_link("btn btn-primary", "/tasks/new", emit, [
                text("New task"),
              ]),
            ]),
          ]),
          if reviews.length() > 0 {
            div(class="overview-block", [
              div(class="overview-block-head", [
                h3("Ready for review"),
                span(class="muted-small", reviews.length().to_string()),
              ]),
              ul(
                class="overview-list",
                reviews.map(fn(task) {
                  li(class="overview-row", [
                    route_link(
                      "overview-row-btn",
                      task_path(task.id.to_string()),
                      emit,
                      [
                        span(
                          class="task-group-dot status-in-review",
                          attrs=@html.Attrs::build().attribute(
                            "aria-hidden", "true",
                          ),
                          "",
                        ),
                        span(class="task-id", task.id.to_string()),
                        span(
                          class="overview-row-title",
                          if task.title.trim().length() > 0 {
                            task.title
                          } else {
                            "Untitled task"
                          },
                        ),
                        span(
                          class="overview-row-meta",
                          relative_time(task.updated_at),
                        ),
                      ],
                    ),
                  ])
                }),
              ),
            ])
          } else {
            text("")
          },
        ]),
      ]),
    ],
  )
}
