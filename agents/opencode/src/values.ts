export const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)

export const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""

export function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error)
}
