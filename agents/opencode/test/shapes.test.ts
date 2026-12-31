import { expect, test } from "bun:test"
import { candidateShapes, chooseShape, DEFAULT_MINIMUMS, ShapeError, VM_SHAPES } from "../src/shapes.ts"

test("default minimums pick 4 CPU, 8 GB memory and 20 GB disk", () => {
  expect(chooseShape()).toEqual({ cpu: 4, memory: 8, disk: 20 })
  expect(chooseShape(DEFAULT_MINIMUMS)).toEqual({ cpu: 4, memory: 8, disk: 20 })
})

test("each minimum alone moves to the cheapest shape that fits it", () => {
  expect(chooseShape({ ...DEFAULT_MINIMUMS, cpu: 2 })).toEqual({ cpu: 2, memory: 8, disk: 20 })
  expect(chooseShape({ ...DEFAULT_MINIMUMS, cpu: 8 })).toEqual({ cpu: 8, memory: 32, disk: 20 })
  expect(chooseShape({ ...DEFAULT_MINIMUMS, memory: 4 })).toEqual({ cpu: 4, memory: 8, disk: 20 })
  expect(chooseShape({ ...DEFAULT_MINIMUMS, memory: 64 })).toEqual({ cpu: 8, memory: 64, disk: 20 })
  expect(chooseShape({ ...DEFAULT_MINIMUMS, disk: 61 })).toEqual({ cpu: 4, memory: 8, disk: 61 })
  expect(chooseShape({ cpu: 2, memory: 4, disk: 20 })).toEqual({ cpu: 2, memory: 4, disk: 20 })
})

test("a sold-out shape is skipped for a larger one, never a smaller one", () => {
  expect(chooseShape(DEFAULT_MINIMUMS, { soldOut: ["4/8"] })).toEqual({ cpu: 4, memory: 16, disk: 20 })
  expect(chooseShape(DEFAULT_MINIMUMS, { soldOut: ["4/8", "4/16"] })).toEqual({ cpu: 4, memory: 32, disk: 20 })
  expect(chooseShape({ cpu: 2, memory: 8, disk: 20 }, { soldOut: ["2/8"] })).toEqual({ cpu: 4, memory: 8, disk: 20 })
})

test("the disk never shrinks below the template's disk", () => {
  expect(chooseShape({ cpu: 2, memory: 4, disk: 10 }, { templateDisk: 40 })).toEqual({ cpu: 2, memory: 4, disk: 40 })
  expect(chooseShape({ cpu: 2, memory: 4, disk: 80 }, { templateDisk: 40 })).toEqual({ cpu: 2, memory: 8, disk: 80 })
  expect(candidateShapes({ cpu: 2, memory: 4, disk: 61 }, 20).map((shape) => `${shape.cpu}/${shape.memory}`)).toEqual([
    "2/8",
    "4/8",
    "4/16",
    "4/32",
    "8/32",
    "8/64",
  ])
})

test("a request above the largest shape names the limit", () => {
  expect(() => chooseShape({ cpu: 9, memory: 8, disk: 20 })).toThrow(/largest shape has 8 CPU, 64 GB memory and 100 GB disk/)
  expect(() => chooseShape({ cpu: 4, memory: 65, disk: 20 })).toThrow(ShapeError)
  expect(() => chooseShape({ cpu: 4, memory: 8, disk: 101 })).toThrow(/100 GB disk/)
  expect(() => chooseShape({ cpu: 4, memory: 8, disk: 20 }, { templateDisk: 101 })).toThrow(/100 GB disk/)
  const error = (() => {
    try {
      chooseShape({ cpu: 4, memory: 8, disk: 20 }, { soldOut: VM_SHAPES.map((shape) => `${shape.cpu}/${shape.memory}`) })
    } catch (error) {
      return error
    }
  })() as ShapeError
  expect(error).toBeInstanceOf(ShapeError)
  expect(error.reason).toBe("sold_out")
  expect(error.message).toContain("sold out")
})
