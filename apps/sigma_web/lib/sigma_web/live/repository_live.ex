defmodule Sigma.Web.RepositoryLive do
  use Sigma.Web, :live_view

  import Sigma.Web.ProjectSidebar

  alias Phoenix.LiveView.AsyncResult
  alias Sigma.Session.{ConfigManager, Log, RepoManager, SessionFiles, Titles}
  alias Sigma.Web.{OperationError, WorktreeLifecycle}

  @impl true
  def mount(%{"repository" => encoded_repository}, _session, socket) do
    case fetch_registered_repo(encoded_repository) do
      {:ok, workdir, _repo} ->
        sessions_dir = ConfigManager.sessions_dir(workdir)
        if connected?(socket), do: Titles.subscribe(sessions_dir)

        socket =
          socket
          |> assign(:active_tab, :repository)
          |> assign(:workdir, workdir)
          |> assign(:encoded_repository, encoded_repository)
          |> assign(:sessions_dir, sessions_dir)
          |> assign(:deleting_session, nil)
          |> assign(:renaming_session, nil)
          |> assign(:renaming_title, nil)
          |> assign(:cleanup_modal_session, nil)
          |> assign(:cleanup_modal_status, nil)
          |> assign(:cleanup_target_branch, "")
          |> assign(:cleanup_error, nil)

        {:ok, refresh_sessions(socket)}

      {:error, :unknown_repository} ->
        {:ok, redirect_unknown_repository(socket)}
    end
  end

  @impl true
  def handle_info({:session_title_updated, %{"sessionId" => id, "title" => title}}, socket) do
    {:noreply, update_session_title(socket, id, title)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex min-h-[calc(100dvh-4rem)] flex-col md:flex-row">
      <!-- Sidebar -->
      <.project_sidebar
        workdir={@workdir}
        encoded_repository={@encoded_repository}
        active_item={:sessions}
      />

      <!-- Content -->
      <main class="min-w-0 flex-1 bg-surface p-4 font-sans text-on-surface md:p-8">
        <div class="w-full">
          <div class="flex justify-between items-end mb-8 border-b border-outline-variant pb-6">
            <div>
              <h1 class="font-display text-4xl font-bold">Sessions</h1>
              <p class="text-on-surface-variant mt-2 text-lg">Manage your active coding sessions for this repository.</p>
            </div>
          </div>

          <.async_result :let={sessions} assign={@sessions}>
            <:loading>
              <div id="repository-sessions-loading" role="status" class="flex items-center gap-3 py-6">
                <.dm_loading_spinner size="sm" />
                Loading sessions…
              </div>
            </:loading>
            <:failed>
              <div id="repository-sessions-error" role="alert" class="flex flex-wrap items-center gap-3 py-6">
                Could not load sessions.
                <.dm_btn phx-click="retry_sessions" variant="outline" size="sm">Retry</.dm_btn>
              </div>
            </:failed>
            <div
              :if={Enum.empty?(sessions)}
              class="text-center py-20 bg-surface-container-low rounded-3xl border-2 border-dashed border-outline-variant"
            >
              <%!-- TODO(upstream): duskmoon-dev/design#9. Adopt the workspace and session state icons as they ship. --%>
              <%!-- WORKAROUND(upstream): duskmoon-dev/design#9. Use chat until chat-off is available. --%>
              <.dm_icon name="ui:chat" class="w-12 h-12 mx-auto text-on-surface-variant mb-4 opacity-40" />
              <h3 class="text-xl font-semibold text-on-surface">No sessions yet</h3>
              <p class="text-on-surface-variant mt-2 max-w-sm mx-auto">
                Start your first session to begin collaborating with ∑ on this project.
              </p>
              <.dm_btn
                id="start-first-session-btn"
                phx-click="new_session"
                variant="primary"
                size="lg"
                class="mt-8"
              >
                Start First Session
              </.dm_btn>
            </div>

            <div :if={!Enum.empty?(sessions)} class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-8">
              <.dm_card
                :for={s <- sessions}
                variant="bordered"
                class="h-full group interactive hover:shadow-xl transition-all duration-300 bg-surface-container-low"
              >
                <:title class="min-w-0 flex-1 overflow-hidden">
                  <form
                    :if={@renaming_session == s.session_id}
                    id={"rename-form-#{s.session_id}"}
                    phx-submit="save_rename_title"
                    class="flex w-full min-w-0 items-center gap-2 py-1"
                  >
                    <input type="hidden" name="_id" value={s.session_id} />
                    <input
                      type="text"
                      name="title"
                      id={"rename-input-#{s.session_id}"}
                      value={@renaming_title}
                      maxlength="120"
                      autofocus
                      aria-label="Session title"
                      placeholder="Session title"
                      phx-blur="save_rename_title"
                      phx-value-id={s.session_id}
                      phx-keydown="rename_keydown"
                      phx-key="Escape"
                      class="flex-1 min-w-0 px-2 py-1 text-base font-semibold bg-surface text-on-surface rounded-lg border border-primary focus:outline-none focus:ring-2 focus:ring-primary/40"
                    />
                    <div class="flex items-center gap-1 shrink-0">
                      <.dm_btn
                        id={"save-title-#{s.session_id}"}
                        type="submit"
                        variant="primary"
                        size="sm"
                        shape="circle"
                        title="Save title"
                        aria-label="Save title"
                      >
                        <.dm_icon name="ui:check" class="w-4 h-4" />
                      </.dm_btn>
                      <.dm_btn
                        id={"cancel-title-#{s.session_id}"}
                        type="button"
                        onmousedown="event.preventDefault()"
                        phx-click="cancel_rename_title"
                        variant="ghost"
                        size="sm"
                        shape="circle"
                        title="Cancel"
                        aria-label="Cancel rename"
                      >
                        <.dm_icon name="ui:close" class="w-4 h-4" />
                      </.dm_btn>
                    </div>
                  </form>

                  <div
                    :if={@renaming_session != s.session_id}
                    class="flex w-full min-w-0 max-w-full items-center justify-between gap-3 overflow-hidden py-1 text-on-surface"
                  >
                    <div
                      class="flex min-w-0 flex-1 items-center gap-3 overflow-hidden cursor-pointer select-none"
                      id={"session-title-container-#{s.session_id}"}
                      phx-hook="SessionTitleDblClick"
                      data-session-id={s.session_id}
                      title="Double-click to rename"
                    >
                      <div class="p-2 bg-primary/10 rounded-lg text-primary group-hover:bg-primary group-hover:text-primary-content transition-colors duration-300 shrink-0">
                        <.dm_icon name="ui:chat-text" class="w-5 h-5" />
                      </div>
                      <span class="block min-w-0 truncate font-bold text-lg" title={s.session_id}>{s.title}</span>
                    </div>
                    <div class="flex items-center gap-1 shrink-0">
                      <.dm_btn
                        id={"rename-session-#{s.session_id}"}
                        phx-click="start_rename_title"
                        phx-value-id={s.session_id}
                        variant="ghost"
                        size="sm"
                        shape="circle"
                        class="shrink-0 opacity-0 group-hover:opacity-100 focus-visible:opacity-100 transition-opacity"
                        title="Rename session"
                        aria-label="Rename session"
                      >
                        <.dm_icon name="ui:edit" class="w-4 h-4 text-on-surface-variant" />
                      </.dm_btn>
                      <.dm_btn
                        id={"delete-session-#{s.session_id}"}
                        phx-click="delete_session"
                        phx-value-id={s.session_id}
                        variant="ghost"
                        size="sm"
                        shape="circle"
                        class="shrink-0 opacity-0 group-hover:opacity-100 focus-visible:opacity-100 transition-opacity"
                        title="Delete session"
                        aria-label="Delete session"
                      >
                        <.dm_icon name="ui:trash" class="w-4 h-4 text-error" />
                      </.dm_btn>
                    </div>
                  </div>
                </:title>

                <div class="py-4 px-1 space-y-3">
                  <div :if={s.archived?} class="flex flex-wrap items-center gap-1.5">
                    <.dm_badge id={"archived-badge-#{s.session_id}"} variant="secondary" size="sm">
                      Archived
                    </.dm_badge>
                  </div>

                  <p class="text-on-surface-variant text-sm italic opacity-60">
                    {s.latest_user_preview || "Session log available"}
                  </p>

                  <div
                    :if={s.worktree_status}
                    id={"session-worktree-status-#{s.session_id}"}
                    class="rounded-xl border border-outline-variant bg-surface p-3 text-xs space-y-1.5"
                  >
                    <div class="flex flex-wrap items-center gap-1.5">
                      <.dm_badge variant="secondary" size="sm">
                        {s.worktree_status.origin_label}
                      </.dm_badge>
                      <.dm_badge
                        :if={s.worktree_status.branch}
                        variant="ghost"
                        size="sm"
                        class="font-mono"
                      >
                        {s.worktree_status.branch}
                      </.dm_badge>
                      <.dm_badge
                        :if={s.worktree_status.exists and s.worktree_status.clean == true}
                        variant="success"
                        size="sm"
                      >
                        Clean
                      </.dm_badge>
                      <.dm_badge
                        :if={s.worktree_status.exists and s.worktree_status.clean == false}
                        variant="warning"
                        size="sm"
                      >
                        Uncommitted changes
                      </.dm_badge>
                      <.dm_badge
                        :if={s.worktree_status.upstream}
                        id={"session-worktree-upstream-#{s.session_id}"}
                        variant="info"
                        size="sm"
                        class="font-mono"
                      >
                        ↑{s.worktree_status.ahead || 0} ↓{s.worktree_status.behind || 0} · {s.worktree_status.upstream}
                      </.dm_badge>
                    </div>
                    <p class="font-mono text-[11px] text-on-surface-variant break-all">
                      {s.worktree_status.cwd}
                    </p>
                    <p
                      :if={is_map(s.worktree_cleanup)}
                      id={"session-worktree-cleanup-state-#{s.session_id}"}
                      class="text-[11px] text-on-surface-variant"
                    >
                      Worktree cleanup: <span class="font-semibold">{s.worktree_cleanup["status"]}</span>
                      <span :if={s.worktree_cleanup["message"]}> · {s.worktree_cleanup["message"]}</span>
                    </p>
                  </div>

                  <p :if={s.cwd_missing?} class="mt-2 text-xs text-warning">
                    Recorded working directory is missing; this session can be adopted.
                  </p>
                  <div class="flex flex-wrap items-center gap-2">
                    <.dm_btn
                      :if={s.cwd_missing?}
                      id={"adopt-session-#{s.session_id}"}
                      phx-click="adopt_session"
                      phx-value-id={s.session_id}
                      variant="ghost"
                      size="sm"
                    >
                      Adopt into this repository
                    </.dm_btn>
                    <.dm_btn
                      :if={not s.archived?}
                      id={"archive-session-#{s.session_id}"}
                      phx-click="archive_session"
                      phx-value-id={s.session_id}
                      variant="ghost"
                      size="sm"
                    >
                      Archive
                    </.dm_btn>
                    <.dm_btn
                      :if={s.archived?}
                      id={"unarchive-session-#{s.session_id}"}
                      phx-click="unarchive_session"
                      phx-value-id={s.session_id}
                      variant="ghost"
                      size="sm"
                    >
                      Restore
                    </.dm_btn>
                    <.dm_btn
                      :if={
                        (s.worktree_status != nil and s.worktree_status.exists and
                           get_in(s.worktree_cleanup || %{}, ["status"]) != "removed") or
                          get_in(s.worktree_cleanup || %{}, ["status"]) in ["removing", "recovery_required"]
                      }
                      id={"cleanup-worktree-#{s.session_id}"}
                      phx-click="open_cleanup_worktree"
                      phx-value-id={s.session_id}
                      variant="outline"
                      size="sm"
                    >
                      {if get_in(s.worktree_cleanup || %{}, ["status"]) == "failed",
                        do: "Retry Worktree Cleanup",
                        else: "Clean Up Worktree"}
                    </.dm_btn>
                  </div>
                </div>

                <:action>
                  <.dm_link
                    navigate={~p"/repository/#{@encoded_repository}/sessions/#{s.session_id}"}
                    class="btn btn-primary w-full"
                  >
                    Open Session
                  </.dm_link>
                </:action>
              </.dm_card>
            </div>
          </.async_result>
        </div>
      </main>

      <!-- Worktree Cleanup Confirmation Modal -->
      <.dm_modal
        :if={@cleanup_modal_session && @cleanup_modal_status}
        id="cleanup-worktree-modal"
        phx-hook="ModalHook"
      >
        <:title>
          <div class="flex items-center gap-2 text-on-surface">
            <%!-- WORKAROUND(upstream): duskmoon-dev/design#9. Use git-branch-remove when published. --%>
            <.dm_icon name="ui:git-branch" class="w-5 h-5 text-warning" />
            <span>Clean Up Worktree</span>
          </div>
        </:title>
        <:body>
          <div class="space-y-3 text-xs text-on-surface">
            <p class="text-on-surface-variant">
              Worktree cleanup is separate from session archiving and runs standard
              <code class="font-mono">git worktree remove</code> (never <code class="font-mono">--force</code>).
            </p>
            <dl class="grid grid-cols-[7.5rem_minmax(0,1fr)] gap-y-1.5 rounded-lg border border-outline-variant bg-surface-container-low p-3">
              <dt class="text-on-surface-variant">Directory</dt>
              <dd class="break-all font-mono">{@cleanup_modal_status.cwd}</dd>
              <dt class="text-on-surface-variant">Branch</dt>
              <dd class="font-mono">{@cleanup_modal_status.branch || "Unknown"}</dd>
              <dt class="text-on-surface-variant">Origin</dt>
              <dd>{@cleanup_modal_status.origin_label}</dd>
              <dt class="text-on-surface-variant">Working tree</dt>
              <dd>{if @cleanup_modal_status.clean == true, do: "Clean", else: "Dirty / unconfirmed"}</dd>
              <dt :if={@cleanup_modal_status.upstream} class="text-on-surface-variant">Upstream</dt>
              <dd :if={@cleanup_modal_status.upstream} class="font-mono">
                ↑{@cleanup_modal_status.ahead || 0} ↓{@cleanup_modal_status.behind || 0} · {@cleanup_modal_status.upstream}
              </dd>
              <dt class="text-on-surface-variant">Other sessions</dt>
              <dd>{length(@cleanup_modal_status.other_referencing_sessions)}</dd>
              <dt class="text-on-surface-variant">Active terminals</dt>
              <dd>
                {if @cleanup_modal_status.terminal_status_confirmed?,
                  do: @cleanup_modal_status.active_terminals,
                  else: "Unconfirmed"}
              </dd>
            </dl>

            <form id="cleanup-target-branch-form" phx-change="update_cleanup_target_branch">
              <label for="cleanup-target-branch-input" class="block text-xs font-medium text-on-surface-variant mb-1">
                Target branch expected to contain HEAD
              </label>
              <input
                id="cleanup-target-branch-input"
                type="text"
                name="target_branch"
                value={@cleanup_target_branch}
                placeholder="main"
                class="w-full rounded-lg border border-outline-variant bg-surface px-2.5 py-1.5 font-mono text-xs text-on-surface"
              />
            </form>

            <div
              :if={@cleanup_modal_status.cleanup_blockers != []}
              id="cleanup-worktree-blockers"
              class="rounded-lg border border-warning/40 bg-warning/10 p-3 text-warning space-y-1"
            >
              <p class="font-semibold">Worktree will be kept until blockers are resolved:</p>
              <ul class="list-disc pl-4 space-y-0.5">
                <li :for={blocker <- @cleanup_modal_status.cleanup_blockers}>{blocker.message}</li>
              </ul>
            </div>

            <div
              :if={@cleanup_error}
              id="cleanup-worktree-error"
              role="alert"
              class="rounded-lg border border-error/40 bg-error/10 p-3 text-error"
            >
              {@cleanup_error}
            </div>
          </div>
        </:body>
        <:footer>
          <.dm_btn id="cancel-cleanup-worktree-btn" phx-click="cancel_cleanup_worktree" variant="ghost">
            Close
          </.dm_btn>
          <.dm_btn
            id="confirm-cleanup-worktree-btn"
            phx-click="confirm_cleanup_worktree"
            variant="warning"
          >
            Remove Worktree
          </.dm_btn>
        </:footer>
      </.dm_modal>

      <!-- Delete Confirmation Modal -->
      <.dm_modal :if={@deleting_session} id="delete-session-modal" phx-hook="ModalHook">
        <:title>
          <div class="flex items-center gap-2 text-error">
            <.dm_icon name="ui:error-circle" class="w-6 h-6" />
            <span>Delete Session</span>
          </div>
        </:title>
        <:body>
          <p class="text-on-surface">
            Are you sure you want to delete the session <span class="font-bold">"{@deleting_session}"</span>?
            This action cannot be undone and all chat history will be permanently lost.
          </p>
        </:body>
        <:footer>
          <.dm_btn
            id="cancel-delete-btn"
            phx-click="cancel_delete"
            variant="ghost"
          >
            Cancel
          </.dm_btn>
          <.dm_btn
            id="confirm-delete-btn"
            phx-click="confirm_delete"
            variant="error"
          >
            Delete Permanently
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  @impl true
  def handle_event("retry_sessions", _, socket), do: {:noreply, refresh_sessions(socket)}

  def handle_event("theme_changed", _, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("delete_session", params, socket) do
    id = Map.get(params, "id")

    if SessionFiles.valid_session_id?(id) do
      {:noreply, assign(socket, deleting_session: id)}
    else
      {:noreply, put_flash(socket, :error, OperationError.message(:invalid_session_id))}
    end
  end

  @impl true
  def handle_event("cancel_delete", _, socket) do
    {:noreply, assign(socket, deleting_session: nil)}
  end

  @impl true
  def handle_event("confirm_delete", _, socket) do
    session_id = socket.assigns.deleting_session

    if SessionFiles.valid_session_id?(session_id) do
      case Sigma.Agent.Runtime.delete_session(
             socket.assigns.workdir,
             session_id,
             socket.assigns.sessions_dir
           ) do
        {:ok, _deleted} ->
          {:noreply,
           socket
           |> assign(deleting_session: nil)
           |> refresh_sessions()
           |> put_flash(:info, "Session deleted successfully.")}

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(deleting_session: nil)
           |> put_flash(:error, OperationError.message(reason))}
      end
    else
      {:noreply,
       socket
       |> assign(deleting_session: nil)
       |> put_flash(:error, OperationError.message(:invalid_session_id))}
    end
  end

  @impl true
  def handle_event("start_rename_title", params, socket) do
    id = Map.get(params, "id")

    if SessionFiles.valid_session_id?(id) do
      session = Enum.find(socket.assigns.sessions.result || [], &(&1.session_id == id))
      current_title = (session && session.title) || id

      {:noreply,
       socket
       |> assign(renaming_session: id, renaming_title: current_title)}
    else
      {:noreply, put_flash(socket, :error, OperationError.message(:invalid_session_id))}
    end
  end

  @impl true
  def handle_event("cancel_rename_title", _, socket) do
    {:noreply, assign(socket, renaming_session: nil, renaming_title: nil)}
  end

  @impl true
  def handle_event("rename_keydown", %{"key" => "Escape"}, socket) do
    {:noreply, assign(socket, renaming_session: nil, renaming_title: nil)}
  end

  @impl true
  def handle_event("rename_keydown", _, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("save_rename_title", params, socket) do
    id = Map.get(params, "id") || Map.get(params, "_id") || socket.assigns.renaming_session

    if socket.assigns.renaming_session != id do
      {:noreply, socket}
    else
      raw_title = Map.get(params, "title") || Map.get(params, "value") || ""
      new_title = raw_title |> String.trim() |> String.slice(0, 120)

      cond do
        not SessionFiles.valid_session_id?(id) ->
          {:noreply,
           socket
           |> assign(renaming_session: nil, renaming_title: nil)
           |> put_flash(:error, OperationError.message(:invalid_session_id))}

        new_title == "" ->
          {:noreply, assign(socket, renaming_session: nil, renaming_title: nil)}

        true ->
          case Titles.set_manual(socket.assigns.sessions_dir, id, new_title) do
            :ok ->
              {:noreply,
               socket
               |> update_session_title(id, new_title)
               |> assign(renaming_session: nil, renaming_title: nil)
               |> put_flash(:info, "Session title updated.")}

            {:error, reason} ->
              {:noreply,
               socket
               |> assign(renaming_session: nil, renaming_title: nil)
               |> put_flash(:error, OperationError.message(reason))}
          end
      end
    end
  end

  @impl true
  def handle_event("new_session", _, socket) do
    {:noreply,
     push_navigate(socket,
       to: ~p"/repository/#{socket.assigns.encoded_repository}/sessions/new"
     )}
  end

  @impl true
  def handle_event("adopt_session", params, socket) do
    session_id = Map.get(params, "id")

    if SessionFiles.valid_session_id?(session_id) do
      result =
        Sigma.Agent.Runtime.adopt_session(
          socket.assigns.workdir,
          session_id,
          socket.assigns.sessions_dir,
          socket.assigns.sessions_dir,
          socket.assigns.workdir
        )

      case result do
        {:ok, _adopted} ->
          {:noreply,
           socket
           |> refresh_sessions()
           |> put_flash(:info, "Session adopted into this repository.")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, OperationError.message(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, OperationError.message(:invalid_session_id))}
    end
  end

  @impl true
  def handle_event("archive_session", %{"id" => session_id}, socket) do
    case WorktreeLifecycle.archive_session(
           socket.assigns.workdir,
           session_id,
           socket.assigns.sessions_dir
         ) do
      {:ok, _result} ->
        {:noreply,
         socket
         |> refresh_sessions()
         |> put_flash(:info, "Session archived. Worktree directory was kept.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OperationError.message(reason))}
    end
  end

  @impl true
  def handle_event("unarchive_session", %{"id" => session_id}, socket) do
    case WorktreeLifecycle.unarchive_session(
           socket.assigns.workdir,
           session_id,
           socket.assigns.sessions_dir
         ) do
      {:ok, _result} ->
        {:noreply,
         socket
         |> refresh_sessions()
         |> put_flash(:info, "Session restored from archive.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OperationError.message(reason))}
    end
  end

  @impl true
  def handle_event("open_cleanup_worktree", %{"id" => session_id}, socket) do
    case WorktreeLifecycle.status(
           socket.assigns.workdir,
           session_id,
           socket.assigns.sessions_dir
         ) do
      {:ok, status} ->
        {:noreply,
         socket
         |> assign(:cleanup_modal_session, session_id)
         |> assign(:cleanup_modal_status, status)
         |> assign(:cleanup_target_branch, status.target_branch || "")
         |> assign(:cleanup_error, nil)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, OperationError.message(reason))}
    end
  end

  @impl true
  def handle_event("cancel_cleanup_worktree", _, socket) do
    {:noreply,
     socket
     |> assign(:cleanup_modal_session, nil)
     |> assign(:cleanup_modal_status, nil)
     |> assign(:cleanup_target_branch, "")
     |> assign(:cleanup_error, nil)}
  end

  @impl true
  def handle_event("update_cleanup_target_branch", %{"target_branch" => target_branch}, socket) do
    trimmed = String.trim(target_branch)

    status =
      case socket.assigns.cleanup_modal_session do
        session_id when is_binary(session_id) ->
          case WorktreeLifecycle.status(
                 socket.assigns.workdir,
                 session_id,
                 socket.assigns.sessions_dir,
                 target_branch: trimmed
               ) do
            {:ok, fresh} -> fresh
            _ -> socket.assigns.cleanup_modal_status
          end

        _ ->
          socket.assigns.cleanup_modal_status
      end

    {:noreply,
     socket
     |> assign(:cleanup_target_branch, target_branch)
     |> assign(:cleanup_modal_status, status)
     |> assign(:cleanup_error, nil)}
  end

  @impl true
  def handle_event("confirm_cleanup_worktree", _, socket) do
    session_id = socket.assigns.cleanup_modal_session
    target_branch = String.trim(socket.assigns.cleanup_target_branch || "")
    opts = if target_branch != "", do: [target_branch: target_branch], else: []

    case WorktreeLifecycle.cleanup_worktree(
           socket.assigns.workdir,
           session_id,
           socket.assigns.sessions_dir,
           opts
         ) do
      {:ok, _result} ->
        {:noreply,
         socket
         |> assign(:cleanup_modal_session, nil)
         |> assign(:cleanup_modal_status, nil)
         |> assign(:cleanup_target_branch, "")
         |> assign(:cleanup_error, nil)
         |> refresh_sessions()
         |> put_flash(:info, "Worktree removed safely.")}

      {:error, %{message: message}} ->
        fresh_status =
          case WorktreeLifecycle.status(
                 socket.assigns.workdir,
                 session_id,
                 socket.assigns.sessions_dir,
                 opts
               ) do
            {:ok, st} -> st
            _ -> socket.assigns.cleanup_modal_status
          end

        {:noreply,
         socket
         |> assign(:cleanup_modal_status, fresh_status)
         |> assign(:cleanup_error, message)
         |> refresh_sessions()}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:cleanup_error, OperationError.message(reason))}
    end
  end

  @impl true
  def handle_event("open_session", %{"id" => id}, socket) do
    {:noreply,
     push_navigate(socket,
       to: ~p"/repository/#{socket.assigns.encoded_repository}/sessions/#{id}"
     )}
  end

  defp refresh_sessions(socket) do
    workdir = socket.assigns.workdir

    socket
    |> cancel_async(:sessions)
    |> assign_async(:sessions, fn ->
      sessions_dir = ConfigManager.ensure_sessions_dir(workdir)

      with {:ok, sessions} <- Log.list_session_summaries(sessions_dir) do
        enriched =
          Enum.map(sessions, fn session ->
            show_worktree? =
              session.worktree? or
                session.worktree_origin in ["sigma_created", "user_attached", "inherited"]

            wt_status =
              if show_worktree? do
                case WorktreeLifecycle.status(workdir, session.session_id, sessions_dir) do
                  {:ok, status} -> status
                  _ -> nil
                end
              else
                nil
              end

            Map.put(session, :worktree_status, wt_status)
          end)

        {:ok, %{sessions: enriched}}
      end
    end)
  end

  defp update_session_title(
         %{assigns: %{sessions: %AsyncResult{ok?: true, loading: nil, result: sessions} = result}} =
           socket,
         id,
         title
       ) do
    if Enum.any?(sessions, &(&1.session_id == id)) do
      updated =
        Enum.map(sessions, fn session ->
          if session.session_id == id, do: %{session | title: title || id}, else: session
        end)

      assign(socket, :sessions, AsyncResult.ok(result, updated))
    else
      refresh_sessions(socket)
    end
  end

  defp update_session_title(socket, _id, _title), do: refresh_sessions(socket)

  defp fetch_registered_repo(encoded_repository) do
    with {:ok, workdir} <- Base.url_decode64(encoded_repository, padding: false),
         %{} = repo <- RepoManager.get_repo(workdir) do
      {:ok, Path.expand(repo["path"]), repo}
    else
      _ -> {:error, :unknown_repository}
    end
  end

  defp redirect_unknown_repository(socket) do
    socket
    |> put_flash(:error, "Repository is not registered.")
    |> redirect(to: ~p"/")
  end
end
