defmodule Sigma.Session.Models do
  @moduledoc "Explicit configured model collection, identified by provider/model pair."
  alias Sigma.Session.ConfigManager

  # Names, budgets, customToolFormat overrides and vendor-specific settings are
  # local. Discovery can only update these normalized catalog fields.
  @catalog_hints ~w(toolMode applyPatchToolType multiAgentVersion multiAgentReasoningEffort
                    catalogCustomToolFormat)
  @catalog_fields ~w(contextWindow maxTokens input reasoning reasoningEfforts default_reasoning_level) ++
                    @catalog_hints
  @removable_fields ~w(customToolFormat default_reasoning_level) ++ @catalog_hints

  def list(config \\ ConfigManager.get_config()) do
    config
    |> Map.get("providers", %{})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {provider_id, provider} ->
      provider
      |> Map.get("models", [])
      |> Enum.map(fn descriptor ->
        metadata = descriptor(descriptor)
        id = metadata["id"]

        %{
          provider_id: provider_id,
          model_id: id,
          name: nonblank(metadata["name"]) || id,
          provider_name: provider["name"] || provider_id,
          default_context_limit: context_limit(metadata["defaultContextLimit"]),
          metadata: metadata
        }
      end)
      |> Enum.reject(&(&1.model_id == ""))
      |> Enum.uniq_by(& &1.model_id)
    end)
  end

  @doc "Configured models eligible for a session."
  def available(config) do
    config
    |> Map.update(
      "providers",
      %{},
      &Map.filter(&1, fn {_id, provider} -> available_provider?(provider) end)
    )
    |> list()
  end

  def resolve(provider_id, model_id) do
    config = ConfigManager.get_config()

    with %{} = provider <- get_in(config, ["providers", provider_id]),
         true <- available_provider?(provider),
         {:ok, _} <- fetch_model(provider, model_id) do
      key = get_in(config, ["credentials", provider["credential_id"], "key"]) || ""
      {:ok, provider |> Map.put("model", model_id) |> Map.put("resolved_key", key)}
    else
      _ -> {:error, :model_unavailable}
    end
  end

  def add(provider_id, descriptors) when is_list(descriptors) do
    ConfigManager.transaction(fn ->
      with {:ok, provider} <- provider(provider_id),
           true <- available_provider?(provider),
           {:ok, added} <- normalize_descriptors(descriptors) do
        existing = provider["models"] || []
        merged = Enum.uniq_by(existing ++ added, &descriptor(&1)["id"])
        ConfigManager.put_provider_models(provider_id, merged)
      else
        false -> {:error, :provider_unavailable}
        {:error, _} = error -> error
      end
    end)
  end

  def update(provider_id, model_id, updates) when is_map(updates) do
    ConfigManager.transaction(fn ->
      with {:ok, provider} <- provider(provider_id),
           {:ok, model} <- fetch_model(provider, model_id),
           {:ok, [updated]} <-
             normalize_descriptors([merge_updates(model, updates)]) do
        if updated["id"] == model_id do
          models =
            Enum.map(provider["models"], fn model ->
              if descriptor(model)["id"] == model_id, do: updated, else: model
            end)

          ConfigManager.put_provider_models(provider_id, models)
        else
          {:error, :invalid_model_id}
        end
      end
    end)
  end

  @doc "Preview only the capability changes for this exact route, without changing membership."
  def capability_changes(%{"id" => id} = current, %{"id" => id} = candidate) do
    # Sparse listings can omit limits. Tool hints belong to the latest catalog,
    # and a replaced list of reasoning levels can invalidate a previous default.
    levels = candidate["reasoningEfforts"]

    candidate =
      if is_list(levels) and current["default_reasoning_level"] not in levels,
        do: Map.put_new(candidate, "default_reasoning_level", nil),
        else: candidate

    for key <- @catalog_fields,
        key in @catalog_hints or Map.has_key?(candidate, key),
        current[key] != candidate[key],
        into: %{},
        do: {key, candidate[key]}
  end

  @doc "Apply a reviewed catalog update only while the saved model still matches its preview."
  def refresh_capabilities(
        %{provider_id: pid, model_id: id, metadata: expected},
        %{"id" => id} = candidate
      ) do
    ConfigManager.transaction(fn ->
      with {:ok, provider} <- provider(pid),
           true <- available_provider?(provider),
           {:ok, current} <- fetch_model(provider, id),
           true <- descriptor(current) == expected do
        case capability_changes(expected, candidate) do
          changes when map_size(changes) == 0 -> {:ok, ConfigManager.get_config()}
          changes -> update(pid, id, changes)
        end
      else
        false -> {:error, :stale_model}
        {:error, _} = error -> error
      end
    end)
  end

  def refresh_capabilities(_, _), do: {:error, :stale_model}

  defp merge_updates(model, updates) do
    model = descriptor(model)

    Enum.reduce(stringify(updates), model, fn
      {key, nil}, acc when key in @removable_fields ->
        Map.delete(acc, key)

      {key, value}, acc ->
        Map.put(acc, key, value)
    end)
  end

  def remove(provider_id, model_id) do
    ConfigManager.transaction(fn ->
      with {:ok, provider} <- provider(provider_id),
           {:ok, _} <- fetch_model(provider, model_id) do
        config = ConfigManager.get_config()
        models = Enum.reject(provider["models"], &(descriptor(&1)["id"] == model_id))

        with {:ok, _} <- ConfigManager.put_provider_models(provider_id, models) do
          if config["active_provider_id"] == provider_id and
               config["default_model_id"] == model_id,
             do: ConfigManager.put_default_model("", ""),
             else: {:ok, ConfigManager.get_config()}
        end
      end
    end)
  end

  def set_default(provider_id, model_id) do
    ConfigManager.transaction(fn ->
      with {:ok, _} <- resolve(provider_id, model_id),
           do: ConfigManager.put_default_model(provider_id, model_id)
    end)
  end

  defp provider(id) do
    case ConfigManager.get_config()["providers"][id] do
      nil -> {:error, :provider_unavailable}
      provider -> {:ok, provider}
    end
  end

  @doc false
  # Saved connections stay editable and can still be referenced by MCP and Skills.
  def available_provider?(%{"api_type" => "openai-completions"}), do: false
  def available_provider?(provider), do: is_map(provider)

  defp fetch_model(provider, model_id) when is_binary(model_id) and model_id != "" do
    case Enum.find(provider["models"] || [], &(descriptor(&1)["id"] == model_id)) do
      nil -> {:error, :model_unavailable}
      model -> {:ok, model}
    end
  end

  defp fetch_model(_provider, _model_id), do: {:error, :model_unavailable}

  defp normalize_descriptors(descriptors) do
    Enum.reduce_while(descriptors, {:ok, []}, fn value, {:ok, result} ->
      model = descriptor(value)
      id = model["id"]
      limit = model["defaultContextLimit"]

      cond do
        id == "" ->
          {:halt, {:error, :invalid_model_id}}

        not blank?(limit) and is_nil(context_limit(limit)) ->
          {:halt, {:error, :invalid_context_limit}}

        true ->
          {:cont, {:ok, result ++ [Map.put(model, "defaultContextLimit", context_limit(limit))]}}
      end
    end)
  end

  defp descriptor(value) when is_map(value),
    do: value |> stringify() |> Map.update("id", "", &trim/1)

  defp descriptor(value), do: %{"id" => trim(value)}
  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_), do: ""

  defp nonblank(value) do
    case trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp blank?(value), do: is_nil(value) or (is_binary(value) and String.trim(value) == "")
  defp context_limit(value) when is_integer(value) and value > 0, do: value

  defp context_limit(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} when number > 0 -> number
      _ -> nil
    end
  end

  defp context_limit(_), do: nil
end
