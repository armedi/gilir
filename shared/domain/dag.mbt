///|
/// Pure dependency DAG operations.
#derive(Eq, @debug.Debug)
pub(all) enum DependencyError {
  SelfDependency
  Cycle
  MissingTask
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
/// Every direct blocker is in-review or done.
pub fn dependencies_clear(
  edges : Array[Dependency],
  statuses : Array[(TaskId, TaskStatus)],
  task : TaskId,
) -> Bool {
  for edge in edges {
    if edge.task_id == task {
      let mut blocker_status = None
      for pair in statuses {
        if pair.0 == edge.depends_on {
          blocker_status = Some(pair.1)
          break
        }
      }
      match blocker_status {
        Some(status) => if !status.clears_dependency() { return false }
        None => return false
      }
    }
  }
  true
}

///|
/// A task may be reserved when it is in a todo leaf, has no open attempt and
/// every direct blocker is in-review or done.
pub fn dispatch_eligible(
  edges : Array[Dependency],
  statuses : Array[(TaskId, TaskStatus)],
  task : Task,
  open_task_ids : Array[TaskId],
) -> Bool {
  if !task.status.is_dispatchable() {
    return false
  }
  for attempt_task in open_task_ids {
    if attempt_task == task.id {
      return false
    }
  }
  dependencies_clear(edges, statuses, task.id)
}
