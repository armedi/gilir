# Gilir for OpenCode

```sh
opencode plugin add 'github:armedi/gilir#main::path:agents/opencode'
```

It needs the `gilir` binary on the `PATH` of the OpenCode server.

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

## Development

```sh
bun install
bun run typecheck
bun test
```

To try a checkout, add its absolute path to `plugins` in `opencode.jsonc`.
