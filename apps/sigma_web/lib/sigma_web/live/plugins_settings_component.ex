defmodule Sigma.Web.PluginsSettingsComponent do
  use Sigma.Web, :live_component

  alias Sigma.Agent.PluginInstallations

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       initialized: false,
       config_revision: 0,
       host: nil,
       page: nil,
       loading: false,
       installing: nil,
       installation: nil,
       error: nil,
       notice: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    refresh? = not socket.assigns.initialized or Map.get(assigns, :refresh, false)
    socket = assign(socket, assigns)

    {:ok,
     if(refresh?,
       do: socket |> update(:config_revision, &(&1 + 1)) |> load_page(%{}),
       else: socket
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="min-w-0 space-y-6">
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h2 class="text-2xl font-bold">Plugins</h2>
          <p class="mt-1 text-sm text-on-surface-variant">Manage marketplaces and choose which plugins are available on the next agent turn.</p>
        </div>
      </div>

      <.dm_tab id="plugin-settings-tabs" active_tab_name="marketplaces" variant="bordered" content_class="min-w-0 pt-4">
        <:tab name="marketplaces">Marketplaces</:tab>
        <:tab name="plugins">Plugins</:tab>

        <:tab_content name="marketplaces">
          <.live_component module={Sigma.Web.PluginMarketplaceComponent} id="plugin-marketplace" panel={:marketplaces} config_revision={@config_revision} />
        </:tab_content>

        <:tab_content name="plugins" class="space-y-6">
          <.live_component module={Sigma.Web.PluginMarketplaceComponent} id="plugin-catalogs" panel={:plugins} config_revision={@config_revision} catalog_revision={@page && @page["revision"]} />

          <div class="flex items-center justify-between gap-3">
            <h3 class="text-lg font-semibold">Installation requests</h3>
            <.dm_btn id="plugins-refresh" type="button" variant="ghost" shape="circle" class="p-0" phx-click="refresh_plugins" phx-target={@myself} disabled={@loading} aria-label="Refresh plugin requests" title="Refresh plugin requests">
              <.dm_icon name="ui:refresh" width="20" height="20" />
            </.dm_btn>
          </div>
          <p :if={@notice} role="status" class="text-on-surface-variant">{@notice}</p>
          <p :if={@error} id="plugins-error" role="alert" class="text-error">{@error}</p>
          <p :if={@loading} role="status">Loading plugin requests…</p>
          <p :if={@installing} role="status">Installing the requested plugin package…</p>

          <div :if={@installation} id="plugin-installation-result" role="status" class="rounded-xl border border-success/30 bg-success/10 p-4 space-y-2">
            <p class="font-bold">Installed {@installation["pluginId"]}</p>
            <p class="text-sm break-all">Release: {@installation["releaseId"]}</p>
            <p class="text-xs text-on-surface-variant break-all">Registry: {@installation["registryUrl"]}</p>
            <p class="text-sm">Check the plugin list to manage activation.</p>
          </div>

          <%= if @page do %>
            <%= if @page["configured"] do %>
              <p class="text-sm text-on-surface-variant break-all">
                <%= if length(@page["marketplaces"] || []) > 1 do %>
                  Marketplaces: {Enum.join(@page["marketplaces"], ", ")}
                <% else %>
                  Registry: {@page["registryUrl"]}
                <% end %>
              </p>
              <p :if={@page["total"] == 0} id="plugins-empty" class="text-on-surface-variant">No plugin installation requests yet.</p>
            <% else %>
              <p id="plugins-unconfigured" class="text-on-surface-variant">No plugin registry is configured.</p>
            <% end %>
            <%= if @page["total"] > 0 do %>
              <div id="plugin-requests" class="grid gap-4 lg:grid-cols-2">
                <.dm_card :for={request <- @page["items"]} id={request_dom_id(request["requestId"])} variant="bordered" class="min-w-0 bg-surface-container-low">
                  <:title>{request["pluginId"]}</:title>
                  <p class="text-sm font-medium">{status_label(request["status"])}</p>
                  <p :if={request["registryUrl"]} class="mt-2 text-xs text-on-surface-variant break-all">Marketplace: {request["registryUrl"]}</p>
                  <p :if={request["sourceAvailable"] == false and request["status"] in ["requested", "installing"]} class="mt-1 text-xs font-medium text-warning">Marketplace removed or disabled</p>
                  <%= if request["releaseId"] do %>
                    <p class="mt-2 text-sm break-all">Release: {request["releaseId"]}</p>
                  <% else %>
                    <p class="mt-2 text-xs text-on-surface-variant">Release: Latest available at install (legacy request without pinned release)</p>
                  <% end %>
                  <p class="mt-2 text-xs text-on-surface-variant break-all">Request: {request["requestId"]}</p>
                  <p class="text-xs text-on-surface-variant">Requested: {format_time(request["requestedAt"])}</p>
                  <.dm_btn :if={request["status"] in ["requested", "installing"]} id={install_dom_id(request["requestId"])} phx-click="install_plugin" phx-value-request-id={request["requestId"]} phx-target={@myself} variant="primary" size="sm" class="mt-4" disabled={@installing != nil or @loading}>
                    {if request["status"] == "installing", do: "Check installation", else: "Install package"}
                  </.dm_btn>
                </.dm_card>
              </div>
              <div class="flex flex-wrap items-center gap-3">
                <p id="plugin-page-position" class="text-sm text-on-surface-variant">Showing {@page["offset"] + 1}–{@page["offset"] + length(@page["items"])} of {@page["total"]}</p>
                <.dm_btn :if={@page["offset"] > 0} id="plugins-first" phx-click="refresh_plugins" phx-target={@myself} variant="outline" disabled={@loading}>First page</.dm_btn>
                <.dm_btn :if={@page["nextOffset"] != nil} id="plugins-next" phx-click="next_plugins" phx-target={@myself} variant="outline" disabled={@loading}>Next page</.dm_btn>
              </div>
            <% end %>
          <% end %>
        </:tab_content>
      </.dm_tab>
    </section>
    """
  end

  @impl true
  def handle_event("refresh_plugins", _, socket),
    do: {:noreply, socket |> assign(:notice, nil) |> load_page(%{})}

  def handle_event("next_plugins", _, %{assigns: %{page: page}} = socket) do
    if page && page["nextOffset"] != nil do
      {:noreply,
       load_page(socket, %{
         "offset" => page["nextOffset"],
         "expectedRevision" => page["revision"]
       })}
    else
      {:noreply, socket}
    end
  end

  def handle_event("install_plugin", %{"request-id" => request_id}, socket) do
    page = socket.assigns.page

    available? =
      not is_nil(page) and
        Enum.any?(page["items"], fn request ->
          request["requestId"] == request_id and request["status"] in ["requested", "installing"]
        end)

    if available? and socket.assigns.installing == nil and not socket.assigns.loading do
      host = socket.assigns.host

      {:noreply,
       socket
       |> assign(installing: request_id, error: nil, notice: nil)
       |> start_async(:plugin_install, fn ->
         PluginInstallations.install(host, request_id, :settings)
       end)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:plugin_requests, {:ok, {:ok, host, page}}, socket),
    do: {:noreply, assign(socket, host: host, page: page, loading: false)}

  def handle_async(:plugin_requests, {:ok, {:error, :plugin_requests_stale}}, socket) do
    {:noreply,
     socket
     |> assign(:notice, "Plugin requests changed. Showing the first page again.")
     |> load_page(%{})}
  end

  def handle_async(:plugin_requests, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, loading: false, error: error_message(reason))}

  def handle_async(:plugin_requests, {:exit, _reason}, socket),
    do:
      {:noreply,
       assign(socket,
         loading: false,
         error: "Plugin requests could not be loaded. Refresh to check again."
       )}

  def handle_async(:plugin_install, {:ok, {:ok, installation}}, socket) do
    {:noreply,
     socket
     |> assign(installing: nil, installation: installation, error: nil)
     |> load_page(%{})}
  end

  def handle_async(:plugin_install, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(installing: nil, error: error_message(reason))
     |> load_page(%{}, preserve_error?: true)}
  end

  def handle_async(:plugin_install, {:exit, _reason}, socket),
    do:
      {:noreply,
       assign(socket,
         installing: nil,
         error: "Installation result is unconfirmed. Refresh to check the saved installation."
       )}

  defp load_page(socket, request, opts \\ []) do
    socket =
      if Keyword.get(opts, :preserve_error?, false),
        do: assign(socket, initialized: true, loading: true),
        else: assign(socket, initialized: true, loading: true, error: nil)

    start_async(socket, :plugin_requests, fn ->
      with {:ok, host} <- PluginInstallations.configured(),
           {:ok, page} <- PluginInstallations.list(host, request),
           do: {:ok, host, page}
    end)
  end

  defp request_dom_id(id), do: "plugin-request-" <> Base.url_encode64(id, padding: false)
  defp install_dom_id(id), do: "plugin-install-" <> Base.url_encode64(id, padding: false)

  defp status_label("requested"), do: "Requested"
  defp status_label("installing"), do: "Installation unconfirmed"
  defp status_label("installed"), do: "Installed"
  defp status_label("failed"), do: "Installation failed"

  defp format_time(timestamp) when is_integer(timestamp) do
    case DateTime.from_unix(timestamp, :microsecond) do
      {:ok, time} -> Calendar.strftime(time, "%Y-%m-%d %H:%M UTC")
      _ -> "Unknown"
    end
  end

  defp format_time(_timestamp), do: "Unknown"

  defp error_message(%{details: %{reason: :marketplace_unavailable, registry_url: url}}),
    do: "Marketplace #{url} is no longer configured or enabled. The original request was preserved."

  defp error_message(%{cause: {:http_status, 404}}),
    do: "The requested plugin release is no longer available from its marketplace. The original request was preserved."

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(:plugin_host_unconfigured), do: "No plugin registry is configured."
  defp error_message(_reason), do: "Plugin operation failed. Refresh to check its saved state."
end
