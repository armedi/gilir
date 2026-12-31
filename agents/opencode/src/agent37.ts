export interface CreateInstance {
  template: string
  type: "vm"
  region?: string
  name: string
  metadata: Record<string, string>
  resources: { cpu: number; memory: number; disk: number }
  /** Agent37 turns this off by default; boxes state it explicitly so a long job cannot be checkpointed. */
  auto_sleep?: boolean
}

export interface Instance {
  id: string
  status: string
  name?: string
  metadata?: Record<string, string>
  mount_path?: string
  resources?: CreateInstance["resources"]
}

export interface Template {
  status: string
  revision: number
  status_reason?: string
  /** Root disk in GB, when Agent37 reports it. */
  disk?: number
}

export interface SshKey {
  id: string
  fingerprint: string
}

// Don't propagate response bodies or transport exceptions: either can echo the Authorization header.
const errors = {
  invalid_api_key: "Invalid API key. Log in again with opencode auth login.",
  insufficient_balance: "Insufficient Agent37 balance.",
  no_balance: "Insufficient Agent37 balance.",
  instance_limit_reached: "Workspace instance limit reached.",
  workspace_memory_limit:
    "Workspace memory limit reached. If the box ran out of memory, raise the repository's memory setting with `gilir repo settings <repo-id> --memory <gb>`; otherwise free workspace memory or lower the repository's minimum.",
  memory_limit_reached:
    "Workspace memory limit reached. If the box ran out of memory, raise the repository's memory setting with `gilir repo settings <repo-id> --memory <gb>`; otherwise free workspace memory or lower the repository's minimum.",
  try_again: "Temporarily unavailable. Try again later.",
  no_capacity: "No capacity in this region. Try again later.",
  ssh_key_exists: "SSH key already registered.",
  idempotency_key_reused: "Create request conflicts with an earlier request.",
  not_found: "Resource not found.",
  request_failed: "Request failed.",
  invalid_response: "Invalid response.",
  network: "Connection failed or timed out.",
}

export class Agent37Error extends Error {
  constructor(readonly code: keyof typeof errors, readonly status?: number) {
    super(`Agent37${status ? ` (${status})` : ""}: ${errors[code]} [${code}]`)
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value)
}

function instance(value: unknown): Instance {
  if (!isRecord(value) || typeof value.id !== "string" || !/^[\w-]+$/.test(value.id) || typeof value.status !== "string") {
    throw new Agent37Error("invalid_response")
  }
  const { id, status, name, metadata, mount_path: mountPath, resources } = value
  return {
    id, status,
    name: typeof name === "string" ? name : undefined,
    metadata: isRecord(metadata) ? Object.fromEntries(Object.entries(metadata).filter(
      (entry): entry is [string, string] => typeof entry[1] === "string",
    )) : undefined,
    mount_path: typeof mountPath === "string" ? mountPath : undefined,
    resources: isRecord(resources) && typeof resources.cpu === "number" && typeof resources.memory === "number" &&
      typeof resources.disk === "number"
      ? { cpu: resources.cpu, memory: resources.memory, disk: resources.disk }
      : undefined,
  }
}

function sshKey(value: unknown): SshKey {
  if (!isRecord(value) || typeof value.id !== "string" || typeof value.fingerprint !== "string") {
    throw new Agent37Error("invalid_response")
  }
  return { id: value.id, fingerprint: value.fingerprint }
}

function templateDisk(value: Record<string, unknown>): number | undefined {
  const direct = [value.disk, value.min_disk, value.disk_gb, value.diskGB]
  for (const candidate of direct) if (typeof candidate === "number" && candidate > 0) return candidate
  for (const nested of [value.resources, value.spec, value.snapshot, value.template]) {
    if (isRecord(nested) && typeof nested.disk === "number" && nested.disk > 0) return nested.disk
  }
  const revisions = Array.isArray(value.revisions) ? value.revisions : []
  for (const revision of revisions) {
    if (isRecord(revision) && typeof revision.size_bytes === "number" && revision.size_bytes > 0) {
      return Math.ceil(revision.size_bytes / (1024 * 1024 * 1024))
    }
  }
  return undefined
}

function template(value: unknown): Template {
  if (!isRecord(value) || typeof value.status !== "string" || typeof value.revision !== "number") {
    throw new Agent37Error("invalid_response")
  }
  const disk = templateDisk(value)
  return {
    status: value.status,
    revision: value.revision,
    status_reason: typeof value.status_reason === "string" ? value.status_reason : undefined,
    ...(disk === undefined ? {} : { disk }),
  }
}

function list(value: unknown): unknown[] {
  if (!isRecord(value) || !Array.isArray(value.data)) throw new Agent37Error("invalid_response")
  return value.data
}

export function agent37(key: string, base = "https://api.agent37.com/v1") {
  async function request(method: string, path: string, body?: object, idempotency?: string): Promise<unknown> {
    let response: Response
    let text: string
    try {
      response = await fetch(`${base}/${path}`, {
        method,
        headers: {
          Authorization: `Bearer ${key}`,
          "Content-Type": "application/json",
          ...(idempotency && { "Idempotency-Key": idempotency }),
        },
        redirect: "error",
        body: body && JSON.stringify(body),
        signal: AbortSignal.timeout(30_000),
      })
      text = await response.text()
    } catch {
      throw new Agent37Error("network")
    }
    if (method === "DELETE" && (response.ok || response.status === 404)) return
    let data: unknown
    try {
      data = JSON.parse(text, (_, value) => typeof value === "string" ? value.replaceAll(key, "[redacted]") : value)
    } catch {
      throw new Agent37Error("invalid_response", response.status)
    }
    if (!response.ok) {
      const code = isRecord(data) && isRecord(data.error) && data.error.code
      throw new Agent37Error(
        typeof code === "string" && Object.hasOwn(errors, code) ? code as keyof typeof errors : "request_failed",
        response.status,
      )
    }
    return data
  }

  return {
    createInstance: async (body: CreateInstance, idempotency: string) =>
      instance(await request("POST", "instances", body, idempotency)),
    instance: async (id: string) => instance(await request("GET", `instances/${encodeURIComponent(id)}`)),
    instances: async () => list(await request("GET", "instances")).map(instance),
    deleteInstance: async (id: string) => { await request("DELETE", `instances/${encodeURIComponent(id)}`) },
    snapshot: async (id: string, name: string, description: string) =>
      template(await request("POST", `instances/${encodeURIComponent(id)}/snapshot`, { name, description })),
    template: async (name: string) => template(await request("GET", `templates/${encodeURIComponent(name)}`)),
    deleteTemplate: async (name: string) => { await request("DELETE", `templates/${encodeURIComponent(name)}`) },
    registerKey: async (publicKey: string, name: string) => {
      try {
        return sshKey(await request("POST", "ssh-keys", { public_key: publicKey, name }))
      } catch (error) {
        if (!(error instanceof Agent37Error && error.code === "ssh_key_exists")) throw error
      }
    },
    keys: async () => list(await request("GET", "ssh-keys")).map(sshKey),
    deleteKey: async (id: string) => { await request("DELETE", `ssh-keys/${encodeURIComponent(id)}`) },
  }
}

export type Agent37 = ReturnType<typeof agent37>
