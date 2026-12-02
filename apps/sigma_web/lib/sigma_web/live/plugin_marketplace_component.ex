defmodule Sigma.Web.PluginMarketplaceComponent do
  use Sigma.Web, :live_component

  alias Sigma.Agent.PluginInstallations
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
       loading: false,
       busy: nil,
       error: nil,
       form: to_form(%{}, as: :marketplace)
     )}
  end

  @impl true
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

        assign(socket, :credentials, credentials)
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
          SettingsDataGrid.column(:actions, "Actions",
            width: 86,
            searchable: false,
            renderer: "marketplaceActions"
          )
        ]
      )

    ~H"""
    <section id={@id} class="min-w-0 space-y-4">
      <svg class="hidden" aria-hidden="true"><.dm_mdi id="marketplace-delete-icon" name="delete-outline" width="24" height="24" /></svg>
      <.form for={@form} id="plugin-marketplace-form" phx-target={@myself} phx-submit="save_marketplace" class="flex flex-wrap items-end gap-3">
        <.dm_input field={@form[:registryUrl]} type="url" label="Marketplace URL" placeholder="https://marketplace.gsmlg.net/marketplaces/backplane" required class="min-w-0 grow" />
        <.dm_select field={@form[:credentialId]} label="Credential" options={@options} />
        <.dm_btn type="submit" variant="primary">Add marketplace</.dm_btn>
      </.form>
      <p :if={@error} id="marketplace-error" role="alert" class="text-error">{@error}</p>
      <.live_component module={SettingsDataGrid} id="plugin-marketplaces-grid" rows={@rows} columns={@columns} />
    </section>
    """
  end

  def render(assigns) do
    assigns =
      assign(assigns,
        rows: plugin_rows(assigns),
        columns: [
          SettingsDataGrid.column(:name, "Plugin", minWidth: 180),
          SettingsDataGrid.column(:marketplace, "Marketplace", minWidth: 220, renderer: "code"),
          SettingsDataGrid.column(:version, "Version", width: 140),
          SettingsDataGrid.column(:description, "Description",
            minWidth: 200,
            renderer: "skillDescription"
          ),
          SettingsDataGrid.enum_column(:enabled, "Status", ["Enabled", "Disabled"],
            width: 104,
            renderer: "pluginEnabled"
          ),
          SettingsDataGrid.column(:actions, "Actions",
            width: 86,
            searchable: false,
            renderer: "pluginActions"
          )
        ]
      )

    ~H"""
    <section id={@id} class="min-w-0 space-y-3">
      <svg class="hidden" aria-hidden="true"><.dm_mdi id="plugin-download-icon" name="download" width="24" height="24" /></svg>
      <div class="flex justify-end">
        <.dm_btn id="refresh-plugin-catalogs" type="button" variant="ghost" shape="circle" class="p-0" phx-click="refresh_catalogs" phx-target={@myself} disabled={@loading or @busy != nil} aria-label="Refresh plugin catalogs" title="Refresh plugin catalogs">
          <.dm_mdi name="refresh" width="20" height="20" />
        </.dm_btn>
      </div>
      <p :if={@loading} role="status">Loading plugins…</p>
      <p :if={@busy} role="status">Saving plugin status…</p>
      <p :if={@error} id="plugin-activation-error" role="alert" class="text-error">{@error}</p>
      <p :for={{url, _entries, error} <- @catalogs} :if={error} role="alert" class="break-all text-error">
        {url} · {catalog_error(error)}
      </p>
      <.live_component module={SettingsDataGrid} id="marketplace-plugins" rows={@rows} columns={@columns} />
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

  def handle_event(
        "toggle_plugin",
        %{"id" => id},
        %{assigns: %{busy: nil, loading: false}} = socket
      ) do
    run_plugin_action(socket, id, fn row ->
      PluginInstallations.set_enabled(
        row.marketplace,
        row.plugin_id,
        row.release,
        row.enabled != "Enabled"
      )
    end)
  end

  def handle_event(
        "install_plugin_release",
        %{"id" => id},
        %{assigns: %{busy: nil, loading: false}} = socket
      ) do
    run_plugin_action(
      socket,
      id,
      fn row ->
        PluginInstallations.install_release(row.marketplace, row.plugin_id, row.release)
      end,
      fn row -> row.upgrade end
    )
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp run_plugin_action(socket, id, action, allowed? \\ fn _ -> true end) do
    case Enum.find(plugin_rows(socket.assigns), &(&1.id == id and allowed?.(&1))) do
      nil ->
        {:noreply, socket}

      row ->
        {:noreply,
         socket
         |> assign(busy: id, error: nil)
         |> start_async(:activation, fn -> action.(row) end)}
    end
  end

  @impl true
  def handle_async(:catalogs, {:ok, catalogs}, socket),
    do: {:noreply, assign(socket, catalogs: catalogs, loading: false)}

  def handle_async(:catalogs, {:exit, _}, socket),
    do: {:noreply, assign(socket, loading: false, error: "Plugin catalogs could not be loaded.")}

  def handle_async(:activation, {:ok, {:ok, record}}, socket) do
    catalogs =
      Enum.map(socket.assigns.catalogs, fn {url, entries, error} ->
        entries =
          Enum.map(entries, fn entry ->
            if record &&
                 {url, entry["plugin_id"]} == {record["registry_url"], record["plugin_id"]},
               do: Map.put(entry, "installed_release", record["release_id"]),
               else: entry
          end)

        {url, entries, error}
      end)

    {:noreply,
     assign(socket, busy: nil, catalogs: catalogs, config: ConfigManager.get_plugin_config())}
  end

  def handle_async(:activation, result, socket),
    do: {:noreply, assign(socket, busy: nil, error: installation_error(result))}

  defp load_catalogs(socket) do
    sources = socket.assigns.enabled_sources || []

    if sources == [] do
      assign(socket, catalogs: [], loading: false, error: nil)
    else
      socket
      |> assign(loading: true, error: nil)
      |> start_async(:catalogs, fn ->
        sources
        |> Task.async_stream(&PluginInstallations.marketplace/1,
          timeout: 60_000,
          on_timeout: :kill_task
        )
        |> Enum.zip_with(sources, fn
          {:ok, {entries, error}}, source -> {source["registryUrl"], entries, error}
          {:exit, _}, source -> {source["registryUrl"], [], :marketplace_unavailable}
        end)
      end)
    end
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

    for {url, entries, _error} <- assigns.catalogs, entry <- entries do
      plugin_id = entry["plugin_id"]
      installed = entry["installed_release"]

      enabled? =
        ConfigManager.plugin_enabled?(config, url, plugin_id, not is_nil(installed))

      %{
        id: Base.url_encode64(url <> "\0" <> plugin_id, padding: false),
        plugin_id: plugin_id,
        name: entry["name"],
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

  defp installation_error({:ok, {:error, %{cause: :digest_mismatch}}}),
    do: "The downloaded package did not match its published SHA-256 digest."

  defp installation_error({:ok, {:error, %{cause: {:http_status, status}}}})
       when status in [401, 403],
       do: "Marketplace returned HTTP #{status}. Check the selected credential."

  defp installation_error({:ok, {:error, %{cause: {:http_status, 404}}}}),
    do: "This version is no longer available. Refresh the catalog to see the current version."

  defp installation_error({:ok, {:error, %{class: :execution_failure, message: message}}}),
    do: message

  defp installation_error(_), do: "Plugin status could not be saved. Refresh to check its state."
end
