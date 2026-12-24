defmodule Sigma.Web.ProjectSettingsLive do
  use Sigma.Web, :live_view

  alias Phoenix.LiveView.AsyncResult
  alias Sigma.Agent.PluginInventory
  alias Sigma.Session.{ConfigManager, RepoManager}
  import Sigma.Web.ProjectSidebar

  @impl true
  def mount(%{"repository" => encoded_repository}, _session, socket) do
    case fetch_registered_repo(encoded_repository) do
      {:ok, workdir, repo} ->
        mcp_servers = ConfigManager.list_mcp_servers()

        socket =
          socket
          |> assign(:active_tab, :repository)
          |> assign(:encoded_repository, encoded_repository)
          |> assign(:workdir, workdir)
          |> assign(:repo, repo)
          |> assign(:name_input, repo["name"] || Path.basename(workdir))
          |> assign(:path_input, workdir)
          |> assign(:mcp_servers, mcp_servers)
          |> assign(:selected_mcp_server_ids, repo_mcp_server_ids(repo, mcp_servers))
          |> assign(:error, nil)
          |> load_plugin_mcp_servers()

        {:ok, socket}

      {:error, :unknown_repository} ->
        {:ok, redirect_unknown_repository(socket)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex min-h-[calc(100dvh-4rem)] flex-col md:flex-row">
      <.project_sidebar
        workdir={@workdir}
        encoded_repository={@encoded_repository}
        active_item={:settings}
      />

      <main class="min-w-0 flex-1 bg-surface p-4 font-sans text-on-surface md:p-8">
        <div class="w-full">
          <div class="mb-8 border-b border-outline-variant pb-6">
            <h1 class="font-display text-4xl font-bold">Project Settings</h1>
            <p class="text-on-surface-variant mt-2 text-lg">
              Rename this project or update its directory if you moved it on disk.
            </p>
          </div>

          <div :if={@repo == nil} class="bg-error/10 border border-error rounded-xl p-4 mb-6">
            <p class="text-error font-medium">
              This workspace is not in the repository list. Settings cannot be edited.
            </p>
          </div>

          <.dm_card :if={@repo} variant="bordered" class="mb-8 bg-surface-container-low">
            <:title>
              <div class="flex items-center gap-3 py-1">
                <%!-- WORKAROUND(upstream): duskmoon-dev/design#9. Use folder-edit when published. --%>
                <.dm_icon name="ui:edit" class="w-5 h-5 text-primary" />
                <span class="font-bold text-lg">General</span>
              </div>
            </:title>

            <form phx-submit="save" class="space-y-6 p-2">
              <.dm_input
                name="name"
                value={@name_input}
                label="Display Name"
                helper="Shown in the sidebar and on the repository card."
                required={true}
                class="w-full"
              />

              <.dm_input
                name="path"
                value={@path_input}
                label="Directory Path"
                helper="Use this when you have moved the project to a new location on disk. Existing sessions will be relocated to follow the new path."
                required={true}
                field_class="font-mono"
                class="w-full"
              />

              <div class="space-y-3">
                <div class="flex items-center gap-2 text-on-surface">
                  <.dm_icon name="ui:server-network" class="w-5 h-5 text-primary" />
                  <span class="font-semibold">MCP Servers</span>
                </div>

                <div
                  :if={
                    map_size(@mcp_servers) == 0 and plugin_mcp_servers_empty?(@plugin_mcp_servers)
                  }
                  class="rounded-xl border border-dashed border-outline-variant p-4 text-sm text-on-surface-variant"
                >
                  No global MCP servers configured.
                </div>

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

                <.async_result :let={plugin_mcp_servers} assign={@plugin_mcp_servers}>
                  <:loading>
                    <div class="flex items-center gap-3 rounded-xl border border-outline-variant p-3 text-sm text-on-surface-variant">
                      <.dm_loading_spinner size="sm" />
                      <span>Loading plugin MCP servers...</span>
                    </div>
                  </:loading>
                  <:failed>
                    <div class="rounded-xl border border-error/30 bg-error/10 p-3 text-sm text-error">
                      Could not load plugin MCP servers.
                    </div>
                  </:failed>
                  <p :if={plugin_mcp_servers != []} class="text-sm text-on-surface-variant">
                    Plugin MCP servers inherit global settings. Confirming a change saves it immediately for new sessions in this project.
                  </p>
                  <div
                    :for={plugin_server <- plugin_mcp_servers}
                    class="flex flex-wrap items-start justify-between gap-3 p-3 rounded-xl border border-secondary/30 bg-surface-container"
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
                    <.plugin_mcp_actions server={plugin_server} />
                  </div>
                </.async_result>
              </div>

              <div :if={@error} class="bg-error/10 border border-error rounded-lg p-3 text-error text-sm flex items-center gap-2">
                <.dm_icon name="ui:error-circle" class="w-4 h-4" />
                {@error}
              </div>

              <div class="flex justify-end gap-3 pt-2">
                <.dm_link navigate={~p"/repository/#{@encoded_repository}"} class="btn btn-ghost">
                  Cancel
                </.dm_link>
                <.dm_btn type="submit" variant="primary">
                  Save Changes
                </.dm_btn>
              </div>
            </form>
          </.dm_card>

          <.dm_card :if={@repo} variant="bordered" class="bg-surface-container-low border-error/40">
            <:title>
              <div class="flex items-center gap-3 py-1">
                <.dm_icon name="ui:warning-triangle" class="w-5 h-5 text-error" />
                <span class="font-bold text-lg">Danger Zone</span>
              </div>
            </:title>

            <div class="p-2">
              <p class="text-sm text-on-surface-variant mb-4">
                Remove this repository from the list. Existing session files on disk are kept; you can re-add the directory later to get back to them.
              </p>
              <.dm_btn
                phx-click="remove"
                id="remove-repo-btn"
                variant="error"
                confirm="Remove this repository from the list? Session files will be kept on disk."
                confirm_title="Remove Repository"
              >
                <:prefix><.dm_icon name="ui:trash" class="w-4 h-4" /></:prefix>
                Remove Repository
              </.dm_btn>
            </div>
          </.dm_card>
        </div>
      </main>
    </div>
    """
  end

  @impl true
  def handle_event("theme_changed", _, socket) do
    {:noreply, socket}
  end

  def handle_event("toggle_plugin_mcp", %{"id" => id, "enabled" => enabled}, socket)
      when enabled in ["true", "false", "inherit"] do
    case Enum.find(socket.assigns.plugin_mcp_servers.result || [], &(&1.row_id == id)) do
      nil ->
        {:noreply, socket}

      server ->
        value = if enabled == "inherit", do: :inherit, else: enabled == "true"

        case RepoManager.set_availability(
               socket.assigns.workdir,
               [],
               [server.component_key],
               value
             ) do
          {:ok, _repo} ->
            {:noreply, load_plugin_mcp_servers(socket)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Could not update project MCP settings.")}
        end
    end
  end

  @impl true
  def handle_event("save", %{"name" => name, "path" => raw_path} = params, socket) do
    old_path = socket.assigns.workdir
    new_path = Path.expand(String.trim(raw_path))
    new_name = String.trim(name)
    mcp_server_ids = params |> Map.get("mcp_server_ids", []) |> List.wrap()

    cond do
      new_name == "" ->
        {:noreply, assign(socket, :error, "Display name cannot be empty.")}

      !File.dir?(new_path) ->
        {:noreply, assign(socket, :error, "Directory does not exist: #{new_path}")}

      true ->
        case apply_changes(old_path, new_path, new_name, mcp_server_ids) do
          {:ok, new_encoded} ->
            {:noreply,
             socket
             |> put_flash(:info, "Project settings saved.")
             |> push_navigate(to: ~p"/repository/#{new_encoded}/settings")}

          {:error, :path_conflict} ->
            {:noreply,
             assign(
               socket,
               :error,
               "Another repository already uses this directory."
             )}

          {:error, :not_found} ->
            {:noreply, assign(socket, :error, "This repository is no longer in the list.")}

          {:error, {:repository_key_too_long, message}} ->
            {:noreply, assign(socket, :error, "Could not save: #{message}")}

          {:error, reason} ->
            {:noreply, assign(socket, :error, "Could not save: #{inspect(reason)}")}
        end
    end
  end

  @impl true
  def handle_event("remove", _, socket) do
    RepoManager.remove_repo(socket.assigns.workdir)
    {:noreply, socket |> put_flash(:info, "Repository removed.") |> push_navigate(to: ~p"/")}
  end

  defp apply_changes(old_path, new_path, new_name, mcp_server_ids) do
    updates = %{
      "name" => new_name,
      "path" => new_path,
      "mcp_server_ids" => Enum.uniq(mcp_server_ids)
    }

    with :ok <- ConfigManager.validate_repository_key(new_path),
         :ok <- preflight_repo_update(old_path, new_path),
         {:ok, rename_result} <- rename_sessions_dir(old_path, new_path),
         {:ok, _entry} <- update_repo_after_sessions_move(old_path, updates, rename_result) do
      {:ok, Base.url_encode64(new_path, padding: false)}
    end
  end

  defp preflight_repo_update(old_path, new_path) do
    old_path = Path.expand(old_path)
    new_path = Path.expand(new_path)

    cond do
      is_nil(RepoManager.get_repo(old_path)) ->
        {:error, :not_found}

      new_path != old_path and RepoManager.get_repo(new_path) ->
        {:error, :path_conflict}

      true ->
        :ok
    end
  end

  defp rename_sessions_dir(same, same), do: {:ok, :not_moved}

  defp rename_sessions_dir(old_path, new_path) do
    with {:ok, old_dir} <- existing_sessions_dir(old_path) do
      new_dir = ConfigManager.sessions_dir(new_path)
      new_legacy_dir = ConfigManager.legacy_sessions_dir(new_path)

      cond do
        is_nil(old_dir) ->
          {:ok, :not_moved}

        target_sessions_dir_exists?(new_dir, old_dir) ->
          {:error, :sessions_dir_conflict}

        target_sessions_dir_exists?(new_legacy_dir, old_dir) ->
          {:error, :sessions_dir_conflict}

        true ->
          rename_sessions_dir_path(old_dir, new_dir)
      end
    end
  end

  defp rename_sessions_dir_path(old_dir, new_dir) do
    case File.rename(old_dir, new_dir) do
      :ok ->
        {:ok, {:moved_sessions_dir, old_dir, new_dir}}

      {:error, reason} ->
        {:error, {:sessions_dir_rename_failed, old_dir, new_dir, reason}}
    end
  end

  defp update_repo_after_sessions_move(old_path, updates, rename_result) do
    case RepoManager.update_repo(old_path, updates) do
      {:ok, _entry} = result ->
        result

      {:error, reason} ->
        {:error, repo_update_failed_after_sessions_move_reason(reason, rename_result)}
    end
  end

  defp repo_update_failed_after_sessions_move_reason(reason, :not_moved), do: reason

  defp repo_update_failed_after_sessions_move_reason(
         reason,
         {:moved_sessions_dir, old_dir, new_dir}
       ) do
    {:repo_update_failed_after_sessions_move, reason, old_dir, new_dir}
  end

  defp target_sessions_dir_exists?(target_dir, source_dir) do
    target_dir != source_dir and File.exists?(target_dir)
  end

  defp existing_sessions_dir(path) do
    sessions_dir = ConfigManager.sessions_dir(path)
    legacy_sessions_dir = ConfigManager.legacy_sessions_dir(path)

    case {File.dir?(sessions_dir), File.dir?(legacy_sessions_dir)} do
      {true, true} ->
        {:error, :multiple_source_sessions_dirs}

      {true, false} ->
        {:ok, sessions_dir}

      {false, true} ->
        {:ok, legacy_sessions_dir}

      {false, false} ->
        {:ok, nil}
    end
  end

  defp load_plugin_mcp_servers(socket) do
    workdir = socket.assigns.workdir

    assign_async(socket, :plugin_mcp_servers, fn ->
      {:ok, %{plugin_mcp_servers: PluginInventory.mcp_servers(workdir)}}
    end)
  end

  defp plugin_mcp_actions(%{server: server} = assigns) do
    subject =
      if server.server_count > 1,
        do: "all #{server.server_count} MCP servers from #{server.plugin_name}",
        else: "#{server.server_name} from #{server.plugin_name}"

    assigns =
      assign(assigns,
        id: "project-mcp-" <> Base.url_encode64(server.row_id, padding: false),
        subject: subject,
        action: if(server.enabled?, do: "Disable", else: "Enable")
      )

    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <span class="text-xs text-on-surface-variant">
        {if @server.enabled?, do: "Enabled", else: "Disabled"} · {if @server.overridden?, do: "Project", else: "Global"}
      </span>
      <.dm_btn id={@id} type="button" variant="outline" size="sm"
        confirm_title={"#{@action} plugin MCP"} confirm={"#{@action} #{@subject} for this project?"} confirm_text={@action}
        phx-click="toggle_plugin_mcp" phx-value-id={@server.row_id} phx-value-enabled={to_string(!@server.enabled?)}>
        {@action}{if @server.server_count > 1, do: " all"}
      </.dm_btn>
      <.dm_btn :if={@server.overridden?} id={@id <> "-inherit"} type="button" variant="ghost" size="sm"
        confirm_title="Use global settings" confirm={"Use global settings for #{@subject}?"} confirm_text="Use global"
        phx-click="toggle_plugin_mcp" phx-value-id={@server.row_id} phx-value-enabled="inherit">
        Use global
      </.dm_btn>
    </div>
    """
  end

  defp plugin_mcp_servers_empty?(%AsyncResult{ok?: true, result: []}), do: true
  defp plugin_mcp_servers_empty?(_), do: false

  defp repo_mcp_server_ids(%{"mcp_server_ids" => ids}, servers) when is_list(ids) do
    Enum.filter(ids, &Map.has_key?(servers, &1))
  end

  defp repo_mcp_server_ids(_, _), do: []

  defp mcp_server_summary(%{"type" => "stdio", "command" => command} = server) do
    Enum.join([command | server["args"] || []], " ")
  end

  defp mcp_server_summary(%{"type" => type, "url" => url}), do: "#{type}: #{url}"
  defp mcp_server_summary(server), do: inspect(server)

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
