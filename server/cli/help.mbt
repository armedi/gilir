///|
/// Help text, built from the command table so a new command or flag cannot
/// drift from its documentation.
///
/// `--help` dispatches on how far the command path resolves: no tokens is the
/// general help, a group name is the group help, and a known command path is
/// that command's own page. Every page lists the flags it accepts with the
/// same two-column layout main uses.

///|
fn flag_descriptions() -> Map[String, String] {
  Map([
    ("project", "Project ID"),
    ("repo", "Repository ID"),
    ("status", "Task status"),
    ("priority", "Task priority"),
    ("search", "Search title, body and status detail"),
    ("limit", "Maximum tasks to show (0 = unlimited; default: 30)"),
    ("all", "Include backlog and done tasks"),
    ("ready", "Only todo tasks whose blockers are all done, in pick-up order"),
    ("session", "Agent session ID to record"),
    ("worktree", "Absolute path of the checkout the work is in"),
    ("url", "Link to the agent session"),
    ("body", "Markdown task body"),
    ("title", "Task title"),
    ("message", "Markdown message"),
    ("host", "HTTP host to bind (default: 127.0.0.1)"),
    ("port", "HTTP port to bind (default: 44547)"),
    ("db", "SQLite database path (default: the Gilir data directory)"),
    ("check", "Only report whether a newer release exists"),
    ("setup", "Setup command for a fresh checkout (stored, never run by Gilir)"),
    ("clear-setup", "Clear the setup command"),
    ("cpu", "Minimum CPU cores (positive number)"),
    ("clear-cpu", "Clear the minimum CPU"),
    ("memory", "Minimum memory in GB (positive number)"),
    ("clear-memory", "Clear the minimum memory"),
    ("disk", "Minimum disk in GB (positive number)"),
    ("clear-disk", "Clear the minimum disk"),
    ("env", "Add an env file from a local file as <repo-path>=<local-file>"),
    ("remove-env", "Remove an env file by its repo-relative path"),
  ])
}

///|
fn flag_placeholders() -> Map[String, String] {
  Map([
    ("project", "id"),
    ("repo", "id"),
    ("status", "status"),
    ("priority", "priority"),
    ("search", "query"),
    ("limit", "n"),
    ("body", "markdown"),
    ("title", "title"),
    ("message", "markdown"),
    ("session", "id"),
    ("worktree", "path"),
    ("url", "url"),
    ("host", "host"),
    ("port", "port"),
    ("db", "path"),
    ("setup", "command"),
    ("cpu", "cores"),
    ("memory", "gb"),
    ("disk", "gb"),
    ("env", "path=file"),
    ("remove-env", "path"),
  ])
}

///|
fn group_summaries() -> Map[String, String] {
  Map([
    ("project", "Manage projects."),
    ("repo", "Manage repositories, their project links and their settings."),
    ("session", "Record agent sessions on tasks."),
    ("service", "Manage the background service."),
  ])
}

///|
/// Where `-h` stands for `--help`: first, or right after a group or command
/// name. `limit` is the number of positionals before `--`.
fn short_help_index(positionals : Array[String], limit : Int32) -> Int32? {
  let is_help = fn(index : Int32) { index < limit && positionals[index] == "-h" }
  if is_help(0) {
    return Some(0)
  }
  if limit < 2 {
    return None
  }
  let first = canonical_command_name(positionals[0])
  let commands = command_by_path()
  if group_names().contains(first) {
    if is_help(1) {
      return Some(1)
    }
    if is_help(2) && commands.contains(first + " " + positionals[1]) {
      return Some(2)
    }
    return None
  }
  if is_help(1) && commands.contains(first) {
    return Some(1)
  }
  None
}

///|
/// The help page for a command path. An unknown first token falls back to the
/// general help; a group with an unknown sub-command shows the group help.
pub fn help_for(positionals : Array[String]) -> String {
  if positionals.length() == 0 {
    return general_help()
  }
  let first = canonical_command_name(positionals[0])
  let groups = group_names()
  let commands = command_by_path()
  if groups.contains(first) {
    if positionals.length() > 1 {
      match commands.get(first + " " + positionals[1]) {
        Some(spec) => return spec.help_text()
        None => ()
      }
    }
    return group_help(first)
  }
  match commands.get(first) {
    Some(spec) => spec.help_text()
    None => general_help()
  }
}

