import { afterEach, expect, test } from "bun:test"
import { execFile } from "node:child_process"
import { mkdir, mkdtemp, readFile, rm, stat, symlink, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { promisify } from "node:util"
import { setupArchive } from "../src/archive.ts"
import { ssh, sshIdentity } from "../src/ssh.ts"

const homes: string[] = []
async function temporaryHome() {
  const home = await mkdtemp(join(tmpdir(), "gilir's home-"))
  homes.push(home)
  return home
}
afterEach(async () => {
  for (const home of homes.splice(0)) await rm(home, { recursive: true, force: true })
})

test("concurrent builders share one private identity, and only the SSH tunnel receives the key", async () => {
  const home = await temporaryHome()
  const directory = join(home, "keys")
  const [first, second] = await Promise.all([sshIdentity(directory), sshIdentity(directory)])
  expect(first.publicKey).toMatch(/^ssh-ed25519 /)
  expect(second).toEqual(first)
  expect((await stat(directory)).mode & 0o777).toBe(0o700)
  for (const path of [first.path, `${first.path}.pub`]) expect((await stat(path)).mode & 0o777).toBe(0o600)

  // Exercise OpenSSH's actual ProxyCommand expansion, including paths with spaces and apostrophes.
  const bin = join(home, "fake.mjs")
  const secret = "sk_test_tunnel"
  await writeFile(bin, `
    import { writeFileSync } from "node:fs"
    writeFileSync(new URL("trace", import.meta.url), JSON.stringify({
      args: process.argv.slice(2), received: process.env.AGENT37_API_KEY === "${secret}"
    }))
    console.error("proxy rejected", process.env.AGENT37_API_KEY)
    process.exit(1)
  `)
  const wrapper = join(home, "ssh")
  await writeFile(wrapper, `#!/bin/sh
    printf '%s\\n' "$@" > "$0.args"
    env > "$0.env"
    exec "${Bun.which("ssh")}" "$@"
  `, { mode: 0o700 })
  const path = process.env.PATH
  process.env.PATH = `${home}:${path}`
  try {
    const error = await ssh("abc123def4", first.path, secret, bin)("true", 3000).catch((e) => e)
    expect(error.message).toContain("proxy rejected")
    expect(Bun.inspect(error)).not.toContain(secret)
  } finally {
    process.env.PATH = path
  }
  const args = await readFile(`${wrapper}.args`, "utf8")
  expect(args).toContain(`-F\n/dev/null\n-i\n${first.path}`)
  expect(args).not.toContain(secret)
  expect(await readFile(`${wrapper}.env`, "utf8")).not.toContain(secret)
  expect(JSON.parse(await readFile(join(home, "trace"), "utf8"))).toEqual({
    args: ["tunnel", "abc123def4.agent37.app"], received: true,
  })
  expect(process.env.AGENT37_API_KEY).not.toBe(secret)
})

test("the actual tarball keeps user settings and skills, excluding credentials, dependencies and Gilir", async () => {
  const home = await temporaryHome()
  const config = join(home, ".config/opencode")
  const skill = join(home, ".agents/skills/demo")
  await mkdir(join(skill, "node_modules/lib"), { recursive: true })
  await mkdir(join(config, "plugins/opencode-gilir"), { recursive: true })
  await mkdir(join(home, ".local/share/opencode"), { recursive: true })
  await writeFile(join(config, "opencode.jsonc"), `{
    // Keep unrelated plugins.
    "plugins": ["example", "opencode-gilir@latest", {"package":"opencode-gilir","options":{"agent37":{}}},],
    "plugin": [["opencode-gilir",{}], "other"],
    "model": "local/model",
  }`)
  await writeFile(join(skill, "SKILL.md"), "Hello")
  await writeFile(join(config, "plugins/example.ts"), "example")
  for (const path of [
    join(config, "auth.json"), join(config, "plugins/opencode-gilir/index.ts"),
    join(home, ".local/share/opencode/opencode.db"), join(skill, "credentials.json"),
    join(skill, ".env"), join(skill, ".env.example"), join(skill, "node_modules/lib/secret"), join(skill, "opencode.db-wal"),
  ]) await writeFile(path, "secret")
  await symlink(join(config, "auth.json"), join(skill, "link"))
  const { archive, plugins } = await setupArchive(home, config)
  expect(plugins).toEqual(["example", "other"])
  const tar = join(home, "setup.tar.gz")
  await writeFile(tar, archive)
  const execFileAsync = promisify(execFile)
  const files = (await execFileAsync("tar", ["-tzf", tar])).stdout.split("\n").filter((p) => p && !p.endsWith("/"))
  expect(files.sort()).toEqual([
    "./.agents/skills/demo/SKILL.md", "./.config/opencode/opencode.jsonc", "./.config/opencode/plugins/example.ts",
  ])
  const settings = await execFileAsync("tar", ["-xOzf", tar, "./.config/opencode/opencode.jsonc"])
  expect(JSON.parse(settings.stdout)).toEqual({ plugins: ["example"], plugin: ["other"], model: "local/model" })
})
