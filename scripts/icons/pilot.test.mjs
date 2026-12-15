import test from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { renderToStaticMarkup } from "react-dom/server"
import { resolveIcon } from "@duskmoon-dev/icons/registry"
import { originalIconUse } from "../../apps/sigma_web/assets/js/hooks/original_icon_use.mjs"

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..")
const read = path => readFileSync(resolve(root, path), "utf8")
const definitions = [
  ["message", "apps/sigma_web/lib/sigma_web/live/session_live.ex", 5],
  ["settings-grid", "apps/sigma_web/lib/sigma_web/live/settings_live.ex", 3],
]
for (const [prefix, file, count] of definitions) {
  test(prefix + " definitions keep stable IDs and resolve to original geometry", () => {
    const source = read(file)
    const defs = [...source.matchAll(/<defs>([\s\S]*?)<\/defs>/g)].map(match => match[1]).find(block => block.includes(prefix + "-icon-"))
    assert.ok(defs)
    assert.ok(defs.includes("<.dm_icon"))
    assert.ok(!defs.includes("dm_mdi"))
    const entries = [...defs.matchAll(/\{"([^"]+)", "([^"]+)"\}/g)]
    assert.equal(entries.length, count)
    for (const [, id, name] of entries) {
      const reference = resolveIcon(name)
      assert.ok(reference, name)
      assert.deepEqual(reference.icon.viewBox, [0, 0, 24, 24])
      assert.equal(reference.icon.variants[reference.variant].style.stroke, "currentColor")
      assert.equal(reference.icon.variants[reference.variant].style.fill, "none")
      const rendered = renderToStaticMarkup(originalIconUse(prefix + "-icon-" + id, 20))
      assert.ok(rendered.includes('href="#' + prefix + "-icon-" + id + '"'))
      assert.match(rendered, /viewBox="0 0 24 24"/)
      assert.match(rendered, /fill="none"/)
      assert.match(rendered, /stroke="currentColor"/)
      assert.match(rendered, /stroke-width="2"/)
      assert.match(rendered, /aria-hidden="true"/)
    }
  })
}
test("both consumers use the shared outline use contract", () => {
  assert.ok(read("apps/sigma_web/assets/js/hooks/session_chat.js").includes("originalIconUse(`message-icon-${actionIcons[action]}`, 20)"))
  assert.ok(read("apps/sigma_web/assets/js/hooks/settings_data_grid.js").includes("return originalIconUse(id)"))
})
