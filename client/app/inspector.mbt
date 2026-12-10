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
      div(class="mobile-back-bar inspector-back-bar", [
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

