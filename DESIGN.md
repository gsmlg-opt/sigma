# Sigma UI design

## DataGrid actions

- The pinned **Actions** column contains **icon buttons only**. Use compact, square DuskMoon ghost buttons. Do not put text buttons or switches in the column.
- Give each button a descriptive `aria-label` and `title`. Hide the decorative SVG from assistive technology. Name the action, not the current state, and make group actions explicit.
- Show the current state in **Status**. Enable (`check-circle-outline`), Disable (`close-circle-outline`) and Use global (`earth`) open a confirmation dialog. Cancel and Escape leave the setting unchanged.
- Keep selection checkboxes in the selection column. Bulk actions outside the grid and confirmation dialogs can use text labels.

Use `SettingsDataGrid.action_column/1` and the shared `actionButton` renderer in
`apps/sigma_web/assets/js/hooks/settings_data_grid.js`. Render
`<SettingsDataGrid.action_icons />` once per page, even when multiple grids share it.
