///|
/// The app shell: the header, the banners and whichever screen the URL names.

///|
/// The app header: brand, navigation, action notice and the call to action.
fn view_header(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let on_projects = model.route is (Projects | AddRepo)
  header(class="app-header", [
    div(class="header-inner", [
      route_link("brand", "/", emit, [
        span(
          class="brand-mark",
          attrs=icon_into(
            @html.Attrs::build().attribute("aria-hidden", "true"),
            brand_mark_svg,
          ),
          "",
        ),
        h1(class="brand-name", "Gilir"),
      ]),
      @html.nav(
        class="header-nav",
        attrs=@html.Attrs::build().attribute("aria-label", "Main"),
        [
          nav_link("/", model.route.has_graph(), [text("Tasks")], emit),
          nav_link(
            "/projects",
            on_projects,
            [
              text("Projects & Repos"),
              span(
                class="nav-count",
                title=count_label(model.projects.length(), "project", "projects") +
                  ", " +
                  count_label(model.repos.length(), "repository", "repositories"),
                model.projects.length().to_string() +
                " · " +
                model.repos.length().to_string(),
              ),
            ],
            emit,
          ),
        ],
      ),
      div(class="header-actions", [
        if model.notice.length() > 0 {
          div(
            class="header-notice",
            attrs=@html.Attrs::build()
              .attribute("role", "status")
              .attribute("aria-live", "polite"),
            [
              span(
                class="header-notice-dot",
                attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
                "",
              ),
              span(model.notice),
            ],
          )
        } else {
          text("")
        },
        route_link("btn btn-primary header-cta", primary_href(model), emit, [
          text(primary_label(model)),
        ]),
      ]),
    ]),
  ])
}

///|
fn nav_link(
  href : String,
  active : Bool,
  children : Array[Html],
  emit : @cmd.Emit[Msg],
) -> Html {
  let attrs = @html.Attrs::build().on_click(fn(event) {
    if event.get_meta_key() || event.get_ctrl_key() {
      @rabbita.none
    } else {
      emit(Navigate(href))
    }
  })
  if active {
    attrs.attribute("aria-current", "page") |> ignore
  }
  a(
    class=if active { "nav-link active" } else { "nav-link" },
    href~,
    attrs~,
    children,
  )
}

///|
/// A failed read's banner. Each list owns its own, so one failure never poses
/// as another.
fn retry_banner(message : String?, retry : @cmd.Cmd) -> Html {
  match message {
    None => text("")
    Some(message) =>
      div(
        class="banner warning",
        attrs=@html.Attrs::build().attribute("role", "alert"),
        [
          span(message),
          button(
            class="btn btn-ghost btn-sm",
            type_="button",
            on_click=retry,
            "Retry",
          ),
        ],
      )
  }
}

///|
fn live_banner(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  match model.live_error {
    None => text("")
    Some(error) =>
      div(
        class="live-banner",
        attrs=@html.Attrs::build().attribute("role", "alert"),
        [
          span(
            class="live-banner-dot",
            attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
            "",
          ),
          span(class="live-banner-text", [
            strong("Live updates unavailable."),
            text(" " + error),
          ]),
          button(
            class="btn btn-ghost btn-sm",
            type_="button",
            on_click=emit(RetryLiveRequested),
            "Retry",
          ),
        ],
      )
  }
}

///|
fn main_view(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  div(class="app", [
    // A fragment link must reach the browser: the captured-link listener would
    // otherwise swallow it.
    a(class="skip-link", href="#main", escape=true, "Skip to content"),
    view_header(model, emit),
    live_banner(model, emit),
    retry_banner(
      model.projects_error.map(fn(error) {
        "Project list refresh failed. " + error
      }),
      emit(RetryProjects),
    ),
    retry_banner(
      model.repos_error.map(fn(error) {
        "Repository list refresh failed. " + error
      }),
      emit(RetryRepos),
    ),
    main_(
      class="workbench",
      attrs=@html.Attrs::build().attribute("id", "main"),
      [
        match model.route {
          Projects | AddRepo => projects_view(model, emit)
          NotFound => not_found_page(emit)
          Queue if model.repos_load == Ready && model.repos.length() == 0 =>
            first_run(model, emit)
          Queue | NewTask | TaskPage(_) => graph_workspace(model, emit)
        },
      ],
    ),
  ])
}

///|
/// The graph with whatever drawer the URL opens over it. The canvas keeps its
/// place in the tree on all three routes, so it stays mounted between them.
fn graph_workspace(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let stale = if model.tasks.length() > 0 {
    "Live updates paused. "
  } else {
    "Could not load tasks. "
  }
  div(class="graph-workspace", [
    graph_toolbar(model, emit),
    retry_banner(
      model.tasks_error.map(fn(error) { stale + error }),
      emit(TasksRetry),
    ),
    div(class="graph-stage", [
      graph_canvas(model, emit),
      match model.route {
        TaskPage(key) => task_drawer(model, key, emit)
        NewTask => new_task_pane(model, emit)
        _ => text("")
      },
    ]),
  ])
}

///|
/// A database without repositories cannot hold a task, so the home page offers
/// the way forward that does not need the CLI.
fn first_run(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "Workspace overview"),
    [
      header(class="center-header", [
        div(class="center-header-inner", [
          div(class="center-head-main", [
            h2(class="center-title", "Connect your first repository"),
            div(class="center-meta", [
              span("Add a local Git repository to queue tasks for it."),
            ]),
          ]),
        ]),
      ]),
      div(class="center-scroll", [
        div(class="stream-column", [add_repo_form(model, emit, cancel=false)]),
      ]),
    ],
  )
}

///|
/// The 404 page for an address that is not part of the dashboard.
fn not_found_page(emit : @cmd.Emit[Msg]) -> Html {
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute("aria-label", "Page not found"),
    [
      div(class="pane-empty", [
        h2("Page not found"),
        p("That address is not part of the Gilir dashboard."),
        route_link("btn btn-secondary", "/", emit, [text("Back to tasks")]),
      ]),
    ],
  )
}
