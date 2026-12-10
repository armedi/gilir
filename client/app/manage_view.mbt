///|
/// The management screen's markup: main's `ProjectsReposView`, `AddRepoForm`
/// and `ProjectForm`, using the same class names so the stylesheet (byte
/// identical to main's) does the layout.

///|
/// main's `SmallCloseIcon`: the 12px × inside a project chip, drawn as an SVG
/// path so it is visible without any CSS for a synthetic glyph.
fn small_close_icon() -> Html {
  span(
    attrs=@html.Attrs::build().attribute("aria-hidden", "true"),
    [
      @svg.svg(
        width=12,
        height=12,
        view_box="0 0 12 12",
        attrs=@svg.Attrs::build().fill("none"),
        [
          @svg.path(
            d="M3 3L9 9M9 3L3 9",
            attrs=@svg.Attrs::build()
              .stroke("currentColor")
              .stroke_width("1.5")
              .stroke_linecap("round"),
          ),
        ],
      ),
    ],
  )
}

///|
/// The add-repository form. `cancel` is false on the first-run queue, where
/// main renders it without a Cancel button because there is nowhere to go back
/// to (`QueuePage` passes no `onCancel`).
pub fn add_repo_form(
  model : Model,
  emit : @cmd.Emit[Msg],
  cancel~ : Bool,
) -> Html {
  let draft = model.add_repo
  let busy = draft.busy
  let error_shown = draft.error.length() > 0
  form(
    class="stack",
    on_submit=emit(AddRepo(Submitted)),
    attrs=if error_shown {
      @html.Attrs::build().attribute("aria-describedby", "add-repo-error")
    } else {
      @html.Attrs::build()
    },
    [
      div(class="field", [
        label(
          class="field-label",
          attrs=@html.Attrs::build().attribute("for", "add-repo-path"),
          "Repository path",
        ),
        input(
          id="add-repo-path",
          class="input input-mono",
          value=draft.path,
          placeholder="/Users/you/code/project",
          on_input=@cmd.Emit(fn(value) { emit(AddRepo(PathChanged(value))) }),
          attrs=@html.Attrs::build()
            .attribute("type", "text")
            .attribute("data-add-repo-path", "")
            .disabled(busy)
            .attribute("autocomplete", "off")
            .attribute("autocapitalize", "off")
            .attribute("spellcheck", "false")
            .attribute("aria-required", "true"),
        ),
        p(
          class="field-hint",
          "Use an absolute path to a Git repository on this machine.",
        ),
      ]),
      div(class="field", [
        label(
          class="field-label",
          attrs=@html.Attrs::build().attribute("for", "add-repo-project"),
          "Project",
        ),
        select(
          id="add-repo-project",
          class="select",
          disabled=busy,
          attrs=@html.Attrs::build().value_prop(draft.project),
          on_change=@cmd.Emit(fn(value) {
            emit(AddRepo(ProjectChanged(value)))
          }),
          [
            option(
              value="",
              selected=draft.project.length() == 0,
              "Auto-create from repository name",
            ),
            ..model.projects.map(fn(project) {
              option(
                value=project.id.to_string(),
                selected=draft.project == project.id.to_string(),
                project.name,
              )
            }),
          ],
        ),
        p(
          class="field-hint",
          "Auto-create names a new project after the repository folder.",
        ),
      ]),
      if error_shown {
        p(
          id="add-repo-error",
          class="field-error",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          draft.error,
        )
      } else {
        text("")
      },
      div(class="form-actions", [
        if cancel {
          button(
            class="btn btn-secondary",
            attrs=@html.Attrs::build().attribute("type", "button"),
            on_click=emit(AddRepo(Toggled(false))),
            "Cancel",
          )
        } else {
          text("")
        },
        button(
          class="btn btn-primary",
          attrs=@html.Attrs::build().attribute("type", "submit"),
          disabled=busy,
          if busy { "Adding…" } else { "Add repository" },
        ),
      ]),
    ],
  )
}

