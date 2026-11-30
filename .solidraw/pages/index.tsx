/** @solidraw-page-id solidraw-1091412f67d94885 */
export const name = "Architecture";

export default function Architecture() {
  return (
    <frame id="architecture" name="Architecture" w={1120} h={1515}>
      <text x={48} y={40} font="mono" size="s" color="blue" text="SYSTEM MAP" />
      <text x={45} y={68} font="sans" size="xl" color="black"><b>Gilir architecture</b></text>
      <text x={48} y={130} font="sans" size="m" color="black" text="A task queue for coding agents, backed by one Go service and SQLite." />

      <mermaid id="system-map" x={48} y={195}>{`flowchart TB
  subgraph clients["Clients"]
    cli["Gilir CLI<br/>Connects via GILIR_URL"]
    dashboard["Web dashboard<br/>React · same-origin API<br/>Queue, review, activity"]
  end

  subgraph service["Gilir service · gilir serve / gilir service start"]
    http["HTTP server<br/>POST /api/v1/command<br/>Serves dashboard bundle"]
    commands["Command handlers<br/>Tasks, projects, repos<br/>Review and queue controls<br/>Polling"]
    store["Store<br/>Task state machine<br/>Transactional updates"]
    sqlite[("SQLite<br/>Queue state and attempts<br/>Append-only activity log")]
    watcher["Watcher<br/>Dispatches into free slots<br/>Tracks session trees"]
    hooks["Hook runner<br/>Reads activity using<br/>saved cursors<br/>Delivers events in order"]
  end

  subgraph integrations["Local integrations"]
    opencode["OpenCode V2<br/>Git worktrees for agents<br/>Agents report via the CLI"]
    hookCommands["Hook commands<br/>Event JSON on stdin<br/>Receive service GILIR_URL"]
  end

  cli --> http
  dashboard --> http
  http --> commands
  commands --> store
  watcher -->|snapshot| commands
  watcher --> store
  watcher --> opencode
  store -->|reads / writes| sqlite
  hooks --> store
  hooks --> hookCommands

  classDef api fill:#eaf2ff,stroke:#466ba3,color:#142b4b
  classDef storage fill:#e9f5ed,stroke:#4e8060,color:#193c29
  classDef runtime fill:#f0eafb,stroke:#7755a3,color:#352050
  classDef events fill:#fff1e3,stroke:#aa6933,color:#522d11
  class cli,dashboard,http,commands api
  class store,sqlite storage
  class watcher,opencode runtime
  class hooks,hookCommands events

  linkStyle 4,5,6 stroke:#7755a3
  linkStyle 8,9 stroke:#aa6933

  style clients fill:#f4f6f9,stroke:#a0aab8,color:#27384d
  style service fill:#f4f6f9,stroke:#a0aab8,color:#27384d
  style integrations fill:#f4f6f9,stroke:#a0aab8,color:#27384d`}</mermaid>

      <text x={48} y={1365} font="mono" size="s" color="violet" text="DISPATCH FLOW" />
      <mermaid id="dispatch-flow" x={48} y={1405}>{`flowchart LR
  reserve["Reserve a ready task"] --> start["Start a worktree session"]
  start --> watch["Watch the session tree"]
  watch --> review["Agent marks ready for review"]

  classDef step fill:#f0eafb,stroke:#7755a3,color:#352050
  class reserve,start,watch,review step`}</mermaid>
    </frame>
  );
}
