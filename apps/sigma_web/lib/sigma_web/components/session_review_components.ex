defmodule Sigma.Web.SessionReviewComponents do
  @moduledoc false

  use Sigma.Web, :html

  attr(:reviews, :list, default: [])
  attr(:open?, :boolean, default: false)

  def review_trigger(assigns) do
    running_count = Enum.count(assigns.reviews, &(&1["status"] == "running"))
    latest = List.first(assigns.reviews)
    latest_findings = if latest, do: length(latest["findings"] || []), else: 0

    assigns =
      assigns
      |> assign(:running_count, running_count)
      |> assign(:latest_findings, latest_findings)

    ~H"""
    <span class="sigma-review-trigger inline-flex items-center">
      <.dm_btn
        id="session-review-open-btn"
        type="button"
        phx-click="open_review_drawer"
        variant="ghost"
        size="sm"
        aria-label="Open code review"
        aria-expanded={to_string(@open?)}
        aria-controls="session-review-drawer"
        class="inline-flex items-center gap-1.5"
      >
        <.dm_mdi name="code-tags-check" class="h-4 w-4" />
        <span class="text-xs font-medium">Review</span>
        <span
          :if={@running_count > 0}
          id="session-review-running-badge"
          class="sigma-diff-count-badge"
          aria-label="Review running"
        >
          …
        </span>
        <span
          :if={@running_count == 0 and @latest_findings > 0}
          id="session-review-count-badge"
          class="sigma-diff-count-badge"
          aria-label={"#{@latest_findings} review findings"}
        >
          {@latest_findings}
        </span>
      </.dm_btn>
    </span>
    """
  end

  attr(:open?, :boolean, default: false)
  attr(:reviews, :list, default: [])
  attr(:selected_review_id, :string, default: nil)
  attr(:form, :map, required: true)
  attr(:branches, :list, default: [])
  attr(:diff_summary, :map, default: nil)
  attr(:model_unavailable, :boolean, default: false)
  attr(:effective_cwd, :string, required: true)

  def review_drawer(assigns) do
    selected =
      Enum.find(assigns.reviews, &(&1["review_id"] == assigns.selected_review_id)) ||
        List.first(assigns.reviews)

    current_fp = get_in(assigns.diff_summary || %{}, [:fingerprint])
    current_head = get_in(assigns.diff_summary || %{}, [:head_sha])

    assigns =
      assigns
      |> assign(:selected, selected)
      |> assign(:current_fp, current_fp)
      |> assign(:current_head, current_head)

    ~H"""
    <div :if={@open?} id="session-review-overlay" class="fixed inset-0 z-50 flex justify-end" phx-window-keydown="review_drawer_keydown">
      <button
        id="session-review-backdrop"
        type="button"
        phx-click="close_review_drawer"
        aria-label="Close code review"
        class="fixed inset-0 bg-scrim/45"
      />
      <aside
        id="session-review-drawer"
        role="dialog"
        aria-modal="true"
        aria-label="Standalone code review"
        class="relative z-10 flex h-full w-full max-w-5xl flex-col border-l border-outline-variant bg-surface text-on-surface shadow-2xl"
      >
        <header class="flex items-center justify-between gap-3 border-b border-outline-variant bg-surface-container-low px-4 py-3">
          <div class="min-w-0">
            <div class="flex items-center gap-2">
              <.dm_mdi name="code-tags-check" class="h-4 w-4 text-primary" />
              <h2 class="text-sm font-semibold">Standalone code review</h2>
              <.dm_badge size="sm" variant="secondary">Read-only</.dm_badge>
            </div>
            <p class="mt-1 truncate font-mono text-[11px] text-on-surface-variant" title={@effective_cwd}>
              {@effective_cwd}
            </p>
          </div>
          <.dm_btn
            id="review-close-btn"
            type="button"
            phx-click="close_review_drawer"
            variant="ghost"
            size="sm"
            aria-label="Close code review"
          >
            <.dm_mdi name="close" class="h-4 w-4" />
          </.dm_btn>
        </header>

        <section class="border-b border-outline-variant bg-surface-container-lowest p-4">
          <form id="review-launch-form" phx-change="review_form_change" phx-submit="start_review" class="space-y-3">
            <div class="flex flex-wrap items-end gap-3">
              <div class="min-w-[12rem] flex-1">
                <label for="review-target-type" class="mb-1 block text-xs font-medium text-on-surface-variant">
                  Review target
                </label>
                <select
                  id="review-target-type"
                  name="target_type"
                  class="w-full rounded-md border border-outline-variant bg-surface px-2.5 py-1.5 text-xs text-on-surface focus:border-primary focus:outline-none"
                >
                  <option value="uncommitted" selected={@form["target_type"] == "uncommitted"}>Uncommitted changes (staged, unstaged, untracked)</option>
                  <option value="base_branch" selected={@form["target_type"] == "base_branch"}>Compare against base branch (merge-base)</option>
                  <option value="commit" selected={@form["target_type"] == "commit"}>Specific commit (SHA / ref)</option>
                  <option value="custom" selected={@form["target_type"] == "custom"}>Custom instructions + scope</option>
                </select>
              </div>

              <div :if={@form["target_type"] == "base_branch" or (@form["target_type"] == "custom" and @form["custom_scope"] == "base_branch")} class="min-w-[11rem] flex-1">
                <label for="review-branch-input" class="mb-1 block text-xs font-medium text-on-surface-variant">
                  Base branch
                </label>
                <input
                  id="review-branch-input"
                  name="branch"
                  type="text"
                  list="review-branches-list"
                  value={@form["branch"] || ""}
                  placeholder="main"
                  class="w-full rounded-md border border-outline-variant bg-surface px-2.5 py-1.5 font-mono text-xs text-on-surface focus:border-primary focus:outline-none"
                />
                <datalist id="review-branches-list">
                  <option :for={b <- @branches} value={b} />
                </datalist>
              </div>

              <div :if={@form["target_type"] == "commit" or (@form["target_type"] == "custom" and @form["custom_scope"] == "commit")} class="min-w-[11rem] flex-1">
                <label for="review-commit-input" class="mb-1 block text-xs font-medium text-on-surface-variant">
                  Commit SHA or ref
                </label>
                <input
                  id="review-commit-input"
                  name="sha"
                  type="text"
                  value={@form["sha"] || ""}
                  placeholder="HEAD"
                  class="w-full rounded-md border border-outline-variant bg-surface px-2.5 py-1.5 font-mono text-xs text-on-surface focus:border-primary focus:outline-none"
                />
              </div>

              <div :if={@form["target_type"] == "custom"} class="min-w-[11rem]">
                <label for="review-custom-scope" class="mb-1 block text-xs font-medium text-on-surface-variant">
                  Scope
                </label>
                <select
                  id="review-custom-scope"
                  name="custom_scope"
                  class="w-full rounded-md border border-outline-variant bg-surface px-2.5 py-1.5 text-xs text-on-surface focus:border-primary focus:outline-none"
                >
                  <option value="uncommitted" selected={@form["custom_scope"] == "uncommitted"}>Uncommitted changes</option>
                  <option value="base_branch" selected={@form["custom_scope"] == "base_branch"}>Base branch</option>
                  <option value="commit" selected={@form["custom_scope"] == "commit"}>Specific commit</option>
                </select>
              </div>

              <.dm_btn
                id="review-start-btn"
                type="submit"
                variant="primary"
                size="sm"
                disabled={@model_unavailable}
              >
                <.dm_mdi name="play" class="mr-1 h-3.5 w-3.5" /> Start review
              </.dm_btn>
            </div>

            <div :if={@form["target_type"] == "custom"}>
              <label for="review-instructions-input" class="mb-1 block text-xs font-medium text-on-surface-variant">
                Custom review instructions
              </label>
              <textarea
                id="review-instructions-input"
                name="instructions"
                rows="2"
                placeholder="Describe what the reviewer should focus on..."
                class="w-full rounded-md border border-outline-variant bg-surface px-2.5 py-1.5 text-xs text-on-surface focus:border-primary focus:outline-none"
              >{@form["instructions"] || ""}</textarea>
            </div>

            <p :if={@model_unavailable} class="text-xs text-error">
              Choose a configured model before starting a review. Saved reviews below remain readable.
            </p>
          </form>
        </section>

        <div class="grid min-h-0 flex-1 grid-cols-1 md:grid-cols-[18rem_minmax(0,1fr)]">
          <nav id="review-history-list" aria-label="Review history" class="min-h-0 overflow-y-auto border-b border-outline-variant bg-surface-container-lowest p-3 md:border-r md:border-b-0">
            <div class="mb-2 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
              Saved reviews ({length(@reviews)})
            </div>
            <p :if={@reviews == []} id="review-empty-history" class="px-1 py-4 text-xs text-on-surface-variant">
              No reviews yet. Run one above or type <code class="font-mono">/review</code>.
            </p>
            <ul :if={@reviews != []} class="space-y-1.5">
              <li :for={rev <- @reviews}>
                <% active? = @selected && @selected["review_id"] == rev["review_id"] %>
                <button
                  id={"review-item-#{rev["review_id"]}"}
                  type="button"
                  phx-click="select_review"
                  phx-value-id={rev["review_id"]}
                  aria-current={if(active?, do: "true", else: "false")}
                  class={[
                    "w-full rounded-lg border p-2.5 text-left text-xs transition-colors",
                    active? && "border-primary bg-primary/10",
                    not active? && "border-outline-variant bg-surface hover:bg-surface-container"
                  ]}
                >
                  <div class="flex items-center justify-between gap-2">
                    <span class="truncate font-semibold">{get_in(rev, ["target", "label"]) || "Review"}</span>
                    <.dm_badge size="sm" variant={status_variant(rev)}>
                      {status_label(rev)}
                    </.dm_badge>
                  </div>
                  <p class="mt-1 truncate font-mono text-[10px] text-on-surface-variant">
                    {get_in(rev, ["snapshot", "snapshot_id"]) || rev["execution_id"]}
                  </p>
                </button>
              </li>
            </ul>
          </nav>

          <section id="review-detail-pane" aria-label="Review details" class="min-h-0 overflow-y-auto p-4">
            <div :if={is_nil(@selected)} class="flex h-full items-center justify-center text-sm text-on-surface-variant">
              Select or start a review to inspect findings.
            </div>

            <div :if={@selected} class="space-y-4">
              <div class="flex flex-wrap items-start justify-between gap-3 border-b border-outline-variant pb-3">
                <div class="min-w-0">
                  <div class="flex flex-wrap items-center gap-2">
                    <h3 class="text-sm font-semibold">{get_in(@selected, ["target", "label"])}</h3>
                    <.dm_badge size="sm" variant={status_variant(@selected)}>{status_label(@selected)}</.dm_badge>
                    <.dm_badge :if={Map.has_key?(@selected, "workspace_changed_during_review") and @selected["workspace_mutated"] == false and @selected["status"] in ["completed", "partial_input"]} size="sm" variant="success">
                      Read-only verified
                    </.dm_badge>
                    <.dm_badge :if={Map.has_key?(@selected, "workspace_changed_during_review") and @selected["workspace_mutated"] == true} size="sm" variant="error">
                      Read-only violation
                    </.dm_badge>
                  </div>
                  <dl class="mt-2 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1 text-xs text-on-surface-variant">
                    <dt>Reviewed version</dt>
                    <dd id="review-snapshot-id" class="font-mono text-on-surface">{get_in(@selected, ["snapshot", "snapshot_id"])}</dd>
                    <dt>Execution ID</dt>
                    <dd class="font-mono">{@selected["execution_id"]}</dd>
                    <dt :if={get_in(@selected, ["target", "instructions"])}>Instructions</dt>
                    <dd :if={get_in(@selected, ["target", "instructions"])} class="text-on-surface">
                      {get_in(@selected, ["target", "instructions"])}
                    </dd>
                  </dl>
                </div>

                <.dm_btn
                  :if={@selected["status"] == "running"}
                  id="review-cancel-btn"
                  type="button"
                  phx-click="cancel_review"
                  phx-value-id={@selected["review_id"]}
                  variant="error"
                  size="sm"
                >
                  Cancel review
                </.dm_btn>
              </div>

              <div
                :if={workspace_drifted?(@selected, @current_fp, @current_head)}
                id="review-drift-banner"
                role="status"
                class="rounded-lg border border-warning/40 bg-warning/10 px-3 py-2 text-xs text-warning"
              >
                Workspace has changed since this review started. Findings still refer to reviewed snapshot
                <code class="font-mono">{get_in(@selected, ["snapshot", "snapshot_id"])}</code>.
              </div>

              <div :if={@selected["status"] == "running"} id="review-running-state" class="flex items-center gap-3 rounded-lg border border-outline-variant bg-surface-container p-4 text-sm">
                <.dm_loading_spinner size="sm" />
                <span>Independent review running in isolated read-only context… You can continue using the parent session.</span>
              </div>

              <div :if={@selected["status"] == "partial_input"} id="review-partial-input-banner" role="status" class="rounded-lg border border-warning/40 bg-warning/10 p-3 text-xs text-warning">
                <p class="font-semibold">Partial input — some target content could not be read completely:</p>
                <ul class="mt-1 list-inside list-disc">
                  <li :for={reason <- get_in(@selected, ["snapshot", "omitted_reasons"]) || []}>{reason}</li>
                </ul>
              </div>

              <div :if={@selected["status"] == "cancelled"} id="review-cancelled-state" class="rounded-lg border border-outline-variant bg-surface-container p-4 text-sm text-on-surface-variant">
                <p class="font-semibold">Review cancelled</p>
                <p class="mt-1 text-xs">{@selected["error"] || "This review was cancelled before completion."}</p>
              </div>

              <div :if={@selected["status"] == "failed"} id="review-failed-state" role="alert" class="rounded-lg border border-error/40 bg-error/10 p-4 text-sm text-error">
                <p class="font-semibold">Review failed</p>
                <p class="mt-1 text-xs">{@selected["error"]}</p>
              </div>

              <div :if={@selected["status"] == "unknown"} id="review-unknown-state" role="status" class="rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm text-warning">
                <p class="font-semibold">Review outcome unknown</p>
                <p class="mt-1 text-xs">{@selected["error"] || "Review terminated without a confirmed outcome. It was not restarted automatically."}</p>
              </div>

              <div :if={is_binary(@selected["overall_explanation"]) and @selected["overall_explanation"] != ""} id="review-overall-explanation" class="rounded-lg border border-outline-variant bg-surface-container-low p-3 text-sm">
                <p class="text-xs font-semibold uppercase tracking-wider text-on-surface-variant">Overall verdict</p>
                <p class="mt-1 whitespace-pre-wrap">{@selected["overall_explanation"]}</p>
              </div>

              <div
                :if={@selected["status"] in ["completed", "partial_input"] and @selected["workspace_mutated"] != true and (@selected["findings"] || []) == []}
                id="review-zero-findings"
                class="flex items-center gap-2 rounded-lg border border-success/30 bg-success/10 p-4 text-sm text-success"
              >
                <.dm_mdi name="check-circle-outline" class="h-5 w-5" />
                <span>Zero findings — no concrete defects were reported for this target.</span>
              </div>

              <div :if={(@selected["findings"] || []) != []} id="review-findings-list" class="space-y-3">
                <h4 class="text-xs font-bold uppercase tracking-wider text-on-surface-variant">
                  Findings ({length(@selected["findings"])}) · sorted by priority
                </h4>
                <article
                  :for={{finding, idx} <- Enum.with_index(@selected["findings"])}
                  id={"review-finding-#{idx}"}
                  data-finding-priority={finding["priority"]}
                  class="rounded-lg border border-outline-variant bg-surface-container-low p-3"
                >
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <div class="flex items-center gap-2">
                      <.dm_badge size="sm" variant={priority_variant(finding["priority"])}>
                        P{finding["priority"]}
                      </.dm_badge>
                      <h5 class="text-sm font-semibold">{finding["title"]}</h5>
                    </div>
                    <div :if={is_binary(finding["file"])} class="flex items-center gap-2">
                      <code class="rounded bg-surface-container px-2 py-0.5 font-mono text-xs">
                        {format_location(finding)}
                      </code>
                      <.dm_btn
                        type="button"
                        variant="ghost"
                        size="xs"
                        phx-click="review_open_finding_file"
                        phx-value-path={finding["file"]}
                      >
                        Open diff
                      </.dm_btn>
                    </div>
                  </div>
                  <p :if={is_binary(finding["body"]) and finding["body"] != ""} class="mt-2 whitespace-pre-wrap text-xs text-on-surface-variant">
                    {finding["body"]}
                  </p>
                </article>
              </div>
            </div>
          </section>
        </div>
      </aside>
    </div>
    """
  end

  # Older records combined observed drift with reviewer activity.
  defp workspace_drifted?(%{"workspace_mutated" => true} = record, _cur_fp, _cur_head)
       when not is_map_key(record, "workspace_changed_during_review"),
       do: true

  defp workspace_drifted?(%{"workspace_changed_during_review" => true}, _cur_fp, _cur_head),
    do: true

  defp workspace_drifted?(
         %{"target" => %{"type" => "uncommitted"}, "snapshot" => %{"fingerprint" => fp}},
         cur_fp,
         _cur_head
       )
       when is_binary(fp) and is_binary(cur_fp),
       do: fp != cur_fp

  defp workspace_drifted?(
         %{"target" => %{"type" => "base_branch"}, "snapshot" => %{"head_sha" => sha}},
         _cur_fp,
         cur_head
       )
       when is_binary(sha) and is_binary(cur_head),
       do: sha != cur_head

  defp workspace_drifted?(_, _, _), do: false

  defp format_location(%{"file" => file, "line_start" => s, "line_end" => e})
       when is_integer(s) and is_integer(e) and e > s,
       do: "#{file}:#{s}-#{e}"

  defp format_location(%{"file" => file, "line_start" => s}) when is_integer(s),
    do: "#{file}:#{s}"

  defp format_location(%{"file" => file}), do: file

  defp status_label(%{"status" => "running"}), do: "Running"

  defp status_label(%{"status" => "completed", "workspace_mutated" => true}),
    do: "Workspace changed"

  defp status_label(%{"status" => "completed", "verdict" => "clean"}), do: "0 findings"

  defp status_label(%{"status" => "completed", "findings" => findings}) when is_list(findings),
    do: "#{length(findings)} finding(s)"

  defp status_label(%{"status" => "partial_input"}), do: "Partial input"
  defp status_label(%{"status" => "cancelled"}), do: "Cancelled"
  defp status_label(%{"status" => "failed"}), do: "Failed"
  defp status_label(%{"status" => "unknown"}), do: "Unknown"
  defp status_label(rev), do: to_string(rev["status"] || "Unknown")

  defp status_variant(%{"status" => "running"}), do: "primary"
  defp status_variant(%{"status" => "completed", "workspace_mutated" => true}), do: "warning"
  defp status_variant(%{"status" => "completed", "verdict" => "clean"}), do: "success"
  defp status_variant(%{"status" => "completed"}), do: "warning"
  defp status_variant(%{"status" => "partial_input"}), do: "warning"
  defp status_variant(%{"status" => "failed"}), do: "error"
  defp status_variant(%{"status" => "unknown"}), do: "warning"
  defp status_variant(_), do: "secondary"

  defp priority_variant(0), do: "error"
  defp priority_variant(1), do: "warning"
  defp priority_variant(2), do: "primary"
  defp priority_variant(_), do: "secondary"
end
