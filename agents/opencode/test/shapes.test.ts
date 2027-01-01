import { expect, test } from "bun:test"
import { candidateShapes, DEFAULT_MINIMUMS, ShapeError } from "../src/shapes.ts"

test("default minimums pick 4 CPU, 8 GB memory and 20 GB disk", () => {
  expect(candidateShapes(DEFAULT_MINIMUMS)[0]).toEqual({ cpu: 4, memory: 8, disk: 20 })
})

test("each minimum alone moves to the cheapest shape that fits it", () => {
  expect(candidateShapes({ ...DEFAULT_MINIMUMS, cpu: 2 })[0]).toEqual({ cpu: 2, memory: 8, disk: 20 })
  expect(candidateShapes({ ...DEFAULT_MINIMUMS, cpu: 8 })[0]).toEqual({ cpu: 8, memory: 32, disk: 20 })
  expect(candidateShapes({ ...DEFAULT_MINIMUMS, memory: 4 })[0]).toEqual({ cpu: 4, memory: 8, disk: 20 })
  expect(candidateShapes({ ...DEFAULT_MINIMUMS, memory: 64 })[0]).toEqual({ cpu: 8, memory: 64, disk: 20 })
  expect(candidateShapes({ ...DEFAULT_MINIMUMS, disk: 61 })[0]).toEqual({ cpu: 4, memory: 8, disk: 61 })
  expect(candidateShapes({ cpu: 2, memory: 4, disk: 20 })[0]).toEqual({ cpu: 2, memory: 4, disk: 20 })
})

test("the disk never shrinks below the template's disk", () => {
  expect(candidateShapes({ cpu: 2, memory: 4, disk: 10 }, 40)[0]).toEqual({ cpu: 2, memory: 4, disk: 40 })
  expect(candidateShapes({ cpu: 2, memory: 4, disk: 80 }, 40)[0]).toEqual({ cpu: 2, memory: 8, disk: 80 })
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
  expect(() => candidateShapes({ cpu: 9, memory: 8, disk: 20 })).toThrow(/largest shape has 8 CPU, 64 GB memory and 100 GB disk/)
  expect(() => candidateShapes({ cpu: 4, memory: 65, disk: 20 })).toThrow(ShapeError)
  expect(() => candidateShapes({ cpu: 4, memory: 8, disk: 101 })).toThrow(/100 GB disk/)
  expect(() => candidateShapes({ cpu: 4, memory: 8, disk: 20 }, 101)).toThrow(/100 GB disk/)
})
