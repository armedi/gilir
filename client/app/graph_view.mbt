///|
/// The graph workspace: the toolbar, the canvas with its cards and edges, and
/// the canvas's loading and empty states.

///|
/// The tasks on the canvas right now.
pub fn Model::visible_tasks(self : Model) -> Array[QueueTask] {
  self.graph_filter.visible(self.tasks)
}

///|
pub fn Model::graph_layout(self : Model) -> GraphLayout {
  layout_graph(
    self.visible_tasks(),
    self.projects,
    banded=self.filters.project.length() == 0,
  )
}

///|
/// Whether anything narrows the default view, which is when Reset is offered.
pub fn Model::view_changed(self : Model) -> Bool {
  self.filters.has_filters() || self.graph_filter != default_graph_filter()
}

///|
/// Whether the canvas is mounted with cards on it, so a camera move has both a
/// size to measure and something to aim at.
fn Model::graph_ready(self : Model) -> Bool {
  self.route.has_graph() &&
  !self.tasks_loading &&
  self.visible_tasks().length() > 0
}

// ---------------------------------------------------------------------------
// Toolbar

///|
fn graph_toolbar(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  div(
    class="graph-toolbar",
    attrs=@html.Attrs::build()
      .attribute("role", "toolbar")
      .attribute("aria-label", "Graph filters"),
    [
      div(class="toolbar-scope", scope_controls(model, emit)),
      div(class="toolbar-status", status_controls(model, emit)),
      div(class="toolbar-camera", camera_controls(model, emit)),
    ],
  )
}

///|
fn scope_controls(model : Model, emit : @cmd.Emit[Msg]) -> Array[Html] {
  let filters = model.filters
  // The store returns projects by name and repositories by path; the options
  // list both in creation order.
  let projects = projects_in_id_order(model.projects)
  let repos = repos_in_id_order(model.repos)
  let (grouped, groups) = repo_groups(projects, repos, filters.project)
  let project_options : Array[Html] = [
    option(value="", selected=filters.project.length() == 0, "All projects"),
  ]
  for project in projects {
    let value = project.id.to_string()
    project_options.push(
      option(value~, selected=filters.project == value, project.name),
    )
  }
  let repo_options : Array[Html] = [
    option(value="", selected=filters.repo.length() == 0, "All repos"),
  ]
  let mut repo_count = 0
  for group in groups {
    repo_count = repo_count + group.repos.length()
    let choices = group.repos.map(fn(repo) {
      let value = repo.id.to_string()
      option(
        value~,
        title=repo.path,
        selected=filters.repo == value,
        queue_repo_label(repos, Some(repo.id)),
      )
    })
    if grouped {
      repo_options.push(optgroup(label=group.label, choices))
    } else {
      repo_options.append(choices)
    }
  }
  let priority_options : Array[Html] = [
    option(value="", selected=filters.priority.length() == 0, "All priorities"),
  ]
  for priority in known_priorities() {
    priority_options.push(
      option(
        value=priority,
        selected=filters.priority == priority,
        priority_label_text(priority),
      ),
    )
  }
  [
    scope_select(
      "graph-filter-project",
      "Project",
      Project,
      filters.project,
      project_options,
      emit,
    ),
    scope_select(
      "graph-filter-repo",
      "Repository",
      Repo,
      filters.repo,
      repo_options,
      emit,
      empty=if repo_count == 0 { "No repositories match this project" } else { "" },
    ),
    scope_select(
      "graph-filter-priority",
      "Priority",
      Priority,
      filters.priority,
      priority_options,
      emit,
    ),
    label(class="sr-only", for_="graph-search", "Search tasks"),
    input(
      input_type=@html.Search,
      id="graph-search",
      class="input input-sm toolbar-search",
      value=model.graph_filter.search,
      placeholder="Search tasks",
      attrs=@html.Attrs::build().attribute("autocomplete", "off"),
      on_input=@cmd.Emit(fn(value) { emit(SearchChanged(value)) }),
    ),
  ]
}

