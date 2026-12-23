import { expect, test } from "bun:test"
import { createElement as h, Fragment } from "react"
import { renderToStaticMarkup } from "react-dom/server"
import { SettingsDataGrid } from "./settings_data_grid.js"

function gridCell(renderer, row) {
  let cell
  const key = renderer.endsWith("Actions") ? "actions" : "name"
  SettingsDataGrid.renderGrid.call({
    el: { id: "settings" },
    grid: { columns: [{ key, renderer }] },
    gridRoot: { render: (grid) => { cell = grid.props.columns[0].renderCell(row[key], row) } },
  })
  return cell
}

const row = { id: "local:examples", name: "Examples", diagnostics: [] }
const diagnostics = [
  { path: "skills/one/SKILL.md", field: "description", message: "Required field", plugin_name: "Example plugin" },
  { path: "skills/two/SKILL.md", message: "Expected <summary>" },
]

test("every Actions column uses only labeled icon buttons", () => {
  const cases = [
    ["credentialActions", {}, ["pencil-outline", "delete-outline"]],
    ["mcpActions", {}, ["pencil-outline", "delete-outline"]],
    ["mcpActions", { from_plugin: true }, ["check-circle-outline"]],
    ["marketplaceActions", { url: "https://example.org" }, ["check-circle-outline", "pencil-outline", "delete-outline"]],
    ["marketplaceActions", { url: "https://example.org", builtin: true }, ["check-circle-outline", "pencil-outline"]],
    ["pluginActions", { upgrade: true }, ["check-circle-outline", "download"]],
    ["skillActions", { selectable: true, overridden: true, enabled: "Enabled" }, ["close-circle-outline", "earth"]],
  ]

  for (const [renderer, props, icons] of cases) {
    const html = renderToStaticMarkup(gridCell(renderer, {
      ...row, enabled: "Disabled", target: 5, confirm_target: 7, ...props,
    }))
    const buttons = [...html.matchAll(/<button\b([^>]*)>(.*?)<\/button>/gs)]
    expect(buttons).toHaveLength(icons.length)
    expect(html.replace(/<[^>]+>/g, "").trim()).toBe("")
    buttons.forEach(([, attributes, body], index) => {
      expect(attributes).toContain("btn-square")
      expect(attributes).toMatch(/aria-label="[^"]+"/)
      expect(attributes).toMatch(/title="[^"]+"/)
      expect(body).toMatch(/<svg\b[^>]*aria-hidden="true"/)
      expect(body).toContain(`href="#settings-grid-icon-${icons[index]}"`)
    })
  }
})

test("status actions request confirmation from the grid instead of toggling inline", () => {
  for (const renderer of ["skillActions", "pluginActions", "marketplaceActions", "mcpActions"]) {
    const html = renderToStaticMarkup(gridCell(renderer, {
      ...row, enabled: "Disabled", selectable: true, from_plugin: true, target: 5, confirm_target: 7,
    }))
    expect(html).not.toContain('role="switch"')
    expect(html).not.toContain("<input")
    expect(html).toContain('aria-haspopup="dialog"')
    expect(html).toContain('phx-click="request_status"')
    expect(html).toContain('phx-target="7"')
    expect(html).toContain('phx-value-id="local:examples"')
    expect(html).toContain('phx-value-enabled="true"')
    expect(html).toContain('aria-label="Enable Examples"')
    expect(html).toContain('title="Enable Examples"')
  }
})

test("overridden project skills offer a separate return to global settings", () => {
  const html = renderToStaticMarkup(gridCell("skillActions", {
    ...row, enabled: "Enabled", selectable: true, overridden: true, confirm_target: 7,
  }))
  expect(html).toContain('phx-value-enabled="false"')
  expect(html).toContain('aria-label="Disable Examples"')
  expect(html).toContain('phx-value-enabled="inherit"')
  expect(html).toContain('aria-label="Use global settings for Examples"')
  expect(renderToStaticMarkup(gridCell("skillActions", { ...row, selectable: false }))).toBe("")
})

test("plugin actions distinguish grouped MCP activation from unavailable actions", () => {
  const html = renderToStaticMarkup(gridCell("mcpActions", {
    ...row, enabled: "Disabled", from_plugin: true, server_count: 2, plugin_name: "Atlas", confirm_target: 7,
  }))
  expect(html).toContain('aria-label="Enable all 2 servers from Atlas"')
  expect(html).toContain('title="Enable all 2 servers from Atlas"')
  const busy = renderToStaticMarkup(gridCell("pluginActions", { ...row, busy: true, confirm_target: 7 }))
  expect(busy).toContain('disabled=""')
  expect(renderToStaticMarkup(gridCell("mcpActions", row))).not.toContain("request_status")
})

test("skills with diagnostics keep their preview and expose each diagnostic as text", () => {
  const html = renderToStaticMarkup(gridCell("skillName", { ...row, diagnostics }))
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
  const html = renderToStaticMarkup(gridCell("skillName", { ...row, diagnostic_only: true, diagnostics }))
  expect(html).toContain("Examples")
  expect(html).not.toContain('phx-click=')
  expect(html).toContain('popover="auto"')
})

test("warnings in different cells target their own details even for the same row identity", () => {
  const warningRow = { ...row, diagnostics }
  const html = renderToStaticMarkup(h(Fragment, null,
    gridCell("skillName", warningRow),
    gridCell("pluginName", warningRow),
  ))
  const targets = Array.from(html.matchAll(/popovertarget="([^"]+)"/gi), ([, id]) => id)
  expect(targets).toHaveLength(2)
  expect(new Set(targets).size).toBe(2)
  for (const id of targets) expect(html).toContain(`id="${id}"`)
})

test("healthy skills keep their preview and healthy plugins show only their name", () => {
  const skill = renderToStaticMarkup(gridCell("skillName", row))
  expect(skill).toContain('phx-click="preview_skill"')
  expect(skill).not.toContain("popover")
  const plugin = renderToStaticMarkup(gridCell("pluginName", row))
  expect(plugin).toContain("Examples")
  expect(plugin).not.toContain("<button")
})
