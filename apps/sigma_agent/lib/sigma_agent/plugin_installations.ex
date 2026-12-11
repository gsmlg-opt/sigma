defmodule Sigma.Agent.PluginInstallations do
  @moduledoc """
  Shared host boundary for explicit plugin installation in settings and Protocol.

  Request history remains immutable. This view joins the application-owned request
  and installation ledgers; it does not assign requests to a transcript branch or
  activate plugin MCP. Installed skills are picked up at the next native binding.
  """

  alias Sigma.Agent.Backplane.PluginResources
  alias Backplane.PluginProtocol.Client
  alias Sigma.Session.ConfigManager

  @receipt_fields ~w(request_id registry_url plugin_id release_id artifact_digest content_digest status started_at installed_at)
  @public_fields ~w(requestId registryUrl pluginId releaseId artifactDigest contentDigest status startedAt installedAt)

  def configured do
    PluginResources.open_store(:configured)
  end

  def marketplace(source) do
    with {:ok, host} <- PluginResources.open_source(source),
         {:ok, installed} <- PluginResources.installed(host) do
      case catalog(host.client, nil, MapSet.new(), []) do
        {:ok, entries} -> {join_installations(entries, installed), nil}
        {:error, error} -> {join_installations([], installed), error}
      end
    else
      {:error, error} -> {[], error}
    end
  end

  defp catalog(client, cursor, seen, pages) do
    with {:ok, %{"data" => entries} = page} when is_list(entries) <-
           Client.catalog(client, cursor: cursor),
         true <- Enum.all?(entries, &marketplace_entry?/1) do
      pages = [entries | pages]

      case page["next_cursor"] do
        nil ->
          {:ok, pages |> Enum.reverse() |> Enum.concat() |> Enum.uniq_by(& &1["plugin_id"])}

        next when is_binary(next) and next != "" ->
          if MapSet.member?(seen, next),
            do: {:error, :invalid_marketplace_catalog},
            else: catalog(client, next, MapSet.put(seen, next), pages)

        _ ->
          {:error, :invalid_marketplace_catalog}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_marketplace_catalog}
    end
  end

  defp join_installations(entries, installed) do
    versions = Map.new(installed, &{&1["plugin_id"], &1["release_id"]})
    ids = MapSet.new(entries, & &1["plugin_id"])

    installed_only =
      for {id, release} <- versions, not MapSet.member?(ids, id) do
        %{"plugin_id" => id, "name" => id, "installed_release" => release}
      end

    Enum.map(entries, &Map.put(&1, "installed_release", versions[&1["plugin_id"]])) ++
      installed_only
  end

  defp marketplace_entry?(%{"plugin_id" => id, "release_id" => release, "name" => name}),
    do: Enum.all?([id, release, name], &(is_binary(&1) and &1 != ""))

  defp marketplace_entry?(_), do: false

  def set_enabled(url, id, release, enabled?) do
    with {:ok, source} <- configured_marketplace(url),
         {:ok, installed} <- prepare_activation(source, id, release, enabled?),
         :ok <- apply(ConfigManager, :set_plugin_enabled, [url, id, enabled?]) do
      {:ok, installed}
    end
  end

  def install_release(url, id, release) do
    with {:ok, source} <- configured_marketplace(url),
         {:ok, host} <- PluginResources.open_source(source),
         do: PluginResources.install_marketplace(host, id, release)
  end

  def list_marketplaces do
    apply(ConfigManager, :list_plugin_marketplaces, [])
  end

  defp configured_marketplace(url) do
    url = apply(ConfigManager, :normalize_marketplace_url, [url])
    config = apply(ConfigManager, :get_plugin_config, []) || %{}
    sources = apply(ConfigManager, :enabled_plugin_marketplaces, [config])

    case Enum.find(sources, &(&1["registryUrl"] == url)) do
      nil -> {:error, :marketplace_changed}
      source -> {:ok, source}
    end
  end

  defp prepare_activation(_source, _id, _release, false), do: {:ok, nil}

  defp prepare_activation(source, id, release, true) do
    with {:ok, host} <- PluginResources.open_source(source),
         {:ok, installed} <- PluginResources.installed(host) do
      case Enum.find(installed, &(&1["plugin_id"] == id)) do
        nil when is_binary(release) -> PluginResources.install_marketplace(host, id, release)
        nil -> {:error, :marketplace_changed}
        record -> {:ok, record}
      end
    end
  end

  def list(host, options \\ %{}) do
    with :ok <- validate_page(options),
         {:ok, snapshot} <- snapshot(host),
         revision = revision(host, snapshot),
         :ok <- current_revision(revision, options),
         items = summaries(snapshot),
         offset = Map.get(options, "offset", 0),
         true <- offset <= length(items) do
      page = Enum.slice(items, offset, Map.get(options, "limit", 20))
      next = offset + length(page)

      configured? = not is_nil(host) and host.sources != []

      {:ok,
       %{
         "configured" => configured?,
         "registryUrl" => if(configured?, do: host.registry_url),
         "marketplaces" => if(host, do: Enum.map(host.sources, & &1.registry_url), else: []),
         "revision" => revision,
         "offset" => offset,
         "nextOffset" => if(next < length(items), do: next),
         "total" => length(items),
         "items" => page
       }}
    else
      false -> {:error, :invalid_plugin_requests_page}
      {:error, _} = error -> error
    end
  end

  def install(host, request_id, confirmation_source \\ nil)

  def install(nil, _request_id, _source), do: {:error, :plugin_host_unconfigured}

  def install(host, request_id, source) when is_binary(request_id) and request_id != "" do
    with {:ok, installed} <- PluginResources.install(host, request_id, source),
         do: {:ok, receipt(installed)}
  end

  def install(_host, _request_id, _source), do: {:error, :invalid_plugin_request_id}

  defp snapshot(nil), do: {:ok, %{requests: [], installations: [], available_sources: MapSet.new()}}
  defp snapshot(host), do: PluginResources.requests(host)

  defp summaries(snapshot) do
    installed = Map.new(snapshot.installations, &{&1["request_id"], &1})
    available_sources = Map.get(snapshot, :available_sources, MapSet.new())

    snapshot.requests
    |> Enum.sort_by(&{&1["requested_at"], &1["id"]}, :desc)
    |> Enum.map(fn request ->
      normalized_url = apply(ConfigManager, :normalize_marketplace_url, [request["registry_url"]])
      plugin_id = request["plugin_id"] || PluginResources.extract_plugin_id(request["arguments"]["tool_id"])
      pinned_release = request["release_id"]
      pinned? = is_binary(pinned_release) and pinned_release != ""

      request_summary =
        %{
          "requestId" => request["id"],
          "pluginId" => plugin_id,
          "registryUrl" => request["registry_url"],
          "requestStatus" => request["status"],
          "status" => "requested",
          "requestedAt" => request["requested_at"],
          "releasePinned" => pinned?,
          "sourceAvailable" => MapSet.member?(available_sources, normalized_url)
        }
        |> then(fn summary ->
          if pinned?, do: Map.put(summary, "releaseId", pinned_release), else: summary
        end)

      case installed[request["id"]] do
        nil -> request_summary
        installation -> Map.merge(request_summary, receipt(installation))
      end
    end)
  end

  defp receipt(installation) do
    @receipt_fields
    |> Enum.zip(@public_fields)
    |> Enum.reduce(%{}, fn {source, target}, result ->
      case Map.fetch(installation, source) do
        {:ok, value} -> Map.put(result, target, value)
        :error -> result
      end
    end)
  end

  defp revision(host, snapshot) do
    identity =
      if host,
        do: {host.root, Enum.map(host.sources, & &1.registry_url)}

    :crypto.hash(:sha256, :erlang.term_to_binary({identity, snapshot}, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  defp current_revision(revision, options) do
    case options["expectedRevision"] do
      nil -> :ok
      ^revision -> :ok
      _ -> {:error, :plugin_requests_stale}
    end
  end

  defp validate_page(options) when is_map(options) and not is_struct(options) do
    offset = Map.get(options, "offset", 0)
    limit = Map.get(options, "limit", 20)
    expected = options["expectedRevision"]

    if Enum.all?(Map.keys(options), &(&1 in ~w(offset limit expectedRevision))) and
         is_integer(offset) and offset >= 0 and is_integer(limit) and limit in 1..50 and
         (is_nil(expected) or (is_binary(expected) and expected != "")) and
         (offset == 0 or not is_nil(expected)),
       do: :ok,
       else: {:error, :invalid_plugin_requests_page}
  end

  defp validate_page(_options), do: {:error, :invalid_plugin_requests_page}
end
