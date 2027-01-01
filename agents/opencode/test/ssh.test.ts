import { afterEach, expect, test } from "bun:test"
import { chmod, mkdir, mkdtemp, rm } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { ssh } from "../src/ssh.ts"

const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup()
})

test("the SSH helper returns command output from the remote shell", async () => {
  const root = await mkdtemp(join(tmpdir(), "gilir-ssh-test-"))
  cleanups.push(() => rm(root, { recursive: true, force: true }))
  const bin = join(root, "bin")
  await mkdir(bin)
  const oldPath = process.env.PATH
  await Bun.write(join(bin, "ssh"), "#!/bin/sh\nprintf 'remote-output\\n'\n")
  await chmod(join(bin, "ssh"), 0o700)
  process.env.PATH = `${bin}:${oldPath}`
  cleanups.push(() => { process.env.PATH = oldPath })
  const remote = ssh("abc123", join(root, "id"), "sk_test_secret")
  expect(await remote("git -C /work status --porcelain", 5000)).toBe("remote-output\n")
})
