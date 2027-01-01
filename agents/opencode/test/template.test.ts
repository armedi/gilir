import { afterEach, expect, spyOn, test } from "bun:test"
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { gunzipSync } from "node:zlib"
import { buildTemplate } from "../src/template.ts"

const secret = "sk_test_build_secret"
const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0)) await cleanup()
})

async function fixture(failure?: "install" | "create" | "unknown" | "snapshot" | "delete" | "both" | "capacity") {
  const home = await mkdtemp(join(tmpdir(), "gilir-build-"))
  cleanups.push(() => rm(home, { recursive: true, force: true }))
  await mkdir(join(home, ".agents/skills/demo"), { recursive: true })
  await writeFile(join(home, ".agents/skills/demo/SKILL.md"), "skill content")
  await writeFile(join(home, ".agents/skills/demo/.env"), secret)
  const config = join(home, "custom.jsonc")
  await writeFile(config, '{"plugins":["example", "opencode-gilir"]}')
  const requests: string[] = []
  const deleted: string[] = []
  const commands: string[] = []
  const vm = { id: "abc123def4", status: "starting" }
  let create: any
  let snapshot: any
  let idempotency: string | null = null
  let archive: Buffer | undefined
  let polls = 0
  let probes = 0
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname
      requests.push(`${req.method} ${path}`)
      if (req.headers.get("Authorization") !== `Bearer ${secret}`) return new Response(null, { status: 401 })
      if (path === "/v1/ssh-keys" && req.method === "POST") {
        const { public_key: publicKey } = await req.json() as any
        if (!publicKey.startsWith("ssh-ed25519 ")) return new Response(null, { status: 400 })
        return Response.json({ id: "key", fingerprint: "SHA256:example" })
      }
      if (path === "/v1/instances" && req.method === "POST") {
        create = await req.json()
        idempotency = req.headers.get("Idempotency-Key")
        if (failure === "create" || failure === "unknown") return new Response('{"id":') // reply truncated
        if (failure === "capacity") {
          return Response.json({ error: { code: "no_capacity", message: secret } }, { status: 503 })
        }
        return Response.json(vm)
      }
      if (path === "/v1/instances") {
        return Response.json({ data: [
          { ...create, ...vm, id: "other", name: "another-build", metadata: { ...create.metadata, build: "another" } },
          ...(failure === "unknown" ? [] : [{ ...create, ...vm }]),
        ] })
      }
      if (req.method === "DELETE") {
        const id = path.split("/").pop()
        if (failure === "delete" || failure === "both") {
          return Response.json({ error: { code: "try_again", message: secret } }, { status: 503 })
        }
        deleted.push(id!)
        return Response.json({ id, deleted: true })
      }
      if (path === `/v1/instances/${vm.id}`) return Response.json({ ...vm, status: "running" })
      if (path === `/v1/instances/${vm.id}/snapshot` && req.method === "POST") {
        snapshot = await req.json()
        return Response.json({ status: "saving", revision: 3 })
      }
      if (path === `/v1/templates/${snapshot?.name}`) {
        polls++
        if (failure === "snapshot") return Response.json({ status: "failed", revision: 3, status_reason: `disk full ${secret}` })
        if (polls === 1) return Response.json({ status: "ready", revision: 2 })
        return Response.json({ status: polls === 2 ? "saving" : "ready", revision: 3 })
      }
      return new Response(null, { status: 404 })
    },
  })
  cleanups.push(() => server.stop(true))
  const build = (agent37?: object) => {
    const ctx: any = {
      options: { agent37 },
      integration: { connection: {
        active: async () => ({ id: 1 }),
        resolve: async () => ({ type: "key", key: secret }),
      } },
    }
    return buildTemplate(ctx, {
      baseURL: `${server.url}v1`, env: { HOME: home, OPENCODE_CONFIG: config },
      version: "2.7.0", pollMs: 0,
      ssh: (id) => async (command, timeout, input) => {
        if (id !== vm.id || !(timeout > 0 && Number.isFinite(timeout))) throw new Error("Invalid SSH invocation")
        commands.push(command)
        if (command === "true" && ++probes === 1) throw new Error("SSH not listening yet")
        if ((failure === "install" || failure === "both") && command.includes("apt-get")) throw new Error("apt failed")
        if (input) archive = input
      },
    })
  }
  return {
    build, requests, commands, deleted,
    result: () => ({ create, idempotency, snapshot, probes, polls, archive }),
  }
}

