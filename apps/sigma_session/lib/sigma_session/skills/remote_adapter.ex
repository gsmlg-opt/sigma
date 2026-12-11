defmodule Sigma.Session.Skills.RemoteAdapter do
  @moduledoc "Session-owned remote Skill discovery, preparation and creation boundary."

  alias Backplane.SkillProtocol.{Descriptor, Error, PreparedSkill, SkillRef}
  alias Sigma.Session.{ConfigManager, Skills, SlashCommands}
  alias Sigma.Session.Skills.{Protocol, RemoteSource}

  @default_limit 50
  @max_limit 100

  @spec sources() :: [map()]
  def sources do
    Enum.map(ConfigManager.skill_sources(), fn source ->
      %{
        source_id: source.source_id,
        name: source.name,
        kind: source.kind,
        enabled?: source.enabled?,
        offline?: source.offline?,
        status: source_status(source)
      }
    end)
  end

  @spec catalog(map(), keyword()) :: {:ok, map()} | {:error, map()}
  def catalog(params, opts \\ []) when is_map(params) and is_list(opts) do
    source_id = value(params, :source_id)

    with {:ok, source} <- configured_source(source_id),
         :ok <- searchable(source),
         {:ok, remote} <- remote_source(source, opts),
         {:ok, result} <- discover(remote, source, params) do
      items = result.data |> Enum.map(&descriptor(&1, source)) |> Enum.uniq_by(&Skills.identity/1)

      {:ok,
       %{
         catalog_revision: revision(items, result.next_cursor),
         items: items,
         next_cursor: result.next_cursor,
         partial: true,
         diagnostics: [],
         remote_sources: sources()
       }}
    else
      {:error, %Error{} = error} -> {:error, remote_error(error)}
      {:error, %{code: _code} = error} -> {:error, error}
      {:error, code} when is_atom(code) -> {:error, safe_error(code)}
    end
  end

  @doc "Lists the published catalog of each enabled online source for display."
  def inventory(sources) do
    sources
    |> Enum.filter(&(&1.enabled? and not &1.offline?))
    |> Enum.reduce(%{skills: [], diagnostics: []}, fn source, acc ->
      {skills, error} =
        with :ok <- searchable(source),
             {:ok, remote} <- remote_source(source, []) do
          {items, error} = inventory_pages(remote, source, nil, MapSet.new(), [])
          {inventory_metadata(remote, Enum.uniq_by(items, &Skills.identity/1)), error}
        else
          {:error, %Error{} = error} -> {[], remote_error(error)}
          {:error, code} -> {[], safe_error(code)}
        end

      diagnostics =
        if error do
          [
            %{source_id: source.source_id, source_name: source.name, message: error.message}
            | acc.diagnostics
          ]
        else
          acc.diagnostics
        end

      %{skills: Enum.reverse(skills, acc.skills), diagnostics: diagnostics}
    end)
    |> then(fn result ->
      %{
        skills: Enum.reverse(result.skills),
        diagnostics: Enum.reverse(result.diagnostics)
      }
    end)
  end

  defp inventory_pages(remote, source, cursor, seen, pages) do
    case RemoteSource.catalog(remote, cursor: cursor, limit: @max_limit) do
      {:ok, page} ->
        pages = [Enum.map(page.data, &descriptor(&1, source)) | pages]
        next = page.next_cursor

        cond do
          is_nil(next) ->
            {Enum.concat(Enum.reverse(pages)), nil}

          MapSet.member?(seen, next) or MapSet.size(seen) >= 63 ->
            {Enum.concat(Enum.reverse(pages)), safe_error(:catalog_limit_exceeded)}

          true ->
            inventory_pages(remote, source, next, MapSet.put(seen, next), pages)
        end

      {:error, error} ->
        {Enum.concat(Enum.reverse(pages)), remote_error(error)}
    end
  end

  defp inventory_metadata(remote, skills) do
    skills
    |> Task.async_stream(&resolve_invocation_metadata(remote, &1),
      max_concurrency: 8,
      timeout: 30_000,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(skills, fn
      {:ok, resolved}, _ -> resolved
      {:exit, _}, skill -> skill
    end)
  end

  defp resolve_invocation_metadata(remote, %{status: "ready", revision: revision} = skill)
       when is_binary(revision) and is_binary(skill.artifact_digest) do
    with {:ok, manifest} <- RemoteSource.resolve(remote, skill.source_key, revision),
         :ok <- exact_digest(%{manifest: manifest}, skill) do
      disabled? = manifest.document_metadata["disable-model-invocation"] == true

      %{
        skill
        | disable_model_invocation?: disabled?,
          manual_only?: skill.manual_only? or disabled?
      }
    else
      {:error, _} -> skill
    end
  end

  defp resolve_invocation_metadata(_remote, skill), do: skill

  def discovery do
    ConfigManager.skill_sources()
    |> Enum.filter(&(&1.enabled? and &1.discovery?))
    |> Enum.reduce(%{skills: [], diagnostics: []}, fn source, acc ->
      case always_pages(source, nil, [], MapSet.new()) do
        {:ok, items} ->
          %{acc | skills: acc.skills ++ items}

        {:error, error} ->
          diagnostic =
            Map.merge(Map.take(error, [:code, :message, :reason, :retryable?]), %{
              source_id: source.source_id
            })

          %{acc | diagnostics: acc.diagnostics ++ [diagnostic]}
      end
    end)
  end

  def automatic do
    discovery().skills |> Enum.filter(&eligible?/1)
  end

  def discovery_sources do
    configured = ConfigManager.skill_sources()

    sources()
    |> Enum.filter(fn source ->
      Enum.any?(
        configured,
        &(&1.source_id == source.source_id and &1.discovery?)
      )
    end)
  end

  def search(params, opts \\ []) do
    with {:ok, source} <- configured_source(value(params, :source_id)),
         true <- source.discovery?,
         :ok <- searchable(source),
         {:ok, remote} <- remote_source(source, opts),
         {:ok, result} <-
           RemoteSource.search(
             remote,
             Keyword.merge(discovery_options(params), Keyword.take(opts, [:cancelled?]))
           ) do
      {:ok,
       %{items: Enum.map(result.data, &descriptor(&1, source)), next_cursor: result.next_cursor}}
    else
      false -> {:error, safe_error(:skill_disabled)}
      {:error, %Error{} = error} -> {:error, remote_error(error)}
      {:error, error} when is_atom(error) -> {:error, safe_error(error)}
    end
  end

  def create(params, opts \\ []) do
    attrs = Map.take(params, ~w(slug name description content))

    with {:ok, source} <- configured_source(value(params, :source_id)),
         true <- source.discovery?,
         :ok <- searchable(source),
         {:ok, remote} <- remote_source(source, opts),
         {:ok, manifest} <- RemoteSource.create(remote, attrs, Keyword.take(opts, [:cancelled?])) do
      {:ok,
       descriptor(
         struct(Descriptor,
           ref: manifest.ref,
           name: manifest.document_metadata["name"],
           description: manifest.document_metadata["description"],
           argument_hint: manifest.document_metadata["argument-hint"],
           disable_model_invocation:
             manifest.document_metadata["disable-model-invocation"] == true,
           revision: manifest.ref.revision,
           artifact_digest: manifest.artifact_digest,
           publication_status: "ready"
         ),
         source
       )}
    else
      false -> {:error, safe_error(:skill_disabled)}
      {:error, %Error{} = error} -> {:error, creation_error(error)}
      {:error, error} when is_atom(error) -> {:error, safe_error(error)}
    end
  end

  defp creation_error(%Error{code: :unsupported_capability, phase: :wire} = error),
    do: %{
      remote_error(error)
      | message: "Skill source needs a Backplane upgrade for remote creation"
    }

  defp creation_error(%Error{code: code} = error)
       when code in [:already_exists, :invalid_request],
       do: %{
         code: code,
         message:
           if(code == :already_exists,
             do: "Remote skill slug already exists",
             else: "Remote skill creation request is invalid"
           ),
         retryable?: error.retryable
       }

  defp creation_error(%Error{code: code, phase: :transport})
       when code in [:temporarily_unavailable, :timeout, :cancelled],
       do: %{code: code, message: "Remote skill creation outcome is unknown", retryable?: false}

  defp creation_error(error), do: remote_error(error)

  def eligible?(%{
        source_config: expected,
        source_key: source_key,
        manual_only?: false,
        enabled?: true,
        revision: revision,
        artifact_digest: digest
      })
      when is_binary(revision) and is_binary(digest) do
    case configured_source(expected.source_id) do
      {:ok, current} ->
        current.enabled? and current.discovery? and
          not MapSet.member?(current.disabled_skill_keys, source_key) and
          Map.delete(current, :disabled_skill_keys) == Map.delete(expected, :disabled_skill_keys)

      _ ->
        false
    end
  end

  def eligible?(_skill), do: false

  def read_prepared(%{root: root, files: files}, relative, opts) do
    prepared = %PreparedSkill{root: root, document: nil, manifest: %{files: files}}
    Backplane.SkillProtocol.Resource.read(prepared, relative, opts)
  end

  def prepare_exact(skill, opts \\ []) do
    with true <- eligible?(skill),
         {:ok, remote} <- remote_source(skill.source_config, opts),
         {:ok, prepared} <-
           RemoteSource.prepare(
             remote,
             skill.source_key,
             Keyword.merge(opts, revision: skill.revision, offline: skill.source_config.offline?)
           ),
         :ok <- exact_digest(prepared, skill),
         true <- prepared.document.metadata["disable-model-invocation"] != true do
      {:ok,
       %{
         root: prepared.root,
         files: Enum.map(prepared.manifest.files, &Map.take(&1, [:path, :bytes, :sha256]))
       }}
    else
      false -> {:error, safe_error(:skill_disabled)}
      {:error, %Error{} = error} -> {:error, remote_error(error)}
      {:error, error} -> {:error, error}
    end
  end

  def authorize_exact(skill, opts \\ []) do
    with true <- eligible?(skill),
         {:ok, remote} <- remote_source(skill.source_config, opts) do
      if skill.source_config.offline? do
        case prepare_exact(skill, opts) do
          {:ok, _} -> :ok
          error -> error
        end
      else
        with {:ok, manifest} <-
               RemoteSource.resolve(
                 remote,
                 skill.source_key,
                 skill.revision,
                 Keyword.take(opts, [:cancelled?])
               ),
             do: exact_digest(%{manifest: manifest}, skill)
      end
    else
      false -> {:error, safe_error(:skill_disabled)}
      {:error, %Error{} = error} -> {:error, remote_error(error)}
      {:error, error} -> {:error, error}
    end
    |> case do
      {:error, %Error{} = error} -> {:error, remote_error(error)}
      result -> result
    end
  end

  defp exact_digest(prepared, skill) do
    if prepared.manifest.artifact_digest == skill.artifact_digest,
      do: :ok,
      else:
        {:error,
         Protocol.error_map(
           Error.new(:integrity_mismatch, :bundle, "Skill descriptor digest changed")
         )}
  end

  defp discover(remote, %{discovery?: true}, params) do
    case optional_string(value(params, :q)) do
      nil -> RemoteSource.catalog(remote, Keyword.put(discovery_options(params), :view, :always))
      _ -> RemoteSource.search(remote, discovery_options(params))
    end
  end

  defp discover(remote, _source, params),
    do: RemoteSource.catalog(remote, catalog_options(params))

  defp always_pages(source, cursor, items, seen) do
    with :ok <- searchable(source),
         {:ok, remote} <- remote_source(source, []),
         {:ok, result} <-
           RemoteSource.catalog(remote,
             view: :always,
             cursor: cursor,
             limit: 100,
             fields: [:argument_hint]
           ) do
      items = items ++ Enum.map(result.data, &descriptor(&1, source))

      cond do
        length(items) > 4_096 or MapSet.size(seen) >= 64 ->
          {:error, safe_error(:catalog_limit_exceeded)}

        is_nil(result.next_cursor) ->
          {:ok, items}

        MapSet.member?(seen, result.next_cursor) ->
          {:error, safe_error(:catalog_limit_exceeded)}

        true ->
          always_pages(source, result.next_cursor, items, MapSet.put(seen, result.next_cursor))
      end
    else
      {:error, %Error{} = error} -> {:error, remote_error(error)}
      {:error, code} -> {:error, safe_error(code)}
    end
  end

  @spec prepare(binary(), binary(), keyword()) :: {:ok, map()} | {:error, map()}
  def prepare(reference, arguments, opts \\ [])
      when is_binary(reference) and is_binary(arguments) and is_list(opts) do
    with {:ok, source, skill_id} <- configured_reference(reference),
         :ok <- preparable(source),
         false <- MapSet.member?(source.disabled_skill_keys, skill_id),
         {:ok, remote} <- remote_source(source, opts),
         {:ok, %PreparedSkill{} = prepared} <-
           RemoteSource.prepare(remote, skill_id, offline: source.offline?) do
      ref = ref_map(prepared.manifest.ref)
      digest = prepared.manifest.artifact_digest

      {:ok,
       %{
         content: SlashCommands.expand_body(prepared.document.body_raw, arguments),
         skill: %{ref: ref, digest: digest},
         prepared_resources: [
           %{
             root: prepared.root,
             ref: ref,
             digest: digest,
             release: fn -> :ok end
           }
         ]
       }}
    else
      true -> {:error, safe_error(:skill_disabled)}
      {:error, %Error{} = error} -> {:error, remote_error(error)}
      {:error, %{code: _code} = error} -> {:error, error}
      {:error, code} when is_atom(code) -> {:error, safe_error(code)}
    end
  end

  @doc "Reads a published skill bundle for preview, including skills disabled on this host."
  def preview(
        %{source_id: source_id, source_key: key, revision: revision, artifact_digest: digest} =
          skill
      )
      when is_binary(revision) and is_binary(digest) do
    with {:ok, source} <- configured_source(source_id),
         :ok <- preparable(source),
         {:ok, remote} <- remote_source(source, []),
         {:ok, prepared} <-
           RemoteSource.prepare(remote, key, revision: revision, offline: source.offline?),
         :ok <- exact_digest(prepared, skill) do
      {:ok, prepared}
    end
  end

  def preview(_skill), do: {:error, :artifact_unavailable}

  defp configured_source(source_id) when is_binary(source_id) and source_id != "" do
    case Enum.find(ConfigManager.skill_sources(), &(&1.source_id == source_id)) do
      nil -> {:error, :skill_not_found}
      source -> {:ok, source}
    end
  end

  defp configured_source(_source_id), do: {:error, :invalid_skill_metadata}

  defp configured_reference(reference) do
    ConfigManager.skill_sources()
    |> Enum.sort_by(&byte_size(&1.source_id), :desc)
    |> Enum.find_value({:error, :skill_not_found}, fn source ->
      prefix = source.source_id <> ":"

      if String.starts_with?(reference, prefix) do
        case String.replace_prefix(reference, prefix, "") do
          "" -> {:error, :skill_not_found}
          skill_id -> {:ok, source, skill_id}
        end
      end
    end)
  end

  defp searchable(%{enabled?: false}), do: {:error, :skill_disabled}
  defp searchable(%{offline?: true}), do: {:error, :remote_unavailable}
  defp searchable(source), do: valid_source(source)

  defp preparable(%{enabled?: false}), do: {:error, :skill_disabled}
  defp preparable(source), do: valid_source(source)

  defp valid_source(source) do
    if source_status(source) in ["configured", "offline"],
      do: :ok,
      else: {:error, :invalid_skill_metadata}
  end

  defp remote_source(source, opts) do
    source_opts =
      opts
      |> Keyword.get(
        :source_options,
        Application.get_env(:sigma_session, :remote_skill_source_options, [])
      )
      |> Keyword.merge(
        endpoint: source.base_url,
        source_id: source.source_id,
        access_context_id: source.access_context_id,
        credential_supplier: ConfigManager.credential_supplier(source.credential_id),
        credential_id: source.credential_id
      )

    RemoteSource.new(source_opts)
  end

  defp discovery_options(params),
    do: Keyword.put(catalog_options(params), :fields, [:argument_hint])

  defp catalog_options(params) do
    [
      q: optional_string(value(params, :q)),
      cursor: optional_string(value(params, :cursor)),
      limit: limit(value(params, :limit)),
      fields: [:argument_hint]
    ]
  end

  defp value(params, :source_id),
    do: Map.get(params, :source_id) || Map.get(params, "source_id") || Map.get(params, "sourceId")

  defp value(params, key), do: Map.get(params, key) || Map.get(params, Atom.to_string(key))

  defp optional_string(value) when is_binary(value) and value != "", do: value
  defp optional_string(_value), do: nil

  defp limit(value) when is_integer(value), do: value |> max(1) |> min(@max_limit)

  defp limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> limit(parsed)
      _invalid -> @default_limit
    end
  end

  defp limit(_value), do: @default_limit

  defp descriptor(%Descriptor{ref: %SkillRef{} = ref} = descriptor, source) do
    %{
      skill_id: source.source_id <> ":" <> ref.skill_id,
      source_id: source.source_id,
      source_key: ref.skill_id,
      name: descriptor.name,
      description: descriptor.description || "",
      reference: source.source_id <> ":" <> ref.skill_id,
      source_kind: "backplane",
      disable_model_invocation?: Map.get(descriptor, :disable_model_invocation),
      manual_only?:
        not source.discovery? or Map.get(descriptor, :disable_model_invocation) == true,
      argument_hint: optional_descriptor_field(descriptor, :argument_hint),
      enabled?:
        descriptor.publication_status == "ready" and
          not MapSet.member?(source.disabled_skill_keys, ref.skill_id),
      revision: descriptor.revision,
      artifact_digest: descriptor.artifact_digest,
      status: descriptor.publication_status,
      source_config: source
    }
  end

  defp ref_map(%SkillRef{} = ref) do
    %{
      source_id: ref.source_id,
      skill_id: ref.skill_id,
      revision: ref.revision,
      artifact_digest: ref.artifact_digest
    }
  end

  defp optional_descriptor_field(descriptor, field), do: Map.get(descriptor, field)

  defp source_status(source) do
    cond do
      not source.enabled? ->
        "disabled"

      source.resolution_error != nil ->
        "provider_unavailable"

      source.base_url == "" ->
        "invalid_configuration"

      source.provider_id == "" and source.credential_id == "" ->
        "invalid_configuration"

      source.access_context_id == "" ->
        "invalid_configuration"

      source.offline? ->
        "offline"

      source.credential_id != "" and not ConfigManager.credential_available?(source.credential_id) ->
        "credential_unavailable"

      true ->
        "configured"
    end
  end

  defp revision(items, cursor) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary({items, cursor}))
    |> Base.encode16(case: :lower)
  end

  defp remote_error(%Error{code: code} = error) when code in [:unauthorized, :forbidden],
    do: Map.put(Protocol.error_map(error), :reason, code)

  defp remote_error(%Error{code: code, phase: :wire} = error)
       when code in [:unsupported_protocol, :unsupported_capability],
       do:
         Map.put(
           Protocol.error_map(error),
           :message,
           "Skill source needs a Backplane upgrade for default discovery and search"
         )

  defp remote_error(error), do: Protocol.error_map(error)

  defp safe_error(code) do
    messages = %{
      skill_not_found: "Skill not found",
      skill_disabled: "Skill is disabled",
      remote_unavailable: "Skill source is unavailable",
      invalid_skill_metadata: "Skill source configuration is invalid",
      catalog_limit_exceeded: "Remote skill catalog exceeds the discovery budget"
    }

    %{code: code, message: Map.get(messages, code, "Skill operation failed"), retryable?: false}
  end
end
