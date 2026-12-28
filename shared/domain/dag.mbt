///|
/// Pure dependency DAG operations.
#derive(Eq, @debug.Debug)
pub(all) enum DependencyError {
  SelfDependency
  Cycle
}

///|
pub fn dependency_exists(
  edges : Array[Dependency],
  task : TaskId,
  dep : TaskId,
) -> Bool {
  for edge in edges {
    if edge.task_id == task && edge.depends_on == dep {
      return true
    }
  }
  false
}

///|
/// `dep` can reach `target` by following `depends_on` edges. Adding
/// `task -> dep` is safe exactly when `dep` cannot already reach `task`.
pub fn reaches(
  edges : Array[Dependency],
  from : TaskId,
  target : TaskId,
) -> Bool {
  if from == target {
    return true
  }
  let stack = [from]
  let seen : Array[TaskId] = []
  while stack.length() > 0 {
    let current = stack.pop().unwrap()
    if current == target {
      return true
    }
    let mut known = false
    for item in seen {
      if item == current {
        known = true
        break
      }
    }
    if known {
      continue
    }
    seen.push(current)
    for edge in edges {
      if edge.task_id == current {
        stack.push(edge.depends_on)
      }
    }
  }
  false
}

///|
/// Add `task -> depends_on`, rejecting self edges and cycles. Repeating an
/// existing edge is a no-op that returns the original graph.
pub fn add_dependency(
  edges : Array[Dependency],
  task : TaskId,
  depends_on : TaskId,
) -> Result[Array[Dependency], DependencyError] {
  if task == depends_on {
    return Err(SelfDependency)
  }
  if dependency_exists(edges, task, depends_on) {
    return Ok(edges)
  }
  if reaches(edges, depends_on, task) {
    return Err(Cycle)
  }
  let next = edges.copy()
  next.push({ task_id: task, depends_on, })
  Ok(next)
}

///|
pub fn remove_dependency(
  edges : Array[Dependency],
  task : TaskId,
  depends_on : TaskId,
) -> Array[Dependency] {
  let next : Array[Dependency] = []
  for edge in edges {
    if !(edge.task_id == task && edge.depends_on == depends_on) {
      next.push(edge)
    }
  }
  next
}

///|
pub fn blockers_of(edges : Array[Dependency], task : TaskId) -> Array[TaskId] {
  let result : Array[TaskId] = []
  for edge in edges {
    if edge.task_id == task {
      result.push(edge.depends_on)
    }
  }
  result
}

///|
/// Each task's direct blockers that do not yet clear it, keyed by task number
/// and in ascending id order. A blocker missing from `tasks` counts as
/// unresolved, so incomplete input can never make a task look ready.
pub fn unresolved_blockers(
  tasks : Array[Task],
  edges : Array[Dependency],
) -> Map[Int64, Array[TaskId]] {
  let statuses : Map[Int64, TaskStatus] = Map([])
  for task in tasks {
    statuses[task.id.value] = task.status
  }
  let unresolved : Map[Int64, Array[TaskId]] = Map([])
  for edge in edges {
    if statuses.get(edge.depends_on.value) is Some(status) &&
      status.clears_dependency() {
      continue
    }
    let blockers = unresolved.get(edge.task_id.value).unwrap_or([])
    if !blockers.contains(edge.depends_on) {
      blockers.push(edge.depends_on)
    }
    unresolved[edge.task_id.value] = blockers
  }
  for _, blockers in unresolved {
    blockers.sort_by(fn(left, right) { left.compare(right) })
  }
  unresolved
}

///|
/// Whether a task can be claimed now: it is `todo` and nothing unresolved
/// blocks it.
pub fn is_ready(status : TaskStatus, unresolved : Array[TaskId]) -> Bool {
  status == Todo && unresolved.is_empty()
}

///|
/// The order ready tasks are picked up in: priority, then oldest first.
pub fn compare_ready(left : Task, right : Task) -> Int32 {
  let priority = left.priority.rank() - right.priority.rank()
  if priority != 0 {
    priority
  } else {
    left.id.compare(right.id)
  }
}