test("build_template waits for SSH and the new revision, uploads filtered setup and deletes the VM", async () => {
  const logs: unknown[] = []
  using log = spyOn(console, "log").mockImplementation((...args) => { logs.push(args) })
  using warn = spyOn(console, "warn").mockImplementation((...args) => { logs.push(args) })
  using error = spyOn(console, "error").mockImplementation((...args) => { logs.push(args) })
  const f = await fixture()
  const summary = await f.build({ template: "team-vm", region: "us-east" })
  const { create, idempotency, snapshot, probes, polls, archive } = f.result()
  expect(create).toMatchObject({
    template: "agent37-ubuntu", type: "vm", region: "us-east", resources: { cpu: 2, memory: 4, disk: 20 },
    metadata: { gilir: "template-build", template: "team-vm" },
  })
  expect(idempotency).toBeTruthy()
  expect(probes).toBe(2)
  const commands = f.commands.join("\n")
  for (const tool of [
    "git", "openssh-client", "jq", "nodejs", "bun.sh/install", "--version 2.7.0",
    "opencode plugin add 'example'", "claude.ai/install.sh", "--standalone",
  ]) {
    expect(commands).toContain(tool)
  }
  expect(commands).not.toContain("opencode-gilir")
  const contents = gunzipSync(archive!).toString()
  expect(contents).toContain("skill content")
  expect(contents).toContain('"plugins":["example"]')
  expect(contents).not.toContain("opencode-gilir")
  expect(snapshot.name).toBe("team-vm")
  expect(polls).toBe(3)
  expect(f.deleted).toEqual(["abc123def4"])
  expect(summary).toMatch(/team-vm revision 3 ready.*deleted/)
  expect([summary, commands, contents, JSON.stringify({ logs, create, snapshot })].join("")).not.toContain(secret)
})

test("install failure surfaces and cleans up without publishing", async () => {
  const f = await fixture("install")
  await expect(f.build()).rejects.toThrow("apt failed")
  expect(f.result().create).not.toHaveProperty("region")
  expect(f.result().create.metadata.template).toBe("gilir-box")
  expect(f.result().snapshot).toBeUndefined()
  expect(f.deleted).toEqual(["abc123def4"])
})

test("lost create reply only reaps this build, leaving concurrent builds alone", async () => {
  const f = await fixture("create")
  await expect(f.build()).rejects.toThrow("invalid_response")
  expect(f.requests).toContain("GET /v1/instances")
  expect(f.deleted).toEqual(["abc123def4"])
  expect(f.commands).toEqual([])
})

test("an unconfirmed allocation gives the user the exact VM name to check", async () => {
  const f = await fixture("unknown")
  const error = await f.build().catch((e) => e)
  expect(error.message).toContain(`Check Agent37 for ${f.result().create.name}`)
  expect(f.deleted).toEqual([])
})

test("cleanup failure preserves the original install problem and identifies the billable VM", async () => {
  const f = await fixture("both")
  await expect(f.build()).rejects.toThrow(/apt failed.*Could not delete.*abc123def4/)
})

for (const [failure, message] of [
  ["capacity", "No capacity"],
  ["snapshot", "disk full"],
  ["delete", "Could not delete Agent37 build VM abc123def4"],
] as const) {
  test(`${failure} failure reports the problem without leaking credentials or claiming success`, async () => {
    const f = await fixture(failure)
    const error = await f.build().catch((e) => e)
    expect(error.message).toContain(message)
    expect(Bun.inspect(error)).not.toContain(secret)
    if (failure === "snapshot") expect(f.deleted).toEqual(["abc123def4"])
    if (failure === "capacity") expect(f.commands).toEqual([])
  })
}
