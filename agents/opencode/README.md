# Gilir for OpenCode

```sh
opencode plugin add opencode-gilir
```

Run `opencode plugin update` to upgrade it later, or install
`opencode-gilir@latest` to follow releases automatically. It needs the `gilir`
binary on the `PATH` of the OpenCode server.

| Skill | Loads |
| --- | --- |
| `gilir` | By itself, when a request mentions gilir or a `GILIR-<n>` task |
| `gilir:write` | When you mention it: `@gilir:write turn this into tasks` |
| `gilir:run` | When you mention it: `@gilir:run`, `@gilir:run only payments, 3 workers`, `@gilir:run stop` |

A `gilir` skill installed as a file, for example with `npx skills add`, takes
precedence over the plugin's. Remove it to use the plugin's version.

The plugin also sets `GILIR_ACTOR` to `agent:<session-id>` in agent shell commands
that mention `gilir`, so writes are recorded under the session that made them.
Commands you type yourself keep the default actor. This works in POSIX shells; in
any other, agents have to pass `--actor`.

## How `gilir:run` is woken

The session that runs `gilir:run` subscribes with `tools.gilir.subscribe`. The
plugin then prompts it to run a pass when:

- a worker it started goes idle, fails, is interrupted or is deleted;
- a worker or one of its subagents asks a question or for permission;
- someone else changes a task in its scope. The plugin reads this from Gilir's
  event feed, so it works with `gilir serve` and `gilir service` alike and needs no
  hook files.

Events that arrive together, or during a pass, become one follow-up pass.
Subscriptions are kept in the plugin's storage and survive a restart: delivery
resumes, from where the feed was left, once OpenCode loads the plugin again, which
it does when a session or project is opened. An hourly automation covers missed
events, for example while Gilir is unreachable. `@gilir:run stop` removes both.

Workers are top-level sessions started by `tools.gilir.start_worker`. They run on
OpenCode's default model unless you name another one, not on the model of the
session that runs `gilir:run`.

## Development

```sh
bun install
bun run typecheck
bun test
```

To try a checkout, add its absolute path to `plugins` in `opencode.jsonc`.
