defmodule Sigma.Web.SessionDiffComponents do
  @moduledoc false

  use Sigma.Web, :html

  attr(:summary, :map, default: nil)
  attr(:open?, :boolean, default: false)
  attr(:loading?, :boolean, default: false)

  def diff_trigger(assigns) do
    unique_count = get_in(assigns.summary || %{}, [:counts, :unique_files]) || 0
    branch = get_in(assigns.summary || %{}, [:branch])
    is_worktree = get_in(assigns.summary || %{}, [:is_worktree]) == true

    assigns =
      assigns
      |> assign(:unique_count, unique_count)
      |> assign(:branch, branch)
      |> assign(:is_worktree, is_worktree)

    ~H"""
    <span class="sigma-diff-trigger inline-flex items-center">
      <.dm_btn
        id="session-diff-open-btn"
        type="button"
        phx-click="open_diff_drawer"
        variant="ghost"
        size="sm"
        aria-label="Open workspace diff"
        aria-expanded={to_string(@open?)}
        aria-controls="session-diff-drawer"
        class="inline-flex items-center gap-1.5"
      >
        <.dm_icon name="ui:file-diff" class="h-4 w-4" />
        <span class="text-xs font-medium">Diff</span>
        <span
          :if={is_binary(@branch) and @branch != ""}
          class="hidden max-w-28 truncate font-mono text-[11px] text-on-surface-variant md:inline"
          title={if(@is_worktree, do: "Worktree · #{@branch}", else: @branch)}
        >
          {@branch}
        </span>
        <span
          :if={@unique_count > 0}
          id="session-diff-count-badge"
          class="sigma-diff-count-badge"
          aria-label={"#{@unique_count} changed files"}
        >
          {@unique_count}
        </span>
      </.dm_btn>
    </span>
    """
  end

  attr(:open?, :boolean, default: false)
  attr(:mode, :string, default: "workspace")
  attr(:summary, :map, default: nil)
  attr(:summary_loading?, :boolean, default: false)
  attr(:scope, :string, default: "all")
  attr(:selected_file, :map, default: nil)
  attr(:patch, :map, default: nil)
  attr(:patch_loading?, :boolean, default: false)
  attr(:turn_diffs, :list, default: [])
  attr(:selected_turn_id, :string, default: nil)
  attr(:workdir, :string, required: true)
  attr(:effective_cwd, :string, required: true)

  def diff_drawer(assigns) do
    summary = assigns.summary

    is_worktree =
      (is_map(summary) and summary[:is_worktree] == true) or
        assigns.effective_cwd != assigns.workdir

    selected_turn =
      Enum.find(assigns.turn_diffs, &(&1["turn_id"] == assigns.selected_turn_id)) ||
        List.last(assigns.turn_diffs)

    assigns =
      assigns
      |> assign(:is_worktree, is_worktree)
      |> assign(:selected_turn, selected_turn)
      |> assign(
        :counts,
        (summary && summary[:counts]) ||
          %{staged: 0, unstaged: 0, untracked: 0, total_entries: 0, unique_files: 0}
      )

    ~H"""
    <div :if={@open?} id="session-diff-overlay" class="sigma-session-drawer-overlay" phx-window-keydown="diff_drawer_keydown">
      <button
        id="session-diff-backdrop"
        type="button"
        phx-click="close_diff_drawer"
        aria-label="Close workspace diff"
        class="fixed inset-0 bg-scrim/45"
      />
      <aside
        id="session-diff-drawer"
        role="dialog"
        aria-modal="true"
        aria-label="Workspace diff"
        class="sigma-diff-drawer relative z-10 flex h-full w-full max-w-5xl flex-col border-l border-outline-variant bg-surface text-on-surface shadow-2xl"
      >
        <header class="flex flex-wrap items-center justify-between gap-3 border-b border-outline-variant bg-surface-container-low px-4 py-3">
          <div class="w-full min-w-0 md:flex-1">
            <div class="flex flex-wrap items-center gap-2">
              <.dm_icon name="ui:file-diff" class="h-4 w-4 shrink-0 text-primary" />
              <h2 class="text-sm font-semibold">Workspace diff</h2>
              <span
                :if={@summary && is_binary(@summary[:branch])}
                id="diff-branch-label"
                class="sigma-session-chip"
              >
                <.dm_icon name="ui:git-branch" class="mr-1 h-3.5 w-3.5" />
                {@summary.branch}
              </span>
              <.dm_badge :if={@is_worktree} id="diff-worktree-badge" variant="secondary" size="sm">
                Worktree
              </.dm_badge>
              <span
                :if={@summary && @summary.status == :ok}
                id="diff-total-stats"
                class="inline-flex items-center gap-2 font-mono text-xs"
              >
                <span class="text-on-surface-variant">{@counts.unique_files} file(s)</span>
                <span class="sigma-diff-stat-add">+{@summary.total_additions}</span>
                <span class="sigma-diff-stat-del">-{@summary.total_deletions}</span>
              </span>
            </div>
            <p id="diff-cwd-path" class="mt-1 truncate font-mono text-[11px] text-on-surface-variant" title={@effective_cwd}>
              {@effective_cwd}
            </p>
          </div>

          <div class="flex items-center gap-1.5">
            <div class="mr-1 inline-flex rounded-md border border-outline-variant bg-surface p-0.5 text-xs">
              <button
                id="diff-mode-workspace"
                type="button"
                phx-click="select_diff_mode"
                phx-value-mode="workspace"
                aria-pressed={to_string(@mode == "workspace")}
                class={[
                  "rounded px-2 py-0.5 font-medium transition-colors",
                  @mode == "workspace" && "bg-primary text-primary-content",
                  @mode != "workspace" && "text-on-surface-variant hover:text-on-surface"
                ]}
              >
                Workspace (Git)
              </button>
              <button
                id="diff-mode-turns"
                type="button"
                phx-click="select_diff_mode"
                phx-value-mode="turns"
                aria-pressed={to_string(@mode == "turns")}
                class={[
                  "rounded px-2 py-0.5 font-medium transition-colors",
                  @mode == "turns" && "bg-primary text-primary-content",
                  @mode != "turns" && "text-on-surface-variant hover:text-on-surface"
                ]}
              >
                By turn ({length(@turn_diffs)})
              </button>
            </div>
            <.dm_btn
              id="diff-refresh-btn"
              type="button"
              phx-click="refresh_diff"
              variant="ghost"
              size="sm"
              disabled={@summary_loading?}
              aria-label="Refresh workspace diff"
            >
              <.dm_icon name="ui:refresh" class="h-4 w-4 sm:mr-1" />
              <span class="hidden sm:inline">Refresh</span>
            </.dm_btn>
            <.dm_btn
              id="diff-close-btn"
              type="button"
              phx-click="close_diff_drawer"
              variant="ghost"
              size="sm"
              aria-label="Close workspace diff"
            >
              <.dm_icon name="ui:close" class="h-4 w-4" />
            </.dm_btn>
          </div>
        </header>

        <div :if={@mode == "turns"} id="diff-turns-view" class="flex min-h-0 flex-1 flex-col">
          <div :if={@turn_diffs == []} id="diff-turns-empty" class="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center text-sm text-on-surface-variant">
            <.dm_icon name="ui:history" class="h-8 w-8 opacity-60" />
            <p class="font-semibold text-on-surface">No confirmed per-turn patches recorded</p>
            <p class="max-w-md text-xs">
              Per-turn diffs track confirmed <code class="font-mono">apply_patch</code> changes per turn.
              Changes made via <code class="font-mono">exec_command</code> appear in the Workspace (Git) view.
            </p>
          </div>

          <div :if={@turn_diffs != []} class="grid min-h-0 flex-1 grid-cols-1 md:grid-cols-[17rem_minmax(0,1fr)]">
            <nav id="diff-turn-list" aria-label="Turns with patches" class="min-h-0 overflow-y-auto border-b border-outline-variant bg-surface-container-lowest p-3 md:border-r md:border-b-0">
              <div class="mb-2 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
                Turns ({length(@turn_diffs)})
              </div>
              <ul class="space-y-1.5">
                <li :for={{turn, idx} <- Enum.with_index(@turn_diffs, 1)}>
                  <% active? = @selected_turn && @selected_turn["turn_id"] == turn["turn_id"] %>
                  <button
                    id={"diff-turn-btn-#{turn["turn_id"]}"}
                    type="button"
                    phx-click="select_turn_diff"
                    phx-value-turn-id={turn["turn_id"]}
                    aria-current={if(active?, do: "true", else: "false")}
                    class={[
                      "w-full rounded-lg border p-2 text-left text-xs transition-colors",
                      active? && "border-primary bg-primary/10",
                      not active? && "border-outline-variant bg-surface hover:bg-surface-container"
                    ]}
                  >
                    <div class="flex items-center justify-between gap-2">
                      <span class="font-semibold">Turn #{idx}</span>
                      <span class="font-mono text-[10px] text-on-surface-variant">{length(turn["files"] || [])} file(s)</span>
                    </div>
                    <p class="mt-0.5 truncate font-mono text-[10px] text-on-surface-variant">{turn["turn_id"]}</p>
                    <div class="mt-1 flex flex-wrap items-center gap-1.5 font-mono text-[10px]">
                      <span :if={is_integer(turn["total_additions"])} class="sigma-diff-stat-add">+{turn["total_additions"]}</span>
                      <span :if={is_integer(turn["total_deletions"])} class="sigma-diff-stat-del">-{turn["total_deletions"]}</span>
                      <span :if={turn["evidence"] == "legacy_tool_result_only"} class="text-on-surface-variant">results only</span>
                      <span :if={(turn["failed_patch_calls"] || []) != []} class="text-error">
                        {length(turn["failed_patch_calls"])} failed
                      </span>
                      <span :if={(turn["unconfirmed_patch_calls"] || []) != []} class="text-warning">
                        {length(turn["unconfirmed_patch_calls"])} unknown
                      </span>
                    </div>
                  </button>
                </li>
              </ul>
            </nav>

            <section id="diff-turn-detail" aria-label="Selected turn diff" class="min-h-0 overflow-y-auto p-4 space-y-4">
              <div :if={@selected_turn}>
                <div class="flex flex-wrap items-center justify-between gap-2 border-b border-outline-variant pb-2">
                  <div>
                    <code class="font-mono text-xs font-semibold">{@selected_turn["turn_id"]}</code>
                    <p :if={@selected_turn["cwd"]} class="font-mono text-[11px] text-on-surface-variant">{@selected_turn["cwd"]}</p>
                  </div>
                  <.dm_badge size="sm" variant={if(@selected_turn["evidence"] == "confirmed_apply_patch", do: "primary", else: "secondary")}>
                    {if(@selected_turn["evidence"] == "confirmed_apply_patch", do: "Confirmed apply_patch net diff", else: "Tool results only")}
                  </.dm_badge>
                </div>

                <div :if={@selected_turn["evidence"] == "legacy_tool_result_only"} id="diff-turn-legacy-notice" class="mt-3 rounded-lg border border-outline-variant bg-surface-container p-2.5 text-xs text-on-surface-variant">
                  A complete net diff is unavailable for this branch. Only file paths confirmed in tool results are shown.
                </div>

                <div :if={(@selected_turn["failed_patch_calls"] || []) != []} id="diff-turn-failed-notice" class="mt-3 rounded-lg border border-error/30 bg-error/10 p-2.5 text-xs text-error">
                  {length(@selected_turn["failed_patch_calls"])} <code class="font-mono">apply_patch</code> call(s) failed. Any files committed before the failure are shown.
                </div>

                <div :if={(@selected_turn["unconfirmed_patch_calls"] || []) != []} id="diff-turn-unknown-notice" class="mt-3 rounded-lg border border-warning/30 bg-warning/10 p-2.5 text-xs text-warning">
                  {length(@selected_turn["unconfirmed_patch_calls"])} <code class="font-mono">apply_patch</code> call(s) have an unknown outcome. Only confirmed file operations are shown.
                </div>

                <p :if={@selected_turn["evidence"] == "confirmed_apply_patch" and @selected_turn["files"] == [] and @selected_turn["unconfirmed_patch_calls"] == []} id="diff-turn-net-zero" class="mt-4 text-xs text-on-surface-variant">
                  No net file changes were recorded for this turn.
                </p>

                <div :for={file <- @selected_turn["files"] || []} class="mt-3 overflow-hidden rounded-lg border border-outline-variant">
                  <div class="flex flex-wrap items-center justify-between gap-2 border-b border-outline-variant bg-surface-container-low px-3 py-2 text-xs">
                    <div class="flex items-center gap-2 font-mono">
                      <span class={["sigma-diff-status-pill text-[10px] font-bold", turn_action_class(file["action"])]}>
                        {file["action"]}
                      </span>
                      <span>
                        <%= if file["old_path"] do %>
                          {file["old_path"]} → {file["path"]}
                        <% else %>
                          {file["path"]}
                        <% end %>
                      </span>
                    </div>
                    <div class="flex items-center gap-2 font-mono text-[11px]">
                      <span :if={file["interleaved"]} class="text-warning">interleaved</span>
                      <span :if={file["content_unavailable"]} class="text-on-surface-variant">content unavailable</span>
                      <span :if={is_integer(file["additions"])} class="sigma-diff-stat-add">+{file["additions"]}</span>
                      <span :if={is_integer(file["deletions"])} class="sigma-diff-stat-del">-{file["deletions"]}</span>
                    </div>
                  </div>
                  <div
                    :if={file["content_unavailable"]}
                    class="bg-surface-container px-3 py-2 text-xs text-on-surface-variant"
                  >
                    Content diff unavailable ({file["content_unavailable_reason"] || "content unavailable"}).
                  </div>
                  <div :if={is_binary(file["patch"]) and file["patch"] != ""} class="sigma-diff-code font-mono text-xs">
                    <% {parsed_lines, _, _} = Sigma.Coding.GitWorkspace.parse_unified_diff(file["patch"]) %>
                    <div
                      :for={line <- parsed_lines}
                      data-line-type={line.type}
                      class={["sigma-diff-line", diff_line_class(line.type)]}
                    >
                      <span class="sigma-diff-gutter">{line.old_line || ""}</span>
                      <span class="sigma-diff-gutter">{line.new_line || ""}</span>
                      <span class="sigma-diff-text">{line.text}</span>
                    </div>
                  </div>
                </div>
              </div>
            </section>
          </div>
        </div>

        <div :if={@mode == "workspace" and @summary_loading? and is_nil(@summary)} id="diff-loading" class="flex flex-1 items-center justify-center gap-3 p-8 text-sm text-on-surface-variant">
          <.dm_loading_spinner size="sm" />
          <span>Inspecting workspace changes…</span>
        </div>

        <div :if={@mode == "workspace" and @summary && @summary.status == :not_git_repo} id="diff-not-git-repo" class="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center">
          <.dm_icon name="ui:folder" class="h-8 w-8 text-on-surface-variant" />
          <p class="text-sm font-semibold">Not a Git repository</p>
          <p class="max-w-md text-xs text-on-surface-variant">
            No Git repository was detected at <code class="font-mono">{@effective_cwd}</code>.
          </p>
        </div>

        <div :if={@mode == "workspace" and @summary && @summary.status == :missing_directory} id="diff-missing-dir" class="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center">
          <%!-- WORKAROUND(upstream): duskmoon-dev/design#9. Use folder-warning when published. --%>
          <.dm_icon name="ui:warning-triangle" class="h-8 w-8 text-error" />
          <p class="text-sm font-semibold text-error">Workspace directory not found</p>
          <p class="max-w-md font-mono text-xs text-on-surface-variant">{@effective_cwd}</p>
        </div>

        <div :if={@mode == "workspace" and @summary && @summary.status == :error} id="diff-error" class="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center">
          <.dm_icon name="ui:error-circle" class="h-8 w-8 text-error" />
          <p class="text-sm font-semibold text-error">Could not read Git status</p>
          <p class="max-w-md text-xs text-on-surface-variant">{@summary.error}</p>
        </div>

        <div :if={@mode == "workspace" and @summary && @summary.status == :ok} class="flex min-h-0 flex-1 flex-col">
          <div :if={@summary.empty_repo} id="diff-empty-repo-banner" role="status" class="border-b border-outline-variant bg-surface-container px-4 py-2 text-xs text-on-surface-variant">
            Empty repository (no commits yet). Staged and untracked files are shown below.
          </div>
          <div :if={@summary.truncated_files} id="diff-truncated-files-banner" role="status" class="border-b border-warning/30 bg-warning/10 px-4 py-2 text-xs text-warning">
            Showing bounded summary ({@summary.omitted_files} additional file entries omitted).
          </div>

          <div class="flex items-center gap-1 border-b border-outline-variant bg-surface-container-low px-4 py-2 text-xs">
            <button
              :for={{tab, label, count} <- [
                {"all", "All", @counts.total_entries},
                {"staged", "Staged", @counts.staged},
                {"unstaged", "Unstaged", @counts.unstaged},
                {"untracked", "Untracked", @counts.untracked}
              ]}
              id={"diff-scope-#{tab}"}
              type="button"
              phx-click="select_diff_scope"
              phx-value-scope={tab}
              aria-pressed={to_string(@scope == tab)}
              class={[
                "rounded-md px-2.5 py-1 font-medium transition-colors",
                @scope == tab && "bg-primary text-primary-content",
                @scope != tab && "text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface"
              ]}
            >
              {label} ({count})
            </button>
          </div>

          <div :if={@counts.total_entries == 0} id="diff-clean-state" class="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center">
            <.dm_icon name="ui:check-circle" class="h-8 w-8 text-success" />
            <p class="text-sm font-semibold">Working tree is clean</p>
            <p class="text-xs text-on-surface-variant">
              No staged, unstaged, or untracked changes in this workspace.
            </p>
          </div>

          <div :if={@counts.total_entries > 0} class="grid min-h-0 flex-1 grid-cols-1 md:grid-cols-[19rem_minmax(0,1fr)]">
            <nav id="diff-file-list" aria-label="Changed files" class="min-h-0 overflow-y-auto border-b border-outline-variant bg-surface-container-lowest p-3 md:border-r md:border-b-0">
              <.diff_file_group
                :if={@scope in ["all", "staged"]}
                id="diff-group-staged"
                scope="staged"
                title="Staged"
                entries={@summary.staged}
                selected={@selected_file}
              />
              <.diff_file_group
                :if={@scope in ["all", "unstaged"]}
                id="diff-group-unstaged"
                scope="unstaged"
                title="Unstaged"
                entries={@summary.unstaged}
                selected={@selected_file}
              />
              <.diff_file_group
                :if={@scope in ["all", "untracked"]}
                id="diff-group-untracked"
                scope="untracked"
                title="Untracked"
                entries={@summary.untracked}
                selected={@selected_file}
              />
            </nav>

            <section id="diff-patch-viewer" aria-label="File diff" class="flex min-h-0 flex-col overflow-hidden bg-surface">
              <div :if={is_nil(@selected_file)} id="diff-patch-empty-selection" class="flex flex-1 flex-col items-center justify-center gap-2 p-8 text-center text-sm text-on-surface-variant">
                <.dm_icon name="ui:file-text" class="h-7 w-7 opacity-60" />
                <p>Select a file to load its patch.</p>
              </div>

              <div :if={@selected_file} class="flex min-h-0 flex-1 flex-col">
                <div id="diff-patch-header" class="flex flex-wrap items-center justify-between gap-2 border-b border-outline-variant bg-surface-container-low px-4 py-2 text-xs">
                  <div class="flex min-w-0 items-center gap-2">
                    <.dm_badge size="sm" variant={scope_badge_variant(@selected_file.scope)}>
                      {scope_label(@selected_file.scope)}
                    </.dm_badge>
                    <code class="truncate font-mono font-semibold" title={@selected_file.path}>
                      <%= if @selected_file[:old_path] do %>
                        {@selected_file.old_path} → {@selected_file.path}
                      <% else %>
                        {@selected_file.path}
                      <% end %>
                    </code>
                  </div>
                  <div :if={@patch && not @patch_loading?} class="flex items-center gap-2 font-mono">
                    <span :if={@patch.binary} class="rounded bg-surface-container-high px-1.5 py-0.5 text-[11px]">binary</span>
                    <span :if={@patch.large} class="rounded bg-warning/15 px-1.5 py-0.5 text-[11px] text-warning">large</span>
                    <span :if={@patch.truncated} class="rounded bg-warning/15 px-1.5 py-0.5 text-[11px] text-warning">truncated</span>
                    <span class="sigma-diff-stat-add">+{@patch.additions}</span>
                    <span class="sigma-diff-stat-del">-{@patch.deletions}</span>
                  </div>
                </div>

                <div :if={@patch_loading?} id="diff-patch-loading" class="flex flex-1 items-center justify-center gap-2 p-8 text-sm text-on-surface-variant">
                  <.dm_loading_spinner size="sm" />
                  <span>Loading patch…</span>
                </div>

                <div :if={not @patch_loading? and @patch} class="flex min-h-0 flex-1 flex-col overflow-auto">
                  <div
                    :if={@patch.message}
                    id="diff-patch-notice"
                    data-patch-status={@patch.status}
                    role="status"
                    class={[
                      "border-b px-4 py-2 text-xs",
                      @patch.status in [:error, :missing] && "border-error/30 bg-error/10 text-error",
                      @patch.status in [:truncated, :large, :binary] && "border-warning/30 bg-warning/10 text-warning",
                      @patch.status in [:empty, :not_git_repo] && "border-outline-variant bg-surface-container text-on-surface-variant"
                    ]}
                  >
                    {@patch.message}
                  </div>

                  <div :if={@patch.lines != []} id="diff-patch-lines" class="sigma-diff-code font-mono text-xs">
                    <div
                      :for={{line, idx} <- Enum.with_index(@patch.lines)}
                      id={"diff-line-#{idx}"}
                      data-line-type={line.type}
                      class={["sigma-diff-line", diff_line_class(line.type)]}
                    >
                      <span class="sigma-diff-gutter">{line.old_line || ""}</span>
                      <span class="sigma-diff-gutter">{line.new_line || ""}</span>
                      <span class="sigma-diff-text">{line.text}</span>
                    </div>
                  </div>
                </div>
              </div>
            </section>
          </div>
        </div>
      </aside>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:scope, :string, required: true)
  attr(:title, :string, required: true)
  attr(:entries, :list, required: true)
  attr(:selected, :map, default: nil)

  defp diff_file_group(assigns) do
    ~H"""
    <section id={@id} data-diff-group={@scope} class="mb-4 last:mb-0">
      <div class="mb-1.5 flex items-center justify-between px-1 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
        <span>{@title}</span>
        <span class="font-mono">{length(@entries)}</span>
      </div>
      <p :if={@entries == []} class="px-2 py-1 text-xs text-on-surface-variant/70">None</p>
      <ul :if={@entries != []} class="space-y-1">
        <li :for={entry <- @entries}>
          <% active? = selected_entry?(@selected, @scope, entry.path) %>
          <button
            type="button"
            phx-click="select_diff_file"
            phx-value-scope={@scope}
            phx-value-path={entry.path}
            phx-value-old-path={entry.old_path || ""}
            data-diff-scope={@scope}
            data-diff-path={entry.path}
            data-diff-old-path={entry.old_path || ""}
            data-diff-status={entry.status_code}
            aria-current={if(active?, do: "true", else: "false")}
            class={[
              "flex w-full items-center gap-2 rounded-lg px-2 py-1.5 text-left text-xs transition-colors",
              active? && "bg-primary/15 text-on-surface ring-1 ring-primary/40",
              not active? && "hover:bg-surface-container-high"
            ]}
          >
            <span class={["sigma-diff-status-pill shrink-0 font-mono text-[10px] font-bold", status_pill_class(entry.status_code)]}>
              {entry.status_code}
            </span>
            <span class="min-w-0 flex-1 truncate font-mono" title={entry_title(entry)}>
              <%= if entry.old_path do %>
                {entry.old_path} → {entry.path}
              <% else %>
                {entry.path}
              <% end %>
            </span>
            <span class="flex shrink-0 items-center gap-1 font-mono text-[10px]">
              <span :if={entry.binary} class="text-on-surface-variant">bin</span>
              <span :if={entry.large and not entry.binary} class="text-warning">large</span>
              <span :if={is_integer(entry.additions) and entry.additions > 0} class="sigma-diff-stat-add">
                +{entry.additions}
              </span>
              <span :if={is_integer(entry.deletions) and entry.deletions > 0} class="sigma-diff-stat-del">
                -{entry.deletions}
              </span>
            </span>
          </button>
        </li>
      </ul>
    </section>
    """
  end

  defp selected_entry?(%{scope: scope, path: path}, target_scope, target_path) do
    to_string(scope) == to_string(target_scope) and path == target_path
  end

  defp selected_entry?(_, _, _), do: false

  defp entry_title(%{old_path: old_path, path: path}) when is_binary(old_path),
    do: "#{old_path} -> #{path}"

  defp entry_title(%{path: path}), do: path

  defp scope_label(:staged), do: "Staged"
  defp scope_label("staged"), do: "Staged"
  defp scope_label(:unstaged), do: "Unstaged"
  defp scope_label("unstaged"), do: "Unstaged"
  defp scope_label(:untracked), do: "Untracked"
  defp scope_label("untracked"), do: "Untracked"
  defp scope_label(other), do: to_string(other)

  defp scope_badge_variant(scope) when scope in [:staged, "staged"], do: "primary"
  defp scope_badge_variant(scope) when scope in [:unstaged, "unstaged"], do: "warning"
  defp scope_badge_variant(_), do: "secondary"

  defp status_pill_class("A"), do: "is-add"
  defp status_pill_class("?"), do: "is-add"
  defp status_pill_class("D"), do: "is-del"
  defp status_pill_class("R"), do: "is-rename"
  defp status_pill_class(_), do: "is-mod"

  defp turn_action_class("add"), do: "is-add"
  defp turn_action_class("delete"), do: "is-del"
  defp turn_action_class("rename"), do: "is-rename"
  defp turn_action_class(_), do: "is-mod"

  defp diff_line_class(:add), do: "sigma-diff-line-add"
  defp diff_line_class(:del), do: "sigma-diff-line-del"
  defp diff_line_class(:hunk), do: "sigma-diff-line-hunk"
  defp diff_line_class(:meta), do: "sigma-diff-line-meta"
  defp diff_line_class(_), do: "sigma-diff-line-context"
end
