import { cloneElement, createElement as h, Fragment, useId } from "react"
import { createRoot } from "react-dom/client"
import { Button } from "@duskmoon-dev/components/button"
import { createDuskmoonDataGrid } from "duskmoon_phoenix/react-data-grid"

function rowButton(id, label, event, values, style = "btn btn-xs btn-outline") {
  return h("button", {
    id,
    type: "button",
    className: style,
    title: label,
    "phx-click": event,
    ...values,
  }, label)
}

function actionButton(icon, label, attributes) {
  return h(Button, {
    type: "button",
    size: "xs",
    shape: "square",
    appearance: "ghost",
    className: "p-0",
    title: label,
    "aria-label": label,
    ...attributes,
  }, gridIcon(icon))
}

function rowActions(...buttons) {
  return h("div", { className: "data-grid-row-actions" }, ...buttons)
}

function editDeleteActions(row, prefix, edit, remove) {
  const action = (name, label, event, icon, color) => actionButton(icon, label, {
    id: `${prefix}-${name}-${row.id}`,
    color,
    "phx-click": event,
    "phx-value-id": row.id,
  })

  return rowActions(
    action("edit", "Edit", edit, "pencil-outline"),
    action("delete", "Delete", remove, "delete-outline", "error"),
  )
}

function gridIcon(name) {
  return h("svg", { width: 16, height: 16, viewBox: "0 0 24 24", "aria-hidden": true },
    h("use", { href: `#settings-grid-icon-${name}` }))
}

function selectionCheckbox(selected, label, attributes) {
  return h("input", {
    type: "checkbox",
    className: "checkbox checkbox-sm",
    checked: selected,
    readOnly: true,
    "aria-label": label,
    "phx-value-selected": String(!selected),
    ...attributes,
  })
}

function skillSelection(selected, row) {
  if (!row.selectable) return null

  return selectionCheckbox(selected, `Select ${row.name}`, {
    "phx-click": "toggle_skill_selection",
    "phx-value-source-id": row.source_id,
    "phx-value-skill-id": row.skill_id,
  })
}

function pluginSelection(selected, row) {
  return selectionCheckbox(selected, `Select ${row.name} from ${row.marketplace}`, {
    disabled: !row.selectable,
    "phx-click": "toggle_plugin_selection",
    "phx-target": String(row.target),
    "phx-value-id": row.id,
  })
}

function selectMatchingRows({ id, event, target, checked, disabled, indeterminate, label }) {
  return h("input", {
    id,
    type: "checkbox",
    className: "checkbox checkbox-sm checkbox-primary",
    checked,
    disabled,
    readOnly: true,
    ref: (input) => { if (input) input.indeterminate = indeterminate },
    "aria-label": label || "Select all matches",
    "phx-click": event,
    "phx-target": target == null ? undefined : String(target),
    "phx-value-selected": String(!checked),
  })
}

function mountGrid(element) {
  const root = createRoot(element)

  return {
    render(grid) {
      const { columns } = grid.props
      if (!columns?.some((column) => column.selectionHeader)) {
        root.render(grid)
        return
      }

      root.render(cloneElement(grid, {
        columns: columns.map((column) => column.selectionHeader
          ? { ...column, renderHeader: () => selectMatchingRows(column.selectionHeader) }
          : column),
      }))
    },
    unmount: () => root.unmount(),
  }
}

function statusButton(row, inherit = false) {
  const enabled = row.enabled !== "Enabled"
  const [action, icon] = inherit
    ? ["Use global settings for", "earth"]
    : enabled ? ["Enable", "check-circle-outline"] : ["Disable", "close-circle-outline"]
  const subject = row.server_count > 1
    ? `all ${row.server_count} servers from ${row.plugin_name}`
    : row.marketplace ? `${row.name} from ${row.marketplace}` : row.name || row.url

  return actionButton(icon, `${action} ${subject}`, {
    disabled: row.busy,
    "aria-haspopup": "dialog",
    "phx-click": "request_status",
    "phx-target": String(row.confirm_target),
    "phx-value-id": row.id,
    "phx-value-enabled": inherit ? "inherit" : String(enabled),
  })
}

function skillActions(_, row) {
  if (!row.selectable) return null
  return rowActions(statusButton(row), row.overridden && statusButton(row, true))
}

function pluginActions(_, row) {
  const upgrade = row.upgrade && actionButton("download", "Install latest release", {
    disabled: row.busy,
    "phx-click": "install_plugin_release",
    "phx-target": String(row.target),
    "phx-value-id": row.id,
  })
  return rowActions(statusButton(row), upgrade)
}

