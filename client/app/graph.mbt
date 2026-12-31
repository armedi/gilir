///|
/// The task graph's pure half: which tasks are on the canvas, where their cards
/// and edges go, and which of them belong to one task's lineage. Nothing here
/// touches the DOM; `graph_view.mbt` renders the result and `camera.mbt` moves
/// over it.

///|
/// The client-side half of the toolbar. The server always returns every status
/// for the project, repository and priority scope, so a pill or a keystroke
/// never waits for a request.
#derive(Eq, @debug.Debug)
pub(all) struct GraphFilter {
  /// The statuses switched on.
  statuses : Array[String]
  search : String
}

///|
/// The statuses in urgency order, as the pills list them and components sort.
pub fn graph_statuses() -> Array[String] {
  ["in-review", "in-progress", "blocked", "todo", "backlog", "done"]
}

///|
/// The view on load: everything that is moving or can be picked up.
pub fn default_graph_filter() -> GraphFilter {
  { statuses: ["in-review", "in-progress", "blocked", "todo"], search: "" }
}

///|
pub fn GraphFilter::shows(self : GraphFilter, status : String) -> Bool {
  self.statuses.contains(status)
}

///|
/// Flip one status. The list keeps its canonical order, so switching a pill off
/// and on again compares equal to where it started.
pub fn GraphFilter::toggle(self : GraphFilter, status : String) -> GraphFilter {
  let statuses = graph_statuses().filter(fn(candidate) {
    if candidate == status {
      !self.shows(candidate)
    } else {
      self.shows(candidate)
    }
  })
  { ..self, statuses, }
}

///|
pub fn GraphFilter::solo(self : GraphFilter, status : String) -> GraphFilter {
  { ..self, statuses: [status], }
}

///|
/// Whether a task matches the search text by title, id or status detail.
fn matches_search(task : QueueTask, needle : String) -> Bool {
  needle.length() == 0 ||
  task.title.to_lower().contains(needle) ||
  task.id.to_lower().contains(needle) ||
  task.status_detail.to_lower().contains(needle)
}

///|
fn GraphFilter::needle(self : GraphFilter) -> String {
  self.search.trim().to_owned().to_lower()
}

///|
/// How many tasks each pill stands for: every task in scope that matches the
/// search, whether or not its status is switched on.
pub fn GraphFilter::counts(
  self : GraphFilter,
  tasks : Array[QueueTask],
) -> Map[String, Int32] {
  let needle = self.needle()
  let counts : Map[String, Int32] = Map([])
  for status in graph_statuses() {
    counts[status] = 0
  }
  for task in tasks {
    if counts.get(task.status) is Some(count) && matches_search(task, needle) {
      counts[task.status] = count + 1
    }
  }
  counts
}

///|
/// The tasks on the canvas. A backlog task that still blocks a visible one stays
/// whatever the filters say, and so does a backlog task blocking that one: an
/// arrow must never start from nothing.
pub fn GraphFilter::visible(
  self : GraphFilter,
  tasks : Array[QueueTask],
) -> Array[QueueTask] {
  let needle = self.needle()
  let by_id : Map[String, QueueTask] = Map([])
  for task in tasks {
    if task.id.length() > 0 && !by_id.contains(task.id) {
      by_id[task.id] = task
    }
  }
  let shown : Map[String, Bool] = Map([])
  let pending : Array[QueueTask] = []
  for id, task in by_id {
    if self.shows(task.status) && matches_search(task, needle) {
      shown[id] = true
      pending.push(task)
    }
  }
  while pending.pop() is Some(task) {
    for id in task.blocked_by {
      if by_id.get(id) is Some(blocker) &&
        blocker.status == "backlog" &&
        !shown.contains(id) {
        shown[id] = true
        pending.push(blocker)
      }
    }
  }
  let visible : Array[QueueTask] = []
  for id, task in by_id {
    if shown.contains(id) {
      visible.push(task)
    }
  }
  visible
}

