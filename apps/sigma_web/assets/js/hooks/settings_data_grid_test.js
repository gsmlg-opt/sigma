import { expect, test } from "bun:test"
import { createElement as h, Fragment } from "react"
import { renderToStaticMarkup } from "react-dom/server"
import { SettingsDataGrid } from "./settings_data_grid.js"

function nameCell(renderer, row) {
  let cell
  SettingsDataGrid.renderGrid.call({
    el: { id: "settings" },
    grid: { columns: [{ key: "name", renderer }] },
    gridRoot: { render: (grid) => { cell = grid.props.columns[0].renderCell(row.name, row) } },
  })
  return cell
}

const row = { id: "local:examples", name: "Examples", diagnostics: [] }
const diagnostics = [
  { path: "skills/one/SKILL.md", field: "description", message: "Required field", plugin_name: "Example plugin" },
  { path: "skills/two/SKILL.md", message: "Expected <summary>" },
]

test("skills with diagnostics keep their preview and expose each diagnostic as text", () => {
  const html = renderToStaticMarkup(nameCell("skillName", { ...row, diagnostics }))
  expect(html).toContain('phx-click="preview_skill"')
  expect(html).toMatch(/<button[^>]*aria-label="[^"]*Examples[^"]*"[^>]*>/)
  expect(html).toContain('popover="auto"')
  const entries = Array.from(html.matchAll(/<li\b[^>]*>(.*?)<\/li>/gs), ([, entry]) => entry)
  expect(entries).toHaveLength(2)
  expect(entries[0]).toContain("Example plugin")
  expect(entries[0]).toContain("skills/one/SKILL.md")
  expect(entries[0]).toContain("description")
  expect(entries[0]).toContain("Required field")
  expect(entries[1]).toContain("skills/two/SKILL.md")
  expect(entries[1]).toContain("Expected &lt;summary&gt;")
})

test("a diagnostic-only skill has a readable name without a preview action", () => {
  const html = renderToStaticMarkup(nameCell("skillName", { ...row, diagnostic_only: true, diagnostics }))
  expect(html).toContain("Examples")
  expect(html).not.toContain('phx-click=')
  expect(html).toContain('popover="auto"')
})

test("warnings in different cells target their own details even for the same row identity", () => {
  const warningRow = { ...row, diagnostics }
  const html = renderToStaticMarkup(h(Fragment, null,
    nameCell("skillName", warningRow),
    nameCell("pluginName", warningRow),
  ))
  const targets = Array.from(html.matchAll(/popovertarget="([^"]+)"/gi), ([, id]) => id)
  expect(targets).toHaveLength(2)
  expect(new Set(targets).size).toBe(2)
  for (const id of targets) expect(html).toContain(`id="${id}"`)
})

test("healthy skills keep their preview and healthy plugins show only their name", () => {
  const skill = renderToStaticMarkup(nameCell("skillName", row))
  expect(skill).toContain('phx-click="preview_skill"')
  expect(skill).not.toContain("popover")
  const plugin = renderToStaticMarkup(nameCell("pluginName", row))
  expect(plugin).toContain("Examples")
  expect(plugin).not.toContain("<button")
})
