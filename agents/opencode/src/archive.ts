import { execFile } from "node:child_process"
import { copyFile, lstat, mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { basename, dirname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"
import { parse, type ParseError } from "jsonc-parser"

const execFileAsync = promisify(execFile)
const pluginRoot = fileURLToPath(new URL("../", import.meta.url))

function isGilir(entry: unknown, directory: string): boolean {
  if (Array.isArray(entry)) return isGilir(entry[0], directory)
  if (entry && typeof entry === "object" && "package" in entry) return isGilir(entry.package, directory)
  if (typeof entry !== "string") return false
  const path = entry.startsWith("file://") ? fileURLToPath(entry) : entry
  return /(^|[/:])opencode-gilir(?:@|\/|$)/.test(path) ||
    resolve(directory, path) === resolve(pluginRoot) || resolve(directory, path) === join(pluginRoot, "src/index.ts")
}

function isExcluded(name: string): boolean {
  return /^(\.env|\.git$|node_modules$|opencode-gilir\b|opencode\.db\b|(?:auth|credentials?|login)(?:[.-]|$))/i.test(name)
}

function addedPlugins(entry: unknown, directory: string): string {
  if (Array.isArray(entry)) return addedPlugins(entry[0], directory)
  if (entry && typeof entry === "object" && "package" in entry) return addedPlugins(entry.package, directory)
  if (typeof entry !== "string") return ""
  const path = entry.startsWith("file://") ? fileURLToPath(entry) : entry
  if (isGilir(entry, directory)) return ""
  // Directives, built-in IDs and local paths are not packages OpenCode can install.
  if (
    entry.startsWith("-") || entry === "*" || entry.endsWith(".*") || entry.startsWith("opencode.") ||
    entry.startsWith("./") || entry.startsWith("../") || entry.startsWith("/") || entry.startsWith("~/") ||
    entry.startsWith("file://")
  ) return ""
  return path
}

async function stage(source: string, target: string, config = false, plugins: string[] = []): Promise<void> {
  if (isExcluded(basename(source))) return
  const info = await lstat(source).catch((error) => {
    if (error.code !== "ENOENT") throw error
  })
  if (config && info?.isDirectory()) throw new Error(`Expected an OpenCode config file: ${source}`)
  if (info?.isDirectory()) {
    for (const name of await readdir(source)) await stage(join(source, name), join(target, name), false, plugins)
  } else if (info?.isFile()) {
    await mkdir(dirname(target), { recursive: true })
    if (!config) return copyFile(source, target)
    const errors: ParseError[] = []
    const data = parse(await readFile(source, "utf8"), errors, { allowTrailingComma: true })
    if (errors.length || !data || typeof data !== "object" || Array.isArray(data)) {
      throw new Error(`Invalid OpenCode configuration: ${source}`)
    }
    for (const field of ["plugins", "plugin"]) {
      if (!(field in data)) continue
      if (!Array.isArray(data[field])) throw new Error(`Expected a ${field} array in ${source}`)
      for (const entry of data[field]) {
        const plugin = addedPlugins(entry, dirname(source))
        if (plugin && !plugins.includes(plugin)) plugins.push(plugin)
      }
      data[field] = data[field].filter((entry: unknown) => !isGilir(entry, dirname(source)))
    }
    await writeFile(target, JSON.stringify(data))
  }
  // Never follow symlinks into the login store or other private directories.
}

export interface SetupArchive {
  archive: Buffer
  /** Package plugins declared in the copied configuration, for `opencode plugin add`. */
  plugins: string[]
}

/** A small allowlist, rooted at the VM user's home. Never archive the OpenCode data directory. */
export async function setupArchive(home: string, configDir: string, configFile?: string): Promise<SetupArchive> {
  const staging = await mkdtemp(join(tmpdir(), "gilir-setup-"))
  try {
    const plugins: string[] = []
    const config = join(staging, ".config/opencode")
    if (configFile) {
      await stage(configFile, join(config, "opencode.json"), true, plugins)
    } else {
      for (const name of ["opencode.json", "opencode.jsonc"]) {
        await stage(join(configDir, name), join(config, name), true, plugins)
      }
    }
    for (const name of ["AGENTS.md", "agents", "commands", "skills", "plugins", "tools"]) {
      await stage(join(configDir, name), join(config, name))
    }
    await stage(join(home, ".agents/skills"), join(staging, ".agents/skills"))
    const flags = process.platform === "darwin" ? ["--no-xattrs"] : []
    const { stdout } = await execFileAsync("tar", [...flags, "-czf", "-", "-C", staging, "."], {
      encoding: "buffer", timeout: 60_000, maxBuffer: 64 * 1024 * 1024,
      env: { PATH: process.env.PATH, COPYFILE_DISABLE: "1" },
    })
    return { archive: stdout, plugins }
  } finally {
    await rm(staging, { recursive: true, force: true })
  }
}