// ---------------------------------------------------------------------------
// Layout

///|
pub const CARD_WIDTH : Int32 = 256

///|
pub const CARD_HEIGHT : Int32 = 114

///|
/// The gutter between columns: room for a curve and its arrowhead.
const COLUMN_GAP : Int32 = 60

///|
const ROW_GAP : Int32 = 20

///|
const COMPONENT_GAP : Int32 = 40

///|
/// The lane an edge takes through a column it only passes.
const LANE_HEIGHT : Int32 = 16

///|
const CARDS_PER_ROW : Int32 = 4

///|
const BAND_HEADER : Int32 = 44

///|
const BAND_GAP : Int32 = 56

///|
/// One card and its top-left corner in canvas coordinates.
pub(all) struct GraphNode {
  task : QueueTask
  x : Int32
  y : Int32
}

///|
/// One dependency, drawn from the blocker's right side to the dependent's left.
/// `points` are the ends of each curve in order: the start, an entry and an exit
/// for every column the edge passes through, and the end.
pub(all) struct GraphEdge {
  blocker : String
  dependent : String
  /// Whether the blocker is already done, so the edge no longer blocks.
  satisfied : Bool
  points : Array[(Int32, Int32)]
}

///|
/// The label above one project's components.
pub(all) struct GraphBand {
  label : String
  y : Int32
}

///|
pub(all) struct GraphLayout {
  nodes : Array[GraphNode]
  edges : Array[GraphEdge]
  bands : Array[GraphBand]
  width : Int32
  height : Int32
}

///|
fn status_urgency(status : String) -> Int32 {
  match graph_statuses().search(status) {
    Some(rank) => rank
    None => graph_statuses().length()
  }
}

///|
/// Urgency first: status, then priority, then the newest update.
pub fn compare_urgency(left : QueueTask, right : QueueTask) -> Int32 {
  let rank = status_urgency(left.status) - status_urgency(right.status)
  if rank != 0 {
    rank
  } else {
    compare_queue_tasks(left, right)
  }
}

///|
fn column_x(column : Int32) -> Int32 {
  column * (CARD_WIDTH + COLUMN_GAP)
}

///|
/// One connected component placed at the origin. `lead` is its most urgent task,
/// which decides where the component goes and which project it belongs to.
priv struct Component {
  lead : QueueTask
  nodes : Array[GraphNode]
  edges : Array[GraphEdge]
  width : Int32
  height : Int32
}

///|
/// Split tasks into connected components, most urgent first. Tasks inside a
/// component are in urgency order too.
fn connected(tasks : Array[QueueTask]) -> Array[Array[QueueTask]] {
  let sorted = tasks.copy()
  sorted.sort_by(compare_urgency)
  let index : Map[String, Int32] = Map([])
  for i, task in sorted {
    index[task.id] = i
  }
  let neighbours : Array[Array[Int32]] = sorted.map(fn(_task) { [] })
  for i, task in sorted {
    for id in task.depends_on {
      if index.get(id) is Some(j) {
        neighbours[i].push(j)
        neighbours[j].push(i)
      }
    }
  }
  let seen = sorted.map(fn(_task) { false })
  let components : Array[Array[QueueTask]] = []
  for start in 0..<sorted.length() {
    if seen[start] {
      continue
    }
    seen[start] = true
    let members = [start]
    let pending = [start]
    while pending.pop() is Some(i) {
      for j in neighbours[i] {
        if !seen[j] {
          seen[j] = true
          members.push(j)
          pending.push(j)
        }
      }
    }
    members.sort()
    components.push(members.map(fn(i) { sorted[i] }))
  }
  components
}

