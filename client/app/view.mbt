///|
/// Status label helpers mirroring the original dashboard's `utils.js`/`tone.js`.
/// The string tables in `queue.mbt` are the single source of truth (they also
/// cover unknown values); these typed wrappers serve the detail pane. The HTML
/// classes and their CSS live in the untouched original stylesheet, so the view
/// must emit exactly the same class names the SolidJS app did.
///|
fn status_label(status : TaskStatus) -> String {
  status_label_text(status.to_string())
}

///|
fn substate_label(status : TaskStatus) -> String {
  substate_label_text(status.to_string())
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
  priority_label_text(priority.to_string())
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
fn basename(path : String) -> String {
  let text = path.trim().to_owned()
  let mut end = text.length()
  while end > 0 {
    match text.get_char(end - 1) {
      Some(ch) =>
        if ch == '/' || ch == '\\' {
          end = end - 1
        } else {
          break
        }
      // A trailing surrogate offset is not a char boundary; stop stripping.
      None => break
    }
  }
  let trimmed = text[:end].to_owned()
  // `iter2` walks UTF-16 offsets with their chars, so a surrogate pair is one
  // step and a separator search never lands between its halves.
  let mut start = 0
  for offset, ch in trimmed.iter2() {
    if ch == '/' || ch == '\\' {
      start = offset + ch.utf16_len()
    }
  }
  trimmed[start:].to_owned()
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
/// A queue row link: `route_link` plus `aria-current="page"` on the selected
/// row, so assistive tech names the open task the way main's `TaskRow` does.
fn row_link(
  href : String,
  current : Bool,
  emit : @cmd.Emit[Msg],
  children : Array[Html],
) -> Html {
  let attrs = @html.Attrs::build().on_click(fn(event) {
    if event.get_meta_key() || event.get_ctrl_key() {
      @rabbita.none
    } else {
      emit(Navigate(href))
    }
  })
  if current {
    attrs.attribute("aria-current", "page") |> ignore
  }
  a(class="task-row-open", href~, attrs~, children)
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
/// The four-bar priority mark that leads a queue row. An unknown priority
/// renders no filled bars and a `priority-neutral` tone, matching main.
fn priority_mark_text(priority : String) -> Html {
  let bars = priority_bars_text(priority)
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
    class="priority-mark priority-" + known_priority(priority),
    attrs=@html.Attrs::build().attribute(
      "title",
      "Priority: " + priority_label_text(priority),
    ),
    [
      ..cells,
      span(class="sr-only", "Priority: " + priority_label_text(priority)),
    ],
  )
}

///|
fn repo_for_id(repos : Array[Repo], id : Int64?) -> Repo? {
  match id {
    Some(wanted) => {
      for repo in repos {
        if repo.id == wanted {
          return Some(repo)
        }
      }
      None
    }
    None => None
  }
}

///|
fn project_for_id(projects : Array[Project], id : Int64?) -> Project? {
  match id {
    Some(wanted) => {
      for project in projects {
        if project.id == wanted {
          return Some(project)
        }
      }
      None
    }
    None => None
  }
}

///|
/// The repo name main shows in a row: the path's basename when there is one,
/// else the path itself, and `Repo #<id>` only when the repo is unknown.
fn queue_repo_label(repos : Array[Repo], id : Int64?) -> String {
  match repo_for_id(repos, id) {
    Some(repo) =>
      match basename(repo.path) {
        "" => repo.path
        name => name
      }
    None =>
      match id {
        Some(value) => "Repo #" + value.to_string()
        None => "Repo #-"
      }
  }
}

///|
fn queue_task_row(
  task : QueueTask,
  selected : TaskId?,
  projects : Array[Project],
  repos : Array[Repo],
  emit : @cmd.Emit[Msg],
) -> Html {
  let active = match selected {
    Some(id) => id.to_string() == task.id
    None => false
  }
  let mut classes = "task-row"
  if active {
    classes = classes + " selected"
  }
  if is_blocked_text(task.status) {
    classes = classes + " is-blocked"
  }
  let repo = repo_for_id(repos, task.repo_id)
  let repo_label = queue_repo_label(repos, task.repo_id)
  let project_name = match project_for_id(projects, task.project_id) {
    Some(project) => Some(project.name)
    None => None
  }
  let name = if task.title.trim().length() > 0 {
    task.title
  } else {
    "Untitled task"
  }
  let tone = substate_tone_text(task.status)
  let repo_title = match repo {
    Some(found) => Some(found.path)
    None => None
  }
  let repo_attrs = @html.Attrs::build()
  match repo_title {
    Some(path) => repo_attrs.attribute("title", path) |> ignore
    None => ()
  }
  let repo_span = span(class="task-repo-mono", attrs=repo_attrs, repo_label)
  // main hides the repo when its name equals the project's, so a repo that
  // shares the project name does not read "alpha alpha".
  let show_repo_with_separator = match project_name {
    Some(project) => project != repo_label
    None => false
  }
  let sub_children : Array[Html] = []
  match project_name {
    Some(project) => sub_children.push(span(project))
    None => ()
  }
  if show_repo_with_separator {
    sub_children.push(
      span(attrs=@html.Attrs::build().attribute("aria-hidden", "true"), "/"),
    )
    sub_children.push(repo_span)
  } else if project_name is None {
    sub_children.push(repo_span)
  }
  if tone.length() > 0 {
    let sub_attrs = @html.Attrs::build()
    if task.status_detail.length() > 0 {
      // main passes `status_detail || undefined`, so an empty detail has no
      // tooltip rather than an empty `title`.
      sub_attrs.attribute("title", task.status_detail) |> ignore
    }
    sub_children.push(
      span(
        class="substate-inline tone-" + tone,
        attrs=sub_attrs,
        substate_label_text(task.status),
      ),
    )
  }
  let time_html = match task.updated_at {
    Some(timestamp) =>
      time(
        class="task-time",
        attrs=@html.Attrs::build()
          .attribute("datetime", format_time(timestamp))
          .attribute("title", format_full_datetime(timestamp)),
        relative_time(timestamp),
      )
    None =>
      // main's `timeAttribute`/`formatFullDateTime`: an invalid timestamp has
      // no `datetime`, an "Unknown time" tooltip and a `-` label.
      time(
        class="task-time",
        attrs=@html.Attrs::build().attribute("title", "Unknown time"),
        "-",
      )
  }
  li(
    class=classes,
    [
      row_link(
        task_path(task.id),
        active,
        emit,
        [
          span(class="task-row-top", [
            priority_mark_text(task.priority),
            span(class="task-id", task.id),
            span(class="task-title", name),
          ]),
          span(class="task-row-meta", [span(class="task-row-sub", sub_children), time_html]),
        ],
      ),
    ],
  )
}

///|
/// A group section. The heading button carries the collapse contract:
/// `aria-expanded` follows the state, and `aria-controls` points at the panel
/// that `hidden` removes from the flow.
fn group_section(
  group : QueueGroup,
  model : Model,
  emit : @cmd.Emit[Msg],
) -> Html {
  let collapsed = group_collapsed(
    model.collapsed,
    group.status,
    model.filters.status,
  )
  let heading_id = "task-group-" + group.status + "-heading"
  let panel_id = "task-group-" + group.status + "-panel"
  let rows : Map[String, Html] = Map([])
  for index, task in group.tasks {
    let mut key = task.id
    if key.length() == 0 || rows.contains(key) {
      key = "row-" + index.to_string()
    }
    rows.set(
      key,
      queue_task_row(task, model.selected(), model.projects, model.repos, emit),
    )
  }
  section(
    class="task-group",
    attrs=@html.Attrs::build().attribute("aria-labelledby", heading_id),
    [
      h3(class="task-group-heading", [
        button(
          id=heading_id,
          class="task-group-toggle",
          attrs=@html.Attrs::build()
            .attribute("type", "button")
            .attribute("aria-expanded", if collapsed { "false" } else { "true" })
            .attribute("aria-controls", panel_id),
          on_click=emit(ToggleGroup(group.status)),
          [
            span(
              class=if collapsed {
                "task-group-chevron collapsed"
              } else {
                "task-group-chevron"
              },
              attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
              [
                @svg.svg(
                  width=12,
                  height=12,
                  view_box="0 0 12 12",
                  [
                    @svg.path(
                      d="M4.25 2.75L7.75 6L4.25 9.25",
                      stroke="currentColor",
                      stroke_width=1,
                      fill="none",
                    ),
                  ],
                ),
              ],
            ),
            span(
              class="task-group-dot status-" + group.status,
              attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
              "",
            ),
            span(class="task-group-label", group.label),
            span(class="task-group-count", group.tasks.length().to_string()),
          ],
        ),
      ]),
      div(
        id=panel_id,
        hidden=collapsed,
        [ul(class="task-rows", rows)],
      ),
    ],
  )
}

///|
fn task_list(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  // Sections are keyed by their parent status: a refresh can add an earlier
  // group (a new Waiting row above Todo), and positional reconciliation would
  // reuse the Todo section for Waiting and tear its rows down.
  let sections : Map[String, Html] = Map([])
  for group in group_queue_tasks(model.tasks) {
    sections.set(group.status, group_section(group, model, emit))
  }
  div(class="task-list", sections)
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
                "aria-label",
                "Edit task body",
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
                  if editor.busy { "Saving…" } else { "Save" },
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
                  if editor.mode == Write { "true" } else { "false" },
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
                  if editor.mode == Preview { "true" } else { "false" },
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
          span(class="composer-hint", "Markdown supported · ⌘↵ to save · Esc to cancel"),
          div(class="action-group", [
            button(
              class="btn btn-ghost btn-sm",
              on_click=emit(BodyDiscardRequested),
              "Cancel",
            ),
            button(
              class="btn btn-primary btn-sm",
              on_click=emit(BodySaveRequested),
              if editor.busy { "Saving…" } else { "Save" },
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
    li(
      class="activity-event tone-" + activity_tone(activity),
      [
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
      ],
    )
  }
}

///|
fn banner_for(task : Task) -> (String, String, String)? {
  match task.status {
    @domain.Waiting(@domain.Input) =>
      Some(
        (
          "Waiting for input",
          "The OpenCode session is waiting for an answer. After 15 minutes Gilir frees its slot; answering resumes it.",
          "",
        ),
      )
    @domain.Waiting(@domain.Idle) =>
      Some(
        (
          "Idle",
          "The session stopped without moving the task to review. After 15 minutes Gilir frees its slot.",
          "",
        ),
      )
    @domain.Blocked(@domain.Timeout(@domain.Input)) =>
      Some(
        (
          "Timed out waiting for input",
          "Answer it in OpenCode and the task resumes by itself. It cannot be unblocked or reviewed meanwhile.",
          "blocked",
        ),
      )
    @domain.Blocked(@domain.Timeout(@domain.Idle)) =>
      Some(
        (
          "Timed out idle",
          "Move it to review if the work is done, or unblock it for a fresh attempt.",
          "blocked",
        ),
      )
    @domain.Failed =>
      Some(
        (
          "Failed",
          "Retry to queue a fresh attempt in the same worktree.",
          "blocked",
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
    None => {
      // A task URL with no snapshot yet: the first detail request is in flight.
      section(class="center-panel", [
        div(
          class="pane-empty",
          attrs=@html.Attrs::build().attribute("role", "status"),
          [p("Loading task…")],
        ),
      ])
    }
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
      section(class="center-panel", [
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
                      .attribute(
                        "datetime",
                        format_time(task.updated_at),
                      )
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
                  "aria-label",
                  "Close task",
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
                        span(class="composer-review-title", "Ready for review"),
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
                        span(class="composer-hint", "Markdown supported · ⌘↵ to comment"),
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
      ])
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
  section(class="center-panel", [
    header(class="center-header", [
      div(class="center-header-inner", [
        div(class="center-head-main", [
          h2(class="center-title", "New task"),
          div(class="center-meta", [
            span("Queue work for OpenCode dispatch"),
          ]),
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
              p(class="field-hint", "Add a repository before creating a task.")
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
  ])
}

///|
fn projects_view(model : Model) -> Html {
  section(class="center-panel", [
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
                    span(
                      class="project-metric",
                      [
                        span(class="project-metric-label", "ID"),
                        span(project.id.to_string()),
                      ],
                    ),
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
                      repo.project_ids.map(fn(id) { id.to_string() }).join(", "),
                    ),
                  ),
                ])
              }),
            )
          },
        ]),
      ]),
    ]),
  ])
}


