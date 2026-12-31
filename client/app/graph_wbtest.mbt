///|
/// A canvas task: `queue_task` with blockers and a project.
fn graph_task(
  id : Int32,
  status : String,
  blocked_by? : Array[Int32] = [],
  project? : Int64 = 1L,
  title? : String = "Work",
  updated? : Int64 = 1L,
) -> QueueTask {
  let blockers = blocked_by.map(fn(blocker) { "GILIR-" + blocker.to_string() })
  {
    ..queue_task(id, status, "medium", updated),
    title,
    project_id: Some(project),
    depends_on: blockers,
    blocked_by: blockers,
  }
}

///|
fn laid_out(tasks : Array[QueueTask]) -> GraphLayout {
  layout_graph(tasks, [], banded=false)
}

///|
fn position(layout : GraphLayout, id : Int32) -> (Int32, Int32) {
  let node = layout.node("GILIR-" + id.to_string()).unwrap()
  (node.x, node.y)
}

///|
fn visible_ids(filter : GraphFilter, tasks : Array[QueueTask]) -> Array[String] {
  queue_task_ids(filter.visible(tasks))
}

// ---------------------------------------------------------------------------
// Visibility

///|
test "a toggled status returns to an equal filter, and solo keeps the search" {
  let filter = default_graph_filter()
  let off = filter.toggle("in-progress")
  assert_false(off.shows("in-progress"))
  assert_true(off.toggle("in-progress") == filter)
  assert_eq({ ..filter, search: "x" }.solo("done"), {
    statuses: ["done"],
    search: "x",
  })
}

///|
test "search matches title, id and status detail in any case" {
  let tasks = [
    graph_task(1, "todo", title="Retry Handling"),
    graph_task(22, "todo"),
    { ..graph_task(3, "blocked"), status_detail: "Waiting on RETRY policy" },
  ]
  let search = fn(text : String) {
    visible_ids({ ..default_graph_filter(), search: text }, tasks)
  }
  assert_eq(search(" retry "), ["GILIR-1", "GILIR-3"])
  assert_eq(search("gilir-22"), ["GILIR-22"])
  assert_eq(search("nothing"), [])
}

///|
test "counts follow the search but not the toggles" {
  let tasks = [
    graph_task(1, "todo", title="alpha"),
    graph_task(2, "done", title="alpha"),
    graph_task(3, "done", title="beta"),
  ]
  let counts = { ..default_graph_filter(), search: "alpha" }.counts(tasks)
  assert_eq(counts.get("todo"), Some(1))
  assert_eq(counts.get("done"), Some(1))
  assert_eq(counts.get("in-review"), Some(0))
}

///|
test "a backlog task that blocks a visible one stays, and so does its own blocker" {
  let tasks = [
    graph_task(1, "backlog"),
    graph_task(2, "backlog", blocked_by=[1]),
    graph_task(3, "todo", blocked_by=[2], title="needle"),
    graph_task(4, "backlog"),
  ]
  assert_eq(visible_ids(default_graph_filter(), tasks), [
    "GILIR-1", "GILIR-2", "GILIR-3",
  ])
  // The search hides neither: the arrow into the match needs its start.
  assert_eq(visible_ids({ ..default_graph_filter(), search: "needle" }, tasks), [
    "GILIR-1", "GILIR-2", "GILIR-3",
  ])
}

// ---------------------------------------------------------------------------
// Layout

///|
test "a chain runs left to right in columns of its longest path" {
  let layout = laid_out([
    graph_task(1, "todo"),
    graph_task(2, "todo", blocked_by=[1]),
    graph_task(3, "todo", blocked_by=[1, 2]),
  ])
  let xs = [1, 2, 3].map(fn(id) { position(layout, id).0 })
  assert_eq(xs, [column_x(0), column_x(1), column_x(2)])
  assert_eq(layout.edges.length(), 3)
  for edge in layout.edges {
    assert_true(edge.points[0].0 < edge.points[edge.points.length() - 1].0)
  }
}

///|
/// Whether two cards share any pixel.
fn overlaps(a : GraphNode, b : GraphNode) -> Bool {
  a.x < b.x + CARD_WIDTH &&
  b.x < a.x + CARD_WIDTH &&
  a.y < b.y + CARD_HEIGHT &&
  b.y < a.y + CARD_HEIGHT
}