///|
/// The column of each task: the longest chain of blockers behind it. A cycle,
/// which the server refuses to store, still terminates: its tasks keep the
/// column reached before the cycle.
fn longest_paths(
  blockers : Array[Array[Int32]],
  dependents : Array[Array[Int32]],
) -> Array[Int32] {
  let columns = blockers.map(fn(_ids) { 0 })
  let waiting = blockers.map(fn(ids) { ids.length() })
  let ready : Array[Int32] = []
  for i, count in waiting {
    if count == 0 {
      ready.push(i)
    }
  }
  while ready.pop() is Some(i) {
    for j in dependents[i] {
      if columns[j] < columns[i] + 1 {
        columns[j] = columns[i] + 1
      }
      waiting[j] = waiting[j] - 1
      if waiting[j] == 0 {
        ready.push(j)
      }
    }
  }
  columns
}

///|
/// Reorder one column by the mean position of each item's neighbours in the
/// column just placed. An item without any keeps its own position.
fn order_by_barycenter(
  layer : Array[Int32],
  neighbours : Array[Array[Int32]],
  position : Array[Int32],
) -> Unit {
  let weights : Map[Int32, Double] = Map([])
  for item in layer {
    let around = neighbours[item]
    weights[item] = if around.length() == 0 {
      position[item].to_double()
    } else {
      let mut sum = 0
      for other in around {
        sum = sum + position[other]
      }
      sum.to_double() / around.length().to_double()
    }
  }
  layer.sort_by(fn(left, right) {
    let order = weights[left].compare(weights[right])
    if order != 0 {
      order
    } else {
      position[left] - position[right]
    }
  })
  for row, item in layer {
    position[item] = row
  }
}

///|
/// Lay out one component left to right, blockers before dependents. An edge that
/// skips columns gets a lane in each of them, so it is drawn beside the cards it
/// passes rather than hidden under them.
fn place_component(tasks : Array[QueueTask]) -> Component {
  let index : Map[String, Int32] = Map([])
  for i, task in tasks {
    index[task.id] = i
  }
  let blockers : Array[Array[Int32]] = tasks.map(fn(_task) { [] })
  let dependents : Array[Array[Int32]] = tasks.map(fn(_task) { [] })
  for i, task in tasks {
    for id in task.depends_on {
      if index.get(id) is Some(j) && !blockers[i].contains(j) {
        blockers[i].push(j)
        dependents[j].push(i)
      }
    }
  }
  let columns = longest_paths(blockers, dependents)
  let layers : Array[Array[Int32]] = []
  for i, column in columns {
    while layers.length() <= column {
      layers.push([])
    }
    layers[column].push(i)
  }
  // Items are the tasks, then one lane per column an edge passes through.
  let before : Array[Array[Int32]] = tasks.map(fn(_task) { [] })
  let after : Array[Array[Int32]] = tasks.map(fn(_task) { [] })
  let routes : Array[(Int32, Int32, Array[Int32])] = []
  for i, ids in blockers {
    for j in ids {
      let lanes : Array[Int32] = []
      let mut previous = j
      for column in (columns[j] + 1)..<columns[i] {
        let lane = before.length()
        before.push([previous])
        after.push([])
        after[previous].push(lane)
        layers[column].push(lane)
        lanes.push(lane)
        previous = lane
      }
      before[i].push(previous)
      after[previous].push(i)
      routes.push((j, i, lanes))
    }
  }
  let position = before.map(fn(_ids) { 0 })
  for layer in layers {
    for row, item in layer {
      position[item] = row
    }
  }
  for _ in 0..<4 {
    for column in 1..<layers.length() {
      order_by_barycenter(layers[column], before, position)
    }
    for step in 1..<layers.length() {
      order_by_barycenter(layers[layers.length() - 1 - step], after, position)
    }
  }
  let height_of = fn(item : Int32) {
    if item < tasks.length() {
      CARD_HEIGHT
    } else {
      LANE_HEIGHT
    }
  }
  let heights = layers.map(fn(layer) {
    let mut height = (layer.length() - 1) * ROW_GAP
    for item in layer {
      height = height + height_of(item)
    }
    height
  })
  let mut height = 0
  for value in heights {
    if value > height {
      height = value
    }
  }
  // Every column is centred on the component, so a fan opens symmetrically.
  let tops = before.map(fn(_ids) { 0 })
  let lane_columns = before.map(fn(_ids) { 0 })
  for column, layer in layers {
    let mut y = (height - heights[column]) / 2
    for item in layer {
      tops[item] = y
      lane_columns[item] = column
      y = y + height_of(item) + ROW_GAP
    }
  }
  let middle = fn(item : Int32) { tops[item] + height_of(item) / 2 }
  let edges = routes.map(fn(route) {
    let (from, to, lanes) = route
    let points = [(column_x(columns[from]) + CARD_WIDTH, middle(from))]
    for lane in lanes {
      let x = column_x(lane_columns[lane])
      points.push((x, middle(lane)))
      points.push((x + CARD_WIDTH, middle(lane)))
    }
    points.push((column_x(columns[to]), middle(to)))
    {
      blocker: tasks[from].id,
      dependent: tasks[to].id,
      satisfied: tasks[from].status == "done",
      points,
    }
  })
  {
    lead: tasks[0],
    nodes: tasks.mapi(fn(i, task) {
      { task, x: column_x(columns[i]), y: tops[i], }
    }),
    edges,
    width: column_x(layers.length() - 1) + CARD_WIDTH,
    height,
  }
}

