///|
/// The camera's maths, and what moves it, opens the drawer and closes it.
fn camera_layout() -> GraphLayout {
  laid_out([graph_task(1, "todo"), graph_task(2, "todo", blocked_by=[1])])
}

///|
fn near(left : Double, right : Double) -> Bool {
  (left - right).abs() < 0.001
}

///|
test "zooming keeps the point under the pointer and stays in range" {
  let camera : Camera = { x: 10.0, y: 20.0, scale: 1.0 }
  let next = camera.zoom_about(110.0, 220.0, 1.5)
  assert_true(near((110.0 - next.x) / next.scale, 100.0))
  assert_true(near((220.0 - next.y) / next.scale, 200.0))
  assert_eq(camera.zoom_about(0.0, 0.0, 100.0).scale, MAX_SCALE)
  assert_eq(camera.zoom_about(0.0, 0.0, 0.0001).scale, MIN_SCALE)
  let layout = camera_layout()
  let view : Viewport = { width: 600.0, height: 400.0 }
  let half : Camera = { x: 40.0, y: 50.0, scale: 0.5 }
  let reset = half.apply(ZoomTo(1.0), layout, view)
  assert_true(near(reset.scale, 1.0))
  assert_true(near((300.0 - reset.x) / reset.scale, (300.0 - 40.0) / 0.5))
  assert_true(near((200.0 - reset.y) / reset.scale, (200.0 - 50.0) / 0.5))
  assert_eq(half.apply(ZoomTo(99.0), layout, view).scale, MAX_SCALE)
}

///|
test "fit shows the whole layout and never enlarges it" {
  let layout = camera_layout()
  let roomy = fit_camera(layout, { width: 2000.0, height: 1000.0 })
  assert_eq(roomy.scale, 1.0)
  assert_true(near(roomy.x * 2.0 + layout.width.to_double(), 2000.0))
  let tight = fit_camera(layout, { width: 300.0, height: 1000.0 })
  assert_true(tight.scale < 1.0)
  assert_true(tight.x >= CANVAS_MARGIN - 0.001)
  assert_true(
    tight.x + layout.width.to_double() * tight.scale <=
    300.0 - CANVAS_MARGIN + 0.001,
  )
}

///|
test "reveal moves only what is out of sight and center always centres" {
  let layout = camera_layout()
  let view : Viewport = { width: 500.0, height: 400.0 }
  let camera : Camera = { x: 50.0, y: 50.0, scale: 1.0 }
  assert_true(camera.apply(Reveal("GILIR-1"), layout, view) == camera)
  let revealed = camera.apply(Reveal("GILIR-2"), layout, view)
  let (_, _, right, _) = revealed.card_edges(layout.node("GILIR-2").unwrap())
  assert_true(near(right, 500.0 - CANVAS_MARGIN))
  assert_eq(revealed.y, 50.0)
  let centred = camera.apply(CenterOn("GILIR-1"), layout, view)
  let (left, _, right, _) = centred.card_edges(layout.node("GILIR-1").unwrap())
  assert_true(near(left + right, 500.0))
  assert_true(camera.apply(CenterOn("GILIR-9"), layout, view) == camera)
}

///|
test "a filter change refits only when nothing is left in sight" {
  let layout = camera_layout()
  let view : Viewport = { width: 500.0, height: 400.0 }
  let here : Camera = { x: 0.0, y: 0.0, scale: 1.0 }
  assert_true(here.apply(KeepInSight, layout, view) == here)
  let away : Camera = { x: 5000.0, y: 0.0, scale: 1.0 }
  assert_true(away.apply(KeepInSight, layout, view) == fit_camera(layout, view))
}

///|
fn graph_model() -> Model {
  let model = served_model(
    [graph_task(1, "todo"), graph_task(2, "todo", blocked_by=[1])],
    [alpha_repo()],
    [alpha_project()],
  )
  { ..model, camera: { x: 7.0, y: 8.0, scale: 0.5 } }
}

///|
/// Whether a message asked for a camera move.
fn moves_camera(model : Model, msg : Msg) -> Bool {
  let asked = step(model, msg, no_emit()).0
  asked.camera_due is Some(_)
}