///|
/// The create-project form, main's `ProjectForm`.
pub fn new_project_form(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let draft = model.new_project
  let busy = draft.busy
  let error_shown = draft.error.length() > 0
  form(
    class="stack",
    on_submit=emit(NewProject(Submitted)),
    attrs=if error_shown {
      @html.Attrs::build().attribute("aria-describedby", "new-project-error")
    } else {
      @html.Attrs::build()
    },
    [
      div(class="field", [
        label(
          class="field-label",
          attrs=@html.Attrs::build().attribute("for", "new-project-name"),
          "Project name",
        ),
        input(
          id="new-project-name",
          class="input",
          value=draft.name,
          placeholder="Payments",
          on_input=@cmd.Emit(fn(value) { emit(NewProject(NameChanged(value))) }),
          attrs=@html.Attrs::build()
            .attribute("type", "text")
            .attribute("data-new-project-name", "")
            .disabled(busy)
            .attribute("autocomplete", "off"),
        ),
      ]),
      if error_shown {
        p(
          id="new-project-error",
          class="field-error",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          draft.error,
        )
      } else {
        text("")
      },
      div(class="form-actions", [
        button(
          class="btn btn-secondary",
          attrs=@html.Attrs::build().attribute("type", "button"),
          on_click=emit(NewProject(Toggled(false))),
          "Cancel",
        ),
        button(
          class="btn btn-primary",
          attrs=@html.Attrs::build().attribute("type", "submit"),
          disabled=busy,
          if busy { "Creating…" } else { "Create project" },
        ),
      ]),
    ],
  )
}

///|
/// One repository row: name, path, project chips with × unlink, the
/// "Link to project…" select, and Remove behind an inline confirm.
fn repo_row(model : Model, repo : Repo, emit : @cmd.Emit[Msg]) -> Html {
  let state = model.repo_row(repo.id)
  let busy = state.busy is Some(_)
  let name = match basename(repo.path) {
    "" => repo.path
    value => value
  }
  let sole = sole_project(repo)
  let available = available_projects(repo, model.projects)
  let has_available = available.length() > 0
  // Main's chip title and × title carry the long explanation; the visible hint
  // under the chips carries the shorter one.
  let unlink_title = if sole {
    "A repository must stay linked to at least one project."
  } else {
    ""
  }
  let link_in_flight = match state.busy {
    Some(Linking) => true
    _ => false
  }
  li(
    class="manage-item",
    attrs=@html.Attrs::build().attribute("data-repo-row", repo.id.to_string()),
    [
      div(class="repo-row", [
        div(class="repo-main", [
          span(class="repo-name", name),
          span(
            class="repo-path",
            attrs=@html.Attrs::build().attribute("title", repo.path),
            repo.path,
          ),
        ]),
        div(class="repo-links", [
          ul(
            class="repo-chips",
            attrs=@html.Attrs::build().attribute(
              "aria-label",
              "Projects linked to " + name,
            ),
            repo.project_ids.map(fn(project_id) {
              let project_name = project_display_name(model.projects, project_id)
              li(
                class="token",
                attrs=if sole {
                  @html.Attrs::build().attribute("title", unlink_title)
                } else {
                  @html.Attrs::build()
                },
                [
                  span(class="token-name", project_name),
                  button(
                    class="token-remove",
                    disabled=sole || busy,
                    attrs=@html.Attrs::build()
                      .attribute("type", "button")
                      .attribute(
                        "aria-label",
                        if sole {
                          project_name +
                          " is the only project for " +
                          name +
                          "; a repository must stay linked to at least one project"
                        } else {
                          "Unlink " + name + " from " + project_name
                        },
                      )
                      .attribute(
                        "title",
                        if sole {
                          unlink_title
                        } else {
                          "Unlink from " + project_name
                        },
                      ),
                    on_click=emit(
                      RepoRow(repo.id, UnlinkRequested(project_id)),
                    ),
                    [small_close_icon()],
                  ),
                ],
              )
            }),
          ),
          if has_available {
            form(
              class="link-form",
              on_submit=emit(RepoRow(repo.id, LinkSubmitted)),
              [
                select(
                  class="select link-picker",
                  disabled=busy,
                  attrs=@html.Attrs::build()
                    .attribute(
                      "aria-label",
                      "Link " + name + " to another project",
                    )
                    .value_prop(state.link_choice),
                  on_change=@cmd.Emit(fn(value) {
                    emit(RepoRow(repo.id, LinkChoiceChanged(value)))
                  }),
                  [
                    option(
                      value="",
                      selected=state.link_choice.length() == 0,
                      "Link to project…",
                    ),
                    ..available.map(fn(project) {
                      option(
                        value=project.id.to_string(),
                        selected=state.link_choice == project.id.to_string(),
                        project.name,
                      )
                    }),
                  ],
                ),
                button(
                  class="btn btn-secondary btn-sm",
                  disabled=state.link_choice.length() == 0 || busy,
                  attrs=@html.Attrs::build().attribute("type", "submit"),
                  if link_in_flight { "Linking…" } else { "Link" },
                ),
              ],
            )
          } else if !sole {
            // Every project already has this repository.
            span(class="manage-hint", "Linked to all projects")
          } else {
            text("")
          },
          if sole {
            span(
              class="manage-hint repo-unlink-hint",
              unlink_hint(has_available),
            )
          } else {
            text("")
          },
        ]),
        div(class="manage-row-actions", [
          if state.confirming {
            div(
              class="confirm-inline",
              attrs=@html.Attrs::build()
                .attribute("role", "group")
                .attribute("aria-label", "Confirm removal of " + name),
              [
                span(class="confirm-text", "Remove?"),
                button(
                  class="btn btn-danger btn-sm",
                  disabled=busy,
                  attrs=@html.Attrs::build()
                    .attribute("type", "button")
                    .attribute(
                      "data-repo-confirm",
                      repo.id.to_string(),
                    )
                    .attribute(
                      "aria-label",
                      "Confirm removal of repository " + name,
                    ),
                  on_click=emit(RepoRow(repo.id, RemoveConfirmed)),
                  if state.busy == Some(Removing) {
                    "Removing…"
                  } else {
                    "Confirm remove"
                  },
                ),
                button(
                  class="btn btn-ghost btn-sm",
                  disabled=busy,
                  attrs=@html.Attrs::build().attribute("type", "button"),
                  on_click=emit(RepoRow(repo.id, RemoveCancelled)),
                  "Cancel",
                ),
              ],
            )
          } else {
            button(
              class="btn btn-ghost btn-sm",
              disabled=busy,
              attrs=@html.Attrs::build()
                .attribute("type", "button")
                .attribute("data-repo-remove", repo.id.to_string())
                .attribute("aria-label", "Remove repository " + name),
              on_click=emit(RepoRow(repo.id, RemoveAsked)),
              "Remove",
            )
          },
        ]),
      ]),
      if state.error.length() > 0 {
        p(
          class="field-error manage-error",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          state.error,
        )
      } else {
        text("")
      },
    ],
  )
}