///|
/// The sizes of the rows that hold `count` standalone cards: at most four each,
/// as even as possible, so five cards read as 3 + 2 rather than 4 + 1.
fn balanced_rows(count : Int32) -> Array[Int32] {
  let rows = (count + CARDS_PER_ROW - 1) / CARDS_PER_ROW
  let sizes : Array[Int32] = []
  for row in 0..<rows {
    sizes.push(count / rows + (if row < count % rows { 1 } else { 0 }))
  }
  sizes
}

///|
/// Replace each run of consecutive standalone cards with rows of them. A row is
/// laid out like any other component, so stacking needs no special case.
fn pack_standalone(components : Array[Component]) -> Array[Array[Component]] {
  let rows : Array[Array[Component]] = []
  let run : Array[Component] = []
  let flush = fn() {
    let mut at = 0
    for size in balanced_rows(run.length()) {
      rows.push(run[at:at + size].to_owned())
      at = at + size
    }
    run.clear()
  }
  for component in components {
    if component.nodes.length() == 1 {
      run.push(component)
    } else {
      flush()
      rows.push([component])
    }
  }
  flush()
  rows
}

///|
fn project_label(projects : Array[Project], id : Int64?) -> String {
  match (project_for_id(projects, id), id) {
    (Some(project), _) => project.name
    (None, Some(value)) => "Project #" + value.to_string()
    (None, None) => "No project"
  }
}

///|
/// Lay out the visible tasks. With `banded`, and tasks from more than one
/// project, each project gets its own labelled band in creation order; a
/// component that spans projects goes with its most urgent task.
pub fn layout_graph(
  tasks : Array[QueueTask],
  projects : Array[Project],
  banded~ : Bool,
) -> GraphLayout {
  let components = connected(tasks).map(place_component)
  let project_ids : Array[Int64?] = []
  if banded {
    for component in components {
      if !project_ids.contains(component.lead.project_id) {
        project_ids.push(component.lead.project_id)
      }
    }
    // Creation order is id order; tasks without a project go last.
    project_ids.sort_by(fn(left, right) {
      match (left, right) {
        (Some(a), Some(b)) => a.compare(b)
        (Some(_), None) => -1
        (None, Some(_)) => 1
        (None, None) => 0
      }
    })
  }
  let groups : Array[(String?, Array[Component])] = if project_ids.length() > 1 {
    project_ids.map(fn(id) {
      (
        Some(project_label(projects, id)),
        components.filter(fn(component) { component.lead.project_id == id }),
      )
    })
  } else {
    [(None, components)]
  }
  let nodes : Array[GraphNode] = []
  let edges : Array[GraphEdge] = []
  let bands : Array[GraphBand] = []
  let mut width = 0
  let mut y = 0
  let mut bottom = 0
  for group in groups {
    let (label, members) = group
    if label is Some(label) {
      if bands.length() > 0 {
        y = bottom + BAND_GAP
      }
      bands.push({ label, y, })
      y = y + BAND_HEADER
    }
    let mut after_cards = false
    for row in pack_standalone(members) {
      let cards = row[0].nodes.length() == 1
      // Rows of standalone cards sit as close as the cards of one column.
      if after_cards && cards {
        y = y - COMPONENT_GAP + ROW_GAP
      }
      after_cards = cards
      for slot, component in row {
        let x = column_x(slot)
        for node in component.nodes {
          nodes.push({ ..node, x: node.x + x, y: node.y + y, })
        }
        for edge in component.edges {
          edges.push({
            ..edge,
            points: edge.points.map(fn(point) { (point.0 + x, point.1 + y) }),
          })
        }
        if x + component.width > width {
          width = x + component.width
        }
      }
      bottom = y + row[0].height
      y = bottom + COMPONENT_GAP
    }
  }
  { nodes, edges, bands, width, height: bottom, }
}

