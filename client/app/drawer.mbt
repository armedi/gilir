///|
/// The right slide-over drawer. The task detail and the new-task composer share
/// one shell: a resizable panel over the live graph whose bar owns Maximize and
/// Close.

///|
pub const DRAWER_WIDTH : Int32 = 560

///|
pub const DRAWER_MIN : Int32 = 420

///|
pub const DRAWER_MAX : Int32 = 1100

///|
/// The strip of graph a resized drawer always leaves visible. `styles.css`
/// applies the same limit to `.drawer`.
const DRAWER_CLEARANCE : Int32 = 280

///|
/// Below this canvas width the drawer covers the graph; `styles.css` uses the
/// same breakpoint.
const DRAWER_BREAKPOINT : Double = 900.0

///|
pub const DRAWER_WIDTH_KEY : String = "gilir:panel:drawer"

///|
/// Whether a route opens a drawer over the graph.
pub fn Route::has_drawer(self : Route) -> Bool {
  self is (TaskPage(_) | NewTask)
}

///|
/// Whether a route keeps the graph mounted.
pub fn Route::has_graph(self : Route) -> Bool {
  self is Queue || self.has_drawer()
}

///|
/// The canvas area the drawer leaves in sight. A drawer that covers everything
/// leaves nothing to aim at, so the camera then works with the whole canvas and
/// is right once the drawer closes.
pub fn Model::clear_view(
  self : Model,
  width : Double,
  height : Double,
) -> Viewport {
  if !self.route.has_drawer() ||
    self.drawer_maximized ||
    width < DRAWER_BREAKPOINT {
    return { width, height }
  }
  let widest = width - DRAWER_CLEARANCE.to_double()
  let wanted = self.drawer_width.to_double()
  { width: width - (if wanted < widest { wanted } else { widest }), height, }
}

///|
/// Whether an editor that owns Escape is open. Escape then never closes the
/// drawer, wherever the focus is: the edit would be lost with it.
pub fn Model::editor_open(self : Model) -> Bool {
  self.editing_title ||
  self.body_editor.editing ||
  self.confirming_delete ||
  self.comment_editors.length() > 0
}

///|
fn drawer_shell(
  model : Model,
  label : String,
  close_label : String,
  lead : Array[Html],
  actions : Array[Html],
  content : Array[Html],
  emit : @cmd.Emit[Msg],
) -> Html {
  let maximize_label = if model.drawer_maximized { "Restore" } else { "Maximize" }
  aside(
    class=if model.drawer_maximized { "drawer is-maximized" } else { "drawer" },
    attrs=@html.Attrs::build()
      .attribute("aria-label", label)
      .attribute("tabindex", "-1")
      .style("width", model.drawer_width.to_string() + "px"),
    [
      div(
        class=if model.drawer_dragging {
          "drawer-resizer dragging"
        } else {
          "drawer-resizer"
        },
        attrs=@html.Attrs::build()
          .attribute("role", "separator")
          .attribute("aria-orientation", "vertical")
          .attribute("aria-label", "Resize drawer")
          .on_pointerdown(fn(event) {
            event.prevent_default()
            emit(ResizeStarted(event.get_client_x()))
          }),
        "",
      ),
      header(class="drawer-bar", [
        div(class="drawer-bar-lead", lead),
        div(class="drawer-bar-actions", [
          ..actions,
          button(
            class="panel-icon-btn drawer-maximize",
            type_="button",
            attrs=@html.Attrs::build()
              .attribute("aria-label", maximize_label)
              .attribute("title", maximize_label),
            on_click=emit(ToggleMaximize),
            [maximize_icon(model.drawer_maximized)],
          ),
          button(
            class="panel-icon-btn",
            type_="button",
            attrs=@html.Attrs::build()
              .attribute("aria-label", close_label)
              .attribute("title", close_label + " (Esc)"),
            on_click=emit(CloseDrawer),
            [close_icon()],
          ),
        ]),
      ]),
      ..content,
    ],
  )
}

///|
/// Arrows out to maximize, arrows in to restore.
fn maximize_icon(maximized : Bool) -> Html {
  span(attrs=@html.Attrs::build().attribute("aria-hidden", "true"), [
    @svg.svg(
      width=14,
      height=14,
      view_box="0 0 16 16",
      attrs=@svg.Attrs::build().fill("none"),
      [
        @svg.path(
          d=if maximized {
            "M13.5 2.5L9.5 6.5M9.5 3V6.5H13M2.5 13.5L6.5 9.5M6.5 13V9.5H3"
          } else {
            "M9.5 6.5L13.5 2.5M10 2.5H13.5V6M6.5 9.5L2.5 13.5M6 13.5H2.5V10"
          },
          attrs=@svg.Attrs::build()
            .stroke("currentColor")
            .stroke_width("1.4")
            .stroke_linecap("round")
            .stroke_linejoin("round"),
        ),
      ],
    ),
  ])
}

