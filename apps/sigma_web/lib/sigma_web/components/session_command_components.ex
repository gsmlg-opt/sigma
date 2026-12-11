defmodule Sigma.Web.SessionCommandComponents do
  @moduledoc false

  use Sigma.Web, :html

  attr(:open?, :boolean, default: false)
  attr(:provider_id, :string, default: nil)
  attr(:model_id, :string, default: nil)
  attr(:model_unavailable, :boolean, default: false)
  attr(:effort_setting, :map, default: nil)
  attr(:context_token_count, :integer, default: nil)
  attr(:context_limit, :integer, default: nil)
  attr(:context_window, :map, default: nil)
  attr(:context_trace, :list, default: [])
  attr(:context_diagnostics, :list, default: [])
  attr(:mcp_server_ids, :list, default: [])
  attr(:plugin_count, :integer, default: 0)
  attr(:workdir, :string, required: true)
  attr(:effective_cwd, :string, required: true)
  attr(:diff_summary, :map, default: nil)
  attr(:subagents, :map, default: %{})
  attr(:subagents_available, :boolean, default: false)
  attr(:worktree_lifecycle, :map, default: nil)
  attr(:session_id, :string, required: true)

  def status_drawer(assigns) do
    effort_value =
      case assigns.effort_setting do
        %{value: v} when is_binary(v) and v != "" -> v
        _ -> "Default / unavailable"
      end

    budget_label =
      cond do
        is_integer(assigns.context_token_count) and is_integer(assigns.context_limit) and
            assigns.context_limit > 0 ->
          pct = Float.round(assigns.context_token_count * 100 / assigns.context_limit, 1)
          "#{assigns.context_token_count} / #{assigns.context_limit} tokens (#{pct}%)"

        is_integer(assigns.context_limit) and assigns.context_limit > 0 ->
          "Unknown usage · limit #{assigns.context_limit} tokens"

        true ->
          "Unknown"
      end

    branch = get_in(assigns.diff_summary || %{}, [:branch])

    is_worktree =
      (is_map(assigns.diff_summary) and assigns.diff_summary[:is_worktree] == true) or
        assigns.effective_cwd != assigns.workdir

    assigns =
      assigns
      |> assign(:effort_value, effort_value)
      |> assign(:budget_label, budget_label)
      |> assign(:branch, branch)
      |> assign(:is_worktree, is_worktree)

    ~H"""
    <div :if={@open?} id="session-status-overlay" class="fixed inset-0 z-50 flex justify-end" phx-window-keydown="command_drawer_keydown">
      <button type="button" phx-click="close_command_overlays" aria-label="Close session status" class="fixed inset-0 bg-scrim/45" />
      <aside
        id="session-status-drawer"
        role="dialog"
        aria-modal="true"
        aria-label="Session status"
        class="relative z-10 flex h-full w-full max-w-xl flex-col border-l border-outline-variant bg-surface text-on-surface shadow-2xl"
      >
        <header class="flex items-center justify-between gap-2 border-b border-outline-variant bg-surface-container-low px-4 py-3">
          <div class="flex items-center gap-2">
            <.dm_mdi name="information-outline" class="h-4 w-4 text-primary" />
            <h2 class="text-sm font-semibold">Session status</h2>
          </div>
          <.dm_btn id="status-close-btn" type="button" phx-click="close_command_overlays" variant="ghost" size="sm" aria-label="Close session status">
            <.dm_mdi name="close" class="h-4 w-4" />
          </.dm_btn>
        </header>

        <div class="flex-1 space-y-4 overflow-y-auto p-4 text-xs">
          <section class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
            <h3 class="mb-2 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">Model & Reasoning</h3>
            <dl class="grid grid-cols-[8rem_minmax(0,1fr)] gap-y-2">
              <dt class="text-on-surface-variant">Provider</dt>
              <dd id="status-provider" class="font-mono">{@provider_id || "None"}</dd>
              <dt class="text-on-surface-variant">Model</dt>
              <dd id="status-model" class="font-mono">
                <%= if @model_unavailable do %>
                  <span class="text-error">Unavailable ({@model_id || "none"})</span>
                <% else %>
                  {@model_id || "None"}
                <% end %>
              </dd>
              <dt class="text-on-surface-variant">Reasoning effort</dt>
              <dd id="status-effort" class="font-mono">{@effort_value}</dd>
              <dt class="text-on-surface-variant">Context budget</dt>
              <dd id="status-context-budget" class="font-mono">{@budget_label}</dd>
              <dt class="text-on-surface-variant">Context window</dt>
              <dd id="status-context-window" class="font-mono">
                <%= if is_map(@context_window) do %>
                  Window #{@context_window[:window] || @context_window["window"]}
                <% else %>
                  Window #1
                <% end %>
              </dd>
            </dl>
          </section>

          <section class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
            <h3 class="mb-2 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">Workspace & Connections</h3>
            <dl class="grid grid-cols-[8rem_minmax(0,1fr)] gap-y-2">
              <dt class="text-on-surface-variant">Session ID</dt>
              <dd id="status-session-id" class="break-all font-mono">{@session_id}</dd>
              <dt class="text-on-surface-variant">Execution cwd</dt>
              <dd id="status-cwd" class="break-all font-mono">{@effective_cwd}</dd>
              <dt class="text-on-surface-variant">Branch / worktree</dt>
              <dd id="status-branch" class="font-mono">
                {@branch || "Not a Git repo"}{if @is_worktree, do: " (worktree)", else: ""}
              </dd>
              <dt class="text-on-surface-variant">MCP servers</dt>
              <dd id="status-mcp">{length(@mcp_server_ids)} configured</dd>
            </dl>
          </section>

          <section
            :if={is_map(@worktree_lifecycle)}
            id="status-worktree-lifecycle"
            class="rounded-lg border border-outline-variant bg-surface-container-low p-3 space-y-2"
          >
            <div class="flex items-center justify-between gap-2">
              <h3 class="text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
                Worktree & Archive
              </h3>
              <.dm_badge :if={@worktree_lifecycle.archived?} variant="secondary" size="sm">
                Archived
              </.dm_badge>
            </div>
            <dl class="grid grid-cols-[8rem_minmax(0,1fr)] gap-y-1.5">
              <dt class="text-on-surface-variant">Origin</dt>
              <dd id="status-worktree-origin">{@worktree_lifecycle.origin_label}</dd>
              <dt class="text-on-surface-variant">Working tree</dt>
              <dd id="status-worktree-clean">
                {cond do
                  not @worktree_lifecycle.exists -> "Directory missing"
                  @worktree_lifecycle.clean == true -> "Clean"
                  @worktree_lifecycle.clean == false -> "Uncommitted changes"
                  true -> "Unknown"
                end}
              </dd>
              <dt :if={@worktree_lifecycle.upstream} class="text-on-surface-variant">Upstream</dt>
              <dd :if={@worktree_lifecycle.upstream} id="status-worktree-upstream" class="font-mono">
                ↑{@worktree_lifecycle.ahead || 0} ↓{@worktree_lifecycle.behind || 0} · {@worktree_lifecycle.upstream}
              </dd>
              <dt :if={is_map(@worktree_lifecycle.worktree_cleanup)} class="text-on-surface-variant">
                Last cleanup
              </dt>
              <dd :if={is_map(@worktree_lifecycle.worktree_cleanup)} id="status-worktree-cleanup">
                {@worktree_lifecycle.worktree_cleanup["status"]}
                <span :if={@worktree_lifecycle.worktree_cleanup["message"]}>
                  · {@worktree_lifecycle.worktree_cleanup["message"]}
                </span>
              </dd>
            </dl>
            <div class="flex flex-wrap items-center gap-2 pt-1">
              <.dm_btn
                :if={not @worktree_lifecycle.archived?}
                id="status-archive-session-btn"
                type="button"
                phx-click="archive_current_session"
                variant="outline"
                size="sm"
              >
                Archive session
              </.dm_btn>
              <.dm_btn
                :if={
                  (@worktree_lifecycle.is_worktree and @worktree_lifecycle.exists and
                     get_in(@worktree_lifecycle.worktree_cleanup || %{}, ["status"]) != "removed") or
                    get_in(@worktree_lifecycle.worktree_cleanup || %{}, ["status"]) in ["removing", "recovery_required"]
                }
                id="status-cleanup-worktree-btn"
                type="button"
                phx-click="cleanup_current_worktree"
                variant="outline"
                size="sm"
              >
                Clean up worktree
              </.dm_btn>
            </div>
          </section>

          <section class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
            <h3 class="mb-2 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
              Context Rules (AGENTS.md) · {length(@context_trace)} active
            </h3>
            <p :if={@context_trace == []} class="text-on-surface-variant">No project context rule files loaded.</p>
            <ul :if={@context_trace != []} id="status-context-rules" class="space-y-1 font-mono">
              <li :for={entry <- @context_trace} class="truncate">
                {entry[:path] || entry["path"] || inspect(entry)}
              </li>
            </ul>
            <p :if={@context_diagnostics != []} class="mt-2 text-warning">
              {length(@context_diagnostics)} diagnostic(s) detected.
            </p>
          </section>

          <section id="status-sigma-extensions" class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
            <div class="mb-2 flex items-center gap-2">
              <h3 class="text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">Sigma Extensions</h3>
              <.dm_badge size="sm" variant="secondary">Sigma</.dm_badge>
            </div>
            <dl class="grid grid-cols-[8rem_minmax(0,1fr)] gap-y-2">
              <dt class="text-on-surface-variant">Active plugins</dt>
              <dd>{@plugin_count || "Unknown"}</dd>
              <dt class="text-on-surface-variant">Subagents</dt>
              <dd>
                <%= if @subagents_available do %>
                  {@subagents.counts.created} created · {@subagents.counts.executing} executing
                <% else %>
                  Unavailable
                <% end %>
              </dd>
              <dt class="text-on-surface-variant">History & Notes</dt>
              <dd>Sigma local storage</dd>
            </dl>
          </section>
        </div>
      </aside>
    </div>
    """
  end

  attr(:open?, :boolean, default: false)
  attr(:terminal_catalog, :map, required: true)
  attr(:subagents, :map, default: %{})
  attr(:subagents_available, :boolean, default: false)

  def ps_drawer(assigns) do
    terminals = Map.get(assigns.terminal_catalog, :terminals, [])
    subagent_items = get_in(assigns.subagents || %{}, [:items]) || []

    assigns =
      assigns
      |> assign(:terminals, terminals)
      |> assign(:subagent_items, subagent_items)

    ~H"""
    <div :if={@open?} id="session-ps-overlay" class="fixed inset-0 z-50 flex justify-end" phx-window-keydown="command_drawer_keydown">
      <button type="button" phx-click="close_command_overlays" aria-label="Close background processes" class="fixed inset-0 bg-scrim/45" />
      <aside
        id="session-ps-drawer"
        role="dialog"
        aria-modal="true"
        aria-label="Background commands and terminals"
        class="relative z-10 flex h-full w-full max-w-xl flex-col border-l border-outline-variant bg-surface text-on-surface shadow-2xl"
      >
        <header class="flex items-center justify-between gap-2 border-b border-outline-variant bg-surface-container-low px-4 py-3">
          <div class="flex items-center gap-2">
            <.dm_mdi name="console-line" class="h-4 w-4 text-primary" />
            <h2 class="text-sm font-semibold">Background terminals & processes</h2>
          </div>
          <div class="flex items-center gap-1.5">
            <.dm_btn type="button" phx-click="terminal_open" variant="ghost" size="xs">
              Open Terminal Dock
            </.dm_btn>
            <.dm_btn id="ps-close-btn" type="button" phx-click="close_command_overlays" variant="ghost" size="sm" aria-label="Close processes drawer">
              <.dm_mdi name="close" class="h-4 w-4" />
            </.dm_btn>
          </div>
        </header>

        <div class="flex-1 space-y-4 overflow-y-auto p-4 text-xs">
          <section id="ps-terminals-section" class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
            <h3 class="mb-2 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
              Session Terminals ({length(@terminals)})
            </h3>
            <p :if={@terminals == []} id="ps-no-terminals" class="text-on-surface-variant">
              No active background terminals or command sessions.
            </p>
            <ul :if={@terminals != []} class="space-y-2">
              <li :for={term <- @terminals} class="flex items-center justify-between gap-2 rounded border border-outline-variant bg-surface p-2 font-mono">
                <span class="truncate">{term[:name] || term["name"] || term[:id] || term["id"]}</span>
                <.dm_badge size="sm">{term[:status] || term["status"] || "unknown"}</.dm_badge>
              </li>
            </ul>
          </section>

          <section id="ps-sigma-extensions" class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
            <div class="mb-2 flex items-center gap-2">
              <h3 class="text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
                Sigma Extensions · Code Mode & Subagents
              </h3>
              <.dm_badge size="sm" variant="secondary">Sigma</.dm_badge>
            </div>
            <p class="mb-2 text-on-surface-variant">
              Code Mode cells (`exec`/`wait`) run inside the active turn's QuickBEAM runtime.
            </p>
            <div class="mt-2">
              <p class="font-semibold">Managed Subagents</p>
              <p :if={not @subagents_available} class="mt-1 text-on-surface-variant">Subagents unavailable in this session.</p>
              <p :if={@subagents_available and @subagent_items == []} class="mt-1 text-on-surface-variant">
                No managed subagents running ({@subagents.counts.created} created · {@subagents.counts.executing} executing).
              </p>
              <ul :if={@subagents_available and @subagent_items != []} class="mt-1 space-y-1">
                <li :for={sub <- @subagent_items} class="flex items-center justify-between gap-2 rounded border border-outline-variant bg-surface p-2 font-mono">
                  <span class="truncate">{sub[:agent_path] || sub[:id] || "subagent"}</span>
                  <.dm_badge size="sm">{sub[:status] || "unknown"}</.dm_badge>
                </li>
              </ul>
            </div>
          </section>
        </div>
      </aside>
    </div>
    """
  end

  attr(:open?, :boolean, default: false)
  attr(:model_options, :list, default: [])
  attr(:current_model_value, :string, default: nil)
  attr(:disabled?, :boolean, default: false)

  def model_picker_modal(assigns) do
    ~H"""
    <.dm_modal :if={@open?} id="session-model-picker-modal" phx-hook="ModalHook">
      <:title>Select model</:title>
      <:body>
        <form id="command-model-form" phx-submit="command_select_model" class="space-y-4">
          <p :if={@model_options == []} class="text-sm text-on-surface-variant">
            No models are configured. Visit <.link navigate={~p"/settings/models"} class="text-primary underline">Models settings</.link>.
          </p>
          <div :if={@model_options != []} class="space-y-2">
            <label for="command-model-select" class="block text-xs font-medium text-on-surface-variant">
              Configured model
            </label>
            <select
              id="command-model-select"
              name="model"
              disabled={@disabled?}
              class="w-full rounded-md border border-outline-variant bg-surface px-3 py-2 text-sm text-on-surface focus:border-primary focus:outline-none"
            >
              <option
                :for={opt <- @model_options}
                value={opt.value}
                selected={opt.value == @current_model_value}
              >
                {opt.label}
              </option>
            </select>
            <p class="text-xs text-on-surface-variant">
              Applies to subsequent turns and synchronizes with the composer bar and /status.
            </p>
          </div>
          <div class="flex justify-end gap-2">
            <.dm_btn type="button" phx-click="close_command_overlays" variant="ghost">Cancel</.dm_btn>
            <.dm_btn :if={@model_options != []} id="command-model-apply-btn" type="submit" variant="primary" disabled={@disabled?}>
              Apply model
            </.dm_btn>
          </div>
        </form>
      </:body>
    </.dm_modal>
    """
  end

  attr(:open?, :boolean, default: false)
  attr(:effort_setting, :map, default: nil)
  attr(:disabled?, :boolean, default: false)

  def effort_picker_modal(assigns) do
    choices = get_in(assigns.effort_setting || %{}, [:choices]) || []
    current = get_in(assigns.effort_setting || %{}, [:value]) || ""

    assigns =
      assigns
      |> assign(:choices, choices)
      |> assign(:current, current)

    ~H"""
    <.dm_modal :if={@open?} id="session-effort-picker-modal" phx-hook="ModalHook">
      <:title>
        <div class="flex items-center gap-2">
          <span>Reasoning effort</span>
          <.dm_badge size="sm" variant="secondary">Sigma shortcut</.dm_badge>
        </div>
      </:title>
      <:body>
        <form id="command-effort-form" phx-submit="command_select_effort" class="space-y-4">
          <p :if={@choices == []} id="command-effort-unavailable" class="text-sm text-on-surface-variant">
            Reasoning effort selection is not available for the current model.
          </p>
          <div :if={@choices != []} class="space-y-2">
            <label for="command-effort-select" class="block text-xs font-medium text-on-surface-variant">
              Effort level
            </label>
            <select
              id="command-effort-select"
              name="effort"
              disabled={@disabled?}
              class="w-full rounded-md border border-outline-variant bg-surface px-3 py-2 text-sm text-on-surface focus:border-primary focus:outline-none"
            >
              <option
                :for={choice <- @choices}
                value={choice.value}
                selected={choice.value == @current}
              >
                {choice.label}
              </option>
            </select>
            <p class="text-xs text-on-surface-variant">
              Applies to subsequent turns and synchronizes with the composer bar and /status.
            </p>
          </div>
          <div class="flex justify-end gap-2">
            <.dm_btn type="button" phx-click="close_command_overlays" variant="ghost">Cancel</.dm_btn>
            <.dm_btn :if={@choices != []} id="command-effort-apply-btn" type="submit" variant="primary" disabled={@disabled?}>
              Apply effort
            </.dm_btn>
          </div>
        </form>
      </:body>
    </.dm_modal>
    """
  end
end
