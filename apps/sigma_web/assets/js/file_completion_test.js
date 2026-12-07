import { expect, test } from "bun:test"
import {
  extractFileQuery,
  formatFileCompletionItems,
  formatFileReference,
  insertFileCandidate
} from "./file_completion.js"

test("extracts @file query at start or after whitespace, ignoring emails and slash commands", () => {
  expect(extractFileQuery("@app")).toEqual({ query: "app", start: 0, end: 4 })
  expect(extractFileQuery("Check @lib/foo")).toEqual({ query: "lib/foo", start: 6, end: 14 })
  expect(extractFileQuery('Check @"docs/设计 规范')).toEqual({ query: "docs/设计 规范", start: 6, end: 18 })
  expect(extractFileQuery("email user@example.com")).toBeNull()
  expect(extractFileQuery("/review @foo")).toBeNull()
})

test("inserts explicit relative path preserving spaces and Unicode", () => {
  expect(formatFileReference("lib/sigma/app.ex")).toBe("@lib/sigma/app.ex")
  expect(formatFileReference("docs/my notes/设计 规范.md")).toBe('@"docs/my notes/设计 规范.md"')

  expect(insertFileCandidate("Inspect @doc", { path: "docs/my notes/设计 规范.md" })).toBe(
    'Inspect @"docs/my notes/设计 规范.md" '
  )
  expect(insertFileCandidate("Inspect @cfg", { path: "apps/a/config.ex" })).toBe(
    "Inspect @apps/a/config.ex "
  )
})

test("distinguishes duplicate filenames in different directories", () => {
  const items = formatFileCompletionItems([
    { path: "apps/alpha/config.ex", name: "config.ex", dir: "apps/alpha" },
    { path: "apps/beta/config.ex", name: "config.ex", dir: "apps/beta" },
    { path: "README.md", name: "README.md", dir: "" }
  ])

  expect(items.map((item) => item.label)).toEqual([
    "apps/alpha/config.ex",
    "apps/beta/config.ex",
    "README.md"
  ])
  expect(items[0].description).toBe("apps/alpha")
  expect(items[1].description).toBe("apps/beta")
  expect(items[2].description).toBe("README.md")
})