///|
pub fn GraphLayout::node(self : GraphLayout, id : String) -> GraphNode? {
  for node in self.nodes {
    if node.task.id == id {
      return Some(node)
    }
  }
  None
}

///|
/// The SVG path of an edge: a horizontal cubic between columns and a straight
/// run through each lane.
pub fn GraphEdge::path(self : GraphEdge) -> String {
  let (x, y) = self.points[0]
  let path = StringBuilder()
  path.write_string("M\{x} \{y}")
  for i in 1..<self.points.length() {
    let (from_x, from_y) = self.points[i - 1]
    let (to_x, to_y) = self.points[i]
    if i % 2 == 0 {
      path.write_string(" L\{to_x} \{to_y}")
    } else {
      let reach = (to_x - from_x).abs() / 2
      path.write_string(
        " C\{from_x + reach} \{from_y} \{to_x - reach} \{to_y} \{to_x} \{to_y}",
      )
    }
  }
  path.to_string()
}

// ---------------------------------------------------------------------------
// Lineage

///|
/// One task's transitive blockers and dependents. The task itself is in both.
pub(all) struct Lineage {
  upstream : Map[String, Bool]
  downstream : Map[String, Bool]
}

///|
fn reach(
  start : String,
  edges : Array[GraphEdge],
  step : (GraphEdge) -> (String, String),
) -> Map[String, Bool] {
  let next : Map[String, Array[String]] = Map([])
  for edge in edges {
    let (from, to) = step(edge)
    match next.get(from) {
      Some(ids) => ids.push(to)
      None => next[from] = [to]
    }
  }
  let found : Map[String, Bool] = Map([])
  found[start] = true
  let pending = [start]
  while pending.pop() is Some(id) {
    for other in next.get(id).unwrap_or([]) {
      if !found.contains(other) {
        found[other] = true
        pending.push(other)
      }
    }
  }
  found
}

///|
/// The lineage of a card on the canvas, or `None` when it is not there.
pub fn GraphLayout::lineage(self : GraphLayout, id : String) -> Lineage? {
  guard self.node(id) is Some(_) else { return None }
  Some({
    upstream: reach(id, self.edges, fn(edge) { (edge.dependent, edge.blocker) }),
    downstream: reach(id, self.edges, fn(edge) { (edge.blocker, edge.dependent) }),
  })
}

///|
pub fn Lineage::has_task(self : Lineage, id : String) -> Bool {
  self.upstream.contains(id) || self.downstream.contains(id)
}

///|
/// Whether an edge lies on a path into or out of the task. An edge that merely
/// joins an upstream task to a downstream one bypasses it.
pub fn Lineage::has_edge(self : Lineage, edge : GraphEdge) -> Bool {
  self.upstream.contains(edge.dependent) ||
  self.downstream.contains(edge.blocker)
}
