defmodule Sigma.Web.PluginMarketplaceComponent do
  use Sigma.Web, :live_component

  alias Sigma.Agent.PluginInstallations
  alias Sigma.Session.ConfigManager

  @impl true
  def mount(socket) do
    {:ok, assign(socket, config: nil, entries: nil, busy: nil, error: nil)}
  end

  @impl true
  def update(assigns, socket) do
    config = Map.take(ConfigManager.get_plugin_config() || %{}, ["registryUrl", "credentialId"])
    socket = if config != socket.assigns.config, do: reset(socket, config), else: socket

    credentials =
      Enum.map(ConfigManager.get_config()["credentials"], fn {id, c} -> {id, c["name"] || id} end)

    {:ok, assign(socket, id: assigns.id, credentials: Enum.sort_by(credentials, &elem(&1, 1)))}
  end

  defp reset(socket, config) do
    assign(socket,
      config: config,
      form: to_form(config, as: :marketplace),
      entries: nil,
      busy: nil,
      error: nil
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} aria-labelledby="marketplace-title" class="min-w-0 space-y-3">
      <h3 id="marketplace-title" class="text-lg font-semibold">Marketplace</h3>
      <.form for={@form} id="plugin-marketplace-form" phx-target={@myself} phx-submit="save_marketplace" class="flex flex-wrap items-end gap-3">
        <.dm_input field={@form[:registryUrl]} type="url" label="Marketplace URL" placeholder="https://backplane.example/marketplaces/backplane/sigma" required class="min-w-0 grow" />
        <.dm_select field={@form[:credentialId]} label="Credential" options={[{"", "None"} | @credentials]} />
        <.dm_btn type="submit" variant="primary" disabled={@busy != nil}>Save and browse</.dm_btn>
      </.form>
      <.dm_btn :if={@config["registryUrl"]} id="browse-marketplace" phx-click="browse_marketplace" phx-target={@myself} variant="outline" disabled={@busy != nil}>{if @entries, do: "Refresh catalog", else: "Browse plugins"}</.dm_btn>
      <p :if={@busy} role="status">{if @busy == :catalog, do: "Loading plugins…", else: "Installing plugin…"}</p>
      <p :if={@error} id="marketplace-error" role="alert" class="text-error">{@error}</p>
      <p :if={@entries == []}>No plugins are published in this marketplace.</p>
      <ul :if={@entries && @entries != []} id="marketplace-plugins" class="divide-y divide-outline-variant">
        <li :for={plugin <- @entries} class="flex flex-wrap items-center justify-between gap-3 py-2">
          <div class="min-w-0">
            <span class="font-medium break-words">{plugin["name"]}</span>
            <span :if={plugin["upstream_version"]} class="ml-2 text-sm">{plugin["upstream_version"]}</span>
            <p :if={get_in(plugin, ["manifest", "description"])} class="text-sm text-on-surface-variant">{get_in(plugin, ["manifest", "description"])}</p>
          </div>
          <%= if plugin["installed_release"] == plugin["release_id"] do %>
            <span class="text-sm font-medium">Installed</span>
          <% else %>
            <.dm_btn type="button" size="sm" variant="outline" phx-click="install_marketplace_plugin" phx-value-plugin={plugin["plugin_id"]} phx-value-release={plugin["release_id"]} phx-target={@myself} disabled={@busy != nil}>
              {if plugin["installed_release"], do: "Install this version", else: "Install"}
            </.dm_btn>
          <% end %>
        </li>
      </ul>
    </section>
    """
  end

  @impl true
  def handle_event("save_marketplace", %{"marketplace" => fields}, socket) do
    case ConfigManager.set_plugin_marketplace(fields["registryUrl"], fields["credentialId"] || "") do
      :ok ->
        {:noreply,
         socket
         |> reset(Map.take(ConfigManager.get_plugin_config(), ["registryUrl", "credentialId"]))
         |> browse()}

      {:error, _} ->
        {:noreply,
         assign(socket,
           form:
             to_form(Map.filter(fields, fn {_key, value} -> is_binary(value) end),
               as: :marketplace
             ),
           error: "Enter an HTTP or HTTPS marketplace URL and choose an available credential."
         )}
    end
  end

  def handle_event("browse_marketplace", _, socket), do: {:noreply, browse(socket)}

  def handle_event("install_marketplace_plugin", %{"plugin" => id, "release" => release}, socket) do
    entry =
      Enum.find(
        socket.assigns.entries || [],
        &(&1["plugin_id"] == id and &1["release_id"] == release)
      )

    if entry && is_nil(socket.assigns.busy) do
      {:noreply,
       run(
         socket,
         {:install, id, release},
         &PluginInstallations.install_from_marketplace(&1, id, release)
       )}
    else
      {:noreply, socket}
    end
  end

  defp browse(socket), do: run(socket, :catalog, &PluginInstallations.marketplace/1)

  defp run(socket, action, fun) do
    config = socket.assigns.config

    socket
    |> assign(busy: action, error: nil)
    |> start_async({action, config}, fn ->
      with {:ok, %{registry_url: url} = host} <- PluginInstallations.configured(),
           true <- url == String.trim_trailing(config["registryUrl"], "/") do
        fun.(host)
      else
        _ -> {:error, :marketplace_changed}
      end
    end)
  end

  @impl true
  def handle_async({_action, config}, _result, %{assigns: %{config: current}} = socket)
      when config != current,
      do: {:noreply, socket}

  def handle_async({:catalog, _}, {:ok, {:ok, entries}}, socket),
    do: {:noreply, assign(socket, entries: entries, busy: nil)}

  def handle_async({{:install, id, release}, _}, {:ok, {:ok, _receipt}}, socket) do
    entries =
      Enum.map(socket.assigns.entries, fn
        %{"plugin_id" => ^id} = item -> Map.put(item, "installed_release", release)
        item -> item
      end)

    {:noreply, assign(socket, entries: entries, busy: nil)}
  end

  def handle_async({:catalog, _}, result, socket) do
    message =
      case result do
        {:ok, {:error, {:http_status, n}}} ->
          "Marketplace returned HTTP #{n}. Check its URL and credential."

        _ ->
          "Could not load the marketplace. Check its URL and try again."
      end

    {:noreply, assign(socket, entries: nil, busy: nil, error: message)}
  end

  def handle_async({{:install, _, _}, _}, result, socket),
    do: {:noreply, assign(socket, busy: nil, error: installation_error(result))}

  defp installation_error({:ok, {:error, %{cause: :digest_mismatch}}}),
    do: "The downloaded package did not match its published SHA-256 digest."

  defp installation_error({:ok, {:error, %{cause: {:http_status, status}}}})
       when status in [401, 403],
       do: "Marketplace returned HTTP #{status}. Check the selected credential."

  defp installation_error({:ok, {:error, %{cause: {:http_status, 404}}}}),
    do: "This version is no longer available. Refresh the catalog to see the current version."

  defp installation_error({:ok, {:error, %{class: :execution_failure, message: message}}}),
    do: message

  defp installation_error(_),
    do: "Installation could not be confirmed. Refresh the catalog to check its saved state."
end
