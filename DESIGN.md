# Sigma UI design

## Icons

Use original [Duskmoon icons](https://duskmoon-dev.github.io/design/icons/) with
canonical `ui:*` IDs for controls and [`brand:*` IDs](https://duskmoon-dev.github.io/design/brands/)
for product identities. Use `<.dm_icon>` in HEEx. Chat and DataGrid controls reuse
the page's SVG definitions. Request missing artwork in
[duskmoon-dev/design](https://github.com/duskmoon-dev/design/issues) and use a
labeled Duskmoon alternative until the original ships.

The app bar uses the `mono` variant of `brand:sigma` to inherit the theme color.
Both favicons use its `small` variant on a white tile for contrast on dark tabs.
Keep the SVG and ICO in sync when the mark changes.

## DataGrid actions

- The pinned **Actions** column contains **icon buttons only**. Use compact, square DuskMoon ghost buttons. Do not put text buttons or switches in the column.
- Give each button a descriptive `aria-label` and `title`. Hide the decorative SVG from assistive technology. Name the action, not the current state, and make group actions explicit.
- Show the current state in **Status**. Enable (`ui:check-circle`), Disable (`ui:close-circle`) and Use global (`ui:globe`) open a confirmation dialog. Cancel and Escape leave the setting unchanged.
- Keep selection checkboxes in the selection column. Bulk actions outside the grid and confirmation dialogs can use text labels.

Use `SettingsDataGrid.action_column/1` and the shared `actionButton` renderer in
`apps/sigma_web/assets/js/hooks/settings_data_grid.js`. Render
`<SettingsDataGrid.action_icons />` once per page, even when multiple grids share it.
