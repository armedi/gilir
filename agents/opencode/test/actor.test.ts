import { expect, test } from "bun:test"
import { withActor } from "../src/actor.ts"

// A function named gilir stands in for the binary and prints the actor it would see.
const GILIR = 'gilir() { echo "${GILIR_ACTOR:-user}"; }; '

function actor(command: string, env: Record<string, string>) {
  const run = Bun.spawnSync(["bash", "-c", withActor(GILIR + command, "/bin/bash")], {
    env: { PATH: process.env.PATH!, ...env },
  })
  return run.stdout.toString().trim()
}

test("an agent's write carries its session, over an actor inherited from the server", () => {
  expect(actor("gilir", { OPENCODE_SESSION_ID: "ses_1", GILIR_ACTOR: "someone" })).toBe("agent:ses_1")
})

test("an actor set in the command wins", () => {
  expect(actor("GILIR_ACTOR=me gilir", { OPENCODE_SESSION_ID: "ses_1" })).toBe("me")
})

test("a command typed by the user keeps the default actor", () => {
  expect(actor("gilir", {})).toBe("user")
})

test("ash, the default shell on Alpine, carries the session too", () => {
  expect(withActor("gilir list", "/bin/ash")).toContain("GILIR_ACTOR=")
})

test("other commands and shells without POSIX syntax are left alone", () => {
  expect(withActor("git status", "/bin/bash")).toBe("git status")
  expect(withActor("gilir list", "/usr/bin/fish")).toBe("gilir list")
})
