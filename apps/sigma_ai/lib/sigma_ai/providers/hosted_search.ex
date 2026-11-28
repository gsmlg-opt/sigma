defmodule Sigma.Ai.Providers.HostedSearch do
  @moduledoc false

  alias Backplane.AiProtocol.{ContentBlock, HostedSearch}
  alias Sigma.Ai.{ProviderError, ProviderEvent}
  alias Sigma.Ai.Providers.OpenAIResponses.Hosted, as: ResponsesHosted

  @key "provider_hosted_search"
  @max_bytes 1_048_576

  def project_metadata(message) do
    case Map.get(message, :metadata, %{}) do
      %{@key => envelope} ->
        validate!(envelope)
        {:ok, envelope}

      _ ->
        :none
    end
  rescue
    _ -> {:error, :provider_hosted_payload_rejected}
  end

  def project_event(%{"source_protocol" => _, "citation" => citation, "index" => index} = event)
      when is_map(citation) and is_integer(index) and index >= 0 do
    {:ok, _} = HostedSearch.text("Search attribution", [citation], event["source_protocol"])
    bounded!(event)
    {:ok, event}
  rescue
    _ -> {:error, :provider_hosted_payload_rejected}
  end

  def project_event(%{"source_protocol" => _} = event) do
    {:ok, _} = ContentBlock.new(%{type: :hosted_search, data: event})
    bounded!(event)
    {:ok, event}
  rescue
    _ -> {:error, :provider_hosted_payload_rejected}
  end

  def project_event(_), do: {:error, :provider_hosted_payload_rejected}

  # Persist canonical provider evidence separately from display content. Hosted
  # calls never enter Sigma's local tool-call lifecycle or acquire local results.
  def observe(%{type: :provider_hosted_event, content: block} = event, message) do
    envelope = envelope(message)
    searches = envelope["searches"]
    index = Enum.find_index(searches, &(&1["id"] == block.data["id"]))

    searches =
      if index, do: List.replace_at(searches, index, block.data), else: searches ++ [block.data]

    message = put_envelope(message, Map.put(envelope, "searches", searches))
    runtime = HostedSearch.runtime_event(event)

    {[
       %ProviderEvent{
         type: runtime.type,
         capability: runtime.capability,
         event: runtime.event,
         message: message
       }
     ], message}
  end

  def observe(%{type: :citation, index: index, content: citation}, message) do
    event = Map.put(citation, "index", index)
    envelope = envelope(message)
    message = put_envelope(message, Map.update!(envelope, "citations", &(&1 ++ [event])))

    {[
       %ProviderEvent{
         type: :provider_hosted_event,
         capability: "web_search",
         event: event,
         message: message
       }
     ], message}
  end

  # This is an ephemeral Provider-context projection. The journal keeps the
  # original native evidence, including opaque attribution fields. Historical
  # search records become ordinary text and grant no search execution authority.
  def project_context(context, protocol) do
    Map.update!(context, :messages, fn messages ->
      Enum.map(messages, &project_message(&1, protocol))
    end)
  end

  defp project_message(%{role: :assistant} = message, protocol) do
    supplemental =
      case project_metadata(message) do
        {:ok, envelope} -> projected(envelope)
        :none -> []
        {:error, _} -> invalid!(:hosted_history)
      end

    supplemental =
      if protocol == :anthropic and
           Map.has_key?(Map.get(message, :metadata, %{}), "openai_responses_hosted") do
        case ResponsesHosted.project_metadata(message) do
          {:ok, %{"items" => entries}} -> supplemental ++ responses_evidence(entries)
          :none -> supplemental
          {:error, _} -> invalid!(:hosted_history)
        end
      else
        supplemental
      end

    metadata = Map.get(message, :metadata, %{}) |> Map.delete(@key)

    metadata =
      if protocol == :anthropic,
        do: Map.delete(metadata, "openai_responses_hosted"),
        else: metadata

    content =
      if is_binary(message.content),
        do: [%{type: :text, text: message.content}],
        else: message.content

    supplemental = Enum.map(supplemental, &attribute(&1, message))
    message |> Map.put(:content, content ++ supplemental) |> Map.put(:metadata, metadata)
  end

  defp project_message(message, _protocol), do: message

  defp attribute(block, %{provider: provider, model: model})
       when is_binary(provider) and provider != "" and is_binary(model) and model != "",
       do: %{block | text: block.text <> "\nOriginal provider #{provider}, model #{model}."}

  defp attribute(block, _message), do: block

  defp responses_evidence(entries) do
    Enum.flat_map(entries, fn
      %{"item" => %{"type" => "web_search_call"} = call} ->
        {:ok, block} = HostedSearch.responses_call(call)
        [text_projection(block)]

      %{"item" => %{"type" => "message", "content" => content}} ->
        for %{"type" => "output_text", "annotations" => annotations} <- content,
            annotations != [] do
          {:ok, block} = HostedSearch.text("Search attribution", annotations, "openai_responses")
          text_projection(block)
        end

      _ ->
        []
    end)
  end

  defp projected(envelope) do
    searches =
      Enum.map(envelope["searches"], fn evidence ->
        {:ok, block} = ContentBlock.new(%{type: :hosted_search, data: evidence})
        text_projection(block)
      end)

    citations =
      Enum.map(envelope["citations"], fn citation ->
        {:ok, block} =
          HostedSearch.text(
            "Search attribution",
            [citation["citation"]],
            citation["source_protocol"]
          )

        text_projection(block)
      end)

    searches ++ citations
  end

  defp text_projection(block) do
    {:ok, text} = HostedSearch.projected_text(block, [])
    %{type: :text, text: text}
  end

  defp envelope(message),
    do:
      Map.get(Map.get(message, :metadata, %{}), @key, %{
        "version" => 1,
        "searches" => [],
        "citations" => []
      })

  defp put_envelope(message, envelope) do
    validate!(envelope)
    Map.update(message, :metadata, %{@key => envelope}, &Map.put(&1, @key, envelope))
  end

  defp validate!(%{"version" => 1, "searches" => searches, "citations" => citations} = envelope)
       when is_list(searches) and is_list(citations) do
    bounded!(envelope)

    unless Enum.sort(Map.keys(envelope)) == ~w(citations searches version),
      do: invalid!(:hosted_history)

    ids = Enum.map(searches, & &1["id"])
    unless ids == Enum.uniq(ids), do: invalid!(:hosted_history)

    Enum.each(searches ++ citations, fn event ->
      unless match?({:ok, _}, project_event(event)), do: invalid!(:hosted_history)
    end)

    envelope
  end

  defp validate!(_), do: invalid!(:hosted_history)

  defp bounded!(value) do
    case Sigma.Ai.JSON.encode(value) do
      {:ok, bytes} when byte_size(bytes) <= @max_bytes -> :ok
      _ -> invalid!(:hosted_output_limit)
    end
  end

  defp invalid!(reason),
    do:
      raise(ProviderError,
        kind: :invalid_request,
        message: "Invalid hosted search history: #{reason}",
        retryable: false
      )
end
