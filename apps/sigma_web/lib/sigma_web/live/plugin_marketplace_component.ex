defmodule Sigma.Web.PluginMarketplaceComponent do
  use Sigma.Web, :live_component

  alias Sigma.Agent.{PluginInstallations, PluginInventory}
  alias Sigma.Session.ConfigManager
  alias Sigma.Web.SettingsDataGrid

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       sources: nil,
       enabled_sources: nil,
       catalog_revision: nil,
       catalogs: [],
       selected: MapSet.new(),
       loading: false,
       busy: nil,
       error: nil,
       activation_error: nil,
       catalog_error: nil,
       editing_marketplace: nil,
       edit_form: nil,
       edit_error: nil,
       form: to_form(%{}, as: :marketplace)
     )}
  end

  @impl true
  def update(%{page_selection: {ids, selected?}}, socket),
    do: {:ok, select_plugins(socket, ids, selected?)}

  def update(%{matching_selection: {ids, selected?}}, socket),
    do: {:ok, select_plugins(socket, ids, selected?)}

  def update(%{clear_selection: true}, socket),
    do: {:ok, assign(socket, :selected, MapSet.new())}

  def update(assigns, socket) do
    config = ConfigManager.get_plugin_config()
    sources = ConfigManager.plugin_marketplaces(config || %{})
    enabled_sources = Enum.filter(sources, &(&1["enabled"] != false))

    reload? =
      assigns.panel == :plugins and
        (enabled_sources != socket.assigns.enabled_sources or
           assigns.catalog_revision != socket.assigns.catalog_revision)

    socket = assign(socket, assigns)
    socket = assign(socket, config: config, sources: sources, enabled_sources: enabled_sources)

    socket =
      if assigns.panel == :marketplaces do
        credentials =
          ConfigManager.get_config()["credentials"]
          |> Map.new(fn {id, credential} -> {id, credential["name"] || id} end)

        editing =
          case socket.assigns.editing_marketplace do
            %{"registryUrl" => editing_url} ->
              Enum.find(sources, &(&1["registryUrl"] == editing_url))

            _ ->
              nil
          end

        socket
        |> assign(:credentials, credentials)
        |> assign(:editing_marketplace, editing)
        |> then(fn sock ->
          if is_nil(editing), do: assign(sock, edit_form: nil, edit_error: nil), else: sock
        end)
      else
        if reload?, do: load_catalogs(socket), else: socket
      end

    {:ok, socket}
  end

  @impl true
  def render(%{panel: :marketplaces} = assigns) do
    assigns =
      assign(assigns,
        rows:
          Enum.map(assigns.sources, fn source ->
            url = source["registryUrl"]
            id = source["credentialId"]
            label = if id in [nil, ""], do: "None", else: assigns.credentials[id] || id
            builtin? = source["builtin"] == true

            %{
              id: Base.url_encode64(url, padding: false),
              url: url,
              origin: if(builtin?, do: "Built-in", else: "Custom"),
              credential: label,
              enabled: if(source["enabled"] != false, do: "Enabled", else: "Disabled"),
              builtin: builtin?,
              target: assigns.myself.cid
            }
          end),
        options: [{"", "None"} | Enum.sort_by(assigns.credentials, &elem(&1, 1))],
        columns: [
          SettingsDataGrid.enum_column(:origin, "Type", ["Built-in", "Custom"],
            width: 100,
            renderer: "marketplaceOrigin"
          ),
          SettingsDataGrid.column(:url, "Marketplace URL", minWidth: 280, renderer: "code"),
          SettingsDataGrid.column(:credential, "Credential", width: 130),
          SettingsDataGrid.enum_column(:enabled, "Status", ["Enabled", "Disabled"],
            width: 104,
            renderer: "marketplaceEnabled"
          ),
          SettingsDataGrid.action_column("marketplaceActions", 96)
        ]
      )

    ~H"""
    <section id={@id} class="min-w-0 space-y-4">
      <svg class="hidden" aria-hidden="true">
        <.dm_mdi id="marketplace-edit-icon" name="pencil-outline" width="24" height="24" />
        <.dm_mdi id="marketplace-delete-icon" name="delete-outline" width="24" height="24" />
      </svg>
      <.form for={@form} id="plugin-marketplace-form" phx-target={@myself} phx-submit="save_marketplace" class="flex flex-wrap items-end gap-3">
        <.dm_input field={@form[:registryUrl]} type="url" label="Marketplace URL" placeholder="https://backplane.gsmlg.net/marketplaces/backplane" required class="min-w-0 grow" />
        <.dm_select field={@form[:credentialId]} label="Credential" options={@options} />
        <.dm_btn type="submit" variant="primary">Add marketplace</.dm_btn>
      </.form>
      <p :if={@error} id="marketplace-error" role="alert" class="text-error">{@error}</p>
      <.live_component module={SettingsDataGrid} id="plugin-marketplaces-grid" rows={@rows} columns={@columns} />
      <.dm_modal :if={@editing_marketplace} id="marketplace-credential-modal" phx-hook="ModalHook" size="md" hide_close={true}>
        <:title>Configure marketplace credential</:title>
        <:body>
          <div class="space-y-4">
            <div class="space-y-1">
              <div class="flex items-center gap-2">
                <span class={[
                  "badge badge-sm",
                  if(@editing_marketplace["builtin"] == true, do: "badge-primary", else: "badge-ghost")
                ]}>
                  {if @editing_marketplace["builtin"] == true, do: "Built-in", else: "Custom"}
                </span>
                <span class="text-xs text-on-surface-variant">Marketplace URL</span>
              </div>
              <code class="block break-all rounded bg-surface-container px-2.5 py-1.5 text-xs">{@editing_marketplace["registryUrl"]}</code>
            </div>
            <.form for={@edit_form} id="marketplace-credential-form" phx-target={@myself} phx-submit="save_marketplace_credential" class="space-y-4">
              <.dm_select field={@edit_form[:credentialId]} label="Credential" options={@options} />
              <p class="text-xs text-on-surface-variant">
                Choose a saved API key sent as a Bearer token, or select None.
                <.link navigate={~p"/settings/credentials"} class="text-primary hover:underline">Manage credentials</.link>
              </p>
              <p :if={@edit_error} id="marketplace-edit-error" role="alert" class="text-sm text-error">{@edit_error}</p>
              <div class="flex justify-end gap-2">
                <.dm_btn id="marketplace-cancel-edit" type="button" variant="ghost" phx-click="cancel_marketplace_edit" phx-target={@myself}>Cancel</.dm_btn>
                <.dm_btn id="marketplace-save-credential" type="submit" variant="primary">Save credential</.dm_btn>
              </div>
            </.form>
          </div>
        </:body>
      </.dm_modal>
    </section>
    """
  end

  def render(assigns) do
    assigns =
      assign(assigns,
        rows: plugin_rows(assigns),
        selection_count: MapSet.size(assigns.selected),
        columns: [
          SettingsDataGrid.plugin_selection_column("plugins-select-all"),
          SettingsDataGrid.column(:name, "Plugin",
            minWidth: 180,
            renderer: "pluginName",
            wrap: true,
            sort: %{directions: ["asc", "desc"]}
          ),
          SettingsDataGrid.column(:marketplace, "Marketplace",
            minWidth: 220,
            renderer: "code",
            sort: %{directions: ["asc", "desc"]}
          ),
          SettingsDataGrid.column(:version, "Version",
            width: 140,
            sort: %{directions: ["asc", "desc"]}
          ),
          SettingsDataGrid.column(:description, "Description",
            minWidth: 200,
            renderer: "skillDescription"
          ),
          SettingsDataGrid.enum_column(:enabled, "Status", ["Enabled", "Disabled"],
            width: 104,
            renderer: "pluginEnabled",
            sort: %{directions: ["asc", "desc"]}
          ),
          SettingsDataGrid.action_column("pluginActions", 86)
        ]
      )

    ~H"""
    <section id={@id} class="min-w-0 space-y-3">
      <svg class="hidden" aria-hidden="true"><.dm_mdi id="plugin-download-icon" name="download" width="24" height="24" /></svg>
      <div class="flex flex-wrap items-center gap-2">
        <%= if @rows != [] do %>
          <span id="plugins-selection-count" class="text-xs font-medium text-on-surface-variant" role="status">{@selection_count} selected</span>
          <.dm_btn id="plugins-enable-selected" type="button" variant="outline" size="sm" phx-click="set_selected_plugins_enabled" phx-value-enabled="true" phx-target={@myself} disabled={@selection_count == 0 or @loading or @busy != nil}>Enable selected<%= if @selection_count > 0, do: " (#{@selection_count})" %></.dm_btn>
          <.dm_btn id="plugins-disable-selected" type="button" variant="outline" size="sm" phx-click="set_selected_plugins_enabled" phx-value-enabled="false" phx-target={@myself} disabled={@selection_count == 0 or @loading or @busy != nil}>Disable selected<%= if @selection_count > 0, do: " (#{@selection_count})" %></.dm_btn>
          <.dm_btn id="plugins-clear-selection" type="button" variant="ghost" size="sm" phx-click="clear_plugin_selection" phx-target={@myself} disabled={@selection_count == 0 or @busy != nil}>Clear<%= if @selection_count > 0, do: " (#{@selection_count})" %></.dm_btn>
        <% end %>
        <.dm_btn id="refresh-plugin-catalogs" type="button" variant="ghost" shape="circle" class="ml-auto p-0" phx-click="refresh_catalogs" phx-target={@myself} disabled={@loading or @busy != nil} aria-label="Refresh plugin catalogs" title="Refresh plugin catalogs">
          <.dm_mdi name="refresh" width="20" height="20" />
        </.dm_btn>
      </div>
      <p :if={@loading} role="status">Loading plugins…</p>
      <p :if={@busy} role="status">Saving plugin status…</p>
      <p :if={@sources != [] and @enabled_sources == [] and not @loading} id="plugins-marketplaces-disabled" role="status" class="text-sm text-on-surface-variant">
        All configured marketplaces are disabled. Enable a marketplace in the Marketplaces tab to load plugins.
      </p>
      <p :if={@activation_error} id="plugin-activation-error" role="alert" class="whitespace-pre-line break-words text-error">{@activation_error}</p>
      <p :if={@catalog_error} id="plugin-catalog-error" role="alert" class="whitespace-pre-line break-words text-error">{@catalog_error}</p>
      <p :for={{url, _entries, _diagnostics, error} <- @catalogs} :if={error} role="alert" class="break-all text-error">
        {url} · {catalog_error(error)}
      </p>
      <.live_component module={SettingsDataGrid} id="marketplace-plugins" rows={@rows} columns={@columns} selection_target={@myself} />
    </section>
    """
  end

  @impl true
  def handle_event("save_marketplace", %{"marketplace" => fields}, socket) do
    case ConfigManager.add_plugin_marketplace(fields["registryUrl"], fields["credentialId"] || "") do
      :ok ->
        {:noreply,
         socket
         |> reload_sources()
         |> assign(form: to_form(%{}, as: :marketplace), error: nil)}

      {:error, reason} ->
        error =
          case reason do
            :marketplace_already_added -> "This marketplace is already in the list."
            _ -> "Enter an HTTP or HTTPS marketplace URL and choose an available credential."
          end

        {:noreply, assign(socket, form: to_form(fields, as: :marketplace), error: error)}
    end
  end

  def handle_event("edit_marketplace", %{"id" => id}, socket) do
    case find_source_by_id(socket.assigns.sources, id) do
      nil ->
        {:noreply, socket}

      source ->
        credential_id = source["credentialId"] || ""

        {:noreply,
         assign(socket,
           editing_marketplace: source,
           edit_form: to_form(%{"credentialId" => credential_id}, as: :marketplace_edit),
           edit_error: nil,
           error: nil
         )}
    end
  end

  def handle_event("cancel_marketplace_edit", _, socket) do
    {:noreply, assign(socket, editing_marketplace: nil, edit_form: nil, edit_error: nil)}
  end

  def handle_event("save_marketplace_credential", %{"marketplace_edit" => fields}, socket) do
    case socket.assigns.editing_marketplace do
      %{"registryUrl" => url} ->
        credential_id = fields["credentialId"] || ""

        case ConfigManager.set_plugin_marketplace_credential(url, credential_id) do
          :ok ->
            {:noreply,
             socket
             |> reload_sources()
             |> assign(editing_marketplace: nil, edit_form: nil, edit_error: nil, error: nil)}

          {:error, :invalid_credential} ->
            {:noreply,
             assign(socket,
               edit_form: to_form(fields, as: :marketplace_edit),
               edit_error: "Choose an available credential or select None."
             )}

          {:error, _reason} ->
            {:noreply,
             assign(socket,
               edit_form: to_form(fields, as: :marketplace_edit),
               edit_error: "Marketplace credential could not be updated."
             )}
        end

      _ ->
        {:noreply, assign(socket, editing_marketplace: nil, edit_form: nil, edit_error: nil)}
    end
  end

  def handle_event("toggle_marketplace", %{"id" => id}, socket) do
    case find_source_by_id(socket.assigns.sources, id) do
      nil ->
        {:noreply, socket}

      source ->
        next_enabled = source["enabled"] == false

        case ConfigManager.set_plugin_marketplace_enabled(source["registryUrl"], next_enabled) do
          :ok ->
            {:noreply, socket |> reload_sources() |> assign(:error, nil)}

          {:error, _reason} ->
            {:noreply, assign(socket, :error, "Marketplace status could not be updated.")}
        end
    end
  end

  def handle_event("delete_marketplace", %{"id" => id}, socket) do
    case find_source_by_id(socket.assigns.sources, id) do
      nil ->
        {:noreply, socket}

      %{"builtin" => true} ->
        {:noreply,
         assign(
           socket,
           :error,
           "The built-in Backplane marketplace cannot be deleted. Disable it instead."
         )}

      source ->
        case ConfigManager.delete_plugin_marketplace(source["registryUrl"]) do
          :ok ->
            {:noreply, socket |> reload_sources() |> assign(:error, nil)}

          {:error, :builtin_marketplace} ->
            {:noreply,
             assign(
               socket,
               :error,
               "The built-in Backplane marketplace cannot be deleted. Disable it instead."
             )}

          {:error, _reason} ->
            {:noreply, assign(socket, :error, "Marketplace could not be deleted.")}
        end
    end
  end

  def handle_event("refresh_catalogs", _, %{assigns: %{busy: nil}} = socket),
    do: {:noreply, load_catalogs(socket)}

  def handle_event("toggle_plugin_selection", %{"id" => id, "selected" => selected}, socket)
      when selected in ["true", "false"],
      do: {:noreply, select_plugins(socket, [id], selected == "true")}

  def handle_event("clear_plugin_selection", _, %{assigns: %{busy: nil}} = socket),
    do: {:noreply, assign(socket, :selected, MapSet.new())}

  def handle_event(
        "set_selected_plugins_enabled",
        %{"enabled" => enabled},
        %{assigns: %{busy: nil, loading: false}} = socket
      )
      when enabled in ["true", "false"] do
    rows = Enum.filter(plugin_rows(socket.assigns), & &1.selected)
    run_plugin_actions(socket, rows, :bulk, &set_enabled(&1, enabled == "true"))
  end

  def handle_event(
        "toggle_plugin",
        %{"id" => id},
        %{assigns: %{busy: nil, loading: false}} = socket
      ) do
    rows = Enum.filter(plugin_rows(socket.assigns), &(&1.id == id))
    run_plugin_actions(socket, rows, :single, &set_enabled(&1, &1.enabled != "Enabled"))
  end

  def handle_event(
        "install_plugin_release",
        %{"id" => id},
        %{assigns: %{busy: nil, loading: false}} = socket
      ) do
    rows = Enum.filter(plugin_rows(socket.assigns), &(&1.id == id and &1.upgrade))

    run_plugin_actions(socket, rows, :single, fn row ->
      PluginInstallations.install_release(row.marketplace, row.plugin_id, row.release)
    end)
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp select_plugins(%{assigns: %{busy: nil, loading: false}} = socket, ids, selected?) do
    current_ids = MapSet.new(plugin_rows(socket.assigns), & &1.id)
    ids = MapSet.intersection(current_ids, MapSet.new(ids))

    update(socket, :selected, fn selection ->
      if selected?, do: MapSet.union(selection, ids), else: MapSet.difference(selection, ids)
    end)
  end

  defp select_plugins(socket, _ids, _selected?), do: socket

  defp set_enabled(row, enabled?) do
    PluginInstallations.set_enabled(row.marketplace, row.plugin_id, row.release, enabled?)
  end

  defp run_plugin_actions(socket, [], _mode, _action), do: {:noreply, socket}

  defp run_plugin_actions(socket, rows, mode, action) do
    {:noreply,
     socket
     |> assign(busy: mode, activation_error: nil)
     |> start_async(:activation, fn ->
       results = Enum.map(rows, &{&1, action.(&1)})
       updated = for {row, {:ok, _}} <- results, uniq: true, do: row.marketplace
       {results, Map.new(updated, &{&1, diagnostics_by_release(&1)})}
     end)}
  end

  @impl true
  def handle_async(:catalogs, {:ok, catalogs}, socket),
    do: {:noreply, put_catalogs(socket, catalogs)}

  def handle_async(:catalogs, {:exit, _}, socket),
    do:
      {:noreply,
       assign(socket, loading: false, catalog_error: "Plugin catalogs could not be loaded.")}

  def handle_async(:activation, {:ok, {results, updated_diagnostics}}, socket) do
    releases =
      for {row, {:ok, %{"release_id" => release}}} <- results,
          into: %{},
          do: {{row.marketplace, row.plugin_id}, release}

    catalogs =
      Enum.map(socket.assigns.catalogs, fn {url, entries, diagnostics, error} ->
        entries =
          Enum.map(entries, fn entry ->
            case Map.fetch(releases, {url, entry["plugin_id"]}) do
              {:ok, release} -> Map.put(entry, "installed_release", release)
              :error -> entry
            end
          end)

        {url, entries, Map.get(updated_diagnostics, url, diagnostics), error}
      end)

    failures =
      for {row, {:error, reason}} <- results do
        "#{row.name} (#{row.marketplace}): #{installation_error(reason)}"
      end

    socket =
      if socket.assigns.busy == :bulk do
        saved = for {row, {:ok, _}} <- results, do: row.id
        update(socket, :selected, &MapSet.difference(&1, MapSet.new(saved)))
      else
        socket
      end

    {:noreply,
     assign(socket,
       busy: nil,
       catalogs: catalogs,
       config: ConfigManager.get_plugin_config(),
       activation_error: if(failures != [], do: Enum.join(failures, "\n"))
     )}
  end

  def handle_async(:activation, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(
       busy: nil,
       config: ConfigManager.get_plugin_config(),
       activation_error:
         "Saving was interrupted. Check the refreshed plugin status before retrying."
     )
     |> load_catalogs()}
  end

  defp put_catalogs(socket, catalogs) do
    socket =
      assign(socket,
        catalogs: catalogs,
        loading: false,
        catalog_error: nil,
        config: ConfigManager.get_plugin_config()
      )

    ids = MapSet.new(plugin_rows(socket.assigns), & &1.id)
    update(socket, :selected, &MapSet.intersection(&1, ids))
  end

  defp load_catalogs(socket) do
    sources = socket.assigns.enabled_sources || []

    if sources == [] do
      socket |> put_catalogs([]) |> assign(:catalog_error, nil)
    else
      socket
      |> assign(loading: true, catalog_error: nil)
      |> start_async(:catalogs, fn ->
        sources
        |> Task.async_stream(
          fn source ->
            {entries, error} = PluginInstallations.marketplace(source)
            {entries, diagnostics_by_release(source["registryUrl"]), error}
          end,
          timeout: 60_000,
          on_timeout: :kill_task
        )
        |> Enum.zip_with(sources, fn
          {:ok, {entries, diagnostics, error}}, source ->
            {source["registryUrl"], entries, diagnostics, error}

          {:exit, _}, source ->
            {source["registryUrl"], [], %{}, :marketplace_unavailable}
        end)
      end)
    end
  end

  defp diagnostics_by_release(url) do
    PluginInventory.skill_diagnostics(url)
    |> Enum.group_by(
      &{&1.plugin_id, &1.release_id},
      &Map.take(&1, [:plugin_name, :path, :field, :message])
    )
  end

  defp reload_sources(socket) do
    config = ConfigManager.get_plugin_config()
    sources = ConfigManager.plugin_marketplaces(config || %{})
    enabled_sources = Enum.filter(sources, &(&1["enabled"] != false))
    assign(socket, config: config, sources: sources, enabled_sources: enabled_sources)
  end

  defp find_source_by_id(sources, id) when is_list(sources) do
    Enum.find(sources, fn source ->
      Base.url_encode64(source["registryUrl"], padding: false) == id
    end)
  end

  defp find_source_by_id(_sources, _id), do: nil

  defp plugin_rows(assigns) do
    config = assigns.config || %{}

    for {url, entries, diagnostics, _error} <- assigns.catalogs, entry <- entries do
      plugin_id = entry["plugin_id"]
      row_id = Base.url_encode64(url <> "\0" <> plugin_id, padding: false)
      installed = entry["installed_release"]

      enabled? =
        ConfigManager.plugin_enabled?(config, url, plugin_id, not is_nil(installed))

      %{
        id: row_id,
        selected: MapSet.member?(assigns.selected, row_id),
        selectable: assigns.busy == nil and not assigns.loading,
        plugin_id: plugin_id,
        name: entry["name"],
        diagnostics: Map.get(diagnostics, {plugin_id, installed}, []),
        marketplace: url,
        version: entry["upstream_version"] || entry["release_id"] || installed,
        release: entry["release_id"],
        upgrade:
          is_binary(installed) and is_binary(entry["release_id"]) and
            installed != entry["release_id"],
        description: description(entry),
        enabled: if(enabled?, do: "Enabled", else: "Disabled"),
        busy: assigns.busy != nil or assigns.loading,
        target: assigns.myself.cid
      }
    end
  end

  defp description(%{"manifest" => %{"description" => text}}) when is_binary(text), do: text
  defp description(_), do: nil

  defp catalog_error({:http_status, status}),
    do: "Marketplace returned HTTP #{status}. Check its URL and credential."

  defp catalog_error(_), do: "Could not load this marketplace."

  defp installation_error(%{cause: :digest_mismatch}),
    do: "The downloaded package did not match its published SHA-256 digest."

  defp installation_error(%{cause: {:http_status, status}})
       when status in [401, 403],
       do: "Marketplace returned HTTP #{status}. Check the selected credential."

  defp installation_error(%{cause: {:http_status, 404}}),
    do: "This version is no longer available. Refresh the catalog to see the current version."

  defp installation_error(%{class: :execution_failure, message: message}),
    do: message

  defp installation_error(_), do: "Plugin status could not be saved. Refresh to check its state."
end