///|
test "the first load and a project change fit; a refresh never moves the camera" {
  assert_eq(initial().camera_due, Some(FitAll))
  // The first load used the pending fit.
  let model = graph_model()
  assert_eq(model.camera_due, None)
  let rows = [graph_task(1, "done"), graph_task(2, "todo")]
  assert_false(moves_camera(model, TasksLoaded(model.filters, rows)))
  assert_false(moves_camera(model, Refresh))
  let (scoped, _) = update(model, SetFilter(Project, "1"), no_emit())
  assert_eq(scoped.camera_due, Some(FitAll))
  let (scoped, _) = update(model, SetFilter(Priority, "high"), no_emit())
  assert_eq(scoped.camera_due, Some(KeepInSight))
}

///|
test "a card click uncovers its card and a blocker chip centres it" {
  let model = graph_model()
  let clicked = step(model, UrlChanged("/tasks/GILIR-2"), no_emit()).0
  assert_eq(clicked.camera_due, Some(Reveal("GILIR-2")))
  assert_eq(clicked.camera, model.camera)
  let focused = step(clicked, FocusTask("GILIR-1"), no_emit()).0
  assert_eq(focused.route, TaskPage("GILIR-1"))
  assert_eq(focused.camera_due, Some(CenterOn("GILIR-1")))
}

///|
test "the camera aims beside the drawer, or at the whole canvas under a full one" {
  let model = apply(graph_model(), UrlChanged("/tasks/GILIR-1"))
  assert_eq(model.clear_view(1400.0, 800.0).width, 840.0)
  // The drawer always leaves the clearance.
  let wide = { ..model, drawer_width: 1100 }
  assert_eq(wide.clear_view(1000.0, 800.0).width, 280.0)
  assert_eq(model.clear_view(800.0, 800.0).width, 800.0)
  let full = apply(model, ToggleMaximize)
  assert_eq(full.clear_view(1400.0, 800.0).width, 1400.0)
  assert_eq(graph_model().clear_view(1400.0, 800.0).width, 1400.0)
}

///|
test "both task routes keep the graph mounted behind one drawer shell" {
  let model = graph_model()
  assert_false(shell_render(model).contains("class=\"drawer\""))
  for path in ["/tasks/GILIR-1", "/tasks/new"] {
    let html = shell_render(apply(model, UrlChanged(path)))
    assert_true(html.contains("class=\"drawer\""))
    assert_true(html.contains("data-task-card=\"GILIR-2\""))
    assert_true(html.contains("aria-label=\"Maximize\""))
  }
}

///|
test "maximize moves the metadata to a rail and ends with the drawer" {
  let model = inspector_detail_model(@domain.Todo)
  assert_true(shell_render(model).contains("class=\"task-meta\""))
  let full = apply(model, ToggleMaximize)
  let html = shell_render(full)
  assert_true(html.contains("drawer is-maximized"))
  assert_true(html.contains("class=\"drawer-rail\""))
  assert_false(html.contains("class=\"task-meta\""))
  assert_true(html.contains("aria-label=\"Restore\""))
  // Another task keeps it; closing drops it.
  assert_true(apply(full, UrlChanged("/tasks/GILIR-2")).drawer_maximized)
  assert_false(apply(full, CloseDrawer).drawer_maximized)
}

///|
test "a review leads with its action bar" {
  let html = shell_render(inspector_detail_model(@domain.InReview))
  assert_true(
    html.find("composer-section").unwrap() < html.find("task-meta").unwrap(),
  )
  let html = shell_render(inspector_detail_model(@domain.Todo))
  assert_true(
    html.find("composer-section").unwrap() > html.find("task-meta").unwrap(),
  )
}

///|
test "Escape closes the drawer unless an editor owns it" {
  let open = inspector_detail_model(@domain.Todo)
  assert_eq(apply(open, EscapePressed).route, Queue)
  for msg in [TitleEditStarted, BodyEditRequested, DeleteStarted] {
    let editing = apply(open, msg)
    assert_true(editing.editor_open())
    assert_true(apply(editing, EscapePressed).route.has_drawer())
  }
  // Without a drawer there is nothing to close.
  let projects = apply(open, UrlChanged("/projects"))
  assert_eq(apply(projects, EscapePressed).route, Projects)
}

///|
test "a task outside the filters opens without dimming the graph" {
  let model = apply(graph_model(), UrlChanged("/tasks/GILIR-77"))
  let html = shell_render(model)
  assert_true(html.contains("class=\"drawer\""))
  assert_false(html.contains("is-dim"))
}