///|
/// One labelled scope select. `empty` explains a select with nothing to offer,
/// which is then disabled.
fn scope_select(
  id : String,
  name : String,
  field : FilterField,
  value : String,
  options : Array[Html],
  emit : @cmd.Emit[Msg],
  empty~ : String = "",
) -> Html {
  let attrs = @html.Attrs::build().value_prop(value)
  if empty.length() > 0 {
    attrs.attribute("title", empty) |> ignore
  }
  div(class="toolbar-field", [
    label(class="sr-only", for_=id, name),
    select(
      id~,
      class="select select-sm",
      disabled=empty.length() > 0,
      attrs~,
      on_change=@cmd.Emit(fn(value) { emit(SetFilter(field, value)) }),
      options,
    ),
  ])
}

///|
fn status_controls(model : Model, emit : @cmd.Emit[Msg]) -> Array[Html] {
  let counts = model.graph_filter.counts(model.tasks)
  let controls : Array[Html] = []
  for status in graph_statuses() {
    // The resting statuses, off by default, sit behind a divider.
    if status == "backlog" {
      controls.push(
        span(
          class="header-divider",
          attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
          "",
        ),
      )
    }
    controls.push(
      status_pill(
        status,
        counts.get(status).unwrap_or(0),
        model.graph_filter.shows(status),
        emit,
      ),
    )
  }
  controls
}

///|
fn status_pill(
  status : String,
  count : Int32,
  on : Bool,
  emit : @cmd.Emit[Msg],
) -> Html {
  let name = status_label_text(status)
  button(
    class="status-pill status-" + status + (if on { " on" } else { "" }),
    type_="button",
    title=(if on { "Hide " } else { "Show " }) +
      name +
      " · Alt-click shows only this status",
    attrs=@html.Attrs::build()
      .attribute("aria-pressed", if on { "true" } else { "false" })
      .on_click(fn(event) {
        if event.get_alt_key() || event.get_shift_key() {
          emit(SoloStatus(status))
        } else {
          emit(ToggleStatus(status))
        }
      }),
    [
      span(
        class="status-pill-dot",
        attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
        "",
      ),
      text(name + " "),
      span(class="status-pill-count", count.to_string()),
    ],
  )
}

///|
fn camera_controls(model : Model, emit : @cmd.Emit[Msg]) -> Array[Html] {
  let dirty = model.view_changed()
  let reset_attrs = @html.Attrs::build()
  if !dirty {
    reset_attrs
    .attribute("aria-hidden", "true")
    .attribute("tabindex", "-1") |> ignore
  }
  let control = fn(
    name : String,
    shortcut : String,
    motion : CameraMove,
    content : String,
  ) {
    button(
      class="btn btn-ghost btn-sm",
      type_="button",
      title=name + " (" + shortcut + ")",
      attrs=@html.Attrs::build().attribute("aria-label", name),
      on_click=emit(CameraRequested(motion)),
      content,
    )
  }
  [
    button(
      class=if dirty {
        "btn btn-ghost btn-sm toolbar-reset"
      } else {
        "btn btn-ghost btn-sm toolbar-reset is-idle"
      },
      type_="button",
      disabled=!dirty,
      title="Reset filters, search and statuses",
      attrs=reset_attrs,
      on_click=emit(ClearFilters),
      "Reset filters",
    ),
    span(
      class=if dirty {
        "header-divider toolbar-reset-divider"
      } else {
        "header-divider toolbar-reset-divider is-idle"
      },
      attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
      "",
    ),
    control("Zoom out", "-", ZoomBy(1.0 / ZOOM_STEP), "−"),
    span(
      class="zoom-level",
      attrs=@html.Attrs::build().attribute("aria-label", "Zoom level"),
      (model.camera.scale * 100.0).round().to_int().to_string() + "%",
    ),
    control("Zoom in", "+", ZoomBy(ZOOM_STEP), "+"),
    control("Fit all tasks", "Shift+1", FitAll, "Fit"),
  ]
}

// ---------------------------------------------------------------------------
// Canvas

///|
fn px(value : Double) -> String {
  value.to_string() + "px"
}

