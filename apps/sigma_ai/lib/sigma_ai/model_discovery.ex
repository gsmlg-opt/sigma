defmodule Sigma.Ai.ModelDiscovery do
  @moduledoc "Discovers model descriptors from a saved provider connection."

  alias Sigma.Ai.{ProviderAuth, ProviderEndpoint}
  alias Sigma.Ai.Providers.OpenAIResponses

  @max_pages 20
  @openai_apis ["openai", "openai-responses"]

  def discover(config, opts \\ []) do
    api = config["api_type"] || "anthropic"

    with true <- api in ["anthropic" | @openai_apis],
         {:ok, source} <- models_url(config, api) do
      auth = [auth_type: config["auth_type"], auth_header_name: config["auth_header_name"]]

      headers =
        ProviderAuth.headers(
          config["resolved_key"],
          auth,
          if(api == "anthropic", do: "x-api-key", else: "bearer")
        )

      headers =
        if api == "anthropic", do: [{"anthropic-version", "2023-06-01"} | headers], else: headers

      with {:ok, models} <- fetch(source, headers, opts, nil, MapSet.new(), [], @max_pages) do
        base = ProviderEndpoint.invocation_base(config)
        {:ok, Enum.map(models, &bind_transport(&1, api, base))}
      end
    else
      false -> {:error, :unsupported}
      error -> error
    end
  end

  defp bind_transport(%{"catalogCustomToolFormat" => format} = model, api, base)
       when api in @openai_apis do
    %{model | "catalogCustomToolFormat" => OpenAIResponses.catalog_tool_format(format, base)}
  end

  defp bind_transport(model, _, _), do: Map.delete(model, "catalogCustomToolFormat")

  defp models_url(config, api) do
    with {:ok, uri} <- ProviderEndpoint.parse(config) do
      if config["kind"] == "backplane" and not named_endpoint?(uri.path) do
        query = if api == "anthropic", do: "protocol=anthropic_messages"
        url = URI.to_string(%{uri | path: uri.path <> "/model-catalog/sigma", query: query})
        {:ok, {url, :codex}}
      else
        suffix =
          if api == "anthropic" and not String.ends_with?(uri.path, "/v1"),
            do: "/v1/models",
            else: "/models"

        {:ok, {URI.to_string(%{uri | path: uri.path <> suffix}), :ordinary}}
      end
    end
  end

  defp named_endpoint?(path), do: Regex.match?(~r{(?:^|/)endpoints/[^/]+/v1$}, path)

  defp fetch(_url, _headers, _opts, _cursor, _seen, _models, 0), do: {:error, :invalid_response}

  defp fetch({url, format} = source, headers, opts, cursor, seen, models, remaining) do
    params = if cursor, do: [after_id: cursor], else: []

    options =
      Keyword.merge(opts,
        url: url,
        headers: headers,
        params: params
      )

    options = Keyword.put_new(options, :receive_timeout, 15_000)

    case Sigma.Ai.HTTP.request(options) do
      {:ok, %{status: 200, body: %{"models" => catalog}}}
      when format == :codex and is_list(catalog) ->
        codex_descriptors(catalog)

      {:ok, %{status: 200, body: %{"data" => data} = body}}
      when format == :ordinary and is_list(data) ->
        models = models ++ Enum.flat_map(data, &descriptor/1)

        case body["has_more"] do
          true ->
            next = nonblank(body["last_id"])

            if next && not MapSet.member?(seen, next) do
              fetch(source, headers, opts, next, MapSet.put(seen, next), models, remaining - 1)
            else
              {:error, :invalid_response}
            end

          value when value in [false, nil] ->
            {:ok, Enum.uniq_by(models, & &1["id"])}

          _ ->
            {:error, :invalid_response}
        end

      {:ok, %{status: 200}} ->
        {:error, :invalid_response}

      {:ok, %{status: 401}} ->
        {:error, :unauthorized}

      {:ok, %{status: 403}} ->
        {:error, :forbidden}

      {:ok, %{status: status}} when status in [404, 405, 501] ->
        {:error, :unsupported}

      {:ok, _response} ->
        {:error, :unavailable}

      {:error, %Sigma.Ai.HTTP.TransportError{reason: reason}}
      when reason in [:timeout, :read_idle_timeout, :connect_timeout] ->
        {:error, :timeout}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  defp codex_descriptors(models) do
    models
    |> Enum.reduce_while({:ok, []}, fn model, {:ok, descriptors} ->
      case codex_descriptor(model) do
        {:ok, descriptor} -> {:cont, {:ok, [descriptor | descriptors]}}
        :error -> {:halt, {:error, :invalid_response}}
      end
    end)
    |> case do
      {:ok, descriptors} -> {:ok, descriptors |> Enum.reverse() |> Enum.uniq_by(& &1["id"])}
      error -> error
    end
  end

  defp codex_descriptor(%{"slug" => slug} = model) do
    case nonblank(slug) do
      nil ->
        :error

      id ->
        descriptor = %{
          "id" => id,
          "name" => nonblank(model["display_name"]) || id
        }

        {:ok, capabilities(descriptor, model)}
    end
  end

  defp codex_descriptor(_), do: :error

  defp descriptor(%{"id" => id} = model) do
    case nonblank(id) do
      nil ->
        []

      id ->
        descriptor = %{
          "id" => id,
          "name" => nonblank(model["name"]) || nonblank(model["display_name"]) || id
        }

        [capabilities(descriptor, model)]
    end
  end

  defp descriptor(_), do: []

  # The catalog describes how a model uses tools. Only an explicit transport
  # declaration tells us whether this endpoint accepts custom Responses tools.
  # Store it separately so a saved customToolFormat always remains an override.
  defp capabilities(descriptor, model) do
    descriptor
    |> put_positive_integer("contextWindow", model["contextWindow"] || model["context_window"])
    |> put_positive_integer("maxTokens", model["max_output_tokens"])
    |> put_input(model["input_modalities"])
    |> put_reasoning(model["supports_reasoning"])
    |> put_reasoning_levels(model["supported_reasoning_levels"])
    |> put_default_reasoning(model["default_reasoning_level"])
    |> put_choice("toolMode", model["tool_mode"], ~w(direct code_mode code_mode_only))
    |> put_choice("applyPatchToolType", model["apply_patch_tool_type"], ~w(freeform function))
    |> put_choice("multiAgentVersion", model["multi_agent_version"], ~w(v1 v2 v3))
    |> put_choice(
      "catalogCustomToolFormat",
      model["custom_tool_format"] || model["customToolFormat"],
      ~w(none text grammar)
    )
    |> put_multi_agent_effort(nonblank(model["multi_agent_reasoning_effort"]))
  end

  defp put_choice(descriptor, key, value, choices) do
    if value in choices, do: Map.put(descriptor, key, value), else: descriptor
  end

  defp put_multi_agent_effort(descriptor, nil), do: descriptor

  defp put_multi_agent_effort(descriptor, effort),
    do: Map.put(descriptor, "multiAgentReasoningEffort", effort)

  defp put_positive_integer(descriptor, key, value) when is_integer(value) and value > 0,
    do: Map.put(descriptor, key, value)

  defp put_positive_integer(descriptor, _key, _value), do: descriptor

  defp put_input(descriptor, input) when is_list(input) do
    if Enum.all?(input, &(is_binary(&1) and not is_nil(nonblank(&1)))),
      do: Map.put(descriptor, "input", input),
      else: descriptor
  end

  defp put_input(descriptor, _input), do: descriptor

  defp put_reasoning(descriptor, reasoning) when is_boolean(reasoning),
    do: Map.put(descriptor, "reasoning", reasoning)

  defp put_reasoning(descriptor, _reasoning), do: descriptor

  defp put_reasoning_levels(descriptor, levels) when is_list(levels) do
    efforts =
      Enum.flat_map(levels, fn
        %{"effort" => effort} -> List.wrap(nonblank(effort))
        _ -> []
      end)

    Map.put(descriptor, "reasoningEfforts", Enum.uniq(efforts))
  end

  defp put_reasoning_levels(descriptor, _levels), do: descriptor

  defp put_default_reasoning(descriptor, effort) do
    if nonblank(effort) in Map.get(descriptor, "reasoningEfforts", []),
      do: Map.put(descriptor, "default_reasoning_level", nonblank(effort)),
      else: descriptor
  end

  defp nonblank(value) when is_binary(value),
    do: if(String.trim(value) != "", do: String.trim(value))

  defp nonblank(_), do: nil
end
