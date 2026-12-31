import { expect, test } from "bun:test"
import { agent37, Agent37Error } from "../src/agent37.ts"
import plugin from "../src/index.ts"
import { agent37Key } from "../src/login.ts"

const secret = "sk_test_secret"

test("setup offers a key login without reading credentials; calls follow the active connection", async () => {
  const integration = { id: "", name: "" }
  const methods: unknown[] = []
  const tools = new Map()
  const skills = new Map()
  let active = false
  let reads = 0
  const ctx: any = {
    integration: {
      transform: (edit: any) => edit({
        update: (id: string, update: any) => {
          integration.id = id
          update(integration)
        },
        method: { update: (method: unknown) => methods.push(method) },
      }),
      connection: {
        active: async (id: string) => {
          reads++
          if (active && id === "agent37") return { id: 42 }
        },
        resolve: async (connection: any) => connection.id === 42 && { type: "key", key: secret },
      },
    },
    skill: { transform: (edit: any) => edit({ add: (skill: any) => skills.set(skill.id, skill) }) },
    shell: { hook: () => {} },
    tool: { transform: (edit: any) => edit({ namespace() {}, add: (tool: any) => tools.set(tool.name, tool) }) },
    event: { async *subscribe() {} },
    storage: { scan: async () => ({ items: [] }) },
  }
  const stop = await plugin.setup(ctx)
  try {
    expect(integration).toEqual({ id: "agent37", name: "Agent37" })
    expect(methods).toMatchObject([{ integrationID: "agent37", method: { type: "key" } }])
    expect(tools.has("start_worker")).toBe(true)
    expect(reads).toBe(0)
    expect(skills.get("gilir:template").autoinvoke).toBe(false)
    const build = tools.get("build_template")
    expect(build.options).toMatchObject({ namespace: "gilir", codemode: true })
    await expect(build.execute({}, {})).rejects.toThrow("opencode auth login")
    await expect(build.execute({ key: "override" }, {})).rejects.toThrow("takes no options")
    active = true
    expect(await agent37Key(ctx)).toBe(secret)
  } finally {
    await stop?.()
  }
})

test("workspace SSH key registration is repeatable and deletion accepts already gone", async () => {
  const key = { id: "k1", fingerprint: "SHA256:example" }
  const requests: string[] = []
  using server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    fetch(req) {
      if (req.headers.get("Authorization") !== `Bearer ${secret}`) return new Response(null, { status: 401 })
      requests.push(`${req.method} ${new URL(req.url).pathname}`)
      if (req.method === "GET") return Response.json({ data: [key] })
      if (req.method === "DELETE") return new Response(null, { status: 404 })
      return Response.json({ error: { code: "ssh_key_exists" } }, { status: 409 })
    },
  })
  const api = agent37(secret, `${server.url}v1`)
  await api.registerKey("ssh-ed25519 example", "gilir")
  expect(await api.keys()).toEqual([key])
  await api.deleteKey(key.id)
  await api.deleteTemplate("old")
  expect(requests).toEqual(["POST /v1/ssh-keys", "GET /v1/ssh-keys", "DELETE /v1/ssh-keys/k1", "DELETE /v1/templates/old"])
})

for (const [status, code, hint] of [
  [401, "invalid_api_key", "opencode auth login"],
  [503, "no_capacity", "No capacity"],
  [409, "instance_limit_reached", "instance limit"],
] as const) {
  test(`Agent37 ${code} is actionable without exposing the key`, async () => {
    using server = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      fetch: () => Response.json({ error: { code, message: `echo ${secret}` } }, { status }),
    })
    const error = await agent37(secret, `${server.url}v1`).instances().catch((error) => error)
    expect(error).toBeInstanceOf(Agent37Error)
    expect(error.code).toBe(code)
    expect(error.message).toContain(hint)
    expect(Bun.inspect(error)).not.toContain(secret)
  })
}
