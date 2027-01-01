/** One Agent37 VM shape, in the order Agent37 prices them. */
export interface VmShape {
  readonly cpu: number
  readonly memory: number
  readonly maxDisk: number
}

/** A chosen box shape: CPU, memory in GB and the whole-GB disk to request. */
export interface BoxShape {
  readonly cpu: number
  readonly memory: number
  readonly disk: number
}

export interface ShapeMinimums {
  readonly cpu: number
  readonly memory: number
  /** Minimum disk in whole GB. A fraction is rounded up. */
  readonly disk: number
}

export const DEFAULT_MINIMUMS: ShapeMinimums = { cpu: 4, memory: 8, disk: 20 }

// Cheapest to dearest. Only the first shape tops out below 100 GB.
const VM_SHAPES: readonly VmShape[] = [
  { cpu: 2, memory: 4, maxDisk: 60 },
  { cpu: 2, memory: 8, maxDisk: 100 },
  { cpu: 4, memory: 8, maxDisk: 100 },
  { cpu: 4, memory: 16, maxDisk: 100 },
  { cpu: 4, memory: 32, maxDisk: 100 },
  { cpu: 8, memory: 32, maxDisk: 100 },
  { cpu: 8, memory: 64, maxDisk: 100 },
]

export class ShapeError extends Error {
  constructor(message: string) {
    super(message)
    this.name = "ShapeError"
  }
}

const positive = (name: string, value: number): number => {
  if (!Number.isFinite(value) || value < 0) throw new RangeError(`${name} must be a non-negative number`)
  return value
}

function minimums(minimum: ShapeMinimums): { cpu: number; memory: number; disk: number } {
  const cpu = positive("cpu", minimum.cpu)
  const memory = positive("memory", minimum.memory)
  const disk = Math.ceil(positive("disk", minimum.disk))
  if (cpu <= 0) throw new RangeError("cpu must be greater than zero")
  if (memory <= 0) throw new RangeError("memory must be greater than zero")
  if (disk <= 0) throw new RangeError("disk must be greater than zero")
  return { cpu, memory, disk }
}

/**
 * Every shape that meets the minimums and the template's disk, cheapest first, with the disk to request.
 * The disk never shrinks below the template's. Throws when no shape is large enough.
 */
export function candidateShapes(minimum: ShapeMinimums, templateDisk = 0): readonly BoxShape[] {
  const wanted = minimums(minimum)
  const disk = Math.max(wanted.disk, Math.ceil(positive("templateDisk", templateDisk)))
  const fitting = VM_SHAPES.filter(
    (shape) => shape.cpu >= wanted.cpu && shape.memory >= wanted.memory && shape.maxDisk >= disk,
  )
  if (!fitting.length) {
    const largest = VM_SHAPES[VM_SHAPES.length - 1]
    throw new ShapeError(
      `No Agent37 VM shape meets ${wanted.cpu} CPU, ${wanted.memory} GB memory, ${disk} GB disk; the largest ` +
        `shape has ${largest.cpu} CPU, ${largest.memory} GB memory and ${largest.maxDisk} GB disk.`,
    )
  }
  return fitting.map((shape) => ({ cpu: shape.cpu, memory: shape.memory, disk }))
}