///|
/// The app header: brand, service strip and the call to action. Split out so a
/// test can check the CTA without the queue's own "New task" link matching.
fn view_header(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let state = if model.paused { "paused" } else { "running" }
  let state_label = if model.paused { "Paused" } else { "Running" }
  let slots : Array[Html] = []
  for index in 0..<(model.max_concurrency) {
    slots.push(
      span(
        class=if index < model.slots_used() { "service-slot busy" } else { "service-slot" },
        attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
        "",
      ),
    )
  }
  header(class="app-header", [
    div(class="header-inner", [
      div(class="header-left", [
        span(class="header-divider", attrs=@html.Attrs::build().attribute("aria-hidden", "true"), ""),
        div(class="brand", [
          span(class="brand-mark", attrs=@html.Attrs::build().attribute("aria-hidden", "true"), ""),
          h1(class="brand-name", "Gilir"),
        ]),
      ]),
      div(class="header-actions", [
        if model.error.length() > 0 {
          div(class="header-notice", [
            span(
              class="header-notice-dot",
              attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
              "",
            ),
            span(model.error),
          ])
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
            span(class="service-segment service-meter", [
              span(class="service-slots", slots),
              span(
                model.slots_used().to_string() +
                "/" +
                model.max_concurrency.to_string(),
              ),
            ]),
            div(
              class="stepper-group",
              attrs=@html.Attrs::build()
                .attribute("role", "group")
                .attribute("aria-label", "Max concurrency"),
              [
                button(
                  class="stepper-btn",
                  attrs=@html.Attrs::build().attribute("aria-label", "Decrease max concurrency"),
                  on_click=emit(ConcurrencyRequested(
                    if model.max_concurrency > 1 {
                      model.max_concurrency - 1
                    } else {
                      1
                    },
                  )),
                  "−",
                ),
                button(
                  class="stepper-btn",
                  attrs=@html.Attrs::build().attribute("aria-label", "Increase max concurrency"),
                  on_click=emit(ConcurrencyRequested(model.max_concurrency + 1)),
                  "+",
                ),
              ],
            ),
            button(
              class="service-toggle-btn",
              on_click=emit(PauseRequested(!model.paused)),
              (if model.paused { "Resume" } else { "Pause" }),
            ),
          ],
        ),
        route_link(
          "btn btn-primary header-cta",
          primary_href(model),
          emit,
          [text(primary_label(model))],
        ),
      ]),
    ]),
  ])
}

