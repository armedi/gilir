///|
/// How the graph workspace changes: the scope and status filters, the camera
/// moves they ask for, and the drawer's width.

///|
/// Apply main's filter hygiene and, when the query changed, clear the rows and
/// reload, so the canvas never shows another query's tasks. A different project
/// is a different graph, so the camera fits it; any other scope change only
/// makes sure something is still in sight.
fn with_filters(
  model : Model,
  next : QueueFilters,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  let filters = sanitize_filters(
    next,
    model.projects,
    model.repos,
    model.projects_loaded,
    model.repos_loaded,
  )
  if filters == model.filters {
    return (model, @rabbita.none)
  }
  let base = {
    ..model,
    filters,
    tasks: [],
    tasks_query: filters,
    tasks_loading: true,
    tasks_pending: true,
    tasks_error: None,
  }
  let motion = if filters.project != model.filters.project {
    FitAll
  } else {
    KeepInSight
  }
  (base.with_camera_move(motion), cmd_tasks(filters, emit))
}

///|
fn with_filter_field(
  model : Model,
  field : FilterField,
  value : String,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  let next = match field {
    Project => { ..model.filters, project: value, repo: "" }
    Repo => { ..model.filters, repo: value }
    Priority => { ..model.filters, priority: value }
  }
  with_filters(model, next, emit)
}

///|
/// Change what the canvas shows of the tasks already loaded.
fn Model::with_graph_filter(self : Model, graph_filter : GraphFilter) -> Model {
  if graph_filter == self.graph_filter {
    self
  } else {
    { ..self, graph_filter, }.with_camera_move(KeepInSight)
  }
}

///|
/// Queue a camera move for the next time the canvas has cards. A fit already
/// waiting wins: it shows every card, whatever the later move was about.
fn Model::with_camera_move(self : Model, motion : CameraMove) -> Model {
  if self.camera_due == Some(FitAll) {
    self
  } else {
    { ..self, camera_due: Some(motion), }
  }
}

///|
/// Measure the canvas once the render that asked for the move is on screen.
fn camera_cmd(emit : @cmd.Emit[Msg], motion : CameraMove) -> @cmd.Cmd {
  @cmd.custom_cmd(
    fn(scheduler) {
      measure_graph(fn(width, height) {
        scheduler.add(emit(CameraMeasured(motion, width, height)))
      })
    },
    kind=@cmd.after_render,
  )
}

///|
/// Navigate now, then push the path. The `UrlChanged` the push reports finds the
/// route already applied and changes nothing.
fn visit(
  model : Model,
  route : Route,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  let (base, detail) = apply_route(model, route, emit)
  (base, @rabbita.batch([detail, history_cmd(emit, route.path())]))
}

///|
/// Where keyboard focus goes when the route changes: into a task's drawer as it
/// opens, and back to that task's card once the drawer has closed. The composer
/// focuses its own title.
fn drawer_focus_cmd(from : Route, to : Route) -> @cmd.Cmd {
  let (selector, only_if_lost) = match (from, to) {
    (_, TaskPage(_)) => (".drawer", false)
    // A click elsewhere may already have moved focus on purpose.
    (TaskPage(key), Queue) => ("[data-task-card=\"\{key}\"]", true)
    _ => return @rabbita.none
  }
  @cmd.custom_cmd(
    fn(_scheduler) { hand_focus(selector, only_if_lost~) },
    kind=@cmd.after_render,
  )
}

///|
/// Close the drawer. Its drafts are stored and its body-editor generation moves
/// on, so a late save cannot apply.
fn close_drawer(model : Model, emit : @cmd.Emit[Msg]) -> (Model, @cmd.Cmd) {
  if model.route.has_drawer() {
    visit(model, Queue, emit)
  } else {
    (model, @rabbita.none)
  }
}

///|
/// Watch a drag on the drawer's edge. JS resizes the drawer live, so dragging
/// never re-renders the dashboard; the final width arrives as `ResizeEnded`.
fn start_drawer_drag_cmd(emit : @cmd.Emit[Msg], start_x : Double) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(scheduler) {
    start_drawer_drag(
      start_x,
      DRAWER_MIN.to_double(),
      DRAWER_MAX.to_double(),
      DRAWER_CLEARANCE.to_double(),
      fn(width) { scheduler.add(emit(ResizeEnded(width))) },
    )
  })
}

///|
/// Pan, zoom and background clicks on the canvas. The handlers sit on the
/// document, so they outlive the canvas while another page is shown.
fn start_graph_gestures(emit : @cmd.Emit[Msg]) -> @sub.Sub {
  @sub.custom_sub(
    "graph-gestures",
    @sub.Global,
    (NoEventPayload : Error),
    @sub.SubLoader(fn(_payload, scheduler) {
      bind_graph_gestures(
        fn(camera) { scheduler.add(emit(CameraMoved(camera))) },
        fn() { scheduler.add(emit(CloseDrawer)) },
        fn() { scheduler.add(emit(EscapePressed)) },
        fn(id) { scheduler.add(emit(CameraRequested(Reveal(id)))) },
        fn(motion) { scheduler.add(emit(CameraRequested(motion))) },
      )
      Some({ unload: fn(_scheduler) { () }, update_tagger: fn(_error) { () }, })
    }),
  )
}