///|
/// The task the URL names, in the drawer: its detail, its loading or failed
/// state, or the not-found notice.
fn task_drawer(model : Model, key : String, emit : @cmd.Emit[Msg]) -> Html {
  let shell = fn(
    label : String,
    lead : Array[Html],
    actions : Array[Html],
    content : Array[Html],
  ) {
    drawer_shell(model, label, "Close task", lead, actions, content, emit)
  }
  let id_only = [span(class="center-id", key)]
  if model.missing == Some(key) {
    return shell("Task not found", id_only, [], [
      div(class="pane-empty", [
        h2("Task not found"),
        p(key + " does not exist or was deleted."),
        route_link("btn btn-secondary", "/", emit, [text("Back to tasks")]),
      ]),
    ])
  }
  match model.detail {
    // A snapshot for another task never renders under this id.
    Some(detail) if detail.task.id.to_string() == key =>
      shell(
        "Task detail",
        [
          span(class="center-id", key),
          status_badge(detail.task.status),
          priority_badge(detail.task.priority),
        ],
        [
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
        ],
        [
          detail_header(model, detail.task, key, emit),
          div(class="drawer-scroll", [
            detail_error_banner(model, true, emit),
            detail_content(model, detail, emit),
          ]),
        ],
      )
    _ =>
      shell("Task detail", id_only, [], [
        detail_error_banner(model, false, emit),
        if model.detail_error is None {
          div(
            class="pane-empty",
            attrs=@html.Attrs::build().attribute("role", "status"),
            [p("Loading task…")],
          )
        } else {
          text("")
        },
      ])
  }
}

///|
/// The task's sections. A drawer stacks them in one column with the metadata
/// near the top; maximized, the metadata moves to a rail so the text keeps a
/// readable measure. A task waiting on a person leads with its action bar.
fn detail_content(
  model : Model,
  detail : TaskDetail,
  emit : @cmd.Emit[Msg],
) -> Html {
  // Keyed, so a live status change that moves the composer keeps the body
  // editor and the activity rows mounted.
  let stream : Map[String, Html] = Map([])
  let needs_person = banner(detail.task.status) is Some(_)
  if needs_person {
    stream["composer"] = composer_section(model, detail, emit)
  }
  if !model.drawer_maximized {
    stream["meta"] = section(
      class="task-meta",
      attrs=@html.Attrs::build().attribute("aria-label", "Task inspector"),
      [
        inspector_properties(model, detail, emit),
        inspector_blockers(model, detail, emit),
      ],
    )
  }
  stream["body"] = body_block(model, emit)
  if !model.drawer_maximized {
    stream["sessions"] = inspector_sessions(detail)
  }
  if !needs_person {
    stream["composer"] = composer_section(model, detail, emit)
  }
  stream["activity"] = activity_section(model, detail, emit)
  if model.drawer_maximized {
    div(class="drawer-columns", [
      div(class="stream-column", stream),
      aside(
        class="drawer-rail",
        attrs=@html.Attrs::build().attribute("aria-label", "Task inspector"),
        [
          inspector_properties(model, detail, emit),
          inspector_blockers(model, detail, emit),
          inspector_sessions(detail),
        ],
      ),
    ])
  } else {
    div(class="stream-column", stream)
  }
}

///|
/// The part of the task drawer that stays put while its sections scroll: the
/// editable title, where the task lives, and the delete confirmation.
fn detail_header(
  model : Model,
  task : Task,
  key : String,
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
  div(class="drawer-head", [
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
      match project_of(model.projects, task.project_id) {
        Some(project) => span(class="center-project", project.name)
        None => text("")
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
    if model.confirming_delete {
      div(
        class="confirm-inline task-delete-confirm",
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
      )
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
/// The new-task composer in the drawer. The original mounts the form only once
/// repositories exist, so a direct load shows a loading state first; that keeps
/// a draft's repository from being overwritten by an empty select.
fn new_task_pane(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  drawer_shell(
    model,
    "New task composer",
    "Close composer",
    [
      h2(class="drawer-title", "New task"),
      span(class="muted-small", "Queue work for you or an agent"),
    ],
    [],
    [
      if model.repos.length() == 0 {
        div(class="pane-empty", [
          div(attrs=@html.Attrs::build().attribute("role", "status"), [
            p("Loading repositories…"),
          ]),
        ])
      } else {
        div(class="drawer-scroll", [
          div(class="stream-column", [form_part(model, emit)]),
        ])
      },
    ],
    emit,
  )
}