///|
/// The queue filter bar and the "More filters" panel, ported from
/// `Filters.jsx`. Fixed ids keep the sr-only labels associated with their
/// selects across re-renders; every option carries an explicit `selected` so a
/// reset moves the control back, which a property-setting `select` would not do
/// on its own.
fn queue_filters(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let filters = model.filters
  let extra = filters.extra_count()
  let show_extra = model.more_filters || extra > 0
  let more_label = if extra > 0 {
    "More filters (" + extra.to_string() + " active)"
  } else {
    "More filters"
  }
  // main supplies projects and repositories in creation order; the port's store
  // returns them by name and path, so order them by id for the option lists.
  let projects = projects_in_id_order(model.projects)
  let repos = repos_in_id_order(model.repos)
  let (grouped, groups) = repo_groups(projects, repos, filters.project)
  let mut repo_count = 0
  for group in groups {
    repo_count = repo_count + group.repos.length()
  }
  let project_options : Array[Html] = [
    option(value="", selected=filters.project.length() == 0, "All projects"),
  ]
  for project in projects {
    let value = project.id.to_string()
    project_options.push(option(value~, selected=filters.project == value, project.name))
  }
  let status_options : Array[Html] = [
    option(value="", selected=filters.status.length() == 0, "All statuses"),
  ]
  for (status, label) in queue_groups() {
    status_options.push(option(value=status, selected=filters.status == status, label))
  }
  let repo_options : Array[Html] = [
    option(value="", selected=filters.repo.length() == 0, "All repos"),
  ]
  for group in groups {
    let repo_children : Array[Html] = []
    for repo in group.repos {
      let value = repo.id.to_string()
      repo_children.push(
        option(
          value~,
          title=repo.path,
          selected=filters.repo == value,
          match basename(repo.path) {
            "" => repo.path
            name => name
          },
        ),
      )
    }
    if grouped {
      repo_options.push(optgroup(label=group.label, repo_children))
    } else {
      for child in repo_children {
        repo_options.push(child)
      }
    }
  }
  let priority_options : Array[Html] = [
    option(value="", selected=filters.priority.length() == 0, "All priorities"),
  ]
  for priority in ["urgent", "high", "medium", "low"] {
    priority_options.push(
      option(
        value=priority,
        selected=filters.priority == priority,
        priority_label_text(priority),
      ),
    )
  }
  let extra_panel : Array[Html] = []
  if show_extra {
    extra_panel.push(
      div(class="extra-filters", [
        div(class="extra-filters-row", [
          div([
            label(
              class="sr-only",
              attrs=@html.Attrs::build().attribute("for", "queue-filter-repo"),
              "Repository",
            ),
            repo_select(filters, repo_count, repo_options, emit),
          ]),
          div([
            label(
              class="sr-only",
              attrs=@html.Attrs::build().attribute("for", "queue-filter-priority"),
              "Priority",
            ),
            select(
              id="queue-filter-priority",
              class="select filter-control",
              attrs=@html.Attrs::build().value_prop(filters.priority),
              on_change=@cmd.Emit(fn(value) { emit(SetFilter(Priority, value)) }),
              priority_options,
            ),
          ]),
        ]),
        div(class="extra-filters-foot", [
          if filters.has_filters() {
            button(
              class="btn btn-ghost btn-sm",
              attrs=@html.Attrs::build().attribute("type", "button"),
              on_click=emit(ClearFilters),
              "Reset",
            )
          } else {
            text("")
          },
        ]),
      ]),
    )
  }
  let bar : Array[Html] = [
    label(
      class="sr-only",
      attrs=@html.Attrs::build().attribute("for", "queue-filter-project"),
      "Project",
    ),
    select(
      id="queue-filter-project",
      class="select queue-scope-select",
      attrs=@html.Attrs::build().value_prop(filters.project),
      on_change=@cmd.Emit(fn(value) { emit(SetFilter(Project, value)) }),
      project_options,
    ),
    label(
      class="sr-only",
      attrs=@html.Attrs::build().attribute("for", "queue-filter-status"),
      "Status",
    ),
    select(
      id="queue-filter-status",
      class="select queue-scope-select",
      attrs=@html.Attrs::build().value_prop(filters.status),
      on_change=@cmd.Emit(fn(value) { emit(SetFilter(Status, value)) }),
      status_options,
    ),
    button(
      class=if show_extra { "filter-icon-btn active" } else { "filter-icon-btn" },
      attrs=@html.Attrs::build()
        .attribute("type", "button")
        .attribute("aria-expanded", if show_extra { "true" } else { "false" })
        .attribute("aria-label", more_label)
        .attribute("title", more_label),
      on_click=emit(ToggleMoreFilters),
      [
        @svg.svg(
          width=14,
          height=14,
          view_box="0 0 16 16",
          [
            @svg.path(
              d="M2.5 4.25H13.5M4.5 8H11.5M6.5 11.75H9.5",
              stroke="currentColor",
              fill="none",
            ),
          ],
        ),
        if extra > 0 {
          span(class="filter-count", extra.to_string())
        } else {
          text("")
        },
      ],
    ),
  ]
  // The refresh spinner shows while a same-query refresh keeps rows on screen.
  if model.tasks_loading && model.tasks.length() > 0 {
    bar.push(
      span(
        class="task-refresh",
        attrs=@html.Attrs::build().attribute("role", "status"),
        [span(class="sr-only", "Refreshing tasks")],
      ),
    )
  }
  div(
    class="queue-panel-top",
    attrs=@html.Attrs::build().attribute("aria-label", "Queue filters"),
    [div(class="queue-panel-bar", bar), ..extra_panel],
  )
}