///|
/// The canvas. During a drag or a wheel zoom `ffi.mbt` paints the camera onto
/// the canvas itself; this renders where the last gesture or move ended.
fn graph_canvas(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let camera = model.camera
  let step = px(grid_step(camera.scale))
  let layout = model.graph_layout()
  let children : Map[String, Html] = Map([])
  children["world"] = graph_world(model, layout, emit)
  if canvas_notice(model, layout.nodes.length(), emit) is Some(notice) {
    children["notice"] = notice
  }
  section(
    id="tasks",
    class=if model.camera_glide { "graph-canvas is-gliding" } else { "graph-canvas" },
    attrs=@html.Attrs::build()
      .attribute("aria-label", "Task graph")
      .attribute("aria-busy", if model.tasks_loading { "true" } else { "false" })
      .style("background-size", step + " " + step)
      .style("background-position", px(camera.x) + " " + px(camera.y)),
    children,
  )
}

///|
fn graph_world(
  model : Model,
  layout : GraphLayout,
  emit : @cmd.Emit[Msg],
) -> Html {
  let camera = model.camera
  let selected = model.selected_key()
  // The pointer leads, then the open task. A task that left the canvas has no
  // lineage, so it never dims the rest.
  let hovered = match model.hovered {
    Some(id) => layout.lineage(id)
    None => None
  }
  let lineage = match (hovered, selected) {
    (None, Some(id)) => layout.lineage(id)
    _ => hovered
  }
  let tone = fn(related : (Lineage) -> Bool) {
    match lineage {
      None => ""
      Some(lineage) => if related(lineage) { " is-lit" } else { " is-dim" }
    }
  }
  let children : Map[String, Html] = Map([])
  children["edges"] = @svg.svg(
    class="graph-edges",
    width=layout.width,
    height=layout.height,
    layout.edges.map(fn(edge) {
      let (x, y) = edge.points[edge.points.length() - 1]
      let (top, bottom) = (y.to_double() - 4.5, y.to_double() + 4.5)
      @svg.g(
        class="graph-edge" +
          (if edge.satisfied { " is-satisfied" } else { "" }) +
          tone(fn(line) { line.has_edge(edge) }),
        [
        @svg.path(d=edge.path(), class="graph-edge-line"),
        @svg.path(
          d="M\{x - 8} \{top}L\{x} \{y}L\{x - 8} \{bottom}Z",
          class="graph-edge-head",
        ),
      ])
    }),
  )
  for band in layout.bands {
    children["band-" + band.label + band.y.to_string()] = h2(
      class="graph-band",
      attrs=@html.Attrs::build()
        .style("top", band.y.to_string() + "px")
        .style("width", layout.width.to_string() + "px"),
      band.label,
    )
  }
  for node in layout.nodes {
    children[node.task.id] = task_card(
      model,
      node,
      selected == Some(node.task.id),
      tone(fn(line) { line.has_task(node.task.id) }),
      emit,
    )
  }
  let world_attrs = @html.Attrs::build().style(
    "transform",
    "translate(" +
    px(camera.x) +
    ", " +
    px(camera.y) +
    ") scale(" +
    camera.scale.to_string() +
    ")",
  )
  match (hovered, lineage) {
    (Some(_), Some(_)) =>
      world_attrs.attribute("data-lineage", "hover") |> ignore
    (None, Some(_)) =>
      world_attrs.attribute("data-lineage", "selected") |> ignore
    _ => ()
  }
  div(class="graph-world", attrs=world_attrs, children)
}

