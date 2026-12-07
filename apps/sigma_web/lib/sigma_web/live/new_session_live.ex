defmodule Sigma.Web.NewSessionLive do
  use Sigma.Web, :live_view

  alias Sigma.Session.{ConfigEvents, ConfigManager, Models, RepoManager, SessionFiles}
  alias Sigma.Agent.{ContextPolicy, PluginInventory}
  alias Phoenix.LiveView.AsyncResult
  import Sigma.Web.ProjectSidebar

  @impl true
  def mount(%{"repository" => encoded_repository} = params, _session, socket) do
    case fetch_registered_repo(encoded_repository) do
      {:ok, workdir, _repo} ->
        if connected?(socket), do: ConfigEvents.subscribe()
        sessions_dir = get_sessions_dir(workdir)

        socket =
          socket
          |> assign(:active_tab, :repository)
          |> assign(:workdir, workdir)
          |> assign(:encoded_repository, encoded_repository)
          |> assign(:sessions_dir, sessions_dir)
          |> assign(:branches, [])
          |> assign(:worktrees, [])
          |> assign(:selected_branch, nil)
          |> assign(:mode, :project_dir)
          |> assign(:selected_worktree, nil)
          |> assign(:worktree_name, "")
          |> assign(:mcp_servers, %{})
          |> assign(:plugin_mcp_servers, [])
          |> assign(:selected_mcp_server_ids, [])
          |> assign(:model_options, [])
          |> assign(:selected_model_value, nil)
          |> assign(:context_limit_input, "")
          |> assign(:skill_reference, params["skill"])
          |> assign(:session_options_loading, true)
          |> assign(:session_options, AsyncResult.loading())
          |> start_async(:session_options, fn -> load_session_options(workdir) end)

        {:ok, socket}

      {:error, :unknown_repository} ->
        {:ok, redirect_unknown_repository(socket)}
    end
  end

  defp load_session_options(workdir) do
    branches = list_git_branches(workdir)
    worktrees = list_existing_worktrees(workdir)
    mcp_servers = ConfigManager.list_mcp_servers()
    plugin_mcp_servers = PluginInventory.mcp_servers()
    system_config = ConfigManager.get_config()
    active_provider_id = system_config["active_provider_id"]
    model_options = model_options(system_config, active_provider_id)

    selected_mcp_server_ids =
      RepoManager.mcp_server_ids(workdir) |> filter_mcp_server_ids(mcp_servers)

    {:ok,
     %{
       branches: branches,
       worktrees: worktrees,
       mcp_servers: mcp_servers,
       plugin_mcp_servers: plugin_mcp_servers,
       selected_mcp_server_ids: selected_mcp_server_ids,
       model_options: model_options,
       selected_model_value: default_model_value(system_config, active_provider_id)
     }}
  end

  @impl true
  def handle_async(:session_options, {:ok, {:ok, options}}, socket) do
    config = ConfigManager.get_config()

    {:noreply,
     socket
     |> assign(:branches, options.branches)
     |> assign(:worktrees, options.worktrees)
     |> assign(:selected_branch, List.first(options.branches))
     |> assign(:selected_worktree, List.first(options.worktrees))
     |> assign(:mcp_servers, options.mcp_servers)
     |> assign(:plugin_mcp_servers, options.plugin_mcp_servers)
     |> assign(:selected_mcp_server_ids, options.selected_mcp_server_ids)
     |> assign(:model_options, model_options(config, config["active_provider_id"]))
     |> assign(:selected_model_value, default_model_value(config, config["active_provider_id"]))
     |> assign(:session_options_loading, false)
     |> assign(:session_options, AsyncResult.ok(socket.assigns.session_options, true))}
  end

  def handle_async(:session_options, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:session_options_loading, false)
     |> assign(:session_options, AsyncResult.failed(socket.assigns.session_options, reason))
     |> put_flash(:error, "Could not load session options: #{inspect(reason)}")}
  end

  def handle_async(:session_options, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:session_options_loading, false)
     |> assign(
       :session_options,
       AsyncResult.failed(socket.assigns.session_options, {:exit, reason})
     )
     |> put_flash(:error, "Could not load session options: #{inspect(reason)}")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex min-h-[calc(100dvh-4rem)] flex-col md:flex-row">
      <!-- Sidebar -->
      <.project_sidebar
        workdir={@workdir}
        encoded_repository={@encoded_repository}
        active_item={:new_session}
      />

      <!-- Content -->
      <main class="min-w-0 flex-1 bg-surface p-4 font-sans text-on-surface md:p-8">
        <div class="w-full">
          <div class="mb-8 border-b border-outline-variant pb-6">
            <h1 class="font-display text-4xl font-bold">New Session</h1>
            <p class="text-on-surface-variant mt-2 text-lg">
              Configure your working environment for this session.
            </p>
          </div>

          <div class="space-y-6">
            <div
              :if={@skill_reference not in [nil, ""]}
              class="rounded-xl border border-primary/30 bg-primary/5 p-4 text-sm text-on-surface"
            >
              <p class="font-semibold">Skill selected</p>
              <code class="mt-1 block font-mono text-xs">/{@skill_reference}</code>
              <p class="mt-2 text-on-surface-variant">Create the session, then review and send the preselected skill command from the chat composer.</p>
            </div>

            <div
              :if={@session_options_loading}
              class="rounded-xl border border-outline-variant bg-surface-container-low p-4"
            >
              <div class="flex items-center gap-3 text-sm text-on-surface-variant">
                <.dm_loading_spinner size="sm" />
                <span>Loading session options...</span>
              </div>
            </div>

            <!-- Branch selection (searchable) -->
            <.dm_card :if={!Enum.empty?(@branches)} variant="bordered" class="bg-surface-container-low">
              <:title>
                <div class="flex items-center gap-2 text-on-surface py-1">
                  <.dm_mdi name="source-branch" class="w-5 h-5 text-primary" />
                  <span class="font-semibold">Branch</span>
                </div>
              </:title>
              <div class="py-4 px-1">
                <.dm_autocomplete
                  id="branch-autocomplete"
                  name="branch"
                  value={@selected_branch}
                  placeholder="Search branches…"
                  options={Enum.map(@branches, &%{value: &1, label: &1})}
                  clearable={false}
                  class="w-full"
                  phx-hook="AutocompleteHook"
                  data-event="select_branch"
                />
              </div>
            </.dm_card>

            <!-- Working directory mode -->
            <.dm_card variant="bordered" class="bg-surface-container-low">
              <:title>
                <div class="flex items-center gap-2 text-on-surface py-1">
                  <.dm_mdi name="folder-cog-outline" class="w-5 h-5 text-primary" />
                  <span class="font-semibold">Working Directory</span>
                </div>
              </:title>
              <div class="py-4 px-1 space-y-3">
                <.mode_option
                  id="mode-project-dir"
                  value={:project_dir}
                  current_mode={@mode}
                  label="Use project directory"
                  description={@workdir}
                  icon="folder-outline"
                />

                <.mode_option
                  :if={!Enum.empty?(@branches)}
                  id="mode-create-worktree"
                  value={:create_worktree}
                  current_mode={@mode}
                  label="Create new worktree"
                  description={worktree_preview_path(assigns)}
                  icon="folder-plus-outline"
                />

                <.mode_option
                  :if={!Enum.empty?(@worktrees)}
                  id="mode-existing-worktree"
                  value={:existing_worktree}
                  current_mode={@mode}
                  label="Use existing worktree"
                  description="Select from existing worktrees below"
                  icon="folder-sync-outline"
                />

                <!-- Worktree name input (when creating a new worktree) -->
                <div :if={@mode == :create_worktree} class="mt-2 pl-4 border-l-2 border-primary space-y-3">
                  <div>
                    <label class="text-sm font-medium mb-2 block text-on-surface">
                      Worktree directory name
                    </label>
                    <form id="worktree-name-form" phx-change="update_worktree_name">
                      <input
                        type="text"
                        name="worktree_name"
                        value={@worktree_name}
                        class="input input-bordered w-full"
                        placeholder="worktree-xxxxxx (auto-generated)"
                        phx-debounce="200"
                      />
                    </form>
                    <p class="text-xs text-on-surface-variant mt-1">
                      Leave empty to auto-generate a name like
                      <code class="font-mono">worktree-a1b2c3</code>
                    </p>
                  </div>
                </div>

                <!-- Existing worktree selector -->
                <div
                  :if={@mode == :existing_worktree and !Enum.empty?(@worktrees)}
                  class="mt-2 pl-4 border-l-2 border-primary"
                >
                  <form id="worktree-select-form" phx-change="select_worktree">
                    <.dm_select
                      id="worktree-select"
                      name="worktree"
                      value={@selected_worktree && @selected_worktree.path}
                      class="w-full"
                    >
                      <option
                        :for={wt <- @worktrees}
                        value={wt.path}
                        selected={@selected_worktree && wt.path == @selected_worktree.path}
                      >
                        {wt.branch} — {wt.path}
                      </option>
                    </.dm_select>
                  </form>
                </div>
              </div>
            </.dm_card>

            <!-- Model selection -->
            <.dm_card :if={!Enum.empty?(@model_options)} variant="bordered" class="bg-surface-container-low">
              <:title>
                <div class="flex items-center gap-2 text-on-surface py-1">
                  <.dm_mdi name="hexagon-multiple-outline" class="w-5 h-5 text-primary" />
                  <span class="font-semibold">Model</span>
                </div>
              </:title>
              <div class="py-4 px-1">
                <form id="session-model-form" phx-change="select_model">
                  <.dm_select
                    id="session-model-select"
                    name="model"
                    value={@selected_model_value}
                    class="w-full"
                  >
                    <option :if={is_nil(@selected_model_value)} value="" disabled selected>Choose a model</option>
                    <option
                      :for={option <- @model_options}
                      value={option.value}
                      selected={option.value == @selected_model_value}
                    >
                      {option.label}
                    </option>
                  </.dm_select>
                </form>
                <p class="mt-2 text-xs text-on-surface-variant">
                  Stored with this session and restored when the session opens.
                </p>
                <form id="session-context-budget-form" phx-change="select_context_limit" class="mt-4">
                  <.dm_input id="session-context-budget" type="number" name="context_limit" min="1" step="1"
                    label="Context budget (tokens)" value={@context_limit_input}
                    placeholder={to_string(default_context_budget(assigns))} />
                  <p class="mt-2 text-xs text-on-surface-variant">Leave empty to use the model default ({default_context_budget(assigns)} tokens). You can adjust this in the session.</p>
                </form>
              </div>
            </.dm_card>
            <div :if={!@session_options_loading and Enum.empty?(@model_options)} class="rounded-xl border border-outline-variant p-4 text-sm">
              No configured models. <.link navigate={~p"/settings/models"} class="text-primary underline">Configure models</.link>
            </div>

            <!-- MCP server overrides -->
            <.dm_card :if={map_size(@mcp_servers) > 0 or @plugin_mcp_servers != []} variant="bordered" class="bg-surface-container-low">
              <:title>
                <div class="flex items-center gap-2 text-on-surface py-1">
                  <.dm_mdi name="server-network-outline" class="w-5 h-5 text-primary" />
                  <span class="font-semibold">MCP Servers</span>
                </div>
              </:title>
              <form :if={map_size(@mcp_servers) > 0} id="session-mcp-form" phx-change="select_mcp_servers" class="py-4 px-1 space-y-2">
                <label
                  :for={{id, server} <- @mcp_servers}
                  class="flex items-start gap-3 p-3 rounded-xl border border-outline-variant hover:border-outline cursor-pointer"
                >
                  <input
                    type="checkbox"
                    name="mcp_server_ids[]"
                    value={id}
                    checked={id in @selected_mcp_server_ids}
                    class="checkbox checkbox-primary mt-1"
                  />
                  <div class="min-w-0">
                    <p class="font-semibold text-sm text-on-surface">{id}</p>
                    <p class="text-xs text-on-surface-variant font-mono break-all">
                      {mcp_server_summary(server)}
                    </p>
                  </div>
                </label>
              </form>
              <div :if={@plugin_mcp_servers != []} class="py-2 px-1 space-y-2">
                <div
                  :for={plugin_server <- @plugin_mcp_servers}
                  class="flex items-start justify-between gap-3 p-3 rounded-xl border border-secondary/30 bg-surface-container"
                >
                  <div class="min-w-0">
                    <div class="flex flex-wrap items-center gap-2">
                      <p class="font-semibold text-sm text-on-surface">{plugin_server.server_name}</p>
                      <.dm_badge variant="secondary" size="sm">Plugin: {plugin_server.plugin_name}</.dm_badge>
                    </div>
                    <p class="text-xs text-on-surface-variant font-mono break-all mt-1">
                      {mcp_server_summary(plugin_server.server)}
                    </p>
                  </div>
                  <span class="shrink-0 text-xs text-on-surface-variant">Active from plugin</span>
                </div>
              </div>
            </.dm_card>

            <!-- Path preview -->
            <div class="bg-surface-container rounded-xl p-4 border border-outline-variant">
              <p class="text-xs text-on-surface-variant uppercase tracking-wider font-bold mb-2">
                Session working directory
              </p>
              <code class="text-sm font-mono break-all">{effective_path(assigns)}</code>
            </div>

            <!-- Actions -->
            <div class="flex gap-4 justify-end pt-2">
              <.dm_link navigate={~p"/repository/#{@encoded_repository}"} class="btn btn-ghost">
                Cancel
              </.dm_link>
              <.dm_btn
                id="create-session-btn"
                phx-click="create_session"
                variant="primary"
                size="lg"
                disabled={@session_options_loading}
              >
                <:prefix><.dm_mdi name="plus" class="w-5 h-5" /></:prefix>
                Create Session
              </.dm_btn>
            </div>
          </div>
        </div>
      </main>
    </div>
    """
  end

  defp mode_option(assigns) do
    assigns = assign(assigns, :selected, assigns.value == assigns.current_mode)

    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="set_mode"
      phx-value-mode={@value}
      class={[
        "w-full text-left p-4 rounded-xl border-2 transition-all duration-200 cursor-pointer",
        if(@selected,
          do: "border-primary bg-primary/5",
          else: "border-outline-variant hover:border-outline bg-transparent"
        )
      ]}
    >
      <div class="flex items-start gap-3">
        <.dm_mdi
          name={@icon}
          class={[
            "w-5 h-5 mt-0.5 shrink-0",
            if(@selected, do: "text-primary", else: "text-on-surface-variant")
          ]}
        />
        <div class="min-w-0 flex-1">
          <p class={[
            "font-semibold text-sm",
            if(@selected, do: "text-primary", else: "text-on-surface")
          ]}>
            {@label}
          </p>
          <p class="text-xs text-on-surface-variant mt-0.5 break-all font-mono">{@description}</p>
        </div>
        <div class={[
          "ml-auto w-4 h-4 rounded-full border-2 shrink-0 mt-0.5 flex items-center justify-center",
          if(@selected, do: "border-primary", else: "border-outline")
        ]}>
          <div :if={@selected} class="w-2 h-2 rounded-full bg-primary"></div>
        </div>
      </div>
    </button>
    """
  end

  defp worktree_preview_path(assigns) do
    name =
      if assigns.worktree_name != "",
        do: assigns.worktree_name,
        else: "worktree-xxxxxx"

    if assigns.selected_branch,
      do: Path.join([assigns.workdir, ".trees", name]),
      else: "Select a branch first"
  end

  defp mcp_server_summary(%{"type" => "stdio", "command" => command} = server) do
    Enum.join([command | server["args"] || []], " ")
  end

  defp mcp_server_summary(%{"type" => type, "url" => url}), do: "#{type}: #{url}"
  defp mcp_server_summary(server), do: inspect(server)

  defp model_options(system_config, active_provider_id) do
    system_config
    |> Models.available()
    |> Enum.sort_by(fn model ->
      {model.provider_id != active_provider_id, model.provider_name, model.provider_id}
    end)
    |> Enum.map(fn model ->
      Map.merge(model, %{
        value: model_option_value(model.provider_id, model.model_id),
        label: "#{model.provider_name}: #{model.name}"
      })
    end)
  end

  defp default_model_value(system_config, active_provider_id) do
    model_id = system_config["default_model_id"]

    if Enum.any?(
         Models.available(system_config),
         &(&1.provider_id == active_provider_id and &1.model_id == model_id)
       ) do
      model_option_value(active_provider_id, model_id)
    end
  end

  defp default_context_budget(assigns) do
    model = selected_model(assigns.model_options, assigns.selected_model_value)
    {:ok, limit} = ContextPolicy.new_session_limit(if(model, do: model.metadata, else: %{}))
    limit
  end

  defp model_option_value(provider_id, model_id) do
    Formata.JSON.encode!(%{"provider_id" => provider_id, "model_id" => model_id})
  end

  defp effective_path(assigns) do
    case assigns.mode do
      :project_dir ->
        assigns.workdir

      :create_worktree ->
        if assigns.selected_branch do
          name =
            if assigns.worktree_name != "",
              do: assigns.worktree_name,
              else: "worktree-xxxxxx"

          Path.join([assigns.workdir, ".trees", name])
        else
          assigns.workdir
        end

      :existing_worktree ->
        case assigns.selected_worktree do
          %{path: path} -> path
          _ -> assigns.workdir
        end
    end
  end

  @impl true
  def handle_event("theme_changed", _, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("select_branch", %{"branch" => branch}, socket) do
    {:noreply, assign(socket, :selected_branch, branch)}
  end

  @impl true
  def handle_event("set_mode", %{"mode" => mode}, socket) do
    mode_atom =
      case mode do
        "create_worktree" -> :create_worktree
        "existing_worktree" -> :existing_worktree
        _ -> :project_dir
      end

    {:noreply, assign(socket, :mode, mode_atom)}
  end

  @impl true
  def handle_event("update_worktree_name", %{"worktree_name" => name}, socket) do
    {:noreply, assign(socket, :worktree_name, String.trim(name))}
  end

  @impl true
  def handle_event("select_worktree", %{"worktree" => path}, socket) do
    worktree = Enum.find(socket.assigns.worktrees, fn wt -> wt.path == path end)
    {:noreply, assign(socket, :selected_worktree, worktree)}
  end

  @impl true
  def handle_event("select_mcp_servers", params, socket) do
    ids = params |> Map.get("mcp_server_ids", []) |> List.wrap()
    {:noreply, assign(socket, :selected_mcp_server_ids, ids)}
  end

  @impl true
  def handle_event("select_model", %{"model" => selected}, socket) do
    options = model_options(ConfigManager.get_config(), nil)

    if valid_model_value?(options, selected) do
      {:noreply, assign(socket, :selected_model_value, selected)}
    else
      {:noreply, put_flash(socket, :error, "Unknown model selection.")}
    end
  end

  @impl true
  def handle_event("select_context_limit", %{"context_limit" => value}, socket) do
    {:noreply, assign(socket, :context_limit_input, value)}
  end

  @impl true
  def handle_event("create_session", _, %{assigns: %{session_options_loading: true}} = socket) do
    {:noreply, put_flash(socket, :info, "Session options are still loading.")}
  end

  @impl true
  def handle_event("create_session", _, socket) do
    workdir = socket.assigns.workdir
    branch = socket.assigns.selected_branch
    mode = socket.assigns.mode
    sessions_dir = socket.assigns.sessions_dir

    options = model_options(ConfigManager.get_config(), nil)

    with %{} = model <- selected_model(options, socket.assigns.selected_model_value),
         {:ok, _config} <- Models.resolve(model.provider_id, model.model_id),
         {:ok, limit} <-
           ContextPolicy.new_session_limit(model.metadata, socket.assigns.context_limit_input),
         {:ok, cwd, is_worktree, worktree_meta} <- session_workdir(socket, workdir, branch, mode) do
      meta =
        %{
          cwd: cwd,
          branch: worktree_meta[:branch] || branch,
          worktree: is_worktree,
          worktree_origin: worktree_meta[:origin],
          mcp_server_ids: socket.assigns.selected_mcp_server_ids,
          context_limit: limit
        }
        |> then(fn base ->
          if is_binary(worktree_meta[:target_branch]) and worktree_meta[:target_branch] != "" do
            Map.put(base, :worktree_target_branch, worktree_meta[:target_branch])
          else
            base
          end
        end)

      case create_session_files(
             sessions_dir,
             meta,
             cwd,
             {model.provider_id, model.model_id}
           ) do
        {:ok, session_id} ->
          {:noreply,
           push_navigate(socket,
             to: ~p"/repository/#{socket.assigns.encoded_repository}/sessions/#{session_id}"
           )}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Could not create session.")}
      end
    else
      nil ->
        {:noreply,
         put_flash(socket, :error, "Choose a configured model before creating a session.")}

      {:error, :model_unavailable} ->
        {:noreply,
         put_flash(socket, :error, "Choose a configured model before creating a session.")}

      {:error, :invalid_context_limit} ->
        {:noreply, put_flash(socket, :error, "Context budget must be a positive integer.")}

      {:error, message} ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_info({:models_changed, _agent_dir}, socket) do
    config = ConfigManager.get_config()
    options = model_options(config, config["active_provider_id"])
    selected = socket.assigns.selected_model_value

    {:noreply,
     assign(socket,
       model_options: options,
       selected_model_value: if(valid_model_value?(options, selected), do: selected)
     )}
  end

  defp session_workdir(socket, workdir, branch, :create_worktree) do
    dir_name =
      if socket.assigns.worktree_name != "",
        do: socket.assigns.worktree_name,
        else: "worktree-#{:crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower)}"

    with :ok <- validate_worktree_branch(socket, workdir, branch),
         true <- valid_worktree_name?(dir_name),
         {:ok, worktree_path} <- resolve_worktree_path(workdir, dir_name),
         {:ok, worktree_path} <- reserve_worktree_path(worktree_path),
         {:ok, worktree_path} <- create_worktree(workdir, worktree_path, branch) do
      target_branch = Sigma.Coding.GitWorktree.default_target_branch(workdir)

      {:ok, worktree_path, true,
       %{origin: "sigma_created", branch: branch, target_branch: target_branch}}
    else
      false -> {:error, "Invalid worktree name"}
      {:error, message} -> {:error, message}
    end
  end

  defp session_workdir(socket, workdir, _branch, :existing_worktree) do
    case socket.assigns.selected_worktree do
      %{path: path} = wt ->
        {:ok, path, true, %{origin: "user_attached", branch: Map.get(wt, :branch)}}

      _ ->
        {:ok, workdir, false, %{origin: "none"}}
    end
  end

  defp session_workdir(_socket, workdir, _branch, _mode),
    do: {:ok, workdir, false, %{origin: "none"}}

  defp create_session_files(sessions_dir, meta, cwd, initial_model, attempts \\ 8)

  defp create_session_files(_sessions_dir, _meta, _cwd, _model, 0),
    do: {:error, :session_id_conflict}

  defp create_session_files(sessions_dir, meta, cwd, initial_model, attempts) do
    session_id = generate_session_id()

    case SessionFiles.create(sessions_dir, session_id, meta, cwd, model: initial_model) do
      :ok ->
        {:ok, session_id}

      {:error, :already_exists} ->
        create_session_files(sessions_dir, meta, cwd, initial_model, attempts - 1)

      {:error, _reason} = error ->
        error
    end
  end

  defp generate_session_id do
    suffix = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    "session_#{suffix}"
  end

  defp valid_model_value?(model_options, selected),
    do: not is_nil(selected_model(model_options, selected))

  defp selected_model(model_options, selected) when is_binary(selected) do
    Enum.find(model_options, &(&1.value == selected))
  end

  defp selected_model(_model_options, _selected), do: nil

  defp validate_worktree_branch(_socket, _workdir, branch)
       when not is_binary(branch) or branch == "" do
    {:error, "Select a branch before creating a worktree"}
  end

  defp validate_worktree_branch(socket, workdir, branch) do
    if branch in socket.assigns.branches and current_git_branch?(workdir, branch) do
      :ok
    else
      {:error, "Select a valid branch before creating a worktree"}
    end
  end

  defp current_git_branch?(workdir, branch) do
    case System.cmd(
           "git",
           ["-C", workdir, "show-ref", "--verify", "--quiet", "refs/heads/#{branch}"],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> true
      _ -> false
    end
  end

  defp valid_worktree_name?(name) when is_binary(name) do
    name not in [".", ".."] and
      Path.basename(name) == name and
      String.match?(name, ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/)
  end

  defp valid_worktree_name?(_name), do: false

  defp resolve_worktree_path(workdir, dir_name) do
    trees_root = Path.expand(Path.join(workdir, ".trees"))

    with :ok <- ensure_worktree_root(trees_root) do
      worktree_path = Path.expand(Path.join(trees_root, dir_name))

      if String.starts_with?(worktree_path <> "/", trees_root <> "/") do
        {:ok, worktree_path}
      else
        {:error, "Invalid worktree name"}
      end
    end
  end

  defp reserve_worktree_path(worktree_path) do
    case File.mkdir(worktree_path) do
      :ok -> {:ok, worktree_path}
      {:error, _reason} -> {:error, "Invalid worktree path"}
    end
  end

  defp ensure_worktree_root(trees_root) do
    case File.lstat(trees_root) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:ok, _stat} ->
        {:error, "Invalid worktree root"}

      {:error, :enoent} ->
        with :ok <- File.mkdir_p(trees_root),
             {:ok, %File.Stat{type: :directory}} <- File.lstat(trees_root) do
          :ok
        else
          _ -> {:error, "Invalid worktree root"}
        end

      {:error, _reason} ->
        {:error, "Invalid worktree root"}
    end
  end

  defp create_worktree(workdir, worktree_path, branch) do
    case System.cmd("git", ["-C", workdir, "worktree", "add", worktree_path, branch],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        {:ok, worktree_path}

      {output, _status} ->
        File.rmdir(worktree_path)
        {:error, "Failed to create worktree: #{String.trim(output)}"}
    end
  end

  defp get_sessions_dir(workdir) do
    Sigma.Session.ConfigManager.ensure_sessions_dir(workdir)
  end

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

  defp list_git_branches(workdir) do
    case System.cmd("git", ["-C", workdir, "branch", "--format=%(refname:short)"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end

  defp list_existing_worktrees(workdir) do
    case System.cmd("git", ["-C", workdir, "worktree", "list", "--porcelain"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        output
        |> String.split("\n\n", trim: true)
        |> Enum.map(&parse_worktree_entry/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.reject(fn wt -> wt.path == workdir end)

      _ ->
        []
    end
  end

  defp parse_worktree_entry(entry) do
    lines = String.split(entry, "\n", trim: true)

    path =
      Enum.find_value(lines, fn line ->
        case String.split(line, " ", parts: 2) do
          ["worktree", p] -> p
          _ -> nil
        end
      end)

    branch =
      Enum.find_value(lines, fn line ->
        case String.split(line, " ", parts: 2) do
          ["branch", b] -> Path.basename(b)
          _ -> nil
        end
      end)

    if path, do: %{path: path, branch: branch}, else: nil
  end

  defp filter_mcp_server_ids(ids, servers) do
    Enum.filter(ids, &Map.has_key?(servers, &1))
  end
end