///|
test "cards never overlap, and an edge never runs under a card it skips" {
  let layout = laid_out([
    graph_task(1, "todo"),
    graph_task(2, "todo"),
    graph_task(3, "todo", blocked_by=[1]),
    graph_task(4, "todo", blocked_by=[3, 1, 2]),
    graph_task(5, "todo", blocked_by=[4, 1]),
    graph_task(6, "in-review"),
    graph_task(7, "blocked"),
    graph_task(8, "backlog", blocked_by=[7]),
  ])
  for i, node in layout.nodes {
    for other in layout.nodes[i + 1:] {
      assert_false(overlaps(node, other))
    }
    assert_true(node.x + CARD_WIDTH <= layout.width)
    assert_true(node.y + CARD_HEIGHT <= layout.height)
  }
  for edge in layout.edges {
    // The straight runs are the pairs between the first and the last point.
    for i in 1..<(edge.points.length() - 1) {
      let (x, y) = edge.points[i]
      for node in layout.nodes {
        assert_false(
          x < node.x + CARD_WIDTH &&
          x + 1 > node.x &&
          y > node.y &&
          y < node.y + CARD_HEIGHT,
        )
      }
    }
  }
}

///|
test "a fan is ordered so its edges do not cross" {
  // 4 waits on 2 and 3 waits on 1: the second column follows the first.
  let layout = laid_out([
    graph_task(1, "todo", updated=9L),
    graph_task(2, "todo", updated=8L),
    graph_task(3, "todo", blocked_by=[1], updated=1L),
    graph_task(4, "todo", blocked_by=[2], updated=5L),
    graph_task(5, "todo", blocked_by=[3, 4]),
  ])
  let below = fn(a : Int32, b : Int32) { position(layout, a).1 < position(layout, b).1 }
  assert_eq(below(1, 2), below(3, 4))
}

///|
test "a dependency cycle still lays out every card" {
  let layout = laid_out([
    graph_task(1, "todo", blocked_by=[2]),
    graph_task(2, "todo", blocked_by=[1]),
  ])
  assert_eq(layout.nodes.length(), 2)
}

///|
test "components run from most to least urgent" {
  let layout = laid_out([
    graph_task(1, "todo"),
    graph_task(2, "backlog", blocked_by=[1]),
    graph_task(3, "in-progress"),
    graph_task(4, "backlog"),
    graph_task(5, "in-review", blocked_by=[4]),
  ])
  let y = fn(id : Int32) { position(layout, id).1 }
  // The review task lifts the backlog task in its chain above in-progress work.
  assert_eq(y(4), y(5))
  assert_true(y(5) < y(3))
  assert_true(y(3) < y(1))
}

///|
test "standalone cards share balanced rows of at most four" {
  assert_eq(balanced_rows(0), [])
  assert_eq(balanced_rows(4), [4])
  assert_eq(balanced_rows(5), [3, 2])
  assert_eq(balanced_rows(9), [3, 3, 3])
  assert_eq(balanced_rows(11), [4, 4, 3])
  let layout = laid_out(Array::makei(5, fn(i) { graph_task(i + 1, "todo") }))
  let ys = layout.nodes.map(fn(node) { node.y })
  assert_eq(ys.filter(fn(y) { y == 0 }).length(), 3)
}

///|
test "projects get bands in creation order only when more than one is visible" {
  let projects = [beta_project(), alpha_project()]
  let tasks = [
    graph_task(1, "todo", project=2L),
    graph_task(2, "backlog", project=1L),
    // Blocked across projects: it stays with the chain's most urgent task.
    graph_task(3, "backlog", project=1L, blocked_by=[1]),
  ]
  let banded = layout_graph(tasks, projects, banded=true)
  assert_eq(banded.bands.map(fn(band) { band.label }), ["alpha", "beta"])
  assert_true(position(banded, 2).1 > banded.bands[0].y)
  assert_true(position(banded, 2).1 < banded.bands[1].y)
  assert_true(position(banded, 3).1 > banded.bands[1].y)
  assert_eq(layout_graph(tasks, projects, banded=false).bands.length(), 0)
  assert_eq(layout_graph([tasks[0]], projects, banded=true).bands.length(), 0)
}

///|
test "an edge path is a horizontal curve per gap and a line per lane" {
  let direct : GraphEdge = {
    blocker: "a",
    dependent: "b",
    satisfied: false,
    points: [(0, 0), (60, 40)],
  }
  assert_eq(direct.path(), "M0 0 C30 0 30 40 60 40")
  let passing = { ..direct, points: [(0, 0), (60, 40), (300, 40), (360, 0)] }
  assert_eq(
    passing.path(),
    "M0 0 C30 0 30 40 60 40 L300 40 C330 40 330 0 360 0",
  )
}

