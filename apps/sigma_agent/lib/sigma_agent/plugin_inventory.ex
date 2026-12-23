defmodule Sigma.Agent.PluginInventory do
  @moduledoc """
  Read-only inventory of skills, MCP servers, and hooks from enabled installed plugins.

  Never performs network calls, starts MCP servers, or writes installation state.
  """

  alias Backplane.PluginProtocol
  alias Backplane.PluginProtocol.Archive
  alias Sigma.Agent.Backplane.{PluginResources, PluginSkills}
  alias Sigma.Agent.PluginComponents
  alias Sigma.Coding.Hooks.{Catalog, Discovery, Spec}
  alias Sigma.Coding.Hooks.Spec.{Command, McpTool}
  alias Sigma.Session.{ConfigManager, SlashCommands}
  alias Sigma.Session.Skills.{Protocol, Skill, Snapshot}

  @native_manifests ~w(.sigma-plugin/plugin.json .codex-plugin/plugin.json .claude-plugin/plugin.json .cursor-plugin/plugin.json)
  @event_names Map.new(Catalog.events(), &{&1.event, &1.name})
  @known_hook_event_names MapSet.new(
                            Enum.flat_map(Catalog.events(), fn event ->
                              [event.name, Atom.to_string(event.event)]
                            end)
                          )

  @doc "Returns a deterministic cache key for currently enabled installed plugins."
  def fingerprint do
    config = apply(ConfigManager, :get_plugin_config, []) || %{}
    marketplaces = apply(ConfigManager, :enabled_plugin_marketplaces, [config])

    installations =
      case PluginResources.enabled_installations(config) do
        {:ok, records} ->
          Enum.map(
            records,
            &Map.take(&1, ~w(registry_url plugin_id release_id artifact_digest content_digest))
          )

        {:error, _} ->
          :error
      end

    :crypto.hash(:sha256, :erlang.term_to_binary({marketplaces, installations}, [:deterministic]))
    |> Base.url_encode64(padding: false)
  end

  @doc "Returns distinct currently active (installed and enabled) plugin identities."
  def active_plugins do
    {packages, _diagnostics} = load_packages()

    packages
    |> Enum.uniq_by(fn pkg ->
      {pkg.record["registry_url"], pkg.record["plugin_id"]}
    end)
    |> Enum.map(fn pkg ->
      %{
        plugin_id: pkg.record["plugin_id"],
        plugin_name: pkg.plugin_name,
        registry_url: pkg.record["registry_url"],
        release_id: pkg.record["release_id"]
      }
    end)
  end

  @doc "Returns the number of distinct currently active plugins (not skills)."
  def active_plugin_count, do: length(active_plugins())

  def active_plugin_count(config) do
    case PluginResources.enabled_installations(config) do
      {:ok, records} -> length(records)
      {:error, _} -> nil
    end
  end

  @doc "Returns all valid skills provided by currently enabled installed plugins."
  def skills(workdir \\ nil), do: skill_inventory(:all, workdir)

  @doc "Returns diagnostics attributable to enabled installations in the selected marketplace."
  def skill_diagnostics(registry_url) when is_binary(registry_url) do
    skill_inventory(registry_url, nil).diagnostics |> Enum.filter(&Map.has_key?(&1, :plugin_id))
  end

  defp skill_inventory(scope, workdir) do
    {packages, package_diagnostics, preferences} = load_components(scope, workdir)

    {skills, skill_diagnostics} =
      Enum.reduce(packages, {[], []}, fn pkg, {acc_skills, acc_diags} ->
        {parsed, diags} = extract_skills(pkg, preferences)

        owned =
          Enum.map(
            pkg.package.diagnostics ++ diags,
            &attribute_diagnostic(&1, pkg.record, pkg.plugin_name)
          )

        {acc_skills ++ parsed, acc_diags ++ owned}
      end)

    %{
      skills: Enum.sort_by(skills, &{&1.name, &1.plugin_name, &1.skill_id}),
      diagnostics: package_diagnostics ++ skill_diagnostics
    }
  end

  @doc "Prepares an enabled plugin skill for slash-command expansion."
  def prepare_skill("plugin:" <> _ = reference, arguments, opts \\ []) do
    {packages, _diagnostics, preferences} = load_components(:all, opts[:cwd])

    match =
      Enum.find_value(packages, fn pkg ->
        {parsed, _diags} = extract_skills(pkg, preferences)

        Enum.find_value(parsed, fn skill ->
          if skill.enabled? and PluginSkills.reference(skill) == reference,
            do: {skill, pkg.record}
        end)
      end)

    case match do
      {skill, record} ->
        with :ok <- PluginSkills.verify(record),
             {:ok, snapshot} <- apply(Snapshot, :prepare, [skill]) do
          {:ok,
           %{
             content: apply(SlashCommands, :expand_body, [snapshot.entry_body, arguments]),
             skill: %{ref: snapshot.ref, digest: snapshot.digest},
             prepared_resources: [
               %{
                 root: snapshot.root,
                 ref: snapshot.ref,
                 digest: snapshot.digest,
                 release: fn -> apply(Snapshot, :release, [snapshot]) end
               }
             ]
           }}
        else
          {:error, %{message: message}} ->
            {:error, "Could not prepare skill #{skill.name}: #{message}"}

          {:error, reason} ->
            {:error, "Could not prepare skill #{skill.name}: #{reason}"}
        end

      nil ->
        {:error, "Skill not found: #{reference}"}
    end
  end

  @doc "Returns all portable MCP server definitions declared by enabled installed plugins."
  def mcp_servers(workdir \\ nil) do
    {packages, _diagnostics, preferences} = load_components(:all, workdir)

    packages
    |> Enum.flat_map(fn pkg ->
      servers = pkg.package.mcp_servers || %{}
      key = PluginComponents.mcp_key(pkg.record)

      Enum.map(servers, fn {server_name, server_config} ->
        %{
          row_id: "plugin:" <> pkg.source_id <> ":" <> server_name,
          component_key: key,
          enabled?: PluginComponents.mcp_enabled?(preferences.values, pkg.record),
          overridden?: Map.has_key?(preferences.overrides, key),
          server_count: map_size(servers),
          server_name: server_name,
          plugin_id: pkg.record["plugin_id"],
          plugin_name: pkg.plugin_name,
          registry_url: pkg.record["registry_url"],
          server: server_config,
          source: :plugin
        }
      end)
    end)
    |> Enum.sort_by(&{&1.server_name, &1.plugin_name, &1.row_id})
  end

  @doc "Returns UI display entries for all hooks declared by enabled installed plugins."
  def hooks do
    {packages, _diagnostics} = load_packages()

    packages
    |> Enum.flat_map(&extract_hooks/1)
    |> Enum.map(fn {spec, source_path, pkg} ->
      %{
        event: spec.event,
        event_name: Map.get(@event_names, spec.event),
        plugin_id: pkg.record["plugin_id"],
        plugin_name: pkg.plugin_name,
        registry_url: pkg.record["registry_url"],
        source_path: source_path,
        matcher: format_matcher(spec.matcher),
        handler: handler_to_display_map(spec.handler),
        source: :plugin
      }
    end)
  end

  @doc "Returns runtime HookSpec structs for all hooks declared by enabled installed plugins."
  def hook_specs do
    {packages, _diagnostics} = load_packages()

    packages
    |> Enum.flat_map(&extract_hooks/1)
    |> Enum.map(fn {spec, _source_path, pkg} ->
      expand_hook_placeholders(spec, pkg.record)
    end)
  end

  defp load_components(scope, workdir) do
    config = apply(ConfigManager, :get_plugin_config, []) || %{}
    {packages, diagnostics} = load_packages(scope, config)
    {packages, diagnostics, PluginComponents.preferences(config, workdir)}
  end

  defp load_packages, do: load_packages(:all, apply(ConfigManager, :get_plugin_config, []) || %{})

  defp load_packages(scope, config) do
    case PluginResources.enabled_installations(config, scope) do
      {:ok, records} ->
        Enum.reduce(records, {[], []}, fn record, {pkgs, diags} ->
          with :ok <- PluginSkills.verify(record),
               {:ok, package} <- PluginProtocol.load_directory(record["root"]) do
            pkg = %{
              record: record,
              package: package,
              plugin_name: package.manifest["name"] || record["plugin_id"],
              source_id: source_id(record)
            }

            {pkgs ++ [pkg], diags}
          else
            {:error, %{message: message}} ->
              diagnostic = %{path: record["plugin_id"] || ".", message: message}
              {pkgs, diags ++ [attribute_diagnostic(diagnostic, record)]}

            {:error, diagnostics} when is_list(diagnostics) ->
              {pkgs, diags ++ Enum.map(diagnostics, &attribute_diagnostic(&1, record))}
          end
        end)

      {:error, %{message: message}} ->
        {[], [%{source: :plugins, path: ".", message: message}]}
    end
  end

  defp attribute_diagnostic(diagnostic, record, name \\ nil) do
    Map.merge(diagnostic, %{
      plugin_id: record["plugin_id"],
      plugin_name: name || record["plugin_name"] || record["plugin_id"],
      registry_url: record["registry_url"],
      release_id: record["release_id"]
    })
  end

  defp source_id(record) do
    Archive.digest(
      Formata.JSON.encode!([
        record["registry_url"],
        record["plugin_id"],
        record["release_id"],
        record["artifact_digest"],
        record["content_digest"]
      ])
    )
  end

  defp extract_skills(pkg, preferences) do
    Enum.reduce(pkg.package.skills || [], {[], []}, fn plugin_skill, {skills, diagnostics} ->
      case apply(Protocol, :parse_document, [plugin_skill.content]) do
        {:ok, document} ->
          key = PluginComponents.skill_key(pkg.record, plugin_skill.name)

          skill =
            struct(Skill,
              name: document.name,
              description: document.description,
              path: Path.join(pkg.record["root"], plugin_skill.path),
              source: :plugin,
              skill_id: pkg.source_id <> ":" <> plugin_skill.name,
              source_id: pkg.source_id,
              source_key: plugin_skill.name,
              plugin_name: pkg.plugin_name,
              metadata: document.metadata,
              argument_hint: document.metadata["argument-hint"],
              disable_model_invocation?: document.metadata["disable-model-invocation"] == true,
              component_key: key,
              overridden?: Map.has_key?(preferences.overrides, key),
              enabled?: PluginComponents.skill_enabled?(preferences.values, key)
            )

          {skills ++ [skill], diagnostics}

        {:error, error} ->
          diagnostic = %{
            path: plugin_skill.path,
            message: apply(Protocol, :primary_diagnostic_message, [error])
          }

          {skills, diagnostics ++ [diagnostic]}
      end
    end)
  end

  defp extract_hooks(pkg) do
    files = pkg.package.files || %{}
    manifest = pkg.package.manifest || %{}
    extensions = if is_map(manifest["extensions"]), do: Map.keys(manifest["extensions"]), else: []

    native_manifests = Enum.map(@native_manifests, &json_file(files, &1))

    defaults =
      ~w(hooks/hooks.json hooks.json .cursor/hooks.json) ++
        Enum.map(extensions, &(&1 <> "/hooks/hooks.json"))

    declarations = Enum.flat_map(native_manifests ++ [manifest], &List.wrap(&1["hooks"]))

    {declared_paths, inline_configs} =
      Enum.reduce(declarations, {[], []}, fn
        path, {paths, inlines} when is_binary(path) ->
          {paths ++ [String.replace_prefix(path, "./", "")], inlines}

        config, {paths, inlines} when is_map(config) ->
          {paths, inlines ++ [config]}

        _, acc ->
          acc
      end)

    file_entries =
      (defaults ++ declared_paths)
      |> Enum.uniq()
      |> Enum.flat_map(fn path ->
        case Map.fetch(files, path) do
          {:ok, bytes} -> [{path, bytes}]
          :error -> []
        end
      end)

    inline_entries =
      Enum.with_index(inline_configs, fn config, idx ->
        payload =
          if Map.has_key?(config, "hooks"),
            do: config,
            else: %{"hooks" => config}

        {"plugin.json#hooks[#{idx}]", Formata.JSON.encode!(payload)}
      end)

    Enum.flat_map(file_entries ++ inline_entries, fn {source_path, bytes} ->
      parse_hook_bytes(bytes)
      |> Enum.map(fn spec ->
        {%{spec | origin: {:plugin, pkg.plugin_name}, trusted?: true}, source_path, pkg}
      end)
    end)
  end

  defp parse_hook_bytes(bytes) when is_binary(bytes) do
    case Formata.JSON.decode(bytes) do
      {:ok, data} when is_list(data) ->
        case Discovery.parse(bytes, :pi) do
          {:ok, specs} -> specs
          {:error, _} -> []
        end

      {:ok, data} when is_map(data) ->
        normalized_bytes =
          cond do
            Map.has_key?(data, "hooks") ->
              bytes

            Enum.any?(Map.keys(data), &MapSet.member?(@known_hook_event_names, &1)) ->
              Formata.JSON.encode!(%{"hooks" => data})

            true ->
              nil
          end

        if normalized_bytes do
          case Discovery.parse(normalized_bytes, :claude) do
            {:ok, specs} -> specs
            {:error, _} -> []
          end
        else
          []
        end

      _ ->
        []
    end
  end

  defp json_file(files, path) do
    with bytes when is_binary(bytes) <- files[path],
         {:ok, object} when is_map(object) <- Formata.JSON.decode(bytes) do
      object
    else
      _ -> %{}
    end
  end

  defp expand_hook_placeholders(%Spec{handler: %Command{cmd: cmd} = handler} = spec, record) do
    root = record["root"] || ""
    data_dir = record["data_dir"] || ""

    expanded_cmd =
      cmd
      |> String.replace("${PLUGIN_ROOT}", root)
      |> String.replace("${CLAUDE_PLUGIN_ROOT}", root)
      |> String.replace("${CURSOR_PLUGIN_ROOT}", root)
      |> String.replace("${GROK_PLUGIN_ROOT}", root)
      |> String.replace("${PLUGIN_DATA}", data_dir)
      |> String.replace("${CLAUDE_PLUGIN_DATA}", data_dir)
      |> String.replace("${GROK_PLUGIN_DATA}", data_dir)

    %{spec | handler: %{handler | cmd: expanded_cmd}}
  end

  defp expand_hook_placeholders(spec, _record), do: spec

  defp format_matcher(:any), do: ""
  defp format_matcher(%Regex{source: source}), do: source
  defp format_matcher(matcher) when is_binary(matcher), do: matcher
  defp format_matcher(_), do: ""

  defp handler_to_display_map(%Command{} = cmd) do
    %{
      "type" => "command",
      "command" => cmd.cmd,
      "timeout" => div(cmd.timeout_ms || 600_000, 1000),
      "async" => cmd.async,
      "statusMessage" => cmd.status_message
    }
  end

  defp handler_to_display_map(%McpTool{} = mcp) do
    %{
      "type" => "mcp_tool",
      "server" => mcp.server,
      "tool" => mcp.tool,
      "timeout" => div(mcp.timeout_ms || 600_000, 1000),
      "statusMessage" => mcp.status_message
    }
  end

  defp handler_to_display_map({:unsupported, type}), do: %{"type" => to_string(type)}
  defp handler_to_display_map(other), do: %{"handler" => inspect(other)}
end
