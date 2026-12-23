defmodule Sigma.Session.ConfigManager do
  @moduledoc """
  Manages AI provider and model configurations.
  """

  @agent_dir_name ".pi"
  @config_subdir "agent"

  @settings_file "settings.json"
  @auth_file "auth.json"
  @models_file "models.json"
  @mcp_file "mcp.json"
  @agents_file "AGENTS.md"
  @embedded_credential_ref_regex ~r/\{\{credential:([^}]+)\}\}/
  @max_session_key_component_bytes 255

  @default_system_prompt ""
  @default_memory_url "http://127.0.0.1:4222"
  @default_permissions %{"default" => "allow", "rules" => %{}}
  @builtin_backplane_marketplace_id "backplane"
  @builtin_backplane_marketplace_name "Backplane"
  @builtin_backplane_marketplace_url "https://backplane.gsmlg.net/marketplaces/backplane"

  @doc false
  def transaction(operation) when is_function(operation, 0) do
    resource = {__MODULE__, Path.expand(agent_dir())}
    marker = {resource, :transaction}

    # Reuse outer ownership: releasing a nested :global lock would unlock the transaction.
    if Process.get(marker) do
      operation.()
    else
      :global.trans(
        {resource, self()},
        fn ->
          Process.put(marker, true)

          try do
            operation.()
          after
            Process.delete(marker)
          end
        end,
        [node()]
      )
    end
  end

  def get_config do
    transaction(fn ->
      settings = load_json(@settings_file, %{})
      auth = load_json(@auth_file, %{})
      models_data = load_json(@models_file, %{"providers" => %{}})
      system_prompt = load_text(@agents_file, @default_system_prompt)

      active_provider_id = settings["defaultProvider"] || ""
      default_model = settings["defaultModel"] || ""

      # Credentials from auth.json (API keys only for now)
      credentials =
        Enum.into(auth, %{}, fn {id, data} ->
          case data do
            %{"type" => "api_key", "key" => key} ->
              {id, %{"id" => id, "name" => data["name"] || id, "key" => key}}

            _ ->
              {id, %{"id" => id, "name" => data["name"] || id, "key" => ""}}
          end
        end)

      # Providers from models.json
      providers =
        Enum.into(models_data["providers"] || %{}, %{}, fn {id, p} ->
          models =
            p
            |> Map.get("models", [])
            |> List.wrap()
            |> Enum.map(&normalize_model_entry/1)
            |> Enum.reject(&(model_id(&1) == ""))

          model_ids = Enum.map(models, &model_id/1)

          selected_model =
            if id == active_provider_id and default_model in model_ids do
              default_model
            else
              ""
            end

          api_type =
            case p["api"] do
              "anthropic-messages" -> "anthropic"
              "openai-responses" -> "openai"
              _ -> p["api"] || "anthropic"
            end

          auth_type =
            normalize_provider_auth_type(
              p["authType"] || p["auth_type"],
              default_auth_type(api_type)
            )

          {id,
           Map.merge(p, %{
             "id" => id,
             "kind" => p["kind"] || "custom",
             "service_origin" => p["serviceOrigin"] || "",
             # pi uses provider ID as name in many places
             "name" => p["name"] || id,
             "api_type" => api_type,
             # pi usually stores key under provider ID in auth.json
             "credential_id" => p["credential_id"] || id,
             "model" => selected_model,
             "models" => models,
             "base_url" => p["baseUrl"] || "",
             "auth_type" => auth_type,
             "auth_header_name" =>
               normalize_provider_auth_header_name(
                 auth_type,
                 p["authHeaderName"] || p["auth_header_name"]
               )
           })}
        end)

      %{
        "active_provider_id" => active_provider_id,
        "default_model_id" => default_model,
        "system_prompt" => system_prompt,
        "disabled_global_skills" => disabled_global_skill_names(settings),
        "load_global_skills" => settings["loadGlobalSkills"] != false,
        "permissions" => permission_settings(settings),
        "credentials" => credentials,
        "providers" => providers,
        "session_titles" => settings["sessionTitles"] || %{}
      }
    end)
  end

  def save_config(config) do
    transaction(fn ->
      # 1. Save AGENTS.md (overwrite)
      save_text(@agents_file, config["system_prompt"])

      # We need to know what to drop
      old_config = get_config()
      deleted_cred_ids = Map.keys(old_config["credentials"]) -- Map.keys(config["credentials"])
      deleted_provider_ids = Map.keys(old_config["providers"]) -- Map.keys(config["providers"])

      # 2. Save settings.json (merge)
      active_provider = config["providers"][config["active_provider_id"]]
      existing_settings = load_json(@settings_file, %{})

      settings =
        Map.merge(existing_settings, %{
          "sessionTitles" => config["session_titles"] || %{},
          "defaultProvider" => config["active_provider_id"],
          "defaultModel" =>
            config["default_model_id"] || (active_provider && active_provider["model"]) || "",
          "permissions" =>
            normalized_permission_settings(
              config["permissions"],
              permission_settings(existing_settings)
            )
        })

      save_json(@settings_file, settings)

      # 3. Save auth.json (merge)
      existing_auth = load_json(@auth_file, %{})
      existing_auth = Map.drop(existing_auth, deleted_cred_ids)

      new_auth_entries =
        Enum.into(config["credentials"], %{}, fn {id, c} ->
          {id, %{"type" => "api_key", "key" => c["key"], "name" => c["name"]}}
        end)

      auth = Map.merge(existing_auth, new_auth_entries)
      save_json(@auth_file, auth)

      # 4. Save models.json (merge providers)
      existing_models = load_json(@models_file, %{"providers" => %{}})
      existing_providers = Map.drop(existing_models["providers"] || %{}, deleted_provider_ids)

      new_providers =
        Enum.into(config["providers"], %{}, fn {id, p} ->
          auth_type =
            normalize_provider_auth_type(p["auth_type"], default_auth_type(p["api_type"]))

          {id,
           Map.merge(existing_providers[id] || %{}, %{
             "name" => p["name"],
             "kind" => p["kind"] || "custom",
             "serviceOrigin" => p["service_origin"] || "",
             "baseUrl" => p["base_url"],
             "credential_id" => p["credential_id"],
             "api" =>
               case p["api_type"] do
                 "anthropic" -> "anthropic-messages"
                 "openai" -> "openai-responses"
                 _ -> p["api_type"]
               end,
             "authType" => auth_type,
             "authHeaderName" =>
               normalize_provider_auth_header_name(auth_type, p["auth_header_name"]),
             "models" => get_in(existing_providers, [id, "models"]) || []
           })}
        end)

      providers = Map.merge(existing_providers, new_providers)
      models_data = Map.put(existing_models, "providers", providers)
      save_json(@models_file, models_data)

      Sigma.Session.ConfigEvents.broadcast()
      {:ok, get_config()}
    end)
  end

  @doc "Returns the effective closed-set permission policy with atom actions."
  def get_permissions do
    settings = load_json(@settings_file, %{})

    case parse_permissions(settings["permissions"]) do
      {:ok, %{default: default, rules: rules}, _settings} ->
        %{default: default, rules: rules}

      {:error, _reason} ->
        %{default: :allow, rules: %{}}
    end
  end

  @doc "Validates and persists the permission policy in settings.json."
  def update_permissions(config) when is_map(config) do
    transaction(fn ->
      with {:ok, _policy, permission_settings} <- parse_permissions(config) do
        settings =
          @settings_file
          |> load_json(%{})
          |> Map.put("permissions", permission_settings)

        :ok = save_json(@settings_file, settings)
        Sigma.Session.ConfigEvents.broadcast()
        {:ok, permission_settings}
      end
    end)
  end

  def update_permissions(_config), do: {:error, :invalid_permission_config}

  # Credentials Management

  def add_credential(name, key) do
    transaction(fn ->
      id = "cred_#{System.unique_integer([:positive])}"
      config = get_config()
      credentials = Map.get(config, "credentials", %{})
      new_cred = %{"id" => id, "name" => name, "key" => key}

      config
      |> Map.put("credentials", Map.put(credentials, id, new_cred))
      |> save_config()
    end)
  end

  def update_credential(id, updates) do
    transaction(fn ->
      config = get_config()
      credentials = config["credentials"]
      cred = credentials[id] || %{"id" => id}
      new_cred = Map.merge(cred, updates)

      config
      |> Map.put("credentials", Map.put(credentials, id, new_cred))
      |> save_config()
    end)
  end

  def delete_credential(id) do
    transaction(fn ->
      config = get_config()
      credentials = Map.delete(config["credentials"], id)

      # Also clear credential_id from any providers using it
      providers =
        Enum.into(config["providers"], %{}, fn {pid, p} ->
          if p["credential_id"] == id do
            {pid, Map.put(p, "credential_id", "")}
          else
            {pid, p}
          end
        end)

      config
      |> Map.put("credentials", credentials)
      |> Map.put("providers", providers)
      |> save_config()
    end)
  end

  # Providers Management

  def add_provider(params) do
    transaction(fn ->
      id = "prov_#{System.unique_integer([:positive])}"
      config = get_config()
      providers = Map.get(config, "providers", %{})
      new_provider = Map.put(params, "id", id)

      config
      |> Map.put("providers", Map.put(providers, id, new_provider))
      |> save_config()
    end)
  end

  def update_provider(id, updates) do
    transaction(fn ->
      config = get_config()
      providers = config["providers"]
      provider = providers[id] || %{"id" => id}
      new_provider = Map.merge(provider, Map.drop(updates, ["model", "models"]))

      config
      |> Map.put("providers", Map.put(providers, id, new_provider))
      |> save_config()
    end)
  end

  def delete_provider(id) do
    transaction(fn ->
      config = get_config()
      references = provider_references(id, config)

      if references == [] do
        config
        |> Map.put("providers", Map.delete(config["providers"], id))
        |> save_config()
      else
        {:error, {:provider_in_use, references}}
      end
    end)
  end

  def provider_references(id, config \\ get_config()) do
    models = get_in(config, ["providers", id, "models"]) || []
    model_refs = Enum.map(models, &{:model, model_id(&1)})

    mcp_refs =
      for {server_id, server} <- list_mcp_servers(),
          server["providerId"] == id,
          do: {:mcp, server_id}

    skill_refs =
      for source <- skill_sources(), source.provider_id == id, do: {:skills, source.source_id}

    title_refs =
      if get_in(config, ["session_titles", "provider_id"]) == id,
        do: [{:titles, "Automatic session titles"}],
        else: []

    model_refs ++ mcp_refs ++ skill_refs ++ title_refs
  end

  def set_active_provider(id) do
    transaction(fn ->
      config = get_config()

      if id == config["active_provider_id"] and config["default_model_id"] != "" do
        Sigma.Session.Models.set_default(id, config["default_model_id"])
      else
        {:error, :model_unavailable}
      end
    end)
  end

  @doc false
  def put_provider_models(id, models) do
    transaction(fn ->
      data = load_json(@models_file, %{"providers" => %{}})

      if is_map(get_in(data, ["providers", id])) do
        save_json(@models_file, put_in(data, ["providers", id, "models"], models))
        Sigma.Session.ConfigEvents.broadcast()
        {:ok, get_config()}
      else
        {:error, :provider_unavailable}
      end
    end)
  end

  @doc false
  def put_default_model(provider_id, model_id) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})

      save_json(
        @settings_file,
        Map.merge(settings, %{"defaultProvider" => provider_id, "defaultModel" => model_id})
      )

      Sigma.Session.ConfigEvents.broadcast()
      {:ok, get_config()}
    end)
  end

  # Preserve the stored connection's implicit bearer auth for MCP and Skills.
  defp default_auth_type(api) when api in ["openai", "openai-completions", "openai-responses"],
    do: "bearer"

  defp default_auth_type(_api_type), do: "x-api-key"

  defp normalize_provider_auth_type(value, fallback) do
    normalize_provider_auth_type_value(value) || normalize_provider_auth_type_value(fallback) ||
      "x-api-key"
  end

  defp normalize_provider_auth_type_value(value) when is_atom(value) do
    value
    |> Atom.to_string()
    |> normalize_provider_auth_type_value()
  end

  defp normalize_provider_auth_type_value(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "x-api-key" -> "x-api-key"
      "x_api_key" -> "x-api-key"
      "bearer" -> "bearer"
      "bearer_token" -> "bearer"
      "bearer token" -> "bearer"
      "custom" -> "custom_header"
      "custom_header" -> "custom_header"
      "custom header" -> "custom_header"
      _ -> nil
    end
  end

  defp normalize_provider_auth_type_value(_value), do: nil

  defp normalize_provider_auth_header_name("custom_header", value), do: trim_config_value(value)
  defp normalize_provider_auth_header_name(_auth_type, _value), do: ""

  defp trim_config_value(value) when is_binary(value), do: String.trim(value)
  defp trim_config_value(_value), do: ""

  defp normalize_theme(theme) when theme in ["sunshine", "moonlight"], do: theme
  defp normalize_theme(_theme), do: "default"

  @doc "The optional Backplane Host Agent connection, independent of LLM providers."
  def backplane_memory, do: Map.take(memory_settings(), [:enabled, :base_url])

  @doc "Local recall stays available by default. Sharing conversation events requires opt-in."
  def memory_settings do
    config = memory_config(load_json(@settings_file, %{}))

    {enabled, url} =
      case memory_url(Map.get(config, "baseUrl", @default_memory_url)) do
        {:ok, url} -> {config["enabled"] == true, url}
        :error -> {false, @default_memory_url}
      end

    %{
      enabled: enabled,
      base_url: url,
      use_memories: Map.get(config, "useMemories", true) == true,
      generate_memories: config["generateMemories"] == true
    }
  end

  defp memory_config(%{"backplaneMemory" => %{} = config}), do: config
  defp memory_config(_), do: %{}

  def configure_backplane_memory(enabled, base_url) when is_boolean(enabled),
    do: save_memory_settings(enabled, base_url, %{})

  def configure_backplane_memory(enabled, base_url, use_memories, generate_memories)
      when is_boolean(enabled) and is_boolean(use_memories) and is_boolean(generate_memories) do
    save_memory_settings(enabled, base_url, %{
      "useMemories" => use_memories,
      "generateMemories" => generate_memories
    })
  end

  defp save_memory_settings(enabled, base_url, updates) do
    case memory_url(base_url) do
      {:ok, url} ->
        transaction(fn ->
          settings = load_json(@settings_file, %{})

          config =
            settings
            |> memory_config()
            |> Map.merge(updates)
            |> Map.merge(%{"enabled" => enabled, "baseUrl" => url})

          :ok = save_json(@settings_file, Map.put(settings, "backplaneMemory", config))
          Sigma.Session.ConfigEvents.broadcast()
        end)

      :error ->
        {:error, :invalid_memory_url}
    end
  end

  defp memory_url(value) do
    url = value |> trim_config_value() |> String.trim_trailing("/")

    with {:ok,
          %URI{
            scheme: scheme,
            host: host,
            port: port,
            path: nil,
            query: nil,
            fragment: nil,
            userinfo: nil
          }} <- URI.new(url),
         true <-
           scheme in ["http", "https"] and is_binary(host) and host != "" and port in 1..65_535 do
      {:ok, url}
    else
      _ -> :error
    end
  end

  def load_global_skills?, do: load_json(@settings_file, %{})["loadGlobalSkills"] != false

  def set_load_global_skills(enabled?) when is_boolean(enabled?) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})
      save_json(@settings_file, Map.put(settings, "loadGlobalSkills", enabled?))
      Sigma.Session.ConfigEvents.broadcast()
      :ok
    end)
  end

  def disabled_global_skills do
    @settings_file
    |> load_json(%{})
    |> disabled_global_skill_names()
  end

  @doc "Returns configured remote Skill sources without resolving credentials."
  @spec skill_sources() :: [map()]
  def skill_sources do
    transaction(fn ->
      @settings_file
      |> load_json(%{})
      |> Map.get("skillSources", %{})
      |> normalize_skill_sources()
    end)
  end

  def skill_source_configuration do
    transaction(fn ->
      settings = load_json(@settings_file, %{})
      sources = normalize_skill_sources(settings["skillSources"])
      active = Enum.find(sources, & &1.enabled?)
      remembered = Enum.find(sources, &(&1.source_id == settings["selectedSkillSource"]))

      %{
        mode: if(active, do: "remote", else: "local"),
        source: active || remembered,
        sources: sources
      }
    end)
  end

  def configure_skill_source(mode, id, provider_id)
      when mode in ["local", "remote"] and is_binary(id) and is_binary(provider_id) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})

      sources =
        Map.new(skill_sources(), &{&1.source_id, raw_skill_source(settings, &1.source_id)})

      with {:ok, active} <- chosen_skill_source(mode, sources[id], id, provider_id) do
        configured =
          Map.new(sources, fn {source_id, source} ->
            {source_id, Map.put(source, "enabled", false)}
          end)

        {configured, settings} =
          if active do
            {Map.put(configured, id, active), Map.put(settings, "selectedSkillSource", id)}
          else
            {configured, settings}
          end

        settings =
          settings
          |> Map.put("loadGlobalSkills", mode == "local")
          |> Map.put("skillSources", Map.merge(settings["skillSources"] || %{}, configured))

        :ok = save_json(@settings_file, settings)
        Sigma.Session.ConfigEvents.broadcast()
        :ok
      end
    end)
  end

  def configure_skill_source(_mode, _id, _provider_id), do: {:error, :invalid_source}

  defp chosen_skill_source("local", _source, _id, _provider_id), do: {:ok, nil}

  defp chosen_skill_source("remote", source, id, provider_id) when byte_size(id) > 0 do
    cond do
      provider_id != "" ->
        with {:ok, _} <- Sigma.Session.Providers.resolve_service(provider_id, :skills) do
          {:ok, skill_source_attrs(source, id, %{"providerId" => provider_id, "enabled" => true})}
        end

      source != nil and trim_config_value(source["providerId"]) == "" ->
        {:ok, Map.put(source, "enabled", true)}

      true ->
        {:error, :provider_required}
    end
  end

  defp chosen_skill_source(_mode, _source, _id, _provider_id), do: {:error, :invalid_source}

  def set_remote_skills_enabled(source_id, keys, enabled?)
      when is_binary(source_id) and is_list(keys) and is_boolean(enabled?) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})

      with %{"kind" => "backplane"} = source <- raw_skill_source(settings, source_id),
           true <- source["enabled"] != false do
        current = disabled_remote_skill_keys(source)
        selected = keys |> Enum.filter(&(is_binary(&1) and &1 != "")) |> MapSet.new()

        disabled =
          if enabled?,
            do: MapSet.difference(current, selected),
            else: MapSet.union(current, selected)

        settings =
          put_in(settings, ["skillSources", source_id, "disabledSkills"], Enum.sort(disabled))

        :ok = save_json(@settings_file, settings)
        Sigma.Session.ConfigEvents.broadcast()
        :ok
      else
        _ -> {:error, :invalid_source}
      end
    end)
  end

  defp raw_skill_source(settings, id), do: get_in(settings, ["skillSources", id])

  defp disabled_remote_skill_keys(source) do
    source["disabledSkills"]
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  def put_skill_source(id, attrs) when is_binary(id) and is_map(attrs) do
    transaction(fn ->
      id = String.trim(id)

      if id == "" do
        {:error, :invalid_id}
      else
        settings = load_json(@settings_file, %{})
        sources = settings["skillSources"] || %{}
        source = skill_source_attrs(sources[id], id, attrs)

        save_json(@settings_file, Map.put(settings, "skillSources", Map.put(sources, id, source)))
        Sigma.Session.ConfigEvents.broadcast()
        {:ok, skill_sources()}
      end
    end)
  end

  defp skill_source_attrs(source, id, attrs) do
    source =
      (source || %{})
      |> Map.merge(stringify_keys(attrs))
      |> Map.put_new("kind", "backplane")
      |> Map.put_new("accessContextId", "sigma:" <> id)
      |> Map.take(
        ~w(kind name providerId baseUrl credentialId accessContextId enabled offline discovery disabledSkills)
      )

    if trim_config_value(source["providerId"]) != "",
      do: Map.drop(source, ["baseUrl", "credentialId"]),
      else: Map.delete(source, "providerId")
  end

  def delete_skill_source(id) when is_binary(id) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})
      sources = Map.delete(settings["skillSources"] || %{}, id)
      save_json(@settings_file, Map.put(settings, "skillSources", sources))
      Sigma.Session.ConfigEvents.broadcast()
      {:ok, skill_sources()}
    end)
  end

  @doc false
  @spec credential_supplier(binary()) :: (-> binary() | nil)
  def credential_supplier(""), do: fn -> nil end

  def credential_supplier(credential_id) when is_binary(credential_id) do
    fn ->
      case load_json(@auth_file, %{})[credential_id] do
        %{"type" => "api_key", "key" => key} when is_binary(key) and key != "" -> key
        _credential -> nil
      end
    end
  end

  @doc false
  @spec credential_available?(binary()) :: boolean()
  def credential_available?(credential_id) when is_binary(credential_id) do
    is_binary(credential_supplier(credential_id).())
  end

  def set_global_skill_enabled(name, enabled?) when is_binary(name) do
    set_global_skills_enabled([name], enabled?)
  end

  def set_global_skills_enabled(names, enabled?) when is_list(names) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})
      current = settings |> disabled_global_skill_names() |> MapSet.new()

      changed =
        names |> Enum.map(&normalize_skill_name/1) |> Enum.reject(&(&1 == "")) |> MapSet.new()

      disabled =
        if enabled? do
          MapSet.difference(current, changed)
        else
          MapSet.union(current, changed)
        end

      disabled_scopes =
        case settings["disabledSkills"] do
          scopes when is_map(scopes) -> scopes
          _ -> %{}
        end

      settings =
        Map.put(
          settings,
          "disabledSkills",
          Map.put(disabled_scopes, "global", disabled |> MapSet.to_list() |> Enum.sort())
        )

      save_json(@settings_file, settings)
      :ok
    end)
  end

  def update_system_prompt(prompt) do
    transaction(fn ->
      get_config()
      |> Map.put("system_prompt", prompt)
      |> save_config()
    end)
  end

  @doc """
  Returns the persisted UI theme ("default", "sunshine", or "moonlight").

  Defaults to "default" when unset or unrecognized.
  """
  def get_theme do
    @settings_file
    |> load_json(%{})
    |> Map.get("theme", "default")
    |> normalize_theme()
  end

  @doc """
  Persists the UI theme to settings.json.

  Accepts "default", "sunshine", or "moonlight"; unknown values fall back to
  "default" silently so a bad config never breaks the app.
  """
  def set_theme(theme) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})
      save_json(@settings_file, Map.put(settings, "theme", normalize_theme(theme)))
      :ok
    end)
  end

  defp normalize_model_entry(model) when is_map(model) do
    model |> stringify_keys() |> Map.put("id", model_id(model))
  end

  defp normalize_model_entry(model), do: %{"id" => model_id(model)}

  defp model_id(%{"id" => id}) when is_binary(id), do: id
  defp model_id(%{id: id}) when is_binary(id), do: id
  defp model_id(id) when is_binary(id), do: id
  defp model_id(_), do: ""

  defp disabled_global_skill_names(settings) do
    case settings["disabledSkills"] do
      %{"global" => names} -> normalize_skill_names(names)
      names when is_list(names) -> normalize_skill_names(names)
      _ -> []
    end
  end

  defp normalize_skill_names(names) when is_list(names) do
    names
    |> Enum.map(&normalize_skill_name/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_skill_names(_), do: []

  defp normalize_skill_name(name) when is_binary(name), do: String.trim(name)

  defp normalize_skill_name(name) when is_atom(name),
    do: name |> Atom.to_string() |> String.trim()

  defp normalize_skill_name(_), do: ""

  defp normalize_skill_sources(sources) when is_map(sources) do
    sources
    |> Enum.flat_map(fn
      {source_id, %{} = source} when is_binary(source_id) ->
        case normalize_skill_source(source_id, source) do
          nil -> []
          normalized -> [normalized]
        end

      _ ->
        []
    end)
    |> Enum.sort_by(& &1.source_id)
  end

  defp normalize_skill_sources(_sources), do: []

  defp normalize_skill_source(source_id, %{"kind" => "backplane"} = source) do
    name = trim_config_value(source["name"])

    normalized = %{
      source_id: source_id,
      kind: "backplane",
      name: if(name == "", do: source_id, else: name),
      provider_id: trim_config_value(source["providerId"]),
      base_url: trim_config_value(source["baseUrl"]),
      credential_id: trim_config_value(source["credentialId"]),
      access_context_id: trim_config_value(source["accessContextId"]),
      enabled?: source["enabled"] != false,
      offline?: source["offline"] == true,
      discovery?: source["discovery"] == true,
      disabled_skill_keys: disabled_remote_skill_keys(source),
      resolution_error: nil
    }

    if normalized.provider_id == "" do
      normalized
    else
      case Sigma.Session.Providers.resolve_service(normalized.provider_id, :skills) do
        {:ok, service} ->
          %{normalized | base_url: service.url, credential_id: service.credential_id}

        {:error, reason} ->
          %{normalized | base_url: "", credential_id: "", resolution_error: reason}
      end
    end
  end

  defp normalize_skill_source(_source_id, _source), do: nil

  # MCP server configuration

  @doc """
  Loads global MCP server configuration from `~/.pi/agent/mcp.json`.

  The saved format uses the Claude-style `mcpServers` top-level key. Loading
  also accepts VS Code-style `servers` so users can drop common `mcp.json`
  files into the pi config directory.
  """
  def get_mcp_config do
    transaction(fn ->
      @mcp_file
      |> load_json(%{})
      |> normalize_mcp_config()
    end)
  end

  @doc "Returns the optional plugin registry settings without choosing a source."
  def get_plugin_config do
    transaction(fn -> load_json(@settings_file, %{})["plugins"] end)
  end

  @doc "Returns built-in plugin marketplaces."
  def builtin_plugin_marketplaces do
    Application.get_env(
      :sigma_session,
      :builtin_plugin_marketplaces,
      default_builtin_plugin_marketplaces()
    )
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"registryUrl" => url} = source when is_binary(url) and url != "" ->
        id = trim_config_value(source["id"])
        name = trim_config_value(source["name"])
        normalized_url = normalize_marketplace_url(url)

        [
          %{
            "id" => if(id == "", do: normalized_url, else: id),
            "name" => if(name == "", do: "Built-in", else: name),
            "registryUrl" => normalized_url,
            "credentialId" => trim_config_value(source["credentialId"]),
            "builtin" => true,
            "enabled" => source["enabled"] != false
          }
        ]

      _ ->
        []
    end)
  end

  defp default_builtin_plugin_marketplaces do
    [
      %{
        "id" => @builtin_backplane_marketplace_id,
        "name" => @builtin_backplane_marketplace_name,
        "registryUrl" => @builtin_backplane_marketplace_url,
        "credentialId" => "",
        "builtin" => true,
        "enabled" => true
      }
    ]
  end

  @doc "Normalizes a marketplace URL, stripping trailing slashes and canonical .git suffixes."
  def normalize_marketplace_url(url) when is_binary(url) do
    trimmed = url |> String.trim() |> String.trim_trailing("/")

    case URI.new(trimmed) do
      {:ok, %URI{path: path} = uri} when is_binary(path) ->
        if Regex.match?(~r|\A(.*/marketplaces/[^/]+)\.git\z|, path) do
          %{uri | path: String.replace_suffix(path, ".git", "")} |> URI.to_string()
        else
          trimmed
        end

      _ ->
        trimmed
    end
  end

  def normalize_marketplace_url(_url), do: ""

  def list_plugin_marketplaces do
    plugin_marketplaces(get_plugin_config() || %{})
  end

  def enabled_plugin_marketplaces(config) do
    config
    |> plugin_marketplaces()
    |> Enum.filter(&(&1["enabled"] != false))
  end

  def plugin_marketplaces(config) when is_map(config) do
    builtin_overrides =
      if is_map(config["builtinMarketplaces"]), do: config["builtinMarketplaces"], else: %{}

    builtins =
      Enum.map(builtin_plugin_marketplaces(), fn entry ->
        override = Map.get(builtin_overrides, entry["id"], %{})
        override = if is_map(override), do: override, else: %{}

        entry
        |> maybe_put_override("enabled", override["enabled"], &is_boolean/1)
        |> maybe_put_override("credentialId", override["credentialId"], &is_binary/1)
      end)

    primary =
      if is_binary(config["registryUrl"]) and config["registryUrl"] != "" do
        [
          config
          |> Map.take(~w(registryUrl credentialId headers))
          |> Map.put("enabled", config["registryEnabled"] != false)
          |> Map.put("builtin", false)
        ]
      else
        []
      end

    custom =
      (primary ++ List.wrap(config["marketplaces"]))
      |> Enum.flat_map(fn
        %{"registryUrl" => url} = source when is_binary(url) and url != "" ->
          [
            source
            |> Map.put("registryUrl", normalize_marketplace_url(url))
            |> Map.put("credentialId", trim_config_value(source["credentialId"]))
            |> Map.put("builtin", false)
            |> Map.put("enabled", source["enabled"] != false)
          ]

        _ ->
          []
      end)

    custom_by_url =
      custom
      |> Enum.uniq_by(& &1["registryUrl"])
      |> Map.new(&{&1["registryUrl"], &1})

    merged_builtins =
      Enum.map(builtins, fn entry ->
        case Map.get(custom_by_url, entry["registryUrl"]) do
          nil ->
            entry

          user_entry ->
            override = Map.get(builtin_overrides, entry["id"], %{})
            override = if is_map(override), do: override, else: %{}

            credential_id =
              cond do
                is_binary(override["credentialId"]) ->
                  trim_config_value(override["credentialId"])

                trim_config_value(entry["credentialId"]) != "" ->
                  entry["credentialId"]

                true ->
                  user_entry["credentialId"]
              end

            enabled? =
              if is_boolean(override["enabled"]),
                do: override["enabled"],
                else: user_entry["enabled"]

            entry
            |> Map.merge(Map.take(user_entry, ["headers"]))
            |> Map.put("credentialId", credential_id)
            |> Map.put("enabled", enabled?)
        end
      end)

    builtin_urls = MapSet.new(merged_builtins, & &1["registryUrl"])

    remaining_custom =
      custom
      |> Enum.reject(&MapSet.member?(builtin_urls, &1["registryUrl"]))
      |> Enum.uniq_by(& &1["registryUrl"])

    (merged_builtins ++ remaining_custom)
    |> Enum.map(&Map.merge(Map.take(config, ["requestsRoot"]), &1))
  end

  def plugin_marketplaces(_), do: []

  defp maybe_put_override(entry, key, value, guard) do
    if guard.(value), do: Map.put(entry, key, value), else: entry
  end

  def plugin_enabled?(config, url, id, installed?) do
    get_in(config, ["activation", url, id]) != false and installed?
  end

  def set_plugin_components_enabled([], _enabled?), do: :ok

  def set_plugin_components_enabled(keys, enabled?) when is_list(keys) and is_boolean(enabled?) do
    transaction(fn ->
      settings = load_json(@settings_file, %{})
      config = settings["plugins"] || %{}
      components = Map.merge(config["components"] || %{}, Map.new(keys, &{&1, enabled?}))
      save_plugin_config(settings, Map.put(config, "components", components))
    end)
  end

  def set_plugin_enabled(url, id, enabled?)
      when is_binary(url) and is_binary(id) and is_boolean(enabled?) do
    url = normalize_marketplace_url(url)

    transaction(fn ->
      settings = load_json(@settings_file, %{})
      config = if is_map(settings["plugins"]), do: settings["plugins"], else: %{}

      if Enum.any?(enabled_plugin_marketplaces(config), &(&1["registryUrl"] == url)) do
        activation =
          Map.update(
            config["activation"] || %{},
            url,
            %{id => enabled?},
            &Map.put(&1, id, enabled?)
          )

        save_plugin_config(settings, Map.put(config, "activation", activation))
      else
        {:error, :marketplace_changed}
      end
    end)
  end

  def set_plugin_marketplace_enabled(url, enabled?)
      when is_binary(url) and is_boolean(enabled?) do
    url = normalize_marketplace_url(url)

    transaction(fn ->
      settings = load_json(@settings_file, %{})
      old = if is_map(settings["plugins"]), do: settings["plugins"], else: %{}
      builtin = Enum.find(builtin_plugin_marketplaces(), &(&1["registryUrl"] == url))

      cond do
        builtin != nil ->
          overrides =
            if is_map(old["builtinMarketplaces"]), do: old["builtinMarketplaces"], else: %{}

          updated_override =
            overrides
            |> Map.get(builtin["id"], %{})
            |> then(&if(is_map(&1), do: &1, else: %{}))
            |> Map.put("enabled", enabled?)

          next =
            Map.put(
              old,
              "builtinMarketplaces",
              Map.put(overrides, builtin["id"], updated_override)
            )

          save_plugin_config(settings, next)

        is_binary(old["registryUrl"]) and normalize_marketplace_url(old["registryUrl"]) == url ->
          marketplaces = update_marketplace_enabled_in_list(old["marketplaces"], url, enabled?)

          next =
            old
            |> Map.put("registryEnabled", enabled?)
            |> maybe_put_marketplaces(marketplaces)

          save_plugin_config(settings, next)

        Enum.any?(List.wrap(old["marketplaces"]), fn
          %{"registryUrl" => entry_url} when is_binary(entry_url) ->
            normalize_marketplace_url(entry_url) == url

          _ ->
            false
        end) ->
          marketplaces = update_marketplace_enabled_in_list(old["marketplaces"], url, enabled?)
          save_plugin_config(settings, Map.put(old, "marketplaces", marketplaces))

        true ->
          {:error, :marketplace_not_found}
      end
    end)
  end

  def set_plugin_marketplace_enabled(_url, _enabled?), do: {:error, :invalid_marketplace}

  def set_plugin_marketplace_credential(url, credential_id)
      when is_binary(url) and is_binary(credential_id) do
    url = normalize_marketplace_url(url)
    credential_id = trim_config_value(credential_id)

    transaction(fn ->
      if credential_id != "" and not credential_available?(credential_id) do
        {:error, :invalid_credential}
      else
        settings = load_json(@settings_file, %{})
        old = if is_map(settings["plugins"]), do: settings["plugins"], else: %{}
        builtin = Enum.find(builtin_plugin_marketplaces(), &(&1["registryUrl"] == url))

        cond do
          builtin != nil ->
            overrides =
              if is_map(old["builtinMarketplaces"]), do: old["builtinMarketplaces"], else: %{}

            updated_override =
              overrides
              |> Map.get(builtin["id"], %{})
              |> then(&if(is_map(&1), do: &1, else: %{}))
              |> Map.put("credentialId", credential_id)

            next =
              old
              |> Map.put(
                "builtinMarketplaces",
                Map.put(overrides, builtin["id"], updated_override)
              )
              |> update_matching_custom_credential(url, credential_id)

            save_plugin_config(settings, next)

          is_binary(old["registryUrl"]) and normalize_marketplace_url(old["registryUrl"]) == url ->
            marketplaces =
              update_marketplace_credential_in_list(old["marketplaces"], url, credential_id)

            next =
              old
              |> Map.put("credentialId", credential_id)
              |> maybe_put_marketplaces(marketplaces)

            save_plugin_config(settings, next)

          Enum.any?(List.wrap(old["marketplaces"]), fn
            %{"registryUrl" => entry_url} when is_binary(entry_url) ->
              normalize_marketplace_url(entry_url) == url

            _ ->
              false
          end) ->
            marketplaces =
              update_marketplace_credential_in_list(old["marketplaces"], url, credential_id)

            save_plugin_config(settings, Map.put(old, "marketplaces", marketplaces))

          true ->
            {:error, :marketplace_not_found}
        end
      end
    end)
  end

  def set_plugin_marketplace_credential(_url, _credential_id), do: {:error, :invalid_marketplace}

  def delete_plugin_marketplace(url) when is_binary(url) do
    url = normalize_marketplace_url(url)

    transaction(fn ->
      if Enum.any?(builtin_plugin_marketplaces(), &(&1["registryUrl"] == url)) do
        {:error, :builtin_marketplace}
      else
        settings = load_json(@settings_file, %{})
        old = if is_map(settings["plugins"]), do: settings["plugins"], else: %{}

        primary_match? =
          is_binary(old["registryUrl"]) and normalize_marketplace_url(old["registryUrl"]) == url

        list_entries = List.wrap(old["marketplaces"])

        list_match? =
          Enum.any?(list_entries, fn
            %{"registryUrl" => entry_url} when is_binary(entry_url) ->
              normalize_marketplace_url(entry_url) == url

            _ ->
              false
          end)

        if primary_match? or list_match? do
          next =
            if primary_match? do
              Map.drop(old, ["registryUrl", "credentialId", "headers", "registryEnabled"])
            else
              old
            end

          remaining =
            Enum.reject(list_entries, fn
              %{"registryUrl" => entry_url} when is_binary(entry_url) ->
                normalize_marketplace_url(entry_url) == url

              _ ->
                false
            end)

          next =
            if Map.has_key?(old, "marketplaces") do
              Map.put(next, "marketplaces", remaining)
            else
              next
            end

          next =
            if is_map(next["activation"]) do
              activation =
                Map.reject(next["activation"], fn {key, _} ->
                  normalize_marketplace_url(key) == url
                end)

              Map.put(next, "activation", activation)
            else
              next
            end

          save_plugin_config(settings, next)
        else
          {:error, :marketplace_not_found}
        end
      end
    end)
  end

  def delete_plugin_marketplace(_url), do: {:error, :invalid_marketplace}

  defp update_marketplace_enabled_in_list(list, url, enabled?) when is_list(list) do
    Enum.map(list, fn
      %{"registryUrl" => entry_url} = source when is_binary(entry_url) ->
        if normalize_marketplace_url(entry_url) == url do
          source
          |> Map.put("registryUrl", url)
          |> Map.put("enabled", enabled?)
        else
          source
        end

      other ->
        other
    end)
  end

  defp update_marketplace_enabled_in_list(other, _url, _enabled?), do: other

  defp update_matching_custom_credential(config, url, credential_id) do
    config =
      if is_binary(config["registryUrl"]) and
           normalize_marketplace_url(config["registryUrl"]) == url do
        Map.put(config, "credentialId", credential_id)
      else
        config
      end

    if is_list(config["marketplaces"]) do
      Map.put(
        config,
        "marketplaces",
        update_marketplace_credential_in_list(config["marketplaces"], url, credential_id)
      )
    else
      config
    end
  end

  defp update_marketplace_credential_in_list(list, url, credential_id) when is_list(list) do
    Enum.map(list, fn
      %{"registryUrl" => entry_url} = source when is_binary(entry_url) ->
        if normalize_marketplace_url(entry_url) == url do
          source
          |> Map.put("registryUrl", url)
          |> Map.put("credentialId", credential_id)
        else
          source
        end

      other ->
        other
    end)
  end

  defp update_marketplace_credential_in_list(other, _url, _credential_id), do: other

  defp maybe_put_marketplaces(config, list) when is_list(list),
    do: Map.put(config, "marketplaces", list)

  defp maybe_put_marketplaces(config, _), do: config

  def add_plugin_marketplace(url, credential_id),
    do: update_plugin_marketplace(url, credential_id, :add)

  def set_plugin_marketplace(url, credential_id),
    do: update_plugin_marketplace(url, credential_id, :set)

  defp update_plugin_marketplace(url, credential_id, operation)
       when is_binary(url) and is_binary(credential_id) do
    url = normalize_marketplace_url(url)

    transaction(fn ->
      with {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
           when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.new(url),
           true <- credential_id == "" or credential_available?(credential_id) do
        settings = load_json(@settings_file, %{})
        old = if is_map(settings["plugins"]), do: settings["plugins"], else: %{}
        source = %{"registryUrl" => url, "credentialId" => credential_id, "enabled" => true}

        case operation do
          :add ->
            cond do
              Enum.any?(plugin_marketplaces(old), &(&1["registryUrl"] == url)) ->
                {:error, :marketplace_already_added}

              (!is_binary(old["registryUrl"]) or old["registryUrl"] == "") and
                  List.wrap(old["marketplaces"]) == [] ->
                primary = %{
                  "registryUrl" => url,
                  "credentialId" => credential_id,
                  "registryEnabled" => true
                }

                save_plugin_config(settings, Map.merge(Map.delete(old, "headers"), primary))

              true ->
                sources = List.wrap(old["marketplaces"]) ++ [source]
                save_plugin_config(settings, Map.put(old, "marketplaces", sources))
            end

          :set ->
            config = if old["registryUrl"] == url, do: old, else: Map.delete(old, "headers")

            primary = %{
              "registryUrl" => url,
              "credentialId" => credential_id,
              "registryEnabled" => true
            }

            save_plugin_config(settings, Map.merge(config, primary))
        end
      else
        _ -> {:error, :invalid_marketplace}
      end
    end)
  end

  defp update_plugin_marketplace(_, _, _), do: {:error, :invalid_marketplace}

  defp save_plugin_config(settings, config) do
    :ok = save_json(@settings_file, Map.put(settings, "plugins", config))
    Sigma.Session.ConfigEvents.broadcast()
    :ok
  end

  def save_mcp_config(config) do
    transaction(fn ->
      servers =
        config
        |> normalize_mcp_config()
        |> Map.fetch!("servers")

      save_json(@mcp_file, %{"mcpServers" => servers})
      Sigma.Session.ConfigEvents.broadcast()
      {:ok, %{"servers" => servers}}
    end)
  end

  def list_mcp_servers do
    get_mcp_config()["servers"]
  end

  def get_mcp_server(id) do
    list_mcp_servers()[id]
  end

  def put_mcp_server(id, server_config) do
    transaction(fn ->
      id = normalize_mcp_server_id(id)

      if id == "" do
        {:error, :invalid_id}
      else
        config = get_mcp_config()
        servers = Map.put(config["servers"], id, normalize_mcp_server(server_config))
        save_mcp_config(%{"servers" => servers})
      end
    end)
  end

  def update_mcp_server(old_id, updates) do
    transaction(fn ->
      config = get_mcp_config()
      old_id = normalize_mcp_server_id(old_id)
      new_id = updates |> Map.get("id", old_id) |> normalize_mcp_server_id()

      cond do
        new_id == "" ->
          {:error, :invalid_id}

        old_id != new_id and Map.has_key?(config["servers"], new_id) ->
          {:error, :id_conflict}

        true ->
          server =
            config["servers"]
            |> Map.get(old_id, %{})
            |> Map.merge(Map.drop(updates, ["id"]))
            |> normalize_mcp_server()

          servers =
            config["servers"]
            |> Map.delete(old_id)
            |> Map.put(new_id, server)

          save_mcp_config(%{"servers" => servers})
      end
    end)
  end

  def delete_mcp_server(id) do
    transaction(fn ->
      config = get_mcp_config()
      servers = Map.delete(config["servers"], id)
      save_mcp_config(%{"servers" => servers})
    end)
  end

  def mcp_servers_for(server_ids) when is_list(server_ids) do
    transaction(fn ->
      servers = list_mcp_servers()
      credentials = get_config()["credentials"] || %{}

      server_ids
      |> Enum.filter(&Map.has_key?(servers, &1))
      |> Enum.into(%{}, fn id -> {id, resolve_mcp_server(servers[id], credentials)} end)
    end)
  end

  def mcp_servers_for(_), do: %{}

  @doc "Returns the path to the global mcp.json file."
  def mcp_file do
    Path.join(agent_dir(), @mcp_file)
  end

  @doc "Returns the path to the user-level hooks.json file."
  def hooks_file do
    Path.join(agent_dir(), "hooks.json")
  end

  @doc "Returns the path to the project-level hooks.json file for the given working directory."
  def project_hooks_file(cwd) do
    Path.join([cwd, ".pi", "hooks.json"])
  end

  @doc "Reads a hooks.json file and returns its raw text content. Returns empty hooks skeleton if not found."
  def get_hooks_json(path) do
    case File.read(path) do
      {:ok, content} -> content
      {:error, _} -> "{\n  \"hooks\": {}\n}"
    end
  end

  @doc "Validates and writes hooks JSON to the given path. Returns :ok or {:error, reason}."
  def save_hooks_json(path, json_text) do
    case Formata.JSON.decode(json_text) do
      {:ok, _} ->
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, json_text)
        :ok

      {:error, [%Formata.Error{} = err | _]} ->
        {:error, "Invalid JSON: #{Exception.message(err)}"}
    end
  end

  # ── Path helpers (pi-compatible) ─────────────────────────────────────────

  @doc "Returns the pi agent config directory (~/.pi/agent/)."
  def agent_dir do
    Application.get_env(:sigma_session, :agent_dir) ||
      Path.join([System.user_home!(), @agent_dir_name, @config_subdir])
  end

  @doc "Returns the root sessions directory (~/.pi/agent/sessions/)."
  def sessions_root do
    Path.join(agent_dir(), "sessions")
  end

  @doc "Returns the collision-safe repository key for a working directory."
  def repository_key(cwd) when is_binary(cwd) do
    cwd
    |> Path.expand()
    |> Base.url_encode64(padding: false)
  end

  @doc "Returns the session directory for a working directory."
  def sessions_dir(cwd) do
    Path.join(sessions_root(), repository_key(cwd))
  end

  @doc "Validates that a working directory can be used as a session repository key."
  def validate_repository_key(cwd) when is_binary(cwd) do
    repository_key = repository_key(cwd)
    validate_repository_key_component(cwd, repository_key)
  end

  @doc "Returns the legacy pi-compatible session directory for a working directory."
  def legacy_sessions_dir(cwd) do
    Path.join(sessions_root(), pi_safe_path(cwd))
  end

  @doc "Ensures the session directory exists, migrating a legacy directory when present."
  def ensure_sessions_dir(cwd) do
    repository_key = repository_key(cwd)
    ensure_repository_key_component!(cwd, repository_key)

    new_dir = Path.join(sessions_root(), repository_key)
    old_dir = legacy_sessions_dir(cwd)

    cond do
      File.dir?(new_dir) ->
        File.mkdir_p!(new_dir)
        new_dir

      File.dir?(old_dir) ->
        File.mkdir_p!(Path.dirname(new_dir))
        rename_legacy_sessions_dir!(old_dir, new_dir)
        new_dir

      true ->
        File.mkdir_p!(new_dir)
        new_dir
    end
  end

  @doc "Returns the path to repos.jsonl."
  def repos_file do
    Path.join(agent_dir(), "repos.jsonl")
  end

  defp pi_safe_path(cwd) do
    safe =
      cwd
      |> String.replace_leading("/", "")
      |> String.replace(~r|[/:\\]|, "-")

    "--#{safe}--"
  end

  defp ensure_repository_key_component!(cwd, repository_key) do
    case validate_repository_key_component(cwd, repository_key) do
      :ok ->
        :ok

      {:error, {:repository_key_too_long, message}} ->
        raise ArgumentError, message
    end
  end

  defp validate_repository_key_component(cwd, repository_key) do
    if byte_size(repository_key) <= @max_session_key_component_bytes do
      :ok
    else
      {:error, {:repository_key_too_long, repository_key_too_long_message(cwd, repository_key)}}
    end
  end

  defp repository_key_too_long_message(cwd, repository_key) do
    "repository session key is too long for a single filesystem path component " <>
      "(#{byte_size(repository_key)} bytes; max #{@max_session_key_component_bytes}) " <>
      "for #{inspect(Path.expand(cwd))}; move the repository to a shorter path before initializing session storage"
  end

  defp rename_legacy_sessions_dir!(old_dir, new_dir) do
    case Sigma.Session.SessionFiles.MutationServer.run(fn ->
           Sigma.Session.Titles.invalidate_directory_inside(old_dir)
           File.rename(old_dir, new_dir)
         end) do
      :ok ->
        :ok

      {:error, :enoent} ->
        if File.dir?(new_dir) do
          :ok
        else
          raise_legacy_sessions_rename_error(old_dir, new_dir, :enoent)
        end

      {:error, reason} ->
        raise_legacy_sessions_rename_error(old_dir, new_dir, reason)
    end
  end

  defp raise_legacy_sessions_rename_error(old_dir, new_dir, reason) do
    raise File.Error,
      reason: reason,
      action: "rename legacy sessions directory from #{old_dir} to #{new_dir}",
      path: old_dir
  end

  def get_active_provider_config do
    config = get_config()
    provider_id = config["active_provider_id"]
    resolve_provider_config(config, provider_id)
  end

  def get_provider_config(provider_id) when is_binary(provider_id) do
    get_config()
    |> resolve_provider_config(provider_id)
  end

  def get_provider_config(_provider_id), do: nil

  defp resolve_provider_config(config, provider_id) do
    provider = get_in(config, ["providers", provider_id])

    if provider do
      credential =
        config["credentials"][provider["credential_id"]]

      Map.put(provider, "resolved_key", (credential && credential["key"]) || "")
    end
  end

  # Specialized persistence helpers

  defp load_json(filename, default) do
    transaction(fn ->
      path = Path.join(get_config_dir(), filename)

      if File.exists?(path) do
        case File.read(path) do
          {:ok, content} ->
            case Formata.JSON.decode(content) do
              {:ok, data} -> data
              {:error, _} -> default
            end

          _ ->
            default
        end
      else
        default
      end
    end)
  end

  defp save_json(filename, data) do
    path = Path.join(get_config_dir(), filename)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Formata.JSON.encode!(data, pretty: true))
  end

  defp permission_settings(settings) do
    case parse_permissions(settings["permissions"]) do
      {:ok, _policy, permission_settings} -> permission_settings
      {:error, _reason} -> @default_permissions
    end
  end

  defp normalized_permission_settings(nil, fallback), do: fallback

  defp normalized_permission_settings(config, fallback) do
    case parse_permissions(config) do
      {:ok, _policy, permission_settings} -> permission_settings
      {:error, _reason} -> fallback
    end
  end

  defp parse_permissions(nil), do: {:ok, %{default: :allow, rules: %{}}, @default_permissions}

  defp parse_permissions(config) when is_map(config) do
    default_value = Map.get(config, "default", Map.get(config, :default, "allow"))
    rules_value = Map.get(config, "rules", Map.get(config, :rules, %{}))

    with {:ok, default, default_string} <- permission_action(default_value),
         {:ok, rules, string_rules} <- permission_rules(rules_value) do
      {:ok, %{default: default, rules: rules},
       %{"default" => default_string, "rules" => string_rules}}
    end
  end

  defp parse_permissions(_config), do: {:error, :invalid_permission_config}

  defp permission_rules(rules) when is_map(rules) do
    Enum.reduce_while(rules, {:ok, %{}, %{}}, fn
      {tool_name, action}, {:ok, parsed, strings}
      when is_binary(tool_name) and tool_name != "" ->
        case permission_action(action) do
          {:ok, parsed_action, string_action} ->
            {:cont,
             {:ok, Map.put(parsed, tool_name, parsed_action),
              Map.put(strings, tool_name, string_action)}}

          {:error, _reason} = error ->
            {:halt, error}
        end

      {_tool_name, _action}, _acc ->
        {:halt, {:error, :invalid_permission_tool_name}}
    end)
  end

  defp permission_rules(_rules), do: {:error, :invalid_permission_rules}

  defp permission_action("allow"), do: {:ok, :allow, "allow"}
  defp permission_action("ask"), do: {:ok, :ask, "ask"}
  defp permission_action("deny"), do: {:ok, :deny, "deny"}
  defp permission_action(:allow), do: {:ok, :allow, "allow"}
  defp permission_action(:ask), do: {:ok, :ask, "ask"}
  defp permission_action(:deny), do: {:ok, :deny, "deny"}
  defp permission_action(action), do: {:error, {:invalid_permission_action, action}}

  defp load_text(filename, default) do
    path = Path.join(get_config_dir(), filename)

    if File.exists?(path) do
      case File.read(path) do
        {:ok, content} -> content
        _ -> default
      end
    else
      default
    end
  end

  defp save_text(filename, text) do
    path = Path.join(get_config_dir(), filename)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp get_config_dir do
    agent_dir()
  end

  defp normalize_mcp_config(config) when is_map(config) do
    servers = config["mcpServers"] || config["servers"] || %{}

    normalized_servers =
      servers
      |> Enum.into(%{}, fn {id, server} ->
        {normalize_mcp_server_id(id), normalize_mcp_server(server)}
      end)
      |> Enum.reject(fn {id, _server} -> id == "" end)
      |> Map.new()

    %{"servers" => normalized_servers}
  end

  defp normalize_mcp_config(_), do: %{"servers" => %{}}

  defp normalize_mcp_server(server) when is_map(server) do
    server = stringify_keys(server)

    type =
      if trim_config_value(server["providerId"]) != "" do
        "http"
      else
        case server["type"] do
          nil -> if server["url"], do: "http", else: "stdio"
          transport when transport in ["streamable-http", "sse"] -> "http"
          other -> other
        end
      end

    server
    |> Map.put("type", type)
    |> normalize_mcp_server_fields(type)
  end

  defp normalize_mcp_server(_),
    do: %{"type" => "stdio", "command" => "", "args" => [], "env" => %{}}

  defp normalize_mcp_server_fields(server, "stdio") do
    server
    |> Map.drop(["url", "headers", "authType", "authHeaderName", "providerId", "urlOverride"])
    |> Map.put("command", server["command"] || "")
    |> Map.put("args", normalize_list(server["args"]))
    |> Map.put("env", normalize_map(server["env"]))
  end

  defp normalize_mcp_server_fields(server, "http") do
    server = Map.drop(server, ["command", "args", "env"])
    provider_id = trim_config_value(server["providerId"])

    if provider_id != "" do
      override = trim_config_value(server["urlOverride"])

      server =
        server
        |> Map.drop(["url", "headers", "authType", "authHeaderName", "urlOverride"])
        |> Map.put("providerId", provider_id)

      if override == "", do: server, else: Map.put(server, "urlOverride", override)
    else
      server
      |> Map.drop(["providerId", "urlOverride"])
      |> Map.put("url", server["url"] || "")
      |> Map.put("headers", normalize_map(server["headers"]))
    end
  end

  defp normalize_mcp_server_fields(server, _type), do: server

  defp normalize_mcp_server_id(id) when is_binary(id) do
    id
    |> String.trim()
    |> String.replace(~r/[^A-Za-z0-9_-]/, "_")
  end

  defp normalize_mcp_server_id(id), do: id |> to_string() |> normalize_mcp_server_id()

  defp stringify_keys(map) do
    Enum.into(map, %{}, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {to_string(key), value}
    end)
  end

  defp normalize_list(value) when is_list(value), do: value
  defp normalize_list(_), do: []

  defp normalize_map(value) when is_map(value), do: stringify_keys(value)
  defp normalize_map(_), do: %{}

  defp resolve_mcp_server(%{"providerId" => id} = server, credentials)
       when is_binary(id) and id != "" do
    case Sigma.Session.Providers.resolve_service(id, :mcp) do
      {:ok, service} ->
        override = trim_config_value(server["urlOverride"])
        url = if override == "", do: service.url, else: override

        if Sigma.Session.Providers.valid_http_url?(url) do
          headers = server["headers"] || %{}
          rejected = ["authorization", "x-api-key", String.downcase(service.auth_header_name)]
          headers = Map.reject(headers, fn {name, _} -> String.downcase(name) in rejected end)

          server
          |> Map.put("type", "http")
          |> Map.put("url", url)
          |> Map.put("headers", Map.merge(headers, Sigma.Session.Providers.auth_headers(service)))
          |> resolve_mcp_credentials(credentials)
        else
          invalid_mcp_server(server, :invalid_service_url)
        end

      {:error, reason} ->
        invalid_mcp_server(server, reason)
    end
  end

  defp resolve_mcp_server(server, credentials), do: resolve_mcp_credentials(server, credentials)

  defp invalid_mcp_server(server, reason) do
    server
    |> Map.drop(["url", "headers", "command", "args", "env"])
    |> Map.put("configuration_error", reason)
  end

  defp resolve_mcp_credentials(server, credentials) do
    server
    |> Map.update(
      "args",
      [],
      &Enum.map(&1, fn value -> resolve_credential_ref(value, credentials) end)
    )
    |> Map.update("env", %{}, &resolve_credential_map(&1, credentials))
    |> Map.update("headers", %{}, &resolve_credential_map(&1, credentials))
  end

  defp resolve_credential_map(values, credentials) when is_map(values) do
    Enum.into(values, %{}, fn {key, value} ->
      {key, resolve_credential_ref(value, credentials)}
    end)
  end

  defp resolve_credential_map(_values, _credentials), do: %{}

  defp resolve_credential_ref(value, credentials) when is_binary(value) do
    Regex.replace(@embedded_credential_ref_regex, value, fn match, credential_id ->
      case credentials[credential_id] do
        %{"key" => key} -> key
        _ -> match
      end
    end)
  end

  defp resolve_credential_ref(value, _credentials), do: value
end
