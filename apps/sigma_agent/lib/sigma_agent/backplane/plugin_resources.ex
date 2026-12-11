defmodule Sigma.Agent.Backplane.PluginResources do
  @moduledoc """
  Configured Backplane plugin catalogs and durable installation requests.

  One application-owned writer serializes requests under the configured root.
  Catalog reads use the public Plugin Protocol client and never create files.
  Requests retain their original Runtime invocation, exact arguments, normalized
  marketplace source, plugin ID, and pinned release ID. Exact retries return the
  saved receipt without another write or network call. Native calls retain their
  public request identity and wait for an explicit settings or Protocol
  installation. Host outcomes are durable facts separate from Runtime settlement;
  late installation never rewrites an already settled tool result. Native calls
  never install or activate plugins automatically.
  """

  use GenServer, restart: :temporary

  alias Backplane.AgentRuntime.Codex.{DynamicRuntime, Session}
  alias Backplane.AgentRuntime.Error
  alias Backplane.AgentRuntime.Plugins.Session, as: PluginSession
  alias Backplane.PluginProtocol.{Archive, Client}
  alias Sigma.Agent.Backplane.PluginPackages
  alias Sigma.Agent.Backplane.Store.FileSystem
  alias Sigma.Session.ConfigManager

  @identity_fields ~w(caller run_id incarnation step_id attempt_id invocation_id enclosing_invocation_id tool_call_id turn_id)a

  @doc "Returns whether at least one enabled plugin marketplace is available for the given config."
  def available?(nil), do: false

  def available?(:configured) do
    available?(apply(ConfigManager, :get_plugin_config, []) || %{})
  end

  def available?(config) when is_map(config) do
    apply(ConfigManager, :enabled_plugin_marketplaces, [config]) != []
  end

  def available?(_), do: false

  @doc "Opens a multi-marketplace plugin host from settings (`:configured`), an explicit map, or `nil`."
  def open(nil), do: {:ok, nil}

  def open(:configured) do
    config = apply(ConfigManager, :get_plugin_config, []) || %{}
    open_enabled(config, true)
  end

  def open(config) when is_map(config), do: open_enabled(config, false)

  def open(_config),
    do: error(:validation, "plugin configuration must be a map, :configured, or nil")

  defp open_enabled(config, configured?) do
    sources = apply(ConfigManager, :enabled_plugin_marketplaces, [config])

    if sources == [] do
      {:ok, nil}
    else
      open_store_with_sources(config, sources, configured?)
    end
  end

  @doc """
  Opens the plugin request/installation store independently of whether any
  marketplace is currently enabled, so historical installations and disabled-source
  requests remain readable.
  """
  def open_store(:configured) do
    config = apply(ConfigManager, :get_plugin_config, []) || %{}
    sources = apply(ConfigManager, :enabled_plugin_marketplaces, [config])
    open_store_with_sources(config, sources, true)
  end

  def open_store(config) when is_map(config) do
    sources = apply(ConfigManager, :enabled_plugin_marketplaces, [config])
    open_store_with_sources(config, sources, false)
  end

  def open_store(nil), do: {:ok, nil}

  def open_store(_config),
    do: error(:validation, "plugin configuration must be a map or :configured")

  defp open_store_with_sources(config, sources, configured?) do
    root =
      (config["requestsRoot"] || Path.join(apply(ConfigManager, :agent_dir, []), "plugins"))
      |> Path.expand()

    entries = Enum.map(sources, &build_source/1)
    first = List.first(entries)

    with {:ok, writer} <- writer(root) do
      {:ok,
       %{
         root: root,
         writer: writer,
         sources: entries,
         client: first && first.client,
         registry_url: first && first.registry_url,
         single_source?: false,
         configured?: configured?
       }}
    end
  end

  @doc "Opens a single normalized marketplace entry without merging other configured sources."
  def open_source(%{"registryUrl" => url} = source) when is_binary(url) and url != "" do
    root =
      (source["requestsRoot"] || Path.join(apply(ConfigManager, :agent_dir, []), "plugins"))
      |> Path.expand()

    entry = build_source(source)

    with {:ok, writer} <- writer(root) do
      {:ok,
       %{
         root: root,
         writer: writer,
         sources: [entry],
         client: entry.client,
         registry_url: entry.registry_url,
         single_source?: true
       }}
    end
  end

  def open_source(_source),
    do: error(:validation, "plugin marketplace source requires registryUrl")

  defp build_source(%{"registryUrl" => url} = source) do
    normalized_url = apply(ConfigManager, :normalize_marketplace_url, [url])
    {headers, auth} = marketplace_auth(source)

    client =
      Client.new(
        base_url: normalized_url,
        headers: headers,
        auth: auth,
        transport: &transport/1
      )

    %{
      registry_url: client.base_url,
      name: source["name"],
      builtin: source["builtin"] == true,
      client: client,
      source: source
    }
  end

  defp marketplace_auth(config) do
    headers = Enum.to_list(config["headers"] || %{})

    case config["credentialId"] do
      id when is_binary(id) and id != "" ->
        supplier = apply(ConfigManager, :credential_supplier, [id])

        {Enum.reject(headers, fn {key, _} -> String.downcase(key) == "authorization" end),
         fn ->
           case supplier.() do
             nil -> []
             key -> [{"authorization", "Bearer " <> key}]
           end
         end}

      _ ->
        {headers, nil}
    end
  end

  @doc "Encodes an unambiguous marketplace-qualified tool_id selector for `request_plugin_install`."
  def encode_tool_id(registry_url, plugin_id, release_id \\ nil)
      when is_binary(registry_url) and is_binary(plugin_id) do
    base = apply(ConfigManager, :normalize_marketplace_url, [registry_url])

    params =
      if is_binary(release_id) and release_id != "" do
        "plugin_id=#{URI.encode_www_form(plugin_id)}&release_id=#{URI.encode_www_form(release_id)}"
      else
        "plugin_id=#{URI.encode_www_form(plugin_id)}"
      end

    base <> "#" <> params
  end

  @doc "Parses a qualified or bare `tool_id` selector."
  def parse_tool_id(tool_id) when is_binary(tool_id) and tool_id != "" do
    if String.starts_with?(tool_id, ["http://", "https://"]) and String.contains?(tool_id, "#") do
      [raw_url, fragment] = String.split(tool_id, "#", parts: 2)
      url = apply(ConfigManager, :normalize_marketplace_url, [raw_url])
      params = URI.decode_query(fragment)
      plugin_id = params["plugin_id"]
      release_id = params["release_id"]

      cond do
        url == "" ->
          {:error, :invalid_tool_id}

        not (is_binary(plugin_id) and plugin_id != "") ->
          {:error, :invalid_tool_id}

        not (is_nil(release_id) or (is_binary(release_id) and release_id != "")) ->
          {:error, :invalid_tool_id}

        true ->
          {:ok, {:qualified, url, plugin_id, release_id}}
      end
    else
      {:ok, {:unqualified, tool_id}}
    end
  end

  def parse_tool_id(_), do: {:error, :invalid_tool_id}

  @doc "Extracts the canonical plugin ID from a bare or marketplace-qualified tool_id."
  def extract_plugin_id(tool_id) do
    case parse_tool_id(tool_id) do
      {:ok, {:qualified, _url, plugin_id, _release_id}} -> plugin_id
      {:ok, {:unqualified, plugin_id}} -> plugin_id
      {:error, _} -> tool_id
    end
  end

  def start_link(root), do: GenServer.start_link(__MODULE__, root, name: via(root))

  @doc "Resolves the application writer for a new run without reading or rewriting storage."
  def refresh(nil), do: {:ok, nil}

  def refresh(%{root: root} = host) do
    with {:ok, writer} <- writer(root), do: {:ok, %{host | writer: writer}}
  end

  def list_candidates(operation, _context) do
    with {:ok, host} <- host(operation) do
      sources = host_sources(host)

      results =
        sources
        |> Task.async_stream(&fetch_source_catalog/1, timeout: 60_000, on_timeout: :kill_task)
        |> Enum.zip_with(sources, fn
          {:ok, {:ok, items}}, source -> {:ok, source, items}
          {:ok, {:error, reason}}, source -> {:error, source, reason}
          {:exit, reason}, source -> {:error, source, reason}
        end)

      {entries, errors} =
        Enum.reduce(results, {[], []}, fn
          {:ok, source, items}, {acc_entries, acc_errors} ->
            enriched = Enum.map(items, &enrich_catalog_entry(&1, source))
            {acc_entries ++ enriched, acc_errors}

          {:error, source, reason}, {acc_entries, acc_errors} ->
            {acc_entries,
             acc_errors ++
               [
                 %{
                   "registry_url" => source.registry_url,
                   "error" => format_catalog_error(reason)
                 }
               ]}
        end)

      if length(errors) == length(sources) do
        error(:execution_failure, "plugin catalog request failed", errors)
      else
        {:ok,
         %{
           "data" => entries,
           "marketplaces" =>
             Enum.map(sources, fn source ->
               %{
                 "registry_url" => source.registry_url,
                 "name" => source.name,
                 "builtin" => source.builtin
               }
             end),
           "errors" => errors,
           "next_cursor" => nil
         }}
      end
    end
  end

  defp fetch_source_catalog(source) do
    fetch_catalog_pages(source.client, nil, MapSet.new(), [])
  end

  defp fetch_catalog_pages(client, cursor, seen, pages) do
    with {:ok, %{"data" => entries} = page} when is_list(entries) <-
           Client.catalog(client, cursor: cursor),
         true <- Enum.all?(entries, &catalog_entry?/1) do
      pages = [entries | pages]

      case page["next_cursor"] do
        nil ->
          {:ok, pages |> Enum.reverse() |> Enum.concat() |> Enum.uniq_by(& &1["plugin_id"])}

        next when is_binary(next) and next != "" ->
          if MapSet.member?(seen, next),
            do: {:error, :invalid_marketplace_catalog},
            else: fetch_catalog_pages(client, next, MapSet.put(seen, next), pages)

        _ ->
          {:error, :invalid_marketplace_catalog}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_marketplace_catalog}
    end
  end

  defp catalog_entry?(%{"plugin_id" => id}) when is_binary(id) and id != "", do: true
  defp catalog_entry?(_), do: false

  defp enrich_catalog_entry(entry, source) do
    plugin_id = entry["plugin_id"]
    release_id = entry["release_id"]

    entry
    |> Map.put("registry_url", source.registry_url)
    |> Map.put("tool_id", encode_tool_id(source.registry_url, plugin_id, release_id))
  end

  defp format_catalog_error({:http_status, status}), do: "HTTP #{status}"
  defp format_catalog_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_catalog_error(reason), do: inspect(reason)

  def request_install(arguments, operation) do
    with {:ok, host} <- host(operation),
         :ok <- validate_install_arguments(arguments),
         {:ok, request} <- find_or_create_request(host, arguments, operation) do
      if is_binary(request["plugin_request_id"]),
        do: observe_installation(host, request, operation),
        else: {:ok, request}
    else
      {:error, %Error{class: class} = err}
      when class in [:validation, :not_found] ->
        if is_binary(Map.get(operation, :plugin_request_id)) do
          {:ok, pre_request_rejection_payload(err)}
        else
          {:error, err}
        end

      other ->
        other
    end
  catch
    :exit, cause -> error(:unknown_outcome, "plugin request did not acknowledge", cause)
  end

  defp pre_request_rejection_payload(%Error{} = err) do
    base = %{
      "status" =>
        if(err.details[:reason] == :ambiguous_plugin_source,
          do: "ambiguous_source",
          else: "rejected"
        ),
      "is_error" => true,
      "error" => Error.to_map(err)
    }

    case err.details[:candidates] do
      candidates when is_list(candidates) -> Map.put(base, "candidates", candidates)
      _ -> base
    end
  end

  defp validate_install_arguments(%{
         "tool_type" => "plugin",
         "action_type" => "install",
         "tool_id" => tool_id
       })
       when is_binary(tool_id) and tool_id != "",
       do: :ok

  defp validate_install_arguments(_),
    do: error(:validation, "plugin install request requires plugin tool_type, install action_type, and tool_id")

  defp find_or_create_request(host, arguments, operation) do
    case GenServer.call(host.writer, {:lookup_request, arguments, operation}, :infinity) do
      {:found, request} ->
        {:ok, request}

      {:error, _} = err ->
        err

      :not_found ->
        with {:ok, %{registry_url: registry_url, plugin_id: plugin_id, release_id: release_id}} <-
               resolve_install_target(host, arguments) do
          GenServer.call(
            host.writer,
            {:request, registry_url, plugin_id, release_id, arguments, operation},
            :infinity
          )
        end
    end
  end

  defp resolve_install_target(host, arguments) do
    sources = host_sources(host)
    explicit_url = normalize_optional_url(arguments["registry_url"])
    explicit_release = non_empty_string(arguments["release_id"])

    case parse_tool_id(arguments["tool_id"]) do
      {:ok, {:qualified, url, plugin_id, release_id}} ->
        if explicit_url && explicit_url != url do
          error(:validation, "conflicting marketplace URLs in plugin install request")
        else
          resolve_from_explicit_source(sources, url, plugin_id, release_id || explicit_release)
        end

      {:ok, {:unqualified, plugin_id}} ->
        if explicit_url do
          resolve_from_explicit_source(sources, explicit_url, plugin_id, explicit_release)
        else
          resolve_from_any_source(sources, plugin_id, explicit_release)
        end

      {:error, :invalid_tool_id} ->
        error(:validation, "invalid plugin tool_id selector")
    end
  end

  defp resolve_from_explicit_source(sources, url, plugin_id, requested_release) do
    case Enum.find(sources, &(&1.registry_url == url)) do
      nil ->
        {:error,
         Error.new(:validation, "requested plugin marketplace is not enabled",
           details: %{
             reason: :marketplace_unavailable,
             registry_url: url,
             available_sources: Enum.map(sources, & &1.registry_url)
           }
         )}

      source ->
        resolve_release(source, plugin_id, requested_release)
    end
  end

  defp resolve_from_any_source([source], plugin_id, requested_release) do
    resolve_release(source, plugin_id, requested_release)
  end

  defp resolve_from_any_source(sources, plugin_id, requested_release) do
    probes =
      sources
      |> Task.async_stream(
        fn source ->
          {source, Client.resolve(source.client, plugin_id: plugin_id, release_id: requested_release)}
        end,
        timeout: 60_000,
        on_timeout: :kill_task
      )
      |> Enum.zip_with(sources, fn
        {:ok, result}, _source -> result
        {:exit, reason}, source -> {source, {:error, reason}}
      end)

    {matches, errors} =
      Enum.reduce(probes, {[], []}, fn
        {source, {:ok, %{"plugin_id" => ^plugin_id, "release_id" => release} = descriptor}},
        {acc_m, acc_e}
        when is_binary(release) and release != "" ->
          if is_nil(requested_release) or release == requested_release do
            {acc_m ++ [{source, release, descriptor}], acc_e}
          else
            {acc_m, acc_e}
          end

        {_source, {:error, {:http_status, 404}}}, acc ->
          acc

        {source, {:error, reason}}, {acc_m, acc_e} ->
          {acc_m, acc_e ++ [%{"registry_url" => source.registry_url, "error" => format_catalog_error(reason)}]}

        {_source, _other}, acc ->
          acc
      end)

    cond do
      length(matches) > 1 ->
        candidates =
          Enum.map(matches, fn {source, release, _descriptor} ->
            %{
              "registry_url" => source.registry_url,
              "plugin_id" => plugin_id,
              "release_id" => release,
              "tool_id" => encode_tool_id(source.registry_url, plugin_id, release)
            }
          end)

        {:error,
         Error.new(
           :validation,
           "plugin matches multiple enabled marketplaces; specify a marketplace source",
           details: %{
             reason: :ambiguous_plugin_source,
             plugin_id: plugin_id,
             candidates: candidates
           }
         )}

      errors != [] ->
        error(:execution_failure, "plugin resolution failed while checking marketplaces", errors)

      matches == [] ->
        {:error,
         Error.new(:not_found, "plugin was not found in any enabled marketplace",
           details: %{
             plugin_id: plugin_id,
             sources: Enum.map(sources, & &1.registry_url)
           }
         )}

      true ->
        [{source, release, _descriptor}] = matches
        {:ok, %{registry_url: source.registry_url, plugin_id: plugin_id, release_id: release}}
    end
  end

  defp resolve_release(source, plugin_id, requested_release) do
    case Client.resolve(source.client, plugin_id: plugin_id, release_id: requested_release) do
      {:ok, %{"plugin_id" => ^plugin_id, "release_id" => release}}
      when is_binary(release) and release != "" ->
        if is_nil(requested_release) or release == requested_release do
          {:ok, %{registry_url: source.registry_url, plugin_id: plugin_id, release_id: release}}
        else
          {:error,
           Error.new(:validation, "requested plugin release does not match resolved release",
             details: %{
               registry_url: source.registry_url,
               plugin_id: plugin_id,
               requested_release: requested_release,
               resolved_release: release
             }
           )}
        end

      {:error, {:http_status, 404}} ->
        {:error,
         Error.new(:not_found, "plugin or release was not found in marketplace",
           details: %{
             registry_url: source.registry_url,
             plugin_id: plugin_id,
             release_id: requested_release
           }
         )}

      {:error, cause} ->
        error(:execution_failure, "plugin release resolution failed", cause)

      other ->
        error(:validation, "plugin marketplace returned an invalid release descriptor", other)
    end
  end

  defp normalize_optional_url(url) when is_binary(url) and url != "" do
    case apply(ConfigManager, :normalize_marketplace_url, [url]) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_optional_url(_), do: nil

  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_), do: nil

  defp host_sources(%{sources: sources}) when is_list(sources), do: sources

  defp host_sources(%{client: client, registry_url: registry_url}) when not is_nil(client) do
    [%{registry_url: registry_url, name: nil, builtin: false, client: client, source: %{}}]
  end

  defp host_sources(_), do: []

  @doc "Installs a saved request through the configured host, independently of a native tool call."
  def install(host, request_id, confirmation_source \\ nil) do
    GenServer.call(
      host.writer,
      {:install, host, request_id, confirmation_source},
      :infinity
    )
  catch
    :exit, cause -> error(:unknown_outcome, "plugin installation did not acknowledge", cause)
  end

  defp current_sources_by_url(%{configured?: true}) do
    config = apply(ConfigManager, :get_plugin_config, []) || %{}

    config
    |> then(&apply(ConfigManager, :enabled_plugin_marketplaces, [&1]))
    |> Enum.map(&build_source/1)
    |> Map.new(&{&1.registry_url, &1.client})
  end

  defp current_sources_by_url(host) do
    host
    |> host_sources()
    |> Map.new(&{&1.registry_url, &1.client})
  end

  @doc "Pins the newest installed release per plugin in the configured registry without effects."
  def installed(nil), do: {:ok, []}

  def installed(host) do
    GenServer.call(host.writer, {:installed, host.registry_url}, :infinity)
  catch
    :exit, cause -> error(:unavailable, "plugin installation host is unavailable", cause)
  end

  def enabled_installations(nil), do: {:ok, []}

  def enabled_installations(:configured) do
    enabled_installations(apply(ConfigManager, :get_plugin_config, []) || %{})
  end

  def enabled_installations(config) when is_map(config), do: enabled_installations(config, :all)
  def enabled_installations(_), do: {:ok, []}

  def enabled_installations(config, registry_url) when is_map(config) do
    config
    |> then(&apply(ConfigManager, :enabled_plugin_marketplaces, [&1]))
    |> Enum.filter(&(registry_url == :all or &1["registryUrl"] == registry_url))
    |> Enum.reduce_while({:ok, []}, fn source, {:ok, accumulated} ->
      root =
        (source["requestsRoot"] || Path.join(apply(ConfigManager, :agent_dir, []), "plugins"))
        |> Path.expand()

      if File.exists?(Path.join(root, "installations.json")) do
        with {:ok, host} <- open_source(source),
             {:ok, receipts} <- installed(host) do
          enabled =
            Enum.filter(receipts, fn receipt ->
              apply(ConfigManager, :plugin_enabled?, [
                config,
                host.registry_url,
                receipt["plugin_id"],
                true
              ])
            end)

          {:cont, {:ok, Enum.reverse(enabled, accumulated)}}
        else
          error -> {:halt, error}
        end
      else
        {:cont, {:ok, accumulated}}
      end
    end)
    |> case do
      {:ok, receipts} -> {:ok, Enum.reverse(receipts)}
      error -> error
    end
  end

  def install_marketplace(host, plugin_id, release_id) do
    with {:ok, items} <- installed(host) do
      current = Enum.find(items, &(&1["plugin_id"] == plugin_id))

      if current && current["release_id"] == release_id do
        {:ok, current}
      else
        with {:ok, prepared} <-
               PluginPackages.fetch_marketplace(host.client, plugin_id, release_id) do
          GenServer.call(
            host.writer,
            {:commit_marketplace, host.registry_url, plugin_id, release_id, prepared},
            :infinity
          )
        end
      end
    end
  catch
    :exit, cause -> error(:unknown_outcome, "plugin installation did not acknowledge", cause)
  end

  @doc "Reads requests and installation receipts together under their application writer."
  def requests(host) do
    scope = if Map.get(host, :single_source?, false), do: host.registry_url, else: :all
    available_sources = MapSet.new(host_sources(host), & &1.registry_url)

    with {:ok, snapshot} <- GenServer.call(host.writer, {:requests, scope}, :infinity) do
      {:ok, Map.put(snapshot, :available_sources, available_sources)}
    end
  catch
    :exit, cause -> error(:unavailable, "plugin installation host is unavailable", cause)
  end

  @doc "Starts a public run-owned plugin Session; the calling host owns and must stop it."
  def activate(host, request_id, run_id, opts \\ []) do
    scope = if Map.get(host, :single_source?, false), do: host.registry_url, else: :all

    with {:ok, record} <-
           GenServer.call(host.writer, {:installation, scope, request_id}, :infinity) do
      installation =
        Map.new(~w(root data_dir plugin_id release_id artifact_digest content_digest)a, fn key ->
          {key, Map.fetch!(record, Atom.to_string(key))}
        end)

      PluginSession.start_link(Keyword.merge(opts, installation: installation, run_id: run_id))
    end
  catch
    :exit, cause -> error(:unavailable, "plugin activation host is unavailable", cause)
  end

  @impl true
  def init(root),
    do: {:ok, %{root: root, path: Path.join(root, "requests.json"), completion_errors: %{}}}

  @impl true
  def handle_call({:lookup_request, arguments, operation}, _from, state) do
    result =
      with {:ok, _host} <- host(operation),
           {:ok, requests} <- load(state.path) do
        invocation = invocation_map(operation)

        case Enum.find(requests, &(&1["invocation"] == invocation)) do
          nil ->
            :not_found

          %{"arguments" => ^arguments} = request ->
            if request["plugin_request_id"] == Map.get(operation, :plugin_request_id),
              do: {:found, request},
              else: error(:resource_conflict, "plugin invocation has a different public request")

          _ ->
            error(:resource_conflict, "plugin invocation already has a different request")
        end
      end

    {:reply, result, state}
  end

  def handle_call({:request, registry, plugin_id, release_id, arguments, operation}, _from, state) do
    result =
      with {:ok, _host} <- host(operation),
           {:ok, requests} <- load(state.path) do
        invocation = invocation_map(operation)
        identity = Enum.map(@identity_fields, &Map.get(operation, &1))

        id =
          "plugin-request-" <>
            Base.url_encode64(:crypto.hash(:sha256, Formata.JSON.encode!([registry | identity])),
              padding: false
            )

        existing = Enum.find(requests, &(&1["id"] == id or &1["invocation"] == invocation))

        case existing do
          nil ->
            request = %{
              "id" => id,
              "status" => "requested",
              "registry_url" => registry,
              "plugin_id" => plugin_id,
              "release_id" => release_id,
              "arguments" => arguments,
              "plugin_request_id" => Map.get(operation, :plugin_request_id),
              "invocation" => invocation,
              "requested_at" => System.system_time(:microsecond)
            }

            with :ok <- save(state.path, requests ++ [request]), do: {:ok, request}

          %{"arguments" => ^arguments} = request ->
            if request["plugin_request_id"] == Map.get(operation, :plugin_request_id),
              do: {:ok, request},
              else: error(:resource_conflict, "plugin invocation has a different public request")

          _ ->
            error(:resource_conflict, "plugin invocation already has a different request")
        end
      end

    {:reply, result, state}
  end

  def handle_call({:install, host, request_id, source}, _from, state) do
    result =
      with true <- source in [nil, :settings, :protocol],
           {:ok, requests} <- load(state.path) do
        case Enum.find(requests, &(&1["id"] == request_id)) do
          nil ->
            error(:validation, "plugin request was not found")

          request ->
            req_url = apply(ConfigManager, :normalize_marketplace_url, [request["registry_url"]])

            case Map.fetch(current_sources_by_url(host), req_url) do
              {:ok, client} ->
                install_request(state, client, request, source)

              :error ->
                case PluginPackages.records(state.root, :all) do
                  {:ok, records} ->
                    case Enum.find(
                           records,
                           &(&1["request_id"] == request["id"] and &1["status"] == "installed")
                         ) do
                      nil ->
                        err =
                          Error.new(
                            :validation,
                            "plugin request marketplace is unavailable or disabled",
                            details: %{
                              reason: :marketplace_unavailable,
                              registry_url: req_url,
                              request_id: request["id"]
                            }
                          )

                        settle_unavailable_source(state, request, source, {:error, err})

                      installed ->
                        {:ok, installed}
                    end

                  {:error, _} = err ->
                    err
                end
            end
        end
      else
        false -> error(:validation, "plugin installation confirmation source is invalid")
        {:error, _} = error -> error
      end

    case result do
      {:host_outcome, installed, request, source} ->
        case save_completion(state, request, source, installed) do
          :ok ->
            {:reply, installed, state}

          {:error, _} = failure ->
            # Installation may already be durable. Preserve its acknowledgement
            # independently of the native completion fact that could not commit.
            next = put_in(state.completion_errors[request["id"]], failure)
            {:reply, installed, next}
        end

      result ->
        {:reply, result, state}
    end
  end

  def handle_call({:native_outcome, request}, _from, state) do
    result =
      case Map.fetch(state.completion_errors, request["id"]) do
        {:ok, failure} -> failure
        :error -> completion(state, request)
      end

    {:reply, result, state}
  end

  def handle_call({:installation, scope, request_id}, _from, state),
    do: {:reply, PluginPackages.lookup(state.root, scope, request_id), state}

  def handle_call({:installed, registry}, _from, state),
    do: {:reply, PluginPackages.installed(state.root, registry), state}

  def handle_call({:install_marketplace, client, plugin_id, release_id}, _from, state) do
    {:reply, PluginPackages.install_marketplace(state.root, client, plugin_id, release_id), state}
  end

  def handle_call(
        {:commit_marketplace, registry_url, plugin_id, release_id, prepared},
        _from,
        state
      ) do
    {:reply,
     PluginPackages.commit_marketplace(state.root, registry_url, plugin_id, release_id, prepared),
     state}
  end

  def handle_call({:requests, :all}, _from, state) do
    result =
      with {:ok, requests} <- load(state.path),
           {:ok, installations} <- PluginPackages.records(state.root, :all) do
        {:ok, %{requests: requests, installations: installations}}
      end

    {:reply, result, state}
  end

  def handle_call({:requests, registry}, _from, state) do
    result =
      with {:ok, requests} <- load(state.path),
           {:ok, installations} <- PluginPackages.records(state.root, registry) do
        {:ok,
         %{
           requests: Enum.filter(requests, &(&1["registry_url"] == registry)),
           installations: installations
         }}
      end

    {:reply, result, state}
  end

  defp invocation_map(operation) do
    Map.new(@identity_fields, &{Atom.to_string(&1), Map.get(operation, &1)})
  end

  defp host(%{backend_context: %{plugin_resources: %{binding: binding} = host}} = operation) do
    with {:ok, _owner} <- Session.validate(binding, operation), do: {:ok, host}
  catch
    :exit, cause -> error(:cancelled, "plugin Session is unavailable before dispatch", cause)
  end

  defp host(_operation), do: error(:unsupported_capability, "plugin host is not configured")

  defp observe_installation(host, request, %{backend_context: %{runtime: runtime}} = operation)
       when is_pid(runtime) do
    DynamicRuntime.plugin_install_wait(operation, request["id"], fn ->
      await_installation(host, request, operation)
    end)
  end

  # Explicit host callers have no Runtime effect to register or retire.
  defp observe_installation(host, request, operation),
    do: await_installation(host, request, operation)

  defp await_installation(host, request, operation) do
    with {:ok, _host} <- host(operation),
         {:ok, outcome} <- GenServer.call(host.writer, {:native_outcome, request}, :infinity) do
      case outcome do
        nil ->
          receive do
          after
            100 -> await_installation(host, request, operation)
          end

        %{result: {:error, %Error{details: %{reason: :marketplace_unavailable}} = err}} ->
          if is_pid(get_in(operation, [:backend_context, :runtime])) do
            with {:ok, _host} <- host(operation) do
              {:ok, pre_request_rejection_payload(err)}
            end
          else
            {:error, err}
          end

        %{result: {:error, %Error{}} = failure} ->
          failure

        %{result: {:ok, _installed}, confirmation_source: source}
        when source in [:settings, :protocol] ->
          # The installation may arrive after cancellation. Its durable host
          # receipt never establishes that the original Runtime is still live.
          with {:ok, _host} <- host(operation) do
            {:ok,
             {:completed,
              %{
                completed: true,
                user_confirmed: true,
                tool_type: request["arguments"]["tool_type"],
                action_type: request["arguments"]["action_type"],
                tool_id: request["arguments"]["tool_id"]
              }}}
          end
      end
    end
  end

  defp settle_unavailable_source(state, request, source, failure) do
    if source in [:settings, :protocol] and is_binary(request["plugin_request_id"]) do
      case completion(state, request) do
        {:ok, nil} -> {:host_outcome, failure, request, source}
        {:ok, %{result: saved_result}} -> saved_result
        {:error, _} = err -> err
      end
    else
      failure
    end
  end

  defp install_request(state, client, request, source) do
    if source && is_binary(request["plugin_request_id"]) do
      with {:ok, saved} <- completion(state, request) do
        case saved do
          nil ->
            result =
              with {:ok, installed} <- PluginPackages.install(state.root, client, request),
                   :ok <- verify_installation(installed),
                   do: {:ok, installed}

            {:host_outcome, result, request, source}

          %{result: {:error, _} = failure} ->
            # A native failure is immutable. An explicit host check may still
            # confirm an independently pending package without preparing it again.
            with {:ok, records} <- PluginPackages.records(state.root, request["registry_url"]) do
              case Enum.find(records, &(&1["request_id"] == request["id"])) do
                %{"status" => status} when status in ["installing", "installed"] ->
                  PluginPackages.install(state.root, client, request)

                _ ->
                  failure
              end
            end

          %{result: result} ->
            result
        end
      end
    else
      PluginPackages.install(state.root, client, request)
    end
  end

  defp verify_installation(installed) do
    with {:ok, snapshot} <- Archive.read_directory_with_metadata(installed["root"]),
         {:ok, bytes} <- Archive.pack(snapshot.files, modes: snapshot.modes),
         true <- Archive.digest(bytes) == installed["content_digest"] do
      :ok
    else
      cause -> error(:execution_failure, "installed plugin verification failed", cause)
    end
  end

  defp completion(state, request) do
    with {:ok, outcomes} <- load_completions(state.root) do
      public_id = request["plugin_request_id"]
      invocation = request["invocation"]

      case Map.get(outcomes, request["id"]) do
        nil ->
          {:ok, nil}

        %{plugin_request_id: ^public_id, invocation: ^invocation} = outcome ->
          {:ok, outcome}

        _ ->
          error(:resource_conflict, "plugin completion belongs to another invocation")
      end
    end
  end

  defp save_completion(state, request, source, result) do
    with {:ok, outcomes} <- load_completions(state.root) do
      outcome = %{
        plugin_request_id: request["plugin_request_id"],
        invocation: request["invocation"],
        confirmation_source: source,
        confirmed_at: System.system_time(:microsecond),
        result: result
      }

      bytes =
        :erlang.term_to_binary(%{version: 1, outcomes: Map.put(outcomes, request["id"], outcome)})

      case FileSystem.write_atomic(Path.join(state.root, "native-installations.etf"), bytes) do
        :ok ->
          :ok

        {:error, cause} ->
          error(:unknown_outcome, "native plugin completion persistence is unconfirmed", cause)
      end
    else
      {:error, cause} ->
        error(:unknown_outcome, "native plugin completion persistence is unconfirmed", cause)
    end
  end

  defp load_completions(root) do
    case File.read(Path.join(root, "native-installations.etf")) do
      {:ok, bytes} ->
        case :erlang.binary_to_term(bytes, [:safe]) do
          %{version: 1, outcomes: outcomes} when is_map(outcomes) ->
            if Enum.all?(outcomes, &stored_completion?/1),
              do: {:ok, outcomes},
              else:
                error(:execution_failure, "native plugin completion store has malformed records")

          _ ->
            error(:execution_failure, "native plugin completion store is malformed")
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, cause} ->
        error(:execution_failure, "native plugin completion store read failed", cause)
    end
  rescue
    cause -> error(:execution_failure, "native plugin completion store is malformed", cause)
  end

  defp stored_completion?(
         {id,
          %{
            plugin_request_id: public_id,
            invocation: invocation,
            confirmation_source: source,
            confirmed_at: time,
            result: result
          }}
       ) do
    is_binary(id) and is_binary(public_id) and public_id != "" and is_map(invocation) and
      source in [:settings, :protocol] and is_integer(time) and
      case result do
        {:ok, %{"status" => "installed", "request_id" => ^id}} -> true
        {:error, %Error{}} -> true
        _ -> false
      end
  end

  defp stored_completion?(_), do: false

  defp load(path) do
    case File.read(path) do
      {:ok, bytes} ->
        case Formata.JSON.decode(bytes) do
          {:ok, %{"version" => 1, "requests" => requests}} when is_list(requests) ->
            if Enum.all?(requests, &stored_request?/1),
              do: {:ok, requests},
              else: error(:execution_failure, "plugin request store has malformed records")

          result ->
            error(:execution_failure, "plugin request store is malformed", result)
        end

      {:error, :enoent} ->
        {:ok, []}

      {:error, cause} ->
        error(:execution_failure, "plugin request store read failed", cause)
    end
  end

  defp stored_request?(%{
         "id" => id,
         "status" => "requested",
         "registry_url" => registry,
         "arguments" => arguments,
         "invocation" => invocation,
         "requested_at" => timestamp
       }) do
    is_binary(id) and is_binary(registry) and is_map(arguments) and is_map(invocation) and
      is_integer(timestamp)
  end

  defp stored_request?(_request), do: false

  defp save(path, requests) do
    with {:ok, bytes} <- Sigma.Ai.JSON.encode(%{version: 1, requests: requests}),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- FileSystem.write_atomic(path, bytes) do
      :ok
    else
      {:error, cause} ->
        error(:unknown_outcome, "plugin request persistence is unconfirmed", cause)
    end
  end

  defp transport(request) do
    case Sigma.Ai.HTTP.request(
           method: request.method,
           url: request.url,
           headers: request.headers,
           body: request.body,
           decode_json: false,
           receive_timeout: 30_000
         ) do
      {:ok, response} -> {:ok, %{status: response.status, body: response.body}}
      {:error, _} = error -> error
    end
  end

  defp via(root),
    do: {:via, Registry, {Sigma.Agent.RepositoryRegistry, {:plugin_requests, root}}}

  defp writer(root) do
    case DynamicSupervisor.start_child(Sigma.Agent.DynamicSupervisor, {__MODULE__, root}) do
      {:ok, writer} -> {:ok, writer}
      {:error, {:already_started, writer}} -> {:ok, writer}
      {:error, _} = error -> error
    end
  end

  defp error(class, message, cause \\ nil),
    do: {:error, Error.new(class, message, cause: cause)}
end