///|
test "done tasks keep edges to active and done dependents only when visible" {
  let tasks = [
    graph_task(1, "done"),
    { ..graph_task(2, "todo"), depends_on: ["GILIR-1"] },
    { ..graph_task(3, "done"), depends_on: ["GILIR-1"] },
    { ..graph_task(4, "done"), depends_on: ["GILIR-2"] },
  ]
  // With Done off, the done tasks are not auto-pulled onto the active task.
  let filter = default_graph_filter()
  assert_eq(visible_ids(filter, tasks), ["GILIR-2"])
  let shown = filter.toggle("done")
  assert_eq(visible_ids(shown, tasks), [
    "GILIR-1", "GILIR-2", "GILIR-3", "GILIR-4",
  ])
  let layout = laid_out(shown.visible(tasks))
  assert_eq(layout.edges.length(), 3)
  let edge_for = fn(blocker : String, dependent : String) -> GraphEdge {
    layout.edges.filter(fn(edge) {
      edge.blocker == blocker && edge.dependent == dependent
    })[0]
  }
  assert_true(edge_for("GILIR-1", "GILIR-2").satisfied)
  assert_true(edge_for("GILIR-1", "GILIR-3").satisfied)
  // A still-active blocker keeps its edge into a done task active.
  assert_false(edge_for("GILIR-2", "GILIR-4").satisfied)
}

///|
test "soloing done keeps done-to-done edges and layout" {
  let tasks = [
    graph_task(1, "done"),
    { ..graph_task(2, "done"), depends_on: ["GILIR-1"] },
    { ..graph_task(3, "todo"), depends_on: ["GILIR-2"] },
  ]
  let solo = default_graph_filter().solo("done")
  let ids = visible_ids(solo, tasks)
  ids.sort()
  assert_eq(ids, ["GILIR-1", "GILIR-2"])
  let layout = laid_out(solo.visible(tasks))
  assert_eq(layout.edges.length(), 1)
  let edge = layout.edges[0]
  assert_eq(edge.blocker, "GILIR-1")
  assert_eq(edge.dependent, "GILIR-2")
  assert_true(edge.satisfied)
  assert_eq(position(layout, 1).0, column_x(0))
  assert_eq(position(layout, 2).0, column_x(1))
}

///|
test "lineage traverses through done tasks" {
  let layout = laid_out([
    graph_task(1, "done"),
    { ..graph_task(2, "done"), depends_on: ["GILIR-1"] },
    { ..graph_task(3, "todo"), depends_on: ["GILIR-2"] },
    { ..graph_task(4, "todo"), depends_on: ["GILIR-3"] },
  ])
  let line = layout.lineage("GILIR-4").unwrap()
  for id in ["GILIR-1", "GILIR-2", "GILIR-3", "GILIR-4"] {
    assert_true(line.has_task(id))
  }
  let lit = layout.edges.filter(fn(edge) { line.has_edge(edge) })
  assert_eq(lit.length(), 3)
  assert_eq(lit.filter(fn(edge) { edge.satisfied }).length(), 2)
  assert_eq(lit.filter(fn(edge) { !edge.satisfied }).length(), 1)
  let middle = layout.lineage("GILIR-2").unwrap()
  assert_true(middle.has_task("GILIR-1"))
  assert_true(middle.has_task("GILIR-3"))
  assert_true(middle.has_task("GILIR-4"))
}

// ---------------------------------------------------------------------------
// Lineage

///|
test "lineage is every transitive blocker and dependent, not their siblings" {
  let layout = laid_out([
    graph_task(1, "todo"),
    graph_task(2, "todo", blocked_by=[1]),
    graph_task(3, "todo", blocked_by=[2]),
    graph_task(4, "todo", blocked_by=[3]),
    // A sibling: it shares an ancestor but lies on no path through 2.
    graph_task(5, "todo", blocked_by=[1]),
    // Joins an ancestor of 2 straight to a descendant of it.
    graph_task(6, "todo", blocked_by=[1, 4]),
  ])
  let line = layout.lineage("GILIR-2").unwrap()
  let related = layout.nodes
    .map(fn(node) { node.task.id })
    .filter(fn(id) { line.has_task(id) })
  related.sort()
  assert_eq(related, ["GILIR-1", "GILIR-2", "GILIR-3", "GILIR-4", "GILIR-6"])
  let lit = layout.edges
    .filter(fn(edge) { line.has_edge(edge) })
    .map(fn(edge) { edge.blocker + ">" + edge.dependent })
  lit.sort()
  assert_eq(lit, [
    "GILIR-1>GILIR-2", "GILIR-2>GILIR-3", "GILIR-3>GILIR-4", "GILIR-4>GILIR-6",
  ])
  assert_true(layout.lineage("GILIR-99") is None)
}