///|
/// One task's card: a real link, so it opens in a new tab like any other.
fn task_card(
  model : Model,
  node : GraphNode,
  selected : Bool,
  tone : String,
  emit : @cmd.Emit[Msg],
) -> Html {
  let task = node.task
  let href = task_path(task.id)
  let readiness = match task.readiness() {
    Some((state, _)) => " is-" + state
    None => ""
  }
  let attrs = @html.Attrs::build()
    .attribute("data-task-card", task.id)
    .attribute("draggable", "false")
    .style("left", node.x.to_string() + "px")
    .style("top", node.y.to_string() + "px")
    .on_click(fn(event) {
      if event.get_meta_key() || event.get_ctrl_key() {
        @rabbita.none
      } else {
        emit(Navigate(href))
      }
    })
    .on_mouseenter(fn(_event) { emit(CardEntered(task.id)) })
    .on_mouseleave(fn(_event) { emit(CardLeft(task.id)) })
  if selected {
    attrs.attribute("aria-current", "page") |> ignore
  }
  a(
    class="graph-card status-" +
      known_status(task.status) +
      readiness +
      (if selected { " is-selected" } else { "" }) +
      tone,
    href~,
    attrs~,
    [
      span(class="graph-card-top", [
        priority_mark_text(task.priority),
        span(class="task-id", task.id),
        card_badge(task),
      ]),
      span(
        class="graph-card-title",
        if task.title.trim().length() > 0 {
          task.title
        } else {
          "Untitled task"
        },
      ),
      span(class="graph-card-meta", [
        card_context(model, task),
        card_time(task.updated_at),
      ]),
    ],
  )
}

///|
/// The card's one status word: readiness for a todo task, else its status.
fn card_badge(task : QueueTask) -> Html {
  let (state, label) = match task.readiness() {
    Some(readiness) => readiness
    None => (known_status(task.status), status_label_text(task.status))
  }
  span(
    class="card-badge tone-" + state,
    title=if state == "waits" { task.blocked_by.join(", ") } else { label },
    label,
  )
}

///|
/// Why a blocked task is stuck, else its repository when that says more than
/// the project name.
fn card_context(model : Model, task : QueueTask) -> Html {
  if task.status == "blocked" && task.status_detail.trim().length() > 0 {
    return span(
      class="card-reason",
      title=task.status_detail,
      task.status_detail,
    )
  }
  let repo = queue_repo_label(model.repos, task.repo_id)
  match project_for_id(model.projects, task.project_id) {
    Some(project) if project.name == repo => span("")
    _ => span(class="task-repo-mono", repo)
  }
}

///|
fn card_time(updated_at : Int64?) -> Html {
  match updated_at {
    Some(timestamp) =>
      time(
        class="task-time",
        attrs=@html.Attrs::build()
          .attribute("datetime", format_time(timestamp))
          .attribute("title", format_full_datetime(timestamp)),
        relative_time(timestamp),
      )
    // main shows an unknown time as `-` with no `datetime`.
    None => time(class="task-time", title="Unknown time", "-")
  }
}

///|
/// What the canvas says when it has no cards: still loading, nothing connected,
/// nothing queued, or nothing that passes the filters.
fn canvas_notice(
  model : Model,
  cards : Int32,
  emit : @cmd.Emit[Msg],
) -> Html? {
  if cards > 0 {
    return None
  }
  let notice = fn(title : String, detail : String, action : Html) {
    Some(
      div(class="graph-notice", [h2(title), p(detail), action]),
    )
  }
  if model.tasks_loading || model.repos_load == Pending {
    return Some(
      div(
        class="graph-notice",
        attrs=@html.Attrs::build().attribute("role", "status"),
        [p("Loading tasks…")],
      ),
    )
  }
  if model.repos_load == Ready && model.repos.length() == 0 {
    notice(
      "No repositories connected",
      "Connect a local Git repository to start queuing work.",
      route_link("btn btn-primary btn-sm", "/projects/repos/new", emit, [
        text("Add repository"),
      ]),
    )
  } else if model.view_changed() {
    notice(
      "No matching tasks",
      "Nothing passes the current filters, search and statuses.",
      button(
        class="btn btn-secondary btn-sm",
        type_="button",
        on_click=emit(ClearFilters),
        "Reset filters",
      ),
    )
  } else {
    // The default view can be empty while Backlog or Done holds tasks. Reset
    // would change nothing then, so say where they are instead.
    notice(
      "Queue is clear",
      if model.tasks.length() > 0 {
        "Nothing is active. Switch on Backlog or Done to see the other tasks."
      } else {
        "Create a task to place work in the local queue."
      },
      route_link("btn btn-primary btn-sm", "/tasks/new", emit, [
        text("New task"),
      ]),
    )
  }
}
