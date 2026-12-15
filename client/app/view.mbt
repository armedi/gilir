///|
/// One typed wrapper folder: the string tables live in `queue.mbt` (GILIR-31),
/// and these helpers adapt a typed status or priority to them. They replace the
/// duplicates this branch used to carry, so there is exactly one definition of
/// each label/rank rule in the package.
///|
/// The typed status's top-level state, for the queue's grouping key.
fn parent_status(status : TaskStatus) -> String {
  parent_status_text(status.to_string())
}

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
  // The separator offset slices `trimmed`, so it must be a code-unit offset,
  // which `rev_find` reports. A character loop indexed by `length()` would
  // panic on a non-BMP path.
  let trimmed = path.trim().trim_end(chars="/\\").to_owned()
  let start = match (trimmed.rev_find("/"), trimmed.rev_find("\\")) {
    (Some(slash), Some(backslash)) =>
      (if slash > backslash { slash } else { backslash }) + 1
    (Some(separator), None) | (None, Some(separator)) => separator + 1
    (None, None) => 0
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
/// The typed repository lookup the detail pane and composer use, over the same
/// `repo_for_id` the queue rows use.
fn repo_of(repos : Array[Repo], id : Int64) -> Repo? {
  repo_for_id(repos, Some(id))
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
  // The renderer's output is generated markup plus raw HTML re-serialised
  // through the DOMPurify allowlist, so every attribute value and text run is
  // escaped before it reaches `inner_html`. The status node is the live region
  // the Copy button announces through, matching main's component.
  let attrs = @html.Attrs::build().inner_html(
    @markdown.render(source, interactive~),
  )
  @html.fragment([
    div(class="markdown", attrs~, ""),
    span(
      class="sr-only",
      attrs=@html.Attrs::build().attribute("role", "status"),
      "",
    ),
  ])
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
    section(
      class="task-body-block",
      attrs=@html.Attrs::build().attribute("aria-label", "Task body"),
      [
        div(class="task-body-view-wrap", [
          div(class="task-body-head", [
            if !unsaved {
              button(
                class="btn btn-ghost btn-sm",
                type_="button",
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
                    type_="button",
                    on_click=emit(BodySaveRequested),
                    if editor.busy {
                      "Saving…"
                    } else {
                      "Save"
                    },
                  ),
                  button(
                    class="btn btn-secondary btn-sm",
                    type_="button",
                    on_click=emit(BodyEditRequested),
                    "Edit",
                  ),
                  button(
                    class="btn btn-ghost btn-sm",
                    type_="button",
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
              type_="button",
              on_click=emit(BodyEditRequested),
              "Add a body…",
            )
          } else {
            div(
              class="task-body-view",
              attrs=@html.Attrs::build().attribute("data-body-host", ""),
              // GILIR-36 disables the checkboxes while a body save is in
              // flight, so a toggle cannot race the write.
              [markdown_html(editor.draft, !editor.busy)],
            )
          },
          if editor.error.length() > 0 {
            p(
              class="field-error",
              attrs=@html.Attrs::build()
                .attribute("id", "task-body-error")
                .attribute("role", "alert"),
              editor.error,
            )
          } else {
            text("")
          },
        ]),
      ],
    )
  } else {
    section(
      class="task-body-block",
      attrs=@html.Attrs::build().attribute("aria-label", "Task body"),
      [
        div(
          class="composer-box task-body-editor",
          attrs=@html.Attrs::build().attribute("data-body-editor-host", ""),
          [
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
                    type_="button",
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
                    type_="button",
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
            label(class="sr-only", for_="task-body-input", "Task body"),
            if editor.mode == Write {
              textarea(
                class="composer-textarea task-body-textarea",
                id="task-body-input",
                placeholder="Add a body…",
                value=editor.draft,
                disabled=editor.busy,
                attrs=@html.Attrs::build()
                  .attribute("rows", "8")
                  .attribute("data-body-editor", "")
                  .attribute(
                    "aria-invalid",
                    if editor.error.length() > 0 {
                      "true"
                    } else {
                      "false"
                    },
                  )
                  .attribute(
                    "aria-describedby",
                    if editor.error.length() > 0 {
                      "task-body-edit-error"
                    } else {
                      ""
                    },
                  ),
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
                  type_="button",
                  on_click=emit(BodyDiscardRequested),
                  "Cancel",
                ),
                button(
                  class="btn btn-primary btn-sm",
                  type_="button",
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
                attrs=@html.Attrs::build()
                  .attribute("id", "task-body-edit-error")
                  .attribute("role", "alert"),
                editor.error,
              )
            } else {
              text("")
            },
          ],
        ),
      ],
    )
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
/// The keys of an object-valued field, in insertion order, which is what
/// main's `Object.keys(data.new)` lists in a `task.updated` summary.
fn json_object_keys(data : @json.Json, name : String) -> Array[String] {
  let keys : Array[String] = []
  match data {
    @json.Json::Object(fields) =>
      match fields.get(name) {
        Some(@json.Json::Object(changed)) =>
          for key, _ in changed {
            keys.push(key.replace_all(old="_", new=" "))
          }
        _ => ()
      }
    _ => ()
  }
  keys
}

///|
/// main's `normalizeType`: a known type is used verbatim, and any other type has
/// its `_` turned into `.` so an older `task.dependency_added` spelling and the
/// `task.dependency.added` style both resolve.
fn normalize_type(kind : String) -> String {
  let raw = ascii_lower(kind)
  if event_title_of(raw).length() > 0 {
    return raw
  }
  let mut buffer = ""
  for i = 0; i < raw.length(); i = i + 1 {
    let ch = raw.get_char(i).unwrap()
    buffer = buffer + (if ch == '_' { "." } else { ch.to_string() })
  }
  buffer
}

///|
/// main's `EVENT_TITLES` lookup. An unknown type yields "".
fn event_title_of(kind : String) -> String {
  match kind {
    "task.created" => "Created task"
    "task.updated" => "Updated task"
    "task.claimed" => "Dispatched to agent"
    "task.status_changed" => "Status"
    "task.priority_changed" => "Priority"
    "task.worktree_recorded" => "Worktree prepared"
    "task.commented" => "Comment"
    "task.dependency_added" => "Added blocker"
    "task.dependency_removed" => "Removed blocker"
    "task.review_approved" => "Approved"
    "task.review_changes_requested" => "Requested changes"
    "session.linked" => "OpenCode session"
    "session.outcome" => "Session finished"
    _ => ""
  }
}

///|
/// The event's row title. An unknown type falls back to `humanize` of the raw
/// value, which also explains the `_`→`.` normalisation above.
fn event_title(kind : String) -> String {
  let known = event_title_of(normalize_type(kind))
  if known.length() > 0 {
    known
  } else {
    humanize(if kind.length() > 0 { kind } else { "activity" })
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
    // main's `fullStatusLabel` falls back to the parent's label (or `humanize`)
    // for a value the parser does not know.
    None => status_label_text(text)
  }
}

///|
/// main's `parentStatus`: the top-level state of a leaf status, so
/// `todo.changes_requested` is `todo` and `blocked.timeout_input` is `blocked`.
fn parent_status_of(text : String) -> String {
  match text.find(".") {
    Some(index) => text[:index].to_owned()
    None => text
  }
}

///|
/// main's `eventTone`: outcomes and statuses are compared case-insensitively
/// and on the parent status, so a capitalised `Succeeded` or a leaf
/// `in-review.x` picks the right dot colour.
fn activity_tone(activity : Activity) -> String {
  let kind = normalize_type(activity.kind)
  match kind {
    "task.review_approved" => "accent"
    "task.review_changes_requested" => "review"
    "session.outcome" => {
      let outcome = ascii_lower(json_text(activity.data, "outcome"))
      match outcome {
        "success" | "succeeded" => "accent"
        "error" | "failed" => "danger"
        _ => "neutral"
      }
    }
    "task.status_changed" => {
      let next = parent_status_of(json_text(activity.data, "new"))
      match next {
        "in-review" => "review"
        "done" => "accent"
        "failed" | "blocked" => "danger"
        _ => "neutral"
      }
    }
    _ => "neutral"
  }
}

///|
/// main's `shortId`: ids longer than 22 characters are cut to 18 plus an
/// ellipsis.
fn short_id(value : String) -> String {
  if value.length() <= 22 {
    value
  } else {
    value[:18].to_owned() + "…"
  }
}

///|
/// Format an actor for display, shortening machine session IDs such as
/// `agent:ses_gilir_<hex>` to `agent · <6-char prefix>` while returning the
/// full raw actor as an optional tooltip title.
fn format_actor(raw : String) -> (String, String?) {
  let trimmed = raw.trim().to_owned()
  if trimmed.length() == 0 {
    return ("system", None)
  }
  if trimmed.has_prefix("agent:") {
    let rest = trimmed[6:].to_owned()
    if rest.length() == 0 {
      return ("agent", Some(trimmed))
    }
    let token = if rest.has_prefix("ses_gilir_") {
      rest[10:].to_owned()
    } else if rest.has_prefix("ses_") {
      rest[4:].to_owned()
    } else {
      rest
    }
    let short = if token.length() > 8 {
      token[:6].to_owned()
    } else if token.length() > 0 {
      token
    } else {
      rest
    }
    return ("agent · " + short, Some(trimmed))
  }
  if trimmed.length() > 22 {
    (short_id(trimmed), Some(trimmed))
  } else {
    (trimmed, None)
  }
}

///|
/// main's `asText`: a JSON scalar as text, `""` when it is not a string.
fn json_any_text(data : @json.Json, name : String) -> String {
  match data {
    @json.Json::Object(fields) =>
      match fields.get(name) {
        Some(@json.Json::String(value)) => value
        Some(@json.Json::Number(n, ..)) => n.to_string()
        _ => ""
      }
    _ => ""
  }
}

///|
/// The first non-empty text value among `names`, which is how main accepts an
/// old and a new spelling of the same field.
fn first_text(data : @json.Json, names : Array[String]) -> String {
  for name in names {
    let value = json_any_text(data, name)
    if value.length() > 0 {
      return value
    }
  }
  ""
}

///|
/// The human-readable summary line for an activity event, mirroring
/// `renderSummary` in the original `ActivityFeed`. `None` means main renders no
/// summary span at all.
fn activity_summary(activity : Activity) -> Html? {
  let kind = normalize_type(activity.kind)
  match activity.data {
    @json.Json::Object(_) => ()
    _ => return None
  }
  match kind {
    "task.status_changed" => {
      let old = json_text(activity.data, "old")
      let new = json_text(activity.data, "new")
      if old.length() == 0 && new.length() == 0 {
        return None
      }
      let reason = status_reason_label(json_text(activity.data, "reason"))
      Some(
        span([
          if reason.length() > 0 {
            span(reason + ": ")
          } else {
            text("")
          },
          text(status_from_text(old) + " → "),
          strong(status_from_text(new)),
        ]),
      )
    }
    "task.priority_changed" => {
      let old = json_text(activity.data, "old")
      let new = json_text(activity.data, "new")
      if old.length() == 0 && new.length() == 0 {
        return None
      }
      Some(
        span([
          text(priority_label_text(old) + " → "),
          strong(priority_label_text(new)),
        ]),
      )
    }
    "task.updated" => {
      // main reads the changed field names out of `new` and lists them with
      // their `_` turned into a space.
      let fields = json_object_keys(activity.data, "new")
      if fields.length() > 0 {
        Some(span("Changed " + fields.join(", ")))
      } else {
        None
      }
    }
    "task.created" => {
      let status = json_text(activity.data, "status")
      let priority = json_text(activity.data, "priority")
      let parts : Array[String] = []
      if status.length() > 0 {
        parts.push(status_label_text(status))
      }
      if priority.length() > 0 {
        parts.push(priority_label_text(priority) + " priority")
      }
      if parts.length() > 0 {
        Some(span(parts.join(", ")))
      } else {
        None
      }
    }
    "task.dependency_added"
    | "task.dependency_removed"
    | "dependency.added"
    | "dependency.removed" => {
      // main accepts `blocker_id`, `depends_on_id` or `id`; the port's server
      // sends `depends_on`, so read that too.
      let blocker = first_text(activity.data, [
        "blocker_id", "depends_on_id", "depends_on", "id",
      ])
      if blocker.length() > 0 {
        Some(span(class="activity-inline-mono", blocker))
      } else {
        None
      }
    }
    "session.linked" => {
      let id = json_text(activity.data, "session_id")
      let label = if id.length() > 0 { short_id(id) } else { "Open session" }
      // main routes this through `safeHttpUrl`, which accepts relative and
      // upper-case forms and rejects any other protocol.
      let url = safe_http_url(json_text(activity.data, "url"))
      if url.length() > 0 {
        Some(
          a(
            class="activity-inline-mono",
            href=url,
            target=Blank,
            rel="noopener noreferrer",
            escape=true,
            label + " ↗",
          ),
        )
      } else if id.length() > 0 {
        Some(span(class="activity-inline-mono", label))
      } else {
        None
      }
    }
    "session.outcome" => {
      let detail = json_text(activity.data, "detail").trim().to_owned()
      let outcome = json_text(activity.data, "outcome").trim().to_owned()
      let value = if detail.length() > 0 { detail } else { outcome }
      if value.length() > 0 {
        Some(span(value))
      } else {
        None
      }
    }
    "task.claimed" => {
      let attempt = json_text(activity.data, "attempt_id")
      if attempt.length() > 0 {
        Some(span(class="activity-inline-mono", "attempt " + short_id(attempt)))
      } else {
        None
      }
    }
    "task.worktree_recorded" => {
      let worktree = json_text(activity.data, "worktree")
      if worktree.length() > 0 {
        Some(span(class="activity-inline-mono", worktree))
      } else {
        None
      }
    }
    _ => None
  }
}

///|
/// A banner explains a state that needs a person. `blocked` selects main's red
/// title tone; `link` offers the last OpenCode session when there is one.
pub struct Banner {
  title : String
  sub : String
  blocked : Bool
  link : Bool
}

///|
/// The banner main's `banner()` derives from the status: manual blocks and
/// reviews carry their own wording, and `blocked.timeout_*`/`waiting.*`/
/// `failed` come from main's BANNERS table.
fn banner(detail : TaskDetail) -> Banner? {
  let task = detail.task
  match task.status {
    @domain.Blocked(@domain.Manual) =>
      Some({
        title: "Blocked",
        sub: if detail.attempt is Some(_) {
          "Unblock it to let the running session continue, or add a comment."
        } else {
          "This task is not dispatched until it is unblocked. Add a comment or unblock it."
        },
        blocked: true,
        link: false,
      })
    @domain.InReview =>
      Some({
        title: "Ready for review",
        sub: "Approve as-is, or describe what needs to change to re-queue for dispatch.",
        blocked: false,
        link: false,
      })
    @domain.Waiting(@domain.Input) =>
      Some({
        title: "Waiting for input",
        sub: "The OpenCode session is waiting for an answer. After 15 minutes Gilir frees its slot; answering resumes it.",
        blocked: false,
        link: true,
      })
    @domain.Waiting(@domain.Idle) =>
      Some({
        title: "Idle",
        sub: "The session stopped without moving the task to review. After 15 minutes Gilir frees its slot.",
        blocked: false,
        link: true,
      })
    @domain.Blocked(@domain.Timeout(@domain.Input)) =>
      Some({
        title: "Timed out waiting for input",
        sub: "Answer it in OpenCode and the task resumes by itself. It cannot be unblocked or reviewed meanwhile.",
        blocked: true,
        link: true,
      })
    @domain.Blocked(@domain.Timeout(@domain.Idle)) =>
      Some({
        title: "Timed out idle",
        sub: "Move it to review if the work is done, or unblock it for a fresh attempt.",
        blocked: true,
        link: true,
      })
    @domain.Failed =>
      Some({
        title: "Failed",
        sub: "Retry to queue a fresh attempt in the same worktree.",
        blocked: true,
        link: false,
      })
    _ => None
  }
}

///|
/// The URL of the last OpenCode session, when it is safe to link (main's
/// `safeHttpUrl`).
fn session_url(detail : TaskDetail) -> String? {
  if detail.sessions.length() == 0 {
    return None
  }
  // main parses the value against the page and checks the protocol, so a
  // relative or upper-case form is accepted and a `javascript:` one is not.
  let url = safe_http_url(detail.sessions[detail.sessions.length() - 1].url)
  if url.length() > 0 {
    Some(url)
  } else {
    None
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
fn is_timeout_input(status : TaskStatus) -> Bool {
  status == @domain.Blocked(@domain.Timeout(@domain.Input))
}

///|
fn is_timeout_idle(status : TaskStatus) -> Bool {
  status == @domain.Blocked(@domain.Timeout(@domain.Idle))
}

///|
/// main's `commentOnly`: nothing else claims the composer, so Comment is primary.
fn comment_only(status : TaskStatus) -> Bool {
  !can_block(status) &&
  status != @domain.InReview &&
  !is_blocked(status) &&
  status != @domain.Failed
}

///|
fn is_action(busy : Action?, action : Action) -> Bool {
  match busy {
    Some(current) => current == action
    None => false
  }
}

///|
fn busy_label(
  busy : Action?,
  action : Action,
  going : String,
  idle : String,
) -> String {
  if is_action(busy, action) {
    going
  } else {
    idle
  }
}

///|
fn composer_hint(status : TaskStatus, has_comment : Bool) -> String {
  if (status == @domain.InReview || can_block(status)) && !has_comment {
    if status == @domain.InReview {
      "Add a comment to request changes"
    } else {
      "Explain why it is blocked"
    }
  } else {
    "Markdown supported · ⌘↵ to comment"
  }
}

///|
fn comment_id_of(activity : Activity) -> Int64? {
  match activity.data {
    @json.Json::Object(fields) =>
      match fields.get("comment") {
        Some(@json.Json::Object(comment)) =>
          match comment.get("id") {
            Some(@json.Json::Number(n, ..)) => Some(n.to_int64())
            _ => None
          }
        _ => None
      }
    _ => None
  }
}

///|
fn live_comment(detail : TaskDetail, id : Int64) -> Comment? {
  for comment in detail.comments {
    if comment.id == id {
      return Some(comment)
    }
  }
  None
}

///|
/// Whether an event is a move inside in-progress (prompt accepted, the settle
/// debounce). main's `isSchedulerBookkeeping` hides those: the task is simply in
/// progress throughout, so the feed would otherwise narrate noise.
fn is_scheduler_bookkeeping(activity : Activity) -> Bool {
  if normalize_type(activity.kind) != "task.status_changed" {
    return false
  }
  match activity.data {
    @json.Json::Object(_) =>
      parent_status_of(json_text(activity.data, "old")) == "in-progress" &&
      parent_status_of(json_text(activity.data, "new")) == "in-progress"
    _ => false
  }
}

///|
/// main's `projectTaskActivity`: comment mutations are folded into the live
/// comment row they belong to. main's event count reads this list, before the
/// bookkeeping filter the component applies to rendering, so this does not hide
/// in-progress moves. A removed comment disappears from the feed.
fn project_activity(detail : TaskDetail) -> Array[Activity] {
  let projected : Array[Activity] = []
  for activity in detail.activity {
    if activity.kind == "task.comment_edited" ||
      activity.kind == "task.comment_removed" {
      continue
    }
    if activity.kind == "task.commented" {
      match comment_id_of(activity) {
        Some(id) =>
          match live_comment(detail, id) {
            Some(_) => projected.push(activity)
            None => continue
          }
        None => projected.push(activity)
      }
    } else {
      projected.push(activity)
    }
  }
  projected
}

///|
fn activity_status_detail(activity : Activity) -> String {
  if normalize_type(activity.kind) != "task.status_changed" {
    return ""
  }
  match activity.data {
    @json.Json::Object(_) => json_text(activity.data, "detail").trim().to_owned()
    _ => ""
  }
}

///|
fn actor_attrs(title : String?) -> @html.Attrs {
  match title {
    Some(full) => @html.Attrs::build().attribute("title", full)
    None => @html.Attrs::build()
  }
}

///|
fn activity_item(
  model : Model,
  detail : TaskDetail,
  activity : Activity,
  emit : @cmd.Emit[Msg],
) -> Html {
  if activity.kind == "task.commented" {
    match comment_id_of(activity) {
      Some(id) =>
        match live_comment(detail, id) {
          Some(comment) => return comment_item(model, activity, comment, emit)
          None => ()
        }
      None => ()
    }
  }
  let (actor_label, actor_title) = format_actor(activity.actor)
  let body : Array[Html] = [
    span(class="activity-event-label", event_title(activity.kind)),
  ]
  match activity_summary(activity) {
    Some(summary) => body.push(span(class="activity-event-summary", [summary]))
    None => ()
  }
  let content : Array[Html] = [
    div(class="activity-event-head", [
      div(class="activity-event-body", body),
      span(class="activity-event-meta", [
        span(
          class="activity-event-actor",
          attrs=actor_attrs(actor_title),
          actor_label,
        ),
        text(" · "),
        time(
          attrs=@html.Attrs::build()
            .attribute("datetime", format_time(activity.timestamp))
            .attribute("title", format_full_datetime(activity.timestamp)),
          format_datetime(activity.timestamp),
        ),
      ]),
    ]),
  ]
  let status_detail = activity_status_detail(activity)
  if status_detail.length() > 0 {
    content.push(
      div(class="activity-status-detail", [markdown_html(status_detail, false)]),
    )
  }
  // A payload that is a bare string is shown verbatim in its own paragraph.
  let raw_data = match activity.data {
    @json.Json::String(value) =>
      if value.trim().length() > 0 {
        value
      } else {
        ""
      }
    _ => ""
  }
  if raw_data.length() > 0 {
    content.push(p(class="activity-plain", raw_data))
  }
  li(class="activity-event tone-" + activity_tone(activity), [
    span(
      class="activity-event-dot",
      attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
      "",
    ),
    div(class="activity-event-content", content),
  ])
}

///|
fn comment_item(
  model : Model,
  activity : Activity,
  comment : Comment,
  emit : @cmd.Emit[Msg],
) -> Html {
  let editor = model.comment_editor(comment.id)
  let mode = match editor {
    Some(current) => Some(current.mode)
    None => None
  }
  let busy = match editor {
    Some(current) => current.busy
    None => false
  }
  let draft = match editor {
    Some(current) => current.draft
    None => ""
  }
  let error = match editor {
    Some(current) => current.error
    None => ""
  }
  let id_text = comment.id.to_string()
  let manageable = activity.actor == DASHBOARD_ACTOR && mode is None
  let (actor_label, actor_title) = format_actor(comment.actor)
  li(class="activity-comment-item", [
    div(class="activity-comment-head", [
      span(
        class="activity-comment-actor",
        attrs=actor_attrs(actor_title),
        actor_label,
      ),
      span(class="activity-comment-meta", [
        time(
          class="activity-comment-time",
          attrs=@html.Attrs::build()
            .attribute("datetime", format_time(activity.timestamp))
            .attribute("title", format_full_datetime(activity.timestamp)),
          format_datetime(activity.timestamp),
        ),
        match comment.edited_at {
          Some(edited) =>
            span(
              class="activity-comment-edited",
              attrs=@html.Attrs::build().attribute(
                "title",
                "Edited " + format_full_datetime(edited),
              ),
              "· edited",
            )
          None => text("")
        },
        if manageable {
          span(class="activity-comment-actions", [
            button(
              class="btn btn-ghost btn-sm",
              type_="button",
              attrs=@html.Attrs::build()
                .attribute("data-comment-edit-button", id_text)
                .attribute("aria-label", "Edit comment"),
              on_click=emit(CommentEditStarted(comment.id, comment.message)),
              "Edit",
            ),
            button(
              class="btn btn-ghost btn-sm",
              type_="button",
              attrs=@html.Attrs::build()
                .attribute("data-comment-remove-button", id_text)
                .attribute("aria-label", "Remove comment"),
              on_click=emit(CommentRemoveStarted(comment.id)),
              "Remove",
            ),
          ])
        } else {
          text("")
        },
      ]),
    ]),
    if mode == Some(EditComment) {
      form(
        class="activity-comment-edit",
        on_submit=emit(CommentEditSaveRequested(comment.id)),
        [
          label(class="sr-only", for_="comment-edit-" + id_text, "Edit comment"),
          div(class="composer-box", [
            textarea(
              class="composer-textarea",
              id="comment-edit-" + id_text,
              rows=3,
              value=draft,
              disabled=busy,
              attrs=@html.Attrs::build()
                .attribute("data-comment-edit", id_text)
                .attribute(
                  "aria-invalid",
                  if error.length() > 0 {
                    "true"
                  } else {
                    "false"
                  },
                )
                .attribute(
                  "aria-describedby",
                  if error.length() > 0 {
                    "comment-edit-error-" + id_text
                  } else {
                    ""
                  },
                )
                .on_keydown(fn(event) {
                  match key_intent(event) {
                    "mod-enter" => {
                      event.prevent_default()
                      emit(CommentEditSaveRequested(comment.id))
                    }
                    "escape" => {
                      event.prevent_default()
                      emit(CommentEditorClosed(comment.id))
                    }
                    _ => @rabbita.none
                  }
                }),
              on_input=@cmd.Emit(fn(value) {
                emit(CommentDraftChanged(comment.id, value))
              }),
              "",
            ),
            div(class="composer-toolbar", [
              span(
                class="composer-hint",
                "Markdown supported · ⌘↵ to save",
              ),
              div(class="action-group", [
                button(
                  class="btn btn-ghost btn-sm",
                  type_="button",
                  disabled=busy,
                  on_click=emit(CommentEditorClosed(comment.id)),
                  "Cancel",
                ),
                button(
                  class="btn btn-primary btn-sm",
                  type_="submit",
                  disabled=busy || draft.trim().length() == 0,
                  if busy {
                    "Saving…"
                  } else {
                    "Save"
                  },
                ),
              ]),
            ]),
          ]),
        ],
      )
    } else {
      comment_text(comment.message)
    },
    if mode == Some(RemoveComment) {
      div(
        class="confirm-inline activity-comment-confirm",
        attrs=@html.Attrs::build()
          .attribute("role", "group")
          .attribute("aria-label", "Confirm comment removal")
          .attribute("data-comment-remove", id_text)
          .on_keydown(fn(event) {
            match key_intent(event) {
              "escape" => {
                event.prevent_default()
                emit(CommentEditorClosed(comment.id))
              }
              _ => @rabbita.none
            }
          }),
        [
          span(class="confirm-text", "Remove this comment?"),
          button(
            class="btn btn-ghost btn-sm",
            type_="button",
            disabled=busy,
            attrs=@html.Attrs::build().attribute(
              "data-comment-remove-cancel", id_text,
            ),
            on_click=emit(CommentEditorClosed(comment.id)),
            "Cancel",
          ),
          button(
            class="btn btn-danger btn-sm",
            type_="button",
            disabled=busy,
            on_click=emit(CommentRemoveConfirmed(comment.id)),
            if busy {
              "Removing…"
            } else {
              "Confirm remove"
            },
          ),
        ],
      )
    } else {
      text("")
    },
    if error.length() > 0 {
      p(
        class="field-error activity-comment-error",
        attrs=@html.Attrs::build()
          .attribute("id", "comment-edit-error-" + id_text)
          .attribute("role", "alert"),
        error,
      )
    } else {
      text("")
    },
  ])
}

///|
/// main's close icon: a 14px X drawn as an SVG path.
fn close_icon() -> Html {
  span(attrs=@html.Attrs::build().attribute("aria-hidden", "true"), [
    @svg.svg(
      width=14,
      height=14,
      view_box="0 0 16 16",
      attrs=@svg.Attrs::build().fill("none"),
      [
        @svg.path(
          d="M4 4L12 12M12 4L4 12",
          attrs=@svg.Attrs::build()
            .stroke("currentColor")
            .stroke_width("1.6")
            .stroke_linecap("round"),
        ),
      ],
    ),
  ])
}

///|
/// The phone-only bar above a task: back to the queue, and the inspector
/// overlay switch. Hidden at desktop widths by the stylesheet.
fn task_mobile_bar(emit : @cmd.Emit[Msg]) -> Html {
  div(class="mobile-back-bar task-mobile-bar", [
    button(
      class="btn btn-ghost btn-sm mobile-queue-back",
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
fn detail_header(
  model : Model,
  task : Task,
  key : String,
  project_name : String,
  emit : @cmd.Emit[Msg],
) -> Html {
  let title = if task.title.length() > 0 { task.title } else { "Untitled task" }
  let editor_attrs = @html.Attrs::build()
    .attribute(
      "contenteditable",
      if model.title_busy {
        "false"
      } else {
        "plaintext-only"
      },
    )
    .attribute("data-title-editor", "")
    .attribute("data-placeholder", "Untitled task")
    .attribute("role", "textbox")
    .attribute("aria-label", "Task title")
    .attribute("aria-multiline", "false")
    .attribute("aria-readonly", if model.title_busy { "true" } else { "false" })
    .attribute(
      "aria-describedby",
      if model.title_error.length() > 0 {
        "task-title-error"
      } else {
        ""
      },
    )
    .on_input(fn(_event) { emit(TitleInput) })
    .on_keydown(fn(event) {
      match key_intent(event) {
        // main saves on a plain Enter; ⌘↵ must not fall through and submit
        // anything else, so both variants save the title.
        "enter" | "mod-enter" => {
          event.prevent_default()
          emit(TitleSaveRequested(event_title_text(event.as_event())))
        }
        "escape" => {
          event.prevent_default()
          emit(TitleCancelled)
        }
        _ => @rabbita.none
      }
    })
    .on_blur(fn(event) {
      emit(TitleSaveRequested(event_title_text(event.as_event())))
    })
  header(class="center-header", [
    div(class="center-header-inner", [
      div(class="center-head-main", [
        if model.editing_title {
          div(class="inline-title-edit", [
            div(
              class="center-title inline-title-textbox",
              attrs=editor_attrs,
              ([] : Array[Html]),
            ),
            if model.title_error.length() > 0 {
              p(
                class="field-error",
                attrs=@html.Attrs::build()
                  .attribute("id", "task-title-error")
                  .attribute("role", "alert"),
                model.title_error,
              )
            } else {
              text("")
            },
          ])
        } else {
          button(
            class="center-title inline-title-trigger",
            type_="button",
            title="Click to edit title",
            on_click=emit(TitleEditStarted),
            title,
          )
        },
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
                .attribute("title", format_full_datetime(task.updated_at)),
              format_datetime(task.updated_at),
            ),
          ]),
        ]),
      ]),
      div(class="center-head-actions", [
        if !model.confirming_delete {
          button(
            class="btn btn-ghost btn-sm",
            type_="button",
            disabled=model.delete_busy,
            attrs=@html.Attrs::build()
              .attribute("data-delete-button", "")
              .attribute("aria-label", "Delete task " + key),
            on_click=emit(DeleteStarted),
            "Delete",
          )
        } else {
          text("")
        },
        button(
          class="panel-icon-btn",
          type_="button",
          attrs=@html.Attrs::build()
            .attribute("aria-label", "Close task")
            .attribute("title", "Close task"),
          on_click=emit(CloseTask),
          [close_icon()],
        ),
      ]),
    ]),
    if model.confirming_delete {
      div(class="center-header-inner task-delete-confirm", [
        div(
          class="confirm-inline",
          attrs=@html.Attrs::build()
            .attribute("role", "group")
            .attribute("aria-label", "Confirm deletion of task " + key)
            .on_keydown(fn(event) {
              match key_intent(event) {
                "escape" => {
                  event.prevent_default()
                  emit(DeleteCancelled)
                }
                _ => @rabbita.none
              }
            }),
          [
            span(class="confirm-text", "Delete task " + key + "?"),
            button(
              class="btn btn-danger btn-sm",
              type_="button",
              disabled=model.delete_busy,
              attrs=@html.Attrs::build()
                .attribute("data-confirm-delete", "")
                .attribute("aria-label", "Confirm deletion of task " + key),
              on_click=emit(DeleteConfirmed),
              if model.delete_busy {
                "Deleting…"
              } else {
                "Confirm delete"
              },
            ),
            button(
              class="btn btn-ghost btn-sm",
              type_="button",
              disabled=model.delete_busy,
              on_click=emit(DeleteCancelled),
              "Cancel",
            ),
          ],
        ),
      ])
    } else {
      text("")
    },
    if model.delete_error.length() > 0 {
      div(
        class="inline-alert task-delete-error",
        attrs=@html.Attrs::build().attribute("role", "alert"),
        [span(model.delete_error)],
      )
    } else {
      text("")
    },
  ])
}

///|
fn banner_sub(detail : TaskDetail, current : Banner) -> Array[Html] {
  let children : Array[Html] = []
  if detail.task.status_detail.length() > 0 {
    children.push(
      span(class="composer-status-detail", detail.task.status_detail),
    )
    children.push(text(" "))
  }
  children.push(text(current.sub))
  if current.link {
    match session_url(detail) {
      Some(url) => {
        children.push(text(" "))
        children.push(
          a(
            href=url,
            target=Blank,
            rel="noopener noreferrer",
            escape=true,
            "Open in OpenCode ↗",
          ),
        )
      }
      None => ()
    }
  }
  children
}

///|
fn composer_section(
  model : Model,
  detail : TaskDetail,
  emit : @cmd.Emit[Msg],
) -> Html {
  let status = detail.task.status
  let in_review = status == @domain.InReview
  let blocked = is_blocked(status)
  let failed = status == @domain.Failed
  let blockable = can_block(status)
  let timed_out_input = is_timeout_input(status)
  let timed_out_idle = is_timeout_idle(status)
  let resumes = status == @domain.Blocked(@domain.Manual) &&
    detail.attempt is Some(_)
  let has_comment = model.comment.trim().length() > 0
  let busy = model.action_busy
  let any_busy = busy is Some(_)
  section(
    class=if blocked || failed {
      "composer-section is-blocked"
    } else if in_review {
      "composer-section is-review"
    } else {
      "composer-section"
    },
    attrs=@html.Attrs::build().attribute(
      "aria-label",
      if blocked {
        "Blocked task"
      } else if in_review {
        "Review and comment"
      } else {
        "Add comment"
      },
    ),
    [
      match banner(detail) {
        Some(current) =>
          div(class="composer-review-head", [
            span(
              class=if current.blocked {
                "composer-review-title is-blocked"
              } else {
                "composer-review-title"
              },
              current.title,
            ),
            span(class="composer-review-sub", banner_sub(detail, current)),
          ])
        None => text("")
      },
      form(class="composer-form", on_submit=emit(CommentRequested), [
        label(
          class="sr-only",
          for_="task-comment-input",
          if blocked {
            "Block comment"
          } else if in_review {
            "Review comment"
          } else {
            "Add a comment"
          },
        ),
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
              id="task-comment-input",
              rows=3,
              value=model.comment,
              disabled=any_busy,
              placeholder=if blocked {
                "Explain what is blocked, or what unblocked this task…"
              } else if in_review {
                "Write review notes or explain what needs to change…"
              } else {
                "Add a comment or instructions for the next agent run…"
              },
              attrs=@html.Attrs::build()
                .attribute("data-comment-input", "")
                .attribute(
                  "aria-invalid",
                  if model.composer_error.length() > 0 {
                    "true"
                  } else {
                    "false"
                  },
                )
                .attribute(
                  "aria-describedby",
                  if model.composer_error.length() > 0 {
                    "task-comment-error"
                  } else {
                    ""
                  },
                )
                .on_keydown(fn(event) {
                  match key_intent(event) {
                    // main always consumes ⌘↵; only a non-blank composer submits
                    // it. The control's own value is recorded first, because the
                    // keystroke may precede the render that would carry it into
                    // the model; gating on the last render would miss it.
                    "mod-enter" => {
                      event.prevent_default()
                      let value = event_value(event.as_event())
                      if !any_busy && value.trim().length() > 0 {
                        @cmd.batch([
                          emit(CommentChanged(value)),
                          emit(CommentRequested),
                        ])
                      } else {
                        @rabbita.none
                      }
                    }
                    _ => @rabbita.none
                  }
                }),
              on_input=@cmd.Emit(fn(value) { emit(CommentChanged(value)) }),
              "",
            ),
            div(class="composer-toolbar", [
              span(class="composer-hint", composer_hint(status, has_comment)),
              div(class="action-group", [
                button(
                  class=if comment_only(status) {
                    "btn btn-primary btn-sm"
                  } else {
                    "btn btn-ghost btn-sm"
                  },
                  type_="submit",
                  disabled=any_busy || !has_comment,
                  busy_label(busy, SendComment, "Sending…", "Comment"),
                ),
                if blockable {
                  button(
                    class="btn btn-secondary btn-sm",
                    type_="button",
                    disabled=any_busy || !has_comment,
                    title=if has_comment {
                      "Block this task"
                    } else {
                      "Explain the block first"
                    },
                    on_click=emit(BlockRequested),
                    busy_label(busy, BlockTask, "Blocking…", "Block"),
                  )
                } else {
                  text("")
                },
                if in_review {
                  button(
                    class="btn btn-secondary btn-sm",
                    type_="button",
                    disabled=any_busy || !has_comment,
                    title=if has_comment {
                      "Send comment and re-queue task"
                    } else {
                      "Write what needs to change first"
                    },
                    on_click=emit(ChangesRequested),
                    busy_label(
                      busy,
                      AskChanges,
                      "Requesting…",
                      "Request changes",
                    ),
                  )
                } else {
                  text("")
                },
                if in_review {
                  button(
                    class="btn btn-primary btn-sm",
                    type_="button",
                    disabled=any_busy,
                    on_click=emit(ApproveRequested),
                    busy_label(busy, ApproveTask, "Approving…", "Approve"),
                  )
                } else {
                  text("")
                },
                if timed_out_idle {
                  button(
                    class="btn btn-secondary btn-sm",
                    type_="button",
                    disabled=any_busy,
                    title="The work is done: close the idle session and review it",
                    on_click=emit(MoveRequested("in-review")),
                    busy_label(busy, MoveTask, "Moving…", "Move to in-review"),
                  )
                } else {
                  text("")
                },
                if failed {
                  button(
                    class="btn btn-primary btn-sm",
                    type_="button",
                    disabled=any_busy,
                    title="Queue this task for a fresh attempt",
                    on_click=emit(MoveRequested("todo")),
                    busy_label(busy, MoveTask, "Re-queueing…", "Retry"),
                  )
                } else {
                  text("")
                },
                if blocked {
                  button(
                    class="btn btn-primary btn-sm",
                    type_="button",
                    disabled=any_busy || timed_out_input,
                    title=if timed_out_input {
                      "Answer the pending question or permission in OpenCode instead"
                    } else if resumes {
                      "Clear the block and let the running session continue"
                    } else {
                      "Clear the block and re-queue this task"
                    },
                    on_click=emit(UnblockRequested),
                    if is_action(busy, UnblockTask) {
                      "Unblocking…"
                    } else if resumes {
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
        if model.composer_error.length() > 0 {
          p(
            class="field-error",
            attrs=@html.Attrs::build()
              .attribute("id", "task-comment-error")
              .attribute("role", "alert"),
            model.composer_error,
          )
        } else {
          text("")
        },
      ]),
    ],
  )
}

///|
/// Build the activity list as keyed children so Rabbita relocates rows instead of
/// diffing positionally (main's `keyed={(event) => event.id}`).
fn keyed_rows(
  model : Model,
  detail : TaskDetail,
  events : Array[Activity],
  emit : @cmd.Emit[Msg],
) -> Map[String, Html] {
  let rows : Map[String, Html] = Map([])
  for item in events {
    rows[item.id.to_string()] = activity_item(model, detail, item, emit)
  }
  rows
}

///|
fn activity_section(
  model : Model,
  detail : TaskDetail,
  emit : @cmd.Emit[Msg],
) -> Html {
  // main counts `detail().activity` after comment folding but before hiding the
  // in-progress bookkeeping, so the count can exceed the rows shown.
  let folded = project_activity(detail)
  let events = folded.filter(fn(activity) {
    !is_scheduler_bookkeeping(activity)
  })
  section(
    class="stream-section",
    attrs=@html.Attrs::build().attribute(
      "aria-labelledby", "stream-activity-heading",
    ),
    [
      div(class="stream-section-head", [
        h3(
          class="stream-heading",
          attrs=@html.Attrs::build().attribute("id", "stream-activity-heading"),
          "Activity & comments",
        ),
        span(
          class="muted-small",
          folded.length().to_string() +
          (if folded.length() == 1 { " event" } else { " events" }),
        ),
      ]),
      // main renders an ordered list, and an empty feed says so instead of
      // leaving a bare heading.
      if events.length() == 0 {
        p(class="muted-small", "No activity recorded yet.")
      } else {
        // Rows are keyed by activity id: polling replaces every event object and
        // removing an earlier row must not unmount or reuse an open editor below.
        ol(class="activity-list", keyed_rows(model, detail, events, emit))
      },
    ],
  )
}

///|
/// The detail can retry both its first load and an update to a shown snapshot.
fn detail_error_banner(model : Model, has_detail : Bool, emit : @cmd.Emit[Msg]) -> Html {
  match model.detail_error {
    None => text("")
    Some(message) =>
      div(class="banner warning", attrs=@html.Attrs::build().attribute("role", "alert"), [
        span((if has_detail { "Live updates paused. " } else { "Could not load this task. " }) + message),
        button(class="btn btn-ghost btn-sm", type_="button", on_click=emit(Refresh), "Retry"),
      ])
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
    None =>
      // A task URL with no snapshot yet: the first detail request is in flight.
      section(
        class="center-panel",
        attrs=@html.Attrs::build().attribute("aria-label", "Task stream"),
        [
          task_mobile_bar(emit),
          detail_error_banner(model, false, emit),
          if model.detail_error is None && model.missing is None {
            div(
              class="pane-empty",
              attrs=@html.Attrs::build().attribute("role", "status"),
              [p("Loading task…")],
            )
          } else {
            text("")
          },
        ],
      )
    Some(detail) => {
      let task = detail.task
      let project_name = match project_of(model.projects, task.project_id) {
        Some(project) => project.name
        None => ""
      }
      section(
        class="center-panel",
        attrs=@html.Attrs::build().attribute("aria-label", "Task stream"),
        [
          // main's phone bar: back to the queue, and the inspector overlay.
          task_mobile_bar(emit),
          detail_header(model, task, key, project_name, emit),
          div(class="center-scroll", [
            div(class="stream-column", [
              detail_error_banner(model, true, emit),
              body_block(model, emit),
              composer_section(model, detail, emit),
              activity_section(model, detail, emit),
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
/// The new-task composer, matching the original's `NewTaskPane`: the mobile
/// back bar, the form-local error, the Write/Preview body mode, the repository
/// select with the project hint or select, and the Status/Priority selects.
///
/// The original mounts the pane only once repositories exist (`NewTaskPage`),
/// so a direct load shows a loading state first. That keeps a draft's
/// repository from being overwritten by an empty select before the list
/// arrives.
fn new_task_pane(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "New task composer"),
    [
      // The mobile layout shows one pane at a time, so the composer needs its
      // own way back to the queue.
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
      if model.repos.length() == 0 {
        div(class="pane-empty", [
          div(attrs=@html.Attrs::build().attribute("role", "status"), [
            p("Loading repositories…"),
          ]),
        ])
      } else {
        div(class="center-scroll", [
          div(class="stream-column", [form_part(model, emit)]),
        ])
      },
    ],
  )
}

///|
fn form_part(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let composer = model.composer
  let draft = composer.form
  let busy = composer.busy
  let repo_selected = match draft.repo_id {
    Some(id) =>
      match repo_of(model.repos, id) {
        Some(repo) => Some(repo)
        None => None
      }
    None => None
  }
  let linked = match draft.repo_id {
    Some(id) => linked_projects(model.repos, model.projects, Some(id))
    None => []
  }
  let ambiguous = linked.length() > 1
  let inferred = inferred_project(model.repos, model.projects, draft.repo_id)
  let error_attr = if composer.error.length() > 0 {
    @html.Attrs::build().attribute("aria-describedby", "new-task-error")
  } else {
    @html.Attrs::build()
  }
  form(class="stack", attrs=error_attr, on_submit=emit(CreateRequested), [
    div(class="field", [
      label(
        class="field-label",
        attrs=@html.Attrs::build().attribute("for", "new-task-title"),
        "Title",
      ),
      input(
        input_type=@html.Text,
        id="new-task-title",
        class="input",
        value=draft.title,
        placeholder="Implement retry handling",
        // `Attrs::disabled` writes the attribute only when true, so an
        // idle input stays enabled; a plain `attribute("disabled",
        // "false")` would disable it for good.
        attrs=@html.Attrs::build()
          .attribute("autocomplete", "off")
          .attribute("aria-required", "true")
          .attribute("data-new-task-title", "")
          .disabled(busy),
        on_input=@cmd.Emit(fn(value) { emit(FormChanged(FormTitle(value))) }),
      ),
    ]),
    div(class="field", [
      div(class="field-label-row", [
        label(
          class="field-label",
          attrs=@html.Attrs::build().attribute("for", "new-task-body"),
          "Body",
        ),
        div(
          class="segmented segmented-compact",
          attrs=@html.Attrs::build()
            .attribute("role", "tablist")
            .attribute("aria-label", "Body mode"),
          [
            button(
              class=if composer.mode == Write {
                "segmented-item active"
              } else {
                "segmented-item"
              },
              attrs=@html.Attrs::build()
                .attribute("type", "button")
                .attribute("role", "tab")
                .attribute(
                  "aria-selected",
                  if composer.mode == Write {
                    "true"
                  } else {
                    "false"
                  },
                ),
              on_click=emit(ComposerModeChanged(Write)),
              "Write",
            ),
            button(
              class=if composer.mode == Preview {
                "segmented-item active"
              } else {
                "segmented-item"
              },
              attrs=@html.Attrs::build()
                .attribute("type", "button")
                .attribute("role", "tab")
                .attribute(
                  "aria-selected",
                  if composer.mode == Preview {
                    "true"
                  } else {
                    "false"
                  },
                ),
              on_click=emit(ComposerModeChanged(Preview)),
              "Preview",
            ),
          ],
        ),
      ]),
      if composer.mode == Write {
        div([
          textarea(
            id="new-task-body",
            class="textarea",
            value=draft.body,
            placeholder="Describe the goal, constraints, and acceptance criteria…",
            disabled=busy,
            rows=6,
            on_input=@cmd.Emit(fn(value) { emit(FormChanged(FormBody(value))) }),
            "",
          ),
          p(class="field-hint", "Markdown is supported."),
        ])
      } else {
        div(class="markdown-preview-well", [
          if draft.body.trim().length() == 0 {
            p(class="muted-small", "Nothing to preview yet.")
          } else {
            markdown_html(draft.body, false)
          },
        ])
      },
    ]),
    div(class="field", [
      label(
        class="field-label",
        attrs=@html.Attrs::build().attribute("for", "new-task-repository"),
        "Repository",
      ),
      if model.repos.length() == 0 {
        p(class="field-hint", "Add a repository before creating a task.")
      } else {
        select(
          id="new-task-repository",
          class="select",
          disabled=busy,
          attrs=@html.Attrs::build()
            .attribute("aria-required", "true")
            .value_prop(
              match draft.repo_id {
                Some(id) => id.to_string()
                None => ""
              },
            ),
          on_change=@cmd.Emit(fn(value) { emit(FormChanged(FormRepo(value))) }),
          model.repos.map(fn(repo) {
            option(
              value=repo.id.to_string(),
              title=repo.path,
              selected=draft.repo_id == Some(repo.id),
              match basename(repo.path) {
                "" => repo.path
                name => name
              },
            )
          }),
        )
      },
    ]),
    match repo_selected {
      None => text("")
      Some(_) =>
        if ambiguous {
          div(class="field", [
            label(
              class="field-label",
              attrs=@html.Attrs::build().attribute("for", "new-task-project"),
              "Project",
            ),
            select(
              id="new-task-project",
              class="select",
              disabled=busy,
              attrs=@html.Attrs::build()
                .attribute("aria-required", "true")
                .value_prop(
                  match draft.project_id {
                    Some(id) => id.to_string()
                    None => ""
                  },
                ),
              on_change=@cmd.Emit(fn(value) {
                emit(FormChanged(FormProject(value)))
              }),
              [
                option(
                  value="",
                  selected=draft.project_id is None,
                  "Select a project",
                ),
                ..linked.map(fn(project) {
                  option(
                    value=project.id.to_string(),
                    selected=draft.project_id == Some(project.id),
                    project.name,
                  )
                }),
              ],
            ),
            p(
              class="field-hint",
              "This repository is linked to multiple projects. Choose which one owns the task.",
            ),
          ])
        } else {
          p(class="field-hint", [
            match inferred {
              Some(project) => text("Project: " + project.name)
              None => text("This repository has no linked project yet.")
            },
          ])
        }
    },
    div(class="field-row", [
      div(class="field", [
        label(
          class="field-label",
          attrs=@html.Attrs::build().attribute("for", "new-task-status"),
          "Status",
        ),
        select(
          id="new-task-status",
          class="select",
          disabled=busy,
          attrs=@html.Attrs::build().value_prop(draft.status.wire()),
          on_change=@cmd.Emit(fn(value) { emit(FormChanged(FormStatus(value))) }),
          creatable_statuses().map(fn(status) {
            option(
              value=status.wire(),
              selected=draft.status == status,
              status.label(),
            )
          }),
        ),
      ]),
      div(class="field", [
        label(
          class="field-label",
          attrs=@html.Attrs::build().attribute("for", "new-task-priority"),
          "Priority",
        ),
        select(
          id="new-task-priority",
          class="select",
          disabled=busy,
          attrs=@html.Attrs::build().value_prop(draft.priority.to_string()),
          on_change=@cmd.Emit(fn(value) {
            emit(FormChanged(FormPriority(value)))
          }),
          creatable_priorities().map(fn(priority) {
            option(
              value=priority.to_string(),
              selected=draft.priority == priority,
              priority_label(priority),
            )
          }),
        ),
      ]),
    ]),
    if composer.error.length() > 0 {
      p(
        id="new-task-error",
        class="field-error",
        attrs=@html.Attrs::build().attribute("role", "alert"),
        composer.error,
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
        disabled=busy || model.repos.length() == 0,
        if busy {
          "Creating…"
        } else {
          "Create task"
        },
      ),
    ]),
  ])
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
            class="header-divider inspector-toggle-divider",
            attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
            "",
          )
        } else {
          text("")
        },
        if show_inspector(model) {
          button(
            class=if model.right_open {
              "panel-icon-btn desktop-panel-toggle inspector-toggle active"
            } else {
              "panel-icon-btn desktop-panel-toggle inspector-toggle"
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
  // One implementation, shared with the live-update tests and the header.
  model.warning()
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
/// The queue list panel, ported from `TaskListPanel.jsx`: the error banner,
/// the loading state, the grouped list or the matching empty state. `#tasks`
/// and `aria-busy` are the panel's stable identity for assistive tech.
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
/// The dashboard shell, ported from main's `App.jsx`: the header, the watcher
/// and per-list banners, the two draggable panels and the mobile layer. The
/// queue sidebar's own contents are GILIR-31's (`queue_filters` +
/// `task_list_panel`); the inspector rail is `inspector.mbt` around GILIR-27's
/// sections.
fn main_view(model : Model, emit : @cmd.Emit[Msg]) -> Html {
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
                  RetryLiveRequested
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
              queue_filters(model, emit),
              task_list_panel(model, emit),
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
          // `/projects` and `/projects/repos/new` are the same screen with the
          // add form open, so both render the management view; the route decides
          // `adding_repo`.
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
/// The queue landing view. When the filters hide everything it says so and
/// offers Clear filters, matching main's `QueuePage`.
fn queue_overview(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  // First run: main's `QueuePage` shows the add-repository form in the center
  // while no repository is connected, so a brand new database has a way forward
  // that does not require the CLI (GILIR-30). It wins over the filtered-empty
  // state because a queue with no repository cannot hold any task at all.
  if model.repos_load == Ready && model.repos.length() == 0 {
    return section(
      class="center-panel",
      attrs=@html.Attrs::build().attribute("aria-label", "Workspace overview"),
      [
        header(class="center-header", [
          div(class="center-header-inner", [
            div(class="center-head-main", [
              h2(class="center-title", "Connect your first repository"),
              div(class="center-meta", [
                span(
                  "Add a local Git repository so Gilir can dispatch ready tasks to OpenCode.",
                ),
              ]),
            ]),
          ]),
        ]),
        div(class="center-scroll", [
          div(class="stream-column", [add_repo_form(model, emit, cancel=false)]),
        ]),
      ],
    )
  }
  // Queue rows keep their raw status text (GILIR-31), so `in-review` is a
  // string here rather than the typed `@domain.InReview`.
  let reviews = model.tasks.filter(fn(task) { task.status == "in-review" })
  // main's `QueuePage`: when the filters hide everything the center says so and
  // offers to reset them.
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

// ---------------------------------------------------------------------------
// Task inspector (main's `TaskInspectorPanel`): properties, OpenCode sessions
// and blockers. The panel is the right-hand rail; it renders only for a task
// page whose task exists.

///|
/// main's `sessionTone`: the semantic-tag class for a session state.
fn session_tone(state : String) -> String {
  match ascii_lower(state) {
    "success" | "succeeded" | "completed" | "done" => "done"
    "running" | "active" | "in-progress" => "in-progress"
    _ => "neutral"
  }
}

///|
/// The leaf statuses main's `REVIEWABLE`, `QUEUEABLE` and `UNQUEUEABLE` sets
/// name. They are matched by leaf spelling because the choice depends on the
/// substate (`in-progress.starting` queues, `in-progress.running` reviews).
fn reviewable(status : TaskStatus) -> Bool {
  match status {
    @domain.Backlog => true
    @domain.Todo(_) => true
    @domain.InProgress(@domain.Running)
    | @domain.InProgress(@domain.Settling) => true
    @domain.Waiting(@domain.Idle) => true
    @domain.Blocked(@domain.Timeout(@domain.Idle)) => true
    _ => false
  }
}

///|
fn queueable(status : TaskStatus) -> Bool {
  match status {
    @domain.Backlog | @domain.Failed | @domain.Done => true
    @domain.InProgress(@domain.Starting) => true
    _ => false
  }
}

///|
fn unqueueable(status : TaskStatus) -> Bool {
  match status {
    @domain.Todo(_) => true
    @domain.InProgress(@domain.Starting) => true
    @domain.Failed | @domain.InReview | @domain.Done => true
    _ => false
  }
}

///|
/// main's `statusChoiceAllowed`: which status moves a person can pick from each
/// state. The store's state machine is authoritative; this only disables the
/// impossible choices. `in-review -> todo` needs a message, so it goes through
/// Request changes.
fn status_choice_allowed(current : TaskStatus, target : String) -> Bool {
  if parent_status(current) == target {
    return true
  }
  match target {
    "todo" => queueable(current)
    "backlog" => unqueueable(current)
    "in-review" => reviewable(current)
    "done" => reviewable(current) || current == @domain.InReview
    _ => false
  }
}

///|
/// Whether the inspector renders a status row at all. main hides the parents a
/// person cannot create in (`in-progress`, `waiting`, `blocked`, `failed`)
/// unless the current state allows moving into them.
fn status_choice_visible(current : TaskStatus, target : String) -> Bool {
  status_choice_allowed(current, target) ||
  target == "todo" ||
  target == "backlog" ||
  target == "in-review" ||
  target == "done"
}

///|
/// The statuses the inspector lists, in main's order.
fn inspector_statuses() -> Array[String] {
  [
    "backlog", "todo", "in-progress", "waiting", "blocked", "failed", "in-review",
    "done",
  ]
}

///|
fn status_label_for(status : String) -> String {
  match @domain.TaskStatus::parse(status) {
    Some(parsed) => status_label(parsed)
    None => status
  }
}

///|
fn priority_label_for(priority : String) -> String {
  match @domain.Priority::parse(priority) {
    Some(parsed) => priority_label(parsed)
    None => priority
  }
}

///|
/// The inspector's Properties section: main's three selects.
fn inspector_properties(
  model : Model,
  detail : TaskDetail,
  emit : @cmd.Emit[Msg],
) -> Html {
  let task = detail.task
  // The inspector offers the repositories linked to the task's project, the
  // same scope the composer uses (`new_task.mbt`'s `scoped_repos`).
  let repos = scoped_repos(model.repos, Some(task.project_id))
  let current_parent = parent_status(task.status)
  section(
    class="rail-section",
    attrs=@html.Attrs::build().attribute(
      "aria-labelledby", "rail-props-heading",
    ),
    [
      div(class="rail-head", [
        h3(
          attrs=@html.Attrs::build().attribute("id", "rail-props-heading"),
          "Properties",
        ),
        if model.prop_busy {
          span(class="rail-saving", "Saving…")
        } else {
          text("")
        },
      ]),
      div(class="stack", [
        div(class="field", [
          label(class="field-label", for_="inspector-status", "Status"),
          select(
            class="select select-sm",
            id="inspector-status",
            disabled=model.prop_busy,
            on_change=@cmd.Emit(fn(value) {
              emit(PropertyChanged("status", value))
            }),
            inspector_statuses()
            .map(fn(status) {
              (status, status_choice_visible(task.status, status))
            })
            .filter(fn(row) { row.1 })
            .map(fn(row) {
              let status = row.0
              option(
                value=status,
                selected=status == current_parent,
                disabled=status == current_parent ||
                  !status_choice_allowed(task.status, status),
                status_label_for(status),
              )
            }),
          ),
        ]),
        div(class="field", [
          label(class="field-label", for_="inspector-priority", "Priority"),
          select(
            class="select select-sm",
            id="inspector-priority",
            disabled=model.prop_busy,
            on_change=@cmd.Emit(fn(value) {
              emit(PropertyChanged("priority", value))
            }),
            ["urgent", "high", "medium", "low"].map(fn(priority) {
              option(
                value=priority,
                selected=priority == task.priority.to_string(),
                priority_label_for(priority),
              )
            }),
          ),
        ]),
        div(class="field", [
          label(class="field-label", for_="inspector-repository", "Repository"),
          select(
            class="select select-sm",
            id="inspector-repository",
            disabled=model.prop_busy,
            on_change=@cmd.Emit(fn(value) {
              emit(PropertyChanged("repo_id", value))
            }),
            repos.map(fn(repo) {
              let name = match basename(repo.path) {
                "" => repo.path
                name => name
              }
              option(
                value=repo.id.to_string(),
                selected=repo.id == task.repo_id,
                title=repo.path,
                name,
              )
            }),
          ),
        ]),
        if model.prop_error.length() > 0 {
          p(
            class="field-error",
            attrs=@html.Attrs::build().attribute("role", "alert"),
            model.prop_error,
          )
        } else {
          text("")
        },
      ]),
    ],
  )
}

///|
/// The inspector's OpenCode sessions list: each session's id, worktree, state
/// and creation time, plus an "Open session" link when its URL is http(s).
fn inspector_sessions(detail : TaskDetail) -> Html {
  section(
    class="rail-section",
    attrs=@html.Attrs::build().attribute(
      "aria-labelledby", "rail-sessions-heading",
    ),
    [
      div(class="rail-head", [
        h3(
          attrs=@html.Attrs::build().attribute("id", "rail-sessions-heading"),
          "OpenCode sessions",
        ),
        span(class="muted-small", detail.sessions.length().to_string()),
      ]),
      if detail.sessions.length() > 0 {
        ul(
          class="flat-list",
          detail.sessions.map(fn(session) {
            let href = safe_http_url(session.url)
            li(class="flat-item", [
              div(class="session-main", [
                span(class="session-id", session.id),
                match session.worktree {
                  Some(worktree) =>
                    span(
                      class="session-worktree",
                      attrs=@html.Attrs::build().attribute("title", worktree),
                      worktree,
                    )
                  None => text("")
                },
                div(class="session-meta", [
                  span(
                    class="semantic-tag semantic-status-" +
                      session_tone(session.state),
                    [
                      span(
                        class="semantic-dot",
                        attrs=@html.Attrs::build().attribute(
                          "aria-hidden", "true",
                        ),
                        "",
                      ),
                      text(
                        humanize(
                          if session.state.length() > 0 {
                            session.state
                          } else {
                            "unknown"
                          },
                        ),
                      ),
                    ],
                  ),
                  time(
                    attrs=@html.Attrs::build()
                      .attribute("datetime", format_time(session.created_at))
                      .attribute(
                        "title",
                        format_full_datetime(session.created_at),
                      ),
                    format_datetime(session.created_at),
                  ),
                ]),
                if href.length() > 0 {
                  a(
                    class="session-link",
                    href~,
                    target=Blank,
                    rel="noopener noreferrer",
                    escape=true,
                    "Open session ↗",
                  )
                } else {
                  text("")
                },
              ]),
            ])
          }),
        )
      } else {
        p(class="muted-small", "No sessions recorded yet.")
      },
    ],
  )
}

///|
fn task_in(tasks : Array[Task], id : TaskId) -> Task? {
  for task in tasks {
    if task.id == id {
      return Some(task)
    }
  }
  None
}

///|
/// The inspector's Blockers section: the current blockers with a Remove
/// button, and main's "Add blocker…" picker over the project's other tasks.
fn inspector_blockers(
  model : Model,
  detail : TaskDetail,
  emit : @cmd.Emit[Msg],
) -> Html {
  // The picker offers the project's other tasks that are not already blockers,
  // sorted by title (main sorts with `localeCompare`, base sensitivity).
  let available = model.blocker_tasks
    .filter(fn(candidate) {
      candidate.id != detail.task.id && !detail.blockers.contains(candidate.id)
    })
    .copy()
  available.sort_by(fn(left, right) {
    ascii_lower(left.title).compare(ascii_lower(right.title))
  })
  let busy = model.blocker_busy.length() > 0
  let picker = if model.blocker_load_error.length() > 0 {
    div(
      class="inline-alert",
      attrs=@html.Attrs::build().attribute("role", "alert"),
      [span(model.blocker_load_error)],
    )
  } else if model.blocker_loading {
    p(class="muted-small", "Loading project tasks…")
  } else if available.length() > 0 {
    form(class="inline-add-form", on_submit=emit(BlockerAddRequested), [
      div(class="field", [
        label(class="sr-only", for_="inspector-blocker", "Add blocker"),
        select(
          class="select select-sm",
          id="inspector-blocker",
          disabled=busy,
          on_change=@cmd.Emit(fn(value) { emit(BlockerChoiceChanged(value)) }),
          [
            option(
              value="",
              selected=model.blocker_choice.length() == 0,
              "Add blocker…",
            ),
            ..available.map(fn(candidate) {
              let title = if candidate.title.trim().length() > 0 {
                candidate.title
              } else {
                "Untitled task"
              }
              option(
                value=candidate.id.to_string(),
                selected=model.blocker_choice == candidate.id.to_string(),
                candidate.id.to_string() + " · " + title,
              )
            }),
          ],
        ),
      ]),
      button(
        class="btn btn-secondary btn-sm",
        type_="submit",
        disabled=busy || model.blocker_choice.length() == 0,
        if model.blocker_busy == "add" {
          "…"
        } else {
          "Add"
        },
      ),
    ])
  } else {
    p(class="muted-small", "No other tasks in this project.")
  }
  section(
    class="rail-section",
    attrs=@html.Attrs::build().attribute(
      "aria-labelledby", "rail-blockers-heading",
    ),
    [
      h3(
        attrs=@html.Attrs::build().attribute("id", "rail-blockers-heading"),
        "Blockers",
      ),
      if detail.blockers.length() > 0 {
        ul(
          class="flat-list",
          detail.blockers.map(fn(blocker) {
            // main shows `title || 'Unknown task'` and names the button after
            // the title or, when blank, the id.
            let found_title = match task_in(model.blocker_tasks, blocker) {
              Some(task) => task.title.trim().to_owned()
              None => ""
            }
            let title = if found_title.length() > 0 {
              found_title
            } else {
              "Unknown task"
            }
            let label = if found_title.length() > 0 {
              found_title
            } else {
              blocker.to_string()
            }
            li(class="flat-item", [
              div(class="blocker-main", [
                span(class="blocker-id", blocker.to_string()),
                span(class="blocker-title", title),
              ]),
              button(
                class="btn btn-ghost btn-sm",
                type_="button",
                disabled=busy,
                attrs=@html.Attrs::build().attribute(
                  "aria-label",
                  "Remove blocker " + label,
                ),
                on_click=emit(BlockerRemoveRequested(blocker)),
                "Remove",
              ),
            ])
          }),
        )
      } else {
        p(class="muted-small rail-empty", "No blockers.")
      },
      picker,
      if model.blocker_error.length() > 0 {
        p(
          class="field-error",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          model.blocker_error,
        )
      } else {
        text("")
      },
    ],
  )
}

///|
/// The task's detail when it is the one the inspector should describe.
fn inspector_detail(model : Model) -> TaskDetail? {
  match (model.detail, model.selected_key()) {
    (Some(detail), Some(key)) =>
      if detail.task.id.to_string() == key {
        Some(detail)
      } else {
        None
      }
    _ => None
  }
}

///|
/// The inspector's content: GILIR-27's Properties / OpenCode sessions /
/// Blockers sections. `inspector.mbt` owns the panel shell (width, mobile back
/// bar, scroll container) and calls this.
fn inspector_body(model : Model, emit : @cmd.Emit[Msg]) -> Array[Html] {
  match inspector_detail(model) {
    Some(detail) =>
      [
        inspector_properties(model, detail, emit),
        inspector_sessions(detail),
        inspector_blockers(model, detail, emit),
      ]
    None =>
      [
        p(
          class="muted-small",
          "Select a task to view its metadata and sessions.",
        ),
      ]
  }
}