///|
/// One project row: the name or its inline rename form, the repo/task metric
/// button, Rename and Remove.
fn project_row(
  model : Model,
  project : Project,
  projects : Array[Project],
  emit : @cmd.Emit[Msg],
) -> Html {
  let _ = projects
  let state = model.project_row(project.id)
  let busy = state.busy is Some(_)
  let repo_count = repos_per_project(model.repos).get(project.id).unwrap_or(0)
  let task_count = tasks_per_project(model.project_tasks).get(project.id).unwrap_or(0)
  let jumpable = repo_count > 0 || task_count > 0
  let name = project.name
  li(
    class="manage-item",
    attrs=@html.Attrs::build().attribute(
      "data-project-row",
      project.id.to_string(),
    ),
    [
      div(class="project-row", [
        div(class="project-main", [
          if state.editing {
            form(
              class="rename-form",
              on_submit=emit(ProjectRow(project.id, RenameSubmitted)),
              attrs=@html.Attrs::build().on_keydown(fn(event) {
                match key_intent(event) {
                  "escape" => {
                    event.prevent_default()
                    emit(ProjectRow(project.id, RenameCancelled))
                  }
                  _ => @rabbita.none
                }
              }),
              [
                label(
                  class="sr-only",
                  attrs=@html.Attrs::build().attribute(
                    "for",
                    "rename-" + project.id.to_string(),
                  ),
                  "Project name",
                ),
                input(
                  id="rename-" + project.id.to_string(),
                  class="input rename-input",
                  value=state.draft,
                  on_input=@cmd.Emit(fn(value) {
                    emit(ProjectRow(project.id, DraftChanged(value)))
                  }),
                  attrs=@html.Attrs::build()
                    .attribute("type", "text")
                    .disabled(busy)
                    .attribute(
                      "data-rename-input",
                      project.id.to_string(),
                    )
                    .attribute("aria-label", "Rename project " + name)
                    .attribute("autocomplete", "off"),
                ),
                button(
                  class="btn btn-primary btn-sm",
                  disabled=busy || state.draft.trim().length() == 0,
                  attrs=@html.Attrs::build().attribute("type", "submit"),
                  if state.busy == Some(Renaming) {
                    "Saving…"
                  } else {
                    "Save"
                  },
                ),
                button(
                  class="btn btn-ghost btn-sm",
                  disabled=busy,
                  attrs=@html.Attrs::build().attribute("type", "button"),
                  on_click=emit(ProjectRow(project.id, RenameCancelled)),
                  "Cancel",
                ),
              ],
            )
          } else {
            span(class="project-name", name)
          },
        ]),
        button(
          class="project-metrics",
          disabled=!jumpable,
          attrs=@html.Attrs::build()
            .attribute("type", "button")
            .attribute(
              "aria-label",
              "View tasks in project " +
              name +
              ": " +
              count_label(repo_count, "repository", "repositories") +
              ", " +
              count_label(task_count, "task", "tasks"),
            )
            .attribute(
              "title",
              if jumpable {
                "View tasks in " + name
              } else {
                "No repositories or tasks in this project yet"
              },
            ),
          on_click=emit(ViewProjectTasks(project.id)),
          [
            span(class="project-metric", [
              text(repo_count.to_string()),
              span(
                class="project-metric-label",
                if repo_count == 1 { "repo" } else { "repos" },
              ),
            ]),
            span(
              class=if task_count == 0 {
                "project-metric is-empty"
              } else {
                "project-metric"
              },
              [
                text(task_count.to_string()),
                span(
                  class="project-metric-label",
                  if task_count == 1 { "task" } else { "tasks" },
                ),
              ],
            ),
          ],
        ),
        div(class="manage-row-actions", [
          if !state.editing {
            button(
              class="btn btn-ghost btn-sm",
              disabled=busy,
              attrs=@html.Attrs::build()
                .attribute("type", "button")
                .attribute(
                  "data-project-rename",
                  project.id.to_string(),
                )
                .attribute("aria-label", "Rename project " + name),
              on_click=emit(ProjectRow(project.id, RenameStarted)),
              "Rename",
            )
          } else {
            text("")
          },
          if state.confirming {
            div(
              class="confirm-inline",
              attrs=@html.Attrs::build()
                .attribute("role", "group")
                .attribute("aria-label", "Confirm removal of " + name),
              [
                span(class="confirm-text", "Remove?"),
                button(
                  class="btn btn-danger btn-sm",
                  disabled=busy,
                  attrs=@html.Attrs::build()
                    .attribute("type", "button")
                    .attribute(
                      "data-project-confirm",
                      project.id.to_string(),
                    )
                    .attribute(
                      "aria-label",
                      "Confirm removal of project " + name,
                    ),
                  on_click=emit(ProjectRow(project.id, RemoveConfirmed)),
                  if state.busy == Some(Removing) {
                    "Removing…"
                  } else {
                    "Confirm remove"
                  },
                ),
                button(
                  class="btn btn-ghost btn-sm",
                  disabled=busy,
                  attrs=@html.Attrs::build().attribute("type", "button"),
                  on_click=emit(ProjectRow(project.id, RemoveCancelled)),
                  "Cancel",
                ),
              ],
            )
          } else {
            button(
              class="btn btn-ghost btn-sm",
              disabled=busy,
              attrs=@html.Attrs::build()
                .attribute("type", "button")
                .attribute(
                  "data-project-remove",
                  project.id.to_string(),
                )
                .attribute("aria-label", "Remove project " + name),
              on_click=emit(ProjectRow(project.id, RemoveAsked)),
              "Remove",
            )
          },
        ]),
      ]),
      if state.error.length() > 0 {
        p(
          class="field-error manage-error",
          attrs=@html.Attrs::build().attribute("role", "alert"),
          state.error,
        )
      } else {
        text("")
      },
    ],
  )
}

