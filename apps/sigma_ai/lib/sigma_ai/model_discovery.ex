defmodule Sigma.Ai.ModelDiscovery do
  @moduledoc "Discovers model descriptors from a saved provider connection."

  alias Sigma.Ai.ProviderAuth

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

      fetch(source, headers, opts, nil, MapSet.new(), [], @max_pages)
    else
      false -> {:error, :unsupported}
      error -> error
    end
  end

  defp models_url(%{"base_url" => value} = config, api) when is_binary(value) do
    uri = URI.parse(String.trim(value))

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
         is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) do
      path = String.trim_trailing(uri.path || "", "/")

      if config["kind"] == "backplane" do
        base = if String.ends_with?(path, "/v1"), do: path, else: path <> "/v1"

        if named_endpoint?(base) do
          {:ok, {URI.to_string(%{uri | path: base <> "/models"}), :ordinary}}
        else
          query = if api == "anthropic", do: "protocol=anthropic_messages"

          {:ok,
           {URI.to_string(%{uri | path: base <> "/model-catalog/sigma", query: query}), :codex}}
        end
      else
        suffix =
          if api == "anthropic" and not String.ends_with?(path, "/v1"),
            do: "/v1/models",
            else: "/models"

        {:ok, {URI.to_string(%{uri | path: path <> suffix}), :ordinary}}
      end
    else
      {:error, :invalid_url}
    end
  rescue
    ArgumentError -> {:error, :invalid_url}
  end

  defp models_url(_, _), do: {:error, :invalid_url}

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

        {:ok,
         descriptor
         |> put_positive_integer("contextWindow", model["context_window"])
         |> put_positive_integer("maxTokens", model["max_output_tokens"])
         |> put_input(model["input_modalities"])
         |> put_reasoning(model["supports_reasoning"])
         |> put_reasoning_levels(model["supported_reasoning_levels"])
         |> put_default_reasoning(model["default_reasoning_level"])}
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

        window = model["contextWindow"] || model["context_window"]

        descriptor =
          if is_integer(window) and window > 0,
            do: Map.put(descriptor, "contextWindow", window),
            else: descriptor

        [descriptor]
    end
  end

  defp descriptor(_), do: []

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