///|
/// The repository filter select. It is disabled with an explanatory tooltip
/// when the project scope has no repositories, matching main's `repoCount === 0`
/// branch; the title is only set in that case.
fn repo_select(
  filters : QueueFilters,
  repo_count : Int32,
  options : Array[Html],
  emit : @cmd.Emit[Msg],
) -> Html {
  let attrs = @html.Attrs::build().value_prop(filters.repo)
  if repo_count == 0 {
    attrs.attribute("title", "No repositories match this project") |> ignore
  }
  select(
    id="queue-filter-repo",
    class="select filter-control",
    disabled=repo_count == 0,
    attrs~,
    on_change=@cmd.Emit(fn(value) { emit(SetFilter(Repo, value)) }),
    options,
  )
}

///|
/// The queue list panel, ported from `TaskListPanel.jsx`: the error banner,
/// the loading state, the grouped list or the matching empty state. `#tasks`
/// and `aria-busy` are the panel's stable identity for assistive tech.
fn task_list_panel(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let has_rows = model.tasks.length() > 0
  let has_repos = model.repos.length() > 0
  // Keyed by role so the banner, loader, list and empty state never reconcile
  // into one another and tear down the rows (and their focus) on a refresh.
  let children : Map[String, Html] = Map([])
  match model.tasks_error {
    Some(message) =>
      children.set(
        "banner",
        div(
          class="banner warning",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          [
            span(
              (if has_rows {
                "Live updates paused. "
              } else {
                "Could not load tasks. "
              }) +
              message,
            ),
            button(
              class="btn btn-ghost btn-sm",
              attrs=@html.Attrs::build().attribute("type", "button"),
              on_click=emit(TasksRetry),
              "Retry",
            ),
          ],
        ),
      )
    None => ()
  }
  if model.tasks_loading && !has_rows && has_repos {
    children.set(
      "loading",
      div(
        class="queue-loading",
        attrs=@html.Attrs::build().attribute("role", "status"),
        "Loading tasks…",
      ),
    )
  }
  if has_rows {
    children.set("list", task_list(model, emit))
  }
  if !model.tasks_loading && !has_rows {
    if !has_repos {
      children.set(
        "empty",
        div(class="queue-empty", [
          h3("No repositories connected"),
          p("Connect a local Git repository to start queuing work."),
          route_link("btn btn-primary btn-sm", "/projects/repos/new", emit, [
            text("Add repository"),
          ]),
        ]),
      )
    } else if model.filters.has_filters() {
      children.set(
        "empty",
        div(class="queue-empty", [
          h3("No matching tasks"),
          p("Widen your active filters to see other tasks in the queue."),
          button(
            class="btn btn-secondary btn-sm",
            attrs=@html.Attrs::build().attribute("type", "button"),
            on_click=emit(ClearFilters),
            "Clear filters",
          ),
        ]),
      )
    } else {
      children.set(
        "empty",
        div(class="queue-empty", [
          h3("Queue is clear"),
          p("Create a task to place work in the local dispatch queue."),
          route_link("btn btn-primary btn-sm", "/tasks/new", emit, [text("New task")]),
        ]),
      )
    }
  }
  div(
    id="tasks",
    class="queue-scroll",
    attrs=@html.Attrs::build()
      .attribute("aria-labelledby", "tasks-title")
      .attribute("aria-busy", if model.tasks_loading { "true" } else { "false" }),
    children,
  )
}