function sourceBadge(value, row) {
  return h("span", {
    className: row.from_plugin ? "badge badge-sm badge-secondary" : "badge badge-sm badge-ghost",
  }, value)
}

function marketplaceOrigin(value, row) {
  return h("span", {
    className: row.builtin ? "badge badge-sm badge-primary" : "badge badge-sm badge-ghost",
  }, value)
}

function marketplaceActions(_, row) {
  const editButton = actionButton("pencil-outline", `Configure credential for ${row.url}`, {
    id: `marketplace-edit-${row.id}`,
    "phx-click": "edit_marketplace",
    "phx-target": String(row.target),
    "phx-value-id": row.id,
  })

  const deleteButton = !row.builtin && actionButton("delete-outline", "Delete marketplace", {
    id: `marketplace-delete-${row.id}`,
    color: "error",
    "phx-click": "delete_marketplace",
    "phx-target": String(row.target),
    "phx-value-id": row.id,
  })

  return rowActions(statusButton(row), editButton, deleteButton)
}

function mcpActions(_, row) {
  if (row.from_plugin) {
    return rowActions(statusButton(row))
  }

  return editDeleteActions(row, "mcp-server", "edit_mcp_server", "confirm_delete_mcp_server")
}

function DiagnosticsButton({ name, diagnostics }) {
  const id = useId()
  const label = `Show diagnostics for ${name}`

  return h(Fragment, null,
    h(Button, {
      type: "button",
      appearance: "ghost",
      size: "xs",
      shape: "square",
      color: "warning",
      className: "shrink-0 p-0",
      title: label,
      "aria-label": label,
      popoverTarget: id,
      onClick: (event) => event.stopPropagation(),
    }, h("svg", {
      width: 16, height: 16, viewBox: "0 0 24 24", fill: "none", stroke: "currentColor",
      strokeWidth: 2, strokeLinejoin: "round", strokeLinecap: "round", "aria-hidden": true,
    }, h("path", { d: "M12 3 22 21H2z M12 9v5 M12 17v.1" }))),
    h("div", {
      id,
      popover: "auto",
      className: "popover popover-bottom popover-start settings-grid-diagnostics",
      onClick: (event) => event.stopPropagation(),
    }, h("ul", { className: "popover-body space-y-3" },
      diagnostics.map(({ plugin_name, path, field, message }, index) =>
        h("li", { key: index },
          plugin_name && h("div", { className: "font-medium" }, plugin_name),
          path && h("code", { className: "text-xs" }, path),
          field && h("div", { className: "text-xs" }, "Field ", h("code", null, field)),
          h("div", null, message),
        )),
    )),
  )
}

function nameWithDiagnostics(row, content) {
  if (!row.diagnostics?.length) return content
  return h("div", { className: "flex items-center gap-1" },
    content, h(DiagnosticsButton, { name: row.name, diagnostics: row.diagnostics }),
  )
}

function skillName(value, row) {
  const name = row.diagnostic_only ? value : rowButton(
    `skill-name-${row.id}`,
    value,
    "preview_skill",
    { "phx-value-key": row.id },
    "cursor-pointer text-left font-medium text-primary hover:underline focus-visible:outline",
  )
  return nameWithDiagnostics(row, name)
}

function skillDescription(value, row) {
  if (!value) return null

  const id = `skill-description-${row.id}`
  const anchor = `--${id}`

  return h(Fragment, null,
    h("button", {
      type: "button",
      className: "block w-full truncate text-left cursor-help",
      interestfor: id,
      "aria-details": id,
      style: { anchorName: anchor },
      onClick: (event) => {
        const popover = event.currentTarget.nextElementSibling
        if (!popover.matches(":popover-open")) popover.showPopover()
      },
    }, value),
    h("div", {
      id,
      popover: "auto",
      className: "popover popover-bottom skill-grid-description",
      style: { positionAnchor: anchor },
    }, h("div", { className: "popover-body" }, value)),
  )
}

export const SettingsDataGrid = createDuskmoonDataGrid({
  mountRoot: mountGrid,
  actionIcons: { plus: gridIcon("plus") },
  renderers: {
    code: (value) => h("code", { className: "break-all text-xs" }, value),
    credentialActions: (_, row) => editDeleteActions(row, "credential", "edit_credential", "confirm_delete_credential"),
    mcpActions,
    sourceBadge,
    marketplaceOrigin,
    marketplaceActions,
    skillSelection,
    pluginSelection,
    skillActions,
    pluginActions,
    skillDescription,
    skillName,
    pluginName: (value, row) => nameWithDiagnostics(row, value),
  },
})