///|
/// The Projects & Repos page, main's `ProjectsReposView`: subtitle counts, the
/// Repositories card first, then the Projects card, and the mobile back bar.
pub fn projects_view(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let repo_count = model.repos.length()
  let project_count = model.projects.length()
  let repos_label = count_label(repo_count, "repository", "repositories")
  let projects_label = count_label(project_count, "project", "projects")
  // The add-repository composer is the `/projects/repos/new` route, so the
  // route decides whether it is open and a deep link restores it.
  let adding_repo = model.route == AddRepo
  let adding_project = model.new_project.open
  let repos_waiting = model.repos_load == Pending
  let projects_waiting = model.projects_load == Pending
  section(
    class="center-panel",
    attrs=@html.Attrs::build().attribute(
      "aria-label",
      "Projects and repositories",
    ),
    [
      div(class="mobile-back-bar", [
        route_link("btn btn-ghost btn-sm", "/", emit, [text("← Back to queue")]),
      ]),
      header(class="center-header", [
        div(class="center-header-inner", [
          div(class="center-head-main", [
            h2(class="center-title", "Projects & Repos"),
            div(class="center-meta", [
              span(repos_label),
              span(projects_label),
            ]),
          ]),
        ]),
      ]),
      div(class="center-scroll", [
        div(class="manage-view", [
          section(
            class="manage-section",
            attrs=@html.Attrs::build().attribute(
              "aria-labelledby",
              "manage-repos-title",
            ),
            [
              header(class="manage-head", [
                div(class="manage-head-main", [
                  div(class="manage-title-row", [
                    h2(
                      class="manage-title",
                      attrs=@html.Attrs::build().attribute(
                        "id",
                        "manage-repos-title",
                      ),
                      "Repositories",
                    ),
                    span(
                      class="manage-count",
                      attrs=@html.Attrs::build().attribute(
                        "aria-live",
                        "polite",
                      ),
                      repos_label,
                    ),
                  ]),
                  p(
                    class="manage-sub",
                    "Local Git repositories linked to the projects whose tasks run inside them.",
                  ),
                ]),
                button(
                  class="btn btn-secondary btn-sm",
                  attrs=@html.Attrs::build()
                    .attribute("type", "button")
                    .attribute(
                      "aria-expanded",
                      if adding_repo { "true" } else { "false" },
                    ),
                  on_click=emit(AddRepo(Toggled(!adding_repo))),
                  if adding_repo { "Close form" } else { "Add repository" },
                ),
              ]),
              if adding_repo {
                div(class="inline-composer", [
                  div(class="inline-composer-inner", [
                    add_repo_form(model, emit, cancel=true),
                  ]),
                ])
              } else {
                text("")
              },
              if repos_waiting && repo_count == 0 {
                p(
                  class="manage-status",
                  attrs=@html.Attrs::build().attribute("role", "status"),
                  "Loading repositories…",
                )
              } else {
                text("")
              },
              if model.repos_load == Ready && repo_count == 0 && !adding_repo {
                div(class="manage-empty", [
                  p([
                    strong("No repositories yet."),
                    text(" Add a Git repository to start queuing work."),
                  ]),
                  button(
                    class="btn btn-primary btn-sm",
                    attrs=@html.Attrs::build().attribute("type", "button"),
                    on_click=emit(AddRepo(Toggled(true))),
                    "Add repository",
                  ),
                ])
              } else {
                text("")
              },
              if repo_count > 0 {
                ul(
                  class="manage-rows",
                  model.repos.map(fn(repo) { repo_row(model, repo, emit) }),
                )
              } else {
                text("")
              },
            ],
          ),
          section(
            class="manage-section",
            attrs=@html.Attrs::build().attribute(
              "aria-labelledby",
              "manage-projects-title",
            ),
            [
              header(class="manage-head", [
                div(class="manage-head-main", [
                  div(class="manage-title-row", [
                    h2(
                      class="manage-title",
                      attrs=@html.Attrs::build().attribute(
                        "id",
                        "manage-projects-title",
                      ),
                      "Projects",
                    ),
                    span(
                      class="manage-count",
                      attrs=@html.Attrs::build().attribute(
                        "aria-live",
                        "polite",
                      ),
                      projects_label,
                    ),
                  ]),
                  p(
                    class="manage-sub",
                    "Projects organize tasks and can share repositories many-to-many.",
                  ),
                ]),
                button(
                  class="btn btn-secondary btn-sm",
                  attrs=@html.Attrs::build()
                    .attribute("type", "button")
                    .attribute(
                      "aria-expanded",
                      if adding_project { "true" } else { "false" },
                    ),
                  on_click=emit(NewProject(Toggled(!adding_project))),
                  if adding_project { "Close form" } else { "New project" },
                ),
              ]),
              if adding_project {
                div(class="inline-composer", [
                  div(class="inline-composer-inner", [
                    new_project_form(model, emit),
                  ]),
                ])
              } else {
                text("")
              },
              if projects_waiting && project_count == 0 {
                p(
                  class="manage-status",
                  attrs=@html.Attrs::build().attribute("role", "status"),
                  "Loading projects…",
                )
              } else {
                text("")
              },
              if model.projects_load == Ready &&
                project_count == 0 &&
                !adding_project {
                div(class="manage-empty", [
                  p([
                    strong("No projects yet."),
                    text(" Create one by name or add a repository."),
                  ]),
                  button(
                    class="btn btn-primary btn-sm",
                    attrs=@html.Attrs::build().attribute("type", "button"),
                    on_click=emit(NewProject(Toggled(true))),
                    "New project",
                  ),
                ])
              } else {
                text("")
              },
              if project_count > 0 {
                ul(
                  class="manage-rows",
                  model.projects.map(fn(project) {
                    project_row(model, project, model.projects, emit)
                  }),
                )
              } else {
                text("")
              },
            ],
          ),
        ]),
      ]),
    ],
  )
}
