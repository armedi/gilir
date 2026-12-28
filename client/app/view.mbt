///|
/// One typed wrapper folder: the string tables live in `queue.mbt` (GILIR-31),
/// and these helpers adapt a typed status or priority to them. They replace the
/// duplicates this branch used to carry, so there is exactly one definition of
/// each label/rank rule in the package.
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
fn is_blocked(status : TaskStatus) -> Bool {
  status == @domain.Blocked
}

///|
fn priority_label(priority : Priority) -> String {
  priority_label_text(priority.to_string())
}

///|
/// The status badge: a dot plus its label, matching `Badges.jsx`.
fn status_badge(status : TaskStatus) -> Html {
  span(class="semantic-tag semantic-status-" + status.to_string(), [
    span(class="semantic-dot", ""),
    text(status_label(status)),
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
    "task.status_changed" => "Status"
    "task.priority_changed" => "Priority"
    "task.worktree_recorded" => "Recorded worktree"
    "task.commented" => "Comment"
    "task.dependency_added" => "Added blocker"
    "task.dependency_removed" => "Removed blocker"
    "task.review_approved" => "Approved"
    "task.review_changes_requested" => "Requested changes"
    "session.linked" => "Linked session"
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
    "claimed" => "Claimed"
    "blocked" => "Blocked"
    "unblocked" => "Unblocked"
    "changes_requested" => "Changes requested"
    "review_approved" => "Approved"
    _ => ""
  }
}

///|
fn status_from_text(text : String) -> String {
  status_label_text(text)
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
    "task.status_changed" => {
      let next = json_text(activity.data, "new")
      match next {
        "in-review" => "review"
        "done" => "accent"
        "blocked" => "danger"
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
      let session = match activity.data {
        @json.Json::Object(fields) => fields.get("session").unwrap_or(@json.null)
        _ => @json.null
      }
      let id = json_text(session, "id")
      let label = if id.length() > 0 { short_id(id) } else { "Open session" }
      // main routes this through `safeHttpUrl`, which accepts relative and
      // upper-case forms and rejects any other protocol.
      let url = safe_http_url(json_text(session, "url"))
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
/// title tone.
pub struct Banner {
  title : String
  sub : String
  blocked : Bool
}

///|
/// The composer banner for the two statuses that wait on a person.
fn banner(status : TaskStatus) -> Banner? {
  match status {
    @domain.Blocked =>
      Some({
        title: "Blocked",
        sub: "Unblock it once the reason is resolved, or add a comment.",
        blocked: true,
      })
    @domain.InReview =>
      Some({
        title: "Ready for review",
        sub: "Approve as-is, or describe what needs to change to return it to todo.",
        blocked: false,
      })
    _ => None
  }
}

///|
/// Whether the composer offers Block; the domain decides which statuses can be.
fn can_block(status : TaskStatus) -> Bool {
  status != @domain.InReview && @domain.step(status, @domain.Block("reason")) is Some(_)
}

///|
/// main's `commentOnly`: nothing else claims the composer, so Comment is primary.
fn comment_only(status : TaskStatus) -> Bool {
  !can_block(status) && status != @domain.InReview && !is_blocked(status)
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
fn composer_section(
  model : Model,
  detail : TaskDetail,
  emit : @cmd.Emit[Msg],
) -> Html {
  let status = detail.task.status
  let in_review = status == @domain.InReview
  let blocked = is_blocked(status)
  let blockable = can_block(status)
  let has_comment = model.comment.trim().length() > 0
  let busy = model.action_busy
  let any_busy = busy is Some(_)
  section(
    class=if blocked {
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
      match banner(status) {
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
            span(
              class="composer-review-sub",
              if detail.task.status_detail.length() > 0 {
                [
                  span(
                    class="composer-status-detail",
                    detail.task.status_detail,
                  ),
                  text(" " + current.sub),
                ]
              } else {
                [text(current.sub)]
              },
            ),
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
                "Add a comment or instructions for whoever works on this…"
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
                      "Send the comment and return the task to todo"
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
                if blocked {
                  button(
                    class="btn btn-primary btn-sm",
                    type_="button",
                    disabled=any_busy,
                    title="Clear the block and return this task to todo",
                    on_click=emit(UnblockRequested),
                    busy_label(busy, UnblockTask, "Unblocking…", "Unblock"),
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
  let events = project_activity(detail)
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
          events.length().to_string() +
          (if events.length() == 1 { " event" } else { " events" }),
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

// ---------------------------------------------------------------------------
// Task inspector (main's `TaskInspectorPanel`): properties, sessions
// and blockers. The panel is the right-hand rail; it renders only for a task
// page whose task exists.

///|
/// Which statuses a person can pick from the inspector: exactly the updates the
/// state machine accepts without a message. Blocking and requesting changes need
/// one, so they go through the composer.
fn status_choice_allowed(current : TaskStatus, target : TaskStatus) -> Bool {
  match @domain.update_trigger(current, target, "") {
    Some(trigger) => @domain.step(current, trigger) is Some(_)
    None => true
  }
}

///|
/// The statuses the inspector lists, in workflow order.
fn inspector_statuses() -> Array[TaskStatus] {
  [
    @domain.Backlog,
    @domain.Todo,
    @domain.InProgress,
    @domain.Blocked,
    @domain.InReview,
    @domain.Done,
  ]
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
            inspector_statuses().map(fn(status) {
              option(
                value=status.to_string(),
                selected=status == task.status,
                disabled=status == task.status ||
                  !status_choice_allowed(task.status, status),
                status_label(status),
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
/// The sessions recorded on the task. Gilir only stores them: the id links to the
/// session when an http(s) URL was recorded and is plain monospace text otherwise.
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
          "Sessions",
        ),
        span(class="muted-small", detail.sessions.length().to_string()),
      ]),
      if detail.sessions.length() > 0 {
        ul(
          class="flat-list",
          detail.sessions.map(fn(session) {
            let href = safe_http_url(session.url.unwrap_or(""))
            li(class="flat-item", [
              div(class="session-main", [
                if href.length() > 0 {
                  a(
                    class="session-id session-link",
                    href~,
                    target=Blank,
                    rel="noopener noreferrer",
                    escape=true,
                    session.id + " ↗",
                  )
                } else {
                  span(class="session-id", session.id)
                },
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
              // The picker's list covers one project; a blocker may be in another.
              None =>
                match model.tasks.search_by(fn(row) { row.id == blocker.to_string() }) {
                  Some(at) => model.tasks[at].title.trim().to_owned()
                  None => ""
                }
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
              a(
                class="blocker-main blocker-chip",
                href=task_path(blocker.to_string()),
                title="Open " + label,
                attrs=@html.Attrs::build().on_click(fn(event) {
                  if event.get_meta_key() || event.get_ctrl_key() {
                    @rabbita.none
                  } else {
                    emit(FocusTask(blocker.to_string()))
                  }
                }),
                [
                  span(class="blocker-id", blocker.to_string()),
                  span(class="blocker-title", title),
                ],
              ),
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