///|
/// The top-level help: every command grouped by area, the global options and
/// the workflow guide.
pub fn general_help() -> String {
  let builder = StringBuilder()
  builder.write_string(
    "gilir tracks projects, repositories, and tasks for coding agents.\n",
  )
  builder.write_string(
    "Before using a command for the first time, run `gilir <command> --help`: its\n",
  )
  builder.write_string("rules are there, not here.\n\n")
  builder.write_string(
    "Usage:\n  gilir [--actor <actor>] [--json] <command> [arguments]\n\n",
  )
  builder.write_string("Ordinary commands use GILIR_URL (default\n")
  builder.write_string(
    "http://127.0.0.1:44547). `gilir serve` runs the service in the foreground;\n",
  )
  builder.write_string(
    "`gilir service` manages a detached one.\n\n",
  )
  builder.write_string("Project commands:\n")
  write_command_usages(builder, fn(spec) {
    spec.path.has_prefix("project ")
  })
  builder.write_string("\nRepository commands:\n")
  write_command_usages(builder, fn(spec) { spec.path.has_prefix("repo ") })
  builder.write_string("\nTask commands:\n")
  write_command_usages(builder, fn(spec) {
    let is_execute = match spec.kind {
      Execute => true
      _ => false
    }
    is_execute &&
    !spec.path.has_prefix("project ") &&
    !spec.path.has_prefix("repo ") &&
    !spec.path.has_prefix("service ") &&
    spec.path != "serve"
  })
  builder.write_string("\nServer commands:\n")
  write_command_usages(builder, fn(spec) { spec.path == "serve" })
  builder.write_string("\nService commands:\n")
  write_command_usages(builder, fn(spec) {
    spec.path.has_prefix("service ")
  })
  builder.write_string("\nLocal commands:\n")
  write_command_usages(builder, fn(spec) {
    match spec.kind {
      Execute => false
      _ => true
    }
  })
  builder.write_string("\nGlobal options (accepted anywhere before --):\n")
  builder.write_string(
    "  --actor <actor>  Audit identity (default: GILIR_ACTOR or \"user\")\n",
  )
  builder.write_string("  --json           Machine-readable JSON output\n")
  builder.write_string("  --help, -h       Show help\n")
  builder.write_string("  --version, -v    Print the version\n")
  builder.write_string("\nUse -- to pass values that begin with --, or a first value of -h.\n\n")
  builder.write_string(workflow_guide())
  builder.to_string()
}

///|
/// One group's page: the sub-commands as a two-column list, each usage with its
/// leading `gilir <group> ` removed.
fn group_help(group : String) -> String {
  let builder = StringBuilder()
  builder.write_string("Usage:\n  gilir \{group} <command> [arguments]\n\n")
  builder.write_string(group_summaries().get(group).unwrap_or(""))
  builder.write_string("\n\nCommands:\n")
  let prefix = "gilir " + group + " "
  for spec in command_specs() {
    if !spec.path.has_prefix(group + " ") {
      continue
    }
    let usage = if spec.usage.has_prefix(prefix) {
      spec.usage[prefix.length():].to_owned()
    } else {
      spec.usage
    }
    builder.write_string("  " + pad_right(usage, 32) + "  " + spec.summary + "\n")
  }
  if group == "service" {
    builder.write_string(
      "\nThese act on the machine hosting the service, never on a remote GILIR_URL.\n\n",
    )
    builder.write_string(hooks_guide())
  }
  builder.write_string("\nGlobal options: --actor <actor>, --json, --help, -h\n")
  builder.to_string()
}

///|
/// One command's page: usage, summary, notes, its own options, then the global
/// ones.
pub fn Spec::help_text(self : Spec) -> String {
  let builder = StringBuilder()
  builder.write_string("Usage:\n  " + self.usage + "\n\n" + self.summary + "\n")
  if self.notes.length() > 0 {
    builder.write_string("\n" + self.notes + "\n")
  }
  if self.flags.length() + self.bool_flags.length() > 0 {
    builder.write_string("\nOptions:\n")
    for flag in self.flags {
      let mut label = "--" + flag
      match flag_placeholders().get(flag) {
        Some(placeholder) => label = label + " <" + placeholder + ">"
        None => ()
      }
      let mut description = flag_descriptions().get(flag).unwrap_or("")
      if self.required.contains(flag) {
        description = description + " (required)"
      }
      builder.write_string("  " + pad_right(label, 27) + " " + description + "\n")
    }
    for flag in self.bool_flags {
      builder.write_string(
        "  " +
        pad_right("--" + flag, 27) +
        " " +
        flag_descriptions().get(flag).unwrap_or("") +
        "\n",
      )
    }
  }
  builder.write_string("\nGlobal options:\n")
  builder.write_string(
    "  --actor <actor>  Audit identity (default: GILIR_ACTOR or \"user\")\n",
  )
  builder.write_string("  --json           Machine-readable JSON output\n")
  builder.write_string("  --help, -h       Show help\n")
  builder.to_string()
}

///|
fn write_command_usages(
  builder : StringBuilder,
  selected : (Spec) -> Bool,
) -> Unit {
  // `selected` decides each command's section; the builder is threaded through
  // so one page is assembled in table order.
  for spec in command_specs() {
    if selected(spec) {
      let usage = if spec.usage.has_prefix("gilir ") {
        spec.usage[6:].to_owned()
      } else {
        spec.usage
      }
      builder.write_string("  " + usage + "\n")
    }
  }
}

///|
/// Pad a label to `width` code points with trailing spaces, never truncating.
/// The two-column help layout depends on it.
pub fn pad_right(text : String, width : Int32) -> String {
  if text.length() >= width {
    return text
  }
  text + " ".repeat(width - text.length())
}
