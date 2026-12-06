///|
/// The inspector rail: the shell around main's `TaskInspectorPanel`. This file
/// owns the panel's width, its mobile back bar and its scroll container; the
/// properties, OpenCode sessions and blockers sections are GILIR-27's, which
/// replaces `inspector_body` only.
fn inspector_panel(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  aside(
    class="inspector-panel",
    attrs=@html.Attrs::build()
      .attribute("aria-label", "Task inspector")
      .style("width", model.right_width.to_string() + "px"),
    [
      div(class="mobile-back-bar", [
        button(
          class="btn btn-ghost btn-sm",
          attrs=@html.Attrs::build().attribute("type", "button"),
          on_click=emit(CloseMobileInspector),
          "← Back to task",
        ),
      ]),
      div(class="inspector-scroll", inspector_body(model, emit)),
    ],
  )
}

///|
/// The inspector's content. GILIR-27 replaces this function with the
/// Properties / OpenCode sessions / Blockers sections; until then it says what
/// main says when a detail has not arrived.
fn inspector_body(model : Model, emit : @cmd.Emit[Msg]) -> Array[Html] {
  let _ = emit
  let loaded = match model.detail {
    Some(detail) =>
      match model.selected_key() {
        Some(key) => detail.task.id.to_string() == key
        None => false
      }
    None => false
  }
  if loaded {
    []
  } else {
    [p(class="muted-small", "Select a task to view its metadata and sessions.")]
  }
}