///|
fn main_view(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  div(class="app", [
    // A fragment link must reach the browser: the captured-link listener would
    // otherwise swallow it.
    a(
      class="skip-link",
      href="#main",
      escape=true,
      "Skip to content",
    ),
    view_header(model, emit),
    main_(
      class=if model.route == Queue {
        "workbench"
      } else {
        "workbench mobile-center-open"
      },
      attrs=@html.Attrs::build().attribute("id", "main"),
      [
        aside(
          class="queue-panel",
          attrs=@html.Attrs::build().attribute("aria-label", "Queue sidebar"),
          [
            queue_filters(model, emit),
            task_list_panel(model, emit),
            footer(class="queue-panel-foot", [
              route_link(
                match model.route {
                  Projects | AddRepo => "panel-foot-link active"
                  _ => "panel-foot-link"
                },
                footer_href(model.route),
                emit,
                [
                  span("Projects & Repos"),
                  span(
                    class="panel-foot-meta",
                    model.repos.length().to_string() +
                    " · " +
                    model.projects.length().to_string(),
                  ),
                ],
              ),
            ]),
          ],
        ),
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
          Projects | AddRepo => projects_view(model)
          NotFound => not_found_page(emit)
        },
      ],
    ),
  ])
}

///|
/// The queue landing view. When the filters hide everything it says so and
/// offers Clear filters, matching main's `QueuePage`.
fn queue_overview(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let reviews = model.tasks.filter(fn(task) { task.status == "in-review" })
  let filtered_empty = model.filters.has_filters() && model.tasks.length() == 0
  let actions : Array[Html] = if filtered_empty {
    [
      button(
        class="btn btn-secondary",
        attrs=@html.Attrs::build().attribute("type", "button"),
        on_click=emit(ClearFilters),
        "Clear filters",
      ),
    ]
  } else {
    [route_link("btn btn-primary", "/tasks/new", emit, [text("New task")])]
  }
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "Workspace overview"),
    [
      div(class="center-scroll", [
        div(class="overview-shell", [
          div(class="overview-head", [
            h2(if filtered_empty { "No matching tasks" } else { "Dispatch queue" }),
            p(
              if filtered_empty {
                "Adjust or reset your filters in the queue panel to inspect other tasks."
              } else {
                "Select a task from the queue panel to inspect its body, OpenCode sessions, and activity, or queue new work."
              },
            ),
            div(class="overview-actions", actions),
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
                    route_link("overview-row-btn", task_path(task.id), emit, [
                      span(
                        class="task-group-dot status-in-review",
                        attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
                        "",
                      ),
                      span(class="task-id", task.id),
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
                        match task.updated_at {
                          Some(timestamp) => relative_time(timestamp)
                          None => "-"
                        },
                      ),
                    ]),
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
