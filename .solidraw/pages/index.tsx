/** @solidraw-page-id solidraw-1091412f67d94885 */
export const name = "Architecture";

export default function Architecture() {
  return (
    <frame id="architecture" name="Architecture" w={1600} h={990}>
      <text x={48} y={40} font="mono" size="s" color="blue" text="SYSTEM MAP" />
      <text x={45} y={68} font="sans" size="xl" color="black" richText={{"type":"doc","attrs":{"dir":"auto"},"content":[{"type":"paragraph","attrs":{"dir":"auto"},"content":[{"type":"text","marks":[{"type":"bold"}],"text":"Gilir architecture"}]}]}} w={352.96}><b>Gilir architecture</b></text>
      <text x={48} y={130} font="sans" size="m" color="black" text="A task queue for coding agents, backed by one Go service and SQLite." />
      <line x={0} y={0} points={[{ x: 52, y: 188 }, { x: 1548, y: 188 }]} color="grey" dash="solid" size="s" />

      <text x={48} y={222} font="mono" size="s" color="blue" text="01  /  CLIENTS" />
      <text x={1230} y={222} font="mono" size="s" color="violet" text="03  /  LOCAL INTEGRATIONS" />
      <rect id="gilir-service" x={412} y={216} w={768} h={580} color="grey" dash="solid" size="s" />
      <text x={433} y={229} font="mono" size="s" color="blue" text="02  /  GILIR SERVICE" />
      <text x={703} y={229} font="mono" size="s" color="black" text="gilir serve  /  gilir service start" />

      <rect id="cli" x={52} y={278} w={270} h={98} color="blue" fill="semi" dash="solid" size="s" />
      <text x={67} y={289} font="sans" size="m" color="black"><b>Gilir CLI</b></text>
      <text x={68} y={329} font="sans" size="s" color="black" text="Connects via GILIR_URL" />

      <rect id="dashboard" x={52} y={408} w={270} h={108} color="blue" fill="semi" dash="solid" size="s" />
      <text x={67} y={420} font="sans" size="m" color="black"><b>Web dashboard</b></text>
      <text x={68} y={460} font="sans" size="s" color="black">React · same-origin API<br />Queue, review, activity</text>

      <rect id="http" x={444} y={278} w={292} h={108} color="blue" fill="semi" dash="solid" size="s" />
      <text x={459} y={289} font="sans" size="m" color="black"><b>HTTP server</b></text>
      <text x={460} y={329} font="sans" size="s" color="black">POST /api/v1/command<br />Serves the dashboard bundle</text>

      <rect id="commands" x={846} y={278} w={302} h={108} color="blue" fill="semi" dash="solid" size="s" />
      <text x={861} y={289} font="sans" size="m" color="black"><b>Command handlers</b></text>
      <text x={862} y={329} font="sans" size="s" color="black">Tasks, projects, repos &amp; review<br />Queue controls and polling</text>

      <rect id="store" x={444} y={470} w={292} h={112} color="green" fill="semi" dash="solid" size="s" />
      <text x={459} y={482} font="sans" size="m" color="black"><b>Store</b></text>
      <text x={460} y={522} font="sans" size="s" color="black">Task state machine<br />Transactional updates</text>

      <rect id="watcher" x={846} y={470} w={302} h={112} color="violet" fill="semi" dash="solid" size="s" />
      <text x={861} y={482} font="sans" size="m" color="black"><b>Watcher</b></text>
      <text x={862} y={522} font="sans" size="s" color="black">Dispatches when slots free up<br />Tracks session trees</text>

      <rect id="sqlite" x={444} y={664} w={292} h={108} color="green" fill="semi" dash="solid" size="s" />
      <text x={459} y={675} font="sans" size="m" color="black"><b>SQLite</b></text>
      <text x={460} y={715} font="sans" size="s" color="black">Queue state and attempts<br />Append-only activity log</text>

      <rect id="hooks" x={846} y={664} w={302} h={108} color="orange" fill="semi" dash="solid" size="s" />
      <text x={861} y={675} font="sans" size="m" color="black"><b>Hook runner</b></text>
      <text x={862} y={715} font="sans" size="s" color="black">Reads activity via saved cursors<br />Delivers events in order</text>

      <rect id="opencode" x={1234} y={470} w={314} h={112} color="violet" fill="semi" dash="solid" size="s" />
      <text x={1249} y={482} font="sans" size="m" color="black"><b>OpenCode V2</b></text>
      <text x={1250} y={522} font="sans" size="s" color="black">Runs agents in Git worktrees<br />Agents report back via the CLI</text>

      <rect id="hook-commands" x={1234} y={664} w={314} h={108} color="orange" fill="semi" dash="solid" size="s" />
      <text x={1249} y={675} font="sans" size="m" color="black"><b>Hook commands</b></text>
      <text x={1250} y={715} font="sans" size="s" color="black">Event JSON on stdin<br />Receive the service’s GILIR_URL</text>

      {/* Client requests and command handling */}
      <arrow id="cli-http" start={{ x: 322, y: 326 }} end={{ x: 444, y: 326 }} color="blue" dash="solid" size="s" />
      <line x={0} y={0} points={[{ x: 322, y: 459 }, { x: 370, y: 459 }, { x: 370, y: 359 }]} color="blue" dash="solid" size="s" />
      <arrow id="web-http" start={{ x: 370, y: 359 }} end={{ x: 444, y: 359 }} color="blue" dash="solid" size="s" />
      <arrow id="http-commands" start={{ x: 736, y: 332 }} end={{ x: 846, y: 332 }} color="blue" dash="solid" size="s" />
      <line x={0} y={0} points={[{ x: 920, y: 386 }, { x: 920, y: 426 }, { x: 590, y: 426 }]} color="blue" dash="solid" size="s" />
      <arrow id="commands-store" start={{ x: 590, y: 426 }} end={{ x: 590, y: 470 }} color="blue" dash="solid" size="s" />

      {/* Runtime observation and durable state */}
      <arrow id="watcher-status" start={{ x: 1060, y: 470 }} end={{ x: 1060, y: 386 }} color="violet" dash="solid" size="s" />
      <text x={1069} y={411} font="sans" size="s" color="violet" text="snapshot" />
      <arrow id="watcher-store" start={{ x: 846, y: 512 }} end={{ x: 736, y: 512 }} color="violet" dash="solid" size="s" />
      <arrow id="watcher-opencode" start={{ x: 1148, y: 526 }} end={{ x: 1234, y: 526 }} color="violet" dash="solid" size="s" />
      <arrow id="store-sqlite" start={{ x: 590, y: 582 }} end={{ x: 590, y: 664 }} color="green" dash="solid" size="s" />
      <text x={600} y={606} font="sans" size="s" color="green" text="reads / writes" />
      <line x={0} y={0} points={[{ x: 846, y: 717 }, { x: 791, y: 717 }, { x: 791, y: 550 }]} color="orange" dash="solid" size="s" />
      <arrow id="hooks-store" start={{ x: 791, y: 550 }} end={{ x: 736, y: 550 }} color="orange" dash="solid" size="s" />
      <arrow id="hook-execution" start={{ x: 1148, y: 718 }} end={{ x: 1234, y: 718 }} color="orange" dash="solid" size="s" />

      <line x={0} y={0} points={[{ x: 52, y: 836 }, { x: 1548, y: 836 }]} color="grey" dash="solid" size="s" />
      <text x={48} y={858} font="mono" size="s" color="violet" text="DISPATCH FLOW" />
      <text x={48} y={898} font="sans" size="m" color="black" text="Reserve a ready task" />
      <text x={426} y={898} font="sans" size="m" color="black" text="Start a worktree session" />
      <text x={811} y={898} font="sans" size="m" color="black" text="Watch the session tree" />
      <text x={1196} y={898} font="sans" size="m" color="black" text="Agent marks ready for review" />
      <arrow start={{ x: 321, y: 919 }} end={{ x: 405, y: 919 }} color="violet" dash="solid" size="s" />
      <arrow start={{ x: 711, y: 919 }} end={{ x: 790, y: 919 }} color="violet" dash="solid" size="s" />
      <arrow start={{ x: 1094, y: 919 }} end={{ x: 1175, y: 919 }} color="violet" dash="solid" size="s" />
    </frame>
  );
}
