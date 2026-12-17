import { createElement as h } from "react"

// The referenced definitions are emitted by Phoenix dm_icon. Preserve their
// stable IDs while using the original catalog's 24-unit outline contract.
export function originalIconUse(id, size = 16) {
  return h("svg", {
    width: size,
    height: size,
    viewBox: "0 0 24 24",
    fill: "none",
    stroke: "currentColor",
    strokeWidth: 2,
    strokeLinecap: "round",
    strokeLinejoin: "round",
    "aria-hidden": true,
    focusable: "false",
  }, h("use", { href: `#${id}` }))
}
