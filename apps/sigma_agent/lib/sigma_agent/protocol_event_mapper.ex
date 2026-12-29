defmodule Sigma.Agent.ProtocolEventMapper do
  @moduledoc "Pure mapping from Agent domain events to bounded Protocol V1 events."

  alias Sigma.Protocol.{
    AsyncInteractionPages,
    AsyncInteractions,
    Codec,
    Envelope,
    Error,
    HostedResultPages,
    Metrics,
    Questions,
    Subagents
  }

  alias Sigma.Ai.Providers.OpenAIResponses.Hosted

  @max_text_bytes 16_384
  @max_parts 100
  @max_metric_summaries 10
  @max_metric_summary_parts 32
  @max_metric_summary_text_bytes 128

  def map({:session_title_updated, title}, session_id, turn_id, capabilities) do
    if "session_titles.v1" in capabilities and title["sessionId"] == session_id do
      event(
        "session.title.changed",
        session_id,
        Map.take(title, ["sessionId", "title", "titleSource", "titleRevision", "titleIncarnation"]),
        turn_id
      )
    else
      {nil, turn_id}
    end
  end

  def map({kind, message}, session_id, turn_id, capabilities)
      when kind in [:message_start, :message_end] do
    projected = public_message(message, capabilities)

    if Map.has_key?(projected, "providerHostedError") do
      {session_error(session_id, turn_id, :provider_hosted_payload_rejected), turn_id}
    else
      type = if kind == :message_start, do: "message.started", else: "message.completed"
      event(type, session_id, %{"message" => projected}, turn_id)
    end
  end

  def map({:provider_hosted_event, "web_search", frame}, session_id, turn_id, capabilities) do
    if "provider_hosted.v1" in capabilities do
      case Hosted.project_event(frame) do
        {:ok, projected} ->
          event(
            "provider.hosted",
            session_id,
            %{"capability" => "web_search", "event" => projected},
            turn_id
          )

        {:error, reason} ->
          {session_error(session_id, turn_id, reason), turn_id}
      end
    else
      {nil, turn_id}
    end
  end

  def map({:async_interactions_updated, snapshot} = raw_event, session_id, turn_id, capabilities) do
    if "async_interactions.pages.v1" in capabilities do
      case AsyncInteractionPages.descriptor(snapshot, session_id) do
        {:ok, inbox} ->
          event("async_interactions.changed", session_id, %{"inbox" => inbox}, turn_id)

        {:error, reason} ->
          {session_error(session_id, turn_id, reason), turn_id}
      end
    else
      map(raw_event, session_id, turn_id)
    end
  end

  def map(raw_event, session_id, turn_id, _capabilities), do: map(raw_event, session_id, turn_id)

  def map({:prompt_admitted, status, info}, session_id, active_turn_id) do
    event_turn_id = info.turn_id

    next_active_turn_id =
      if status == :queued_as_follow_up, do: active_turn_id, else: event_turn_id

    case Envelope.event(
           "prompt.admitted",
           session_id,
           public_map(Map.put(info, :status, status)),
           turn_id: event_turn_id
         ) do
      {:ok, protocol_event} -> {protocol_event, next_active_turn_id}
      {:error, _reason} -> {nil, active_turn_id}
    end
  end

  def map({:prompt_rejected, message_id, reason}, session_id, turn_id)
      when reason == :turn_mismatch or is_binary(reason) do
    code = if reason == :turn_mismatch, do: "turn_mismatch", else: "prompt_hook_rejected"
    details = %{"messageId" => message_id, "reason" => code}
    {session_error(session_id, turn_id, {:prompt_rejected, details}), turn_id}
  end

  def map({:turn_start}, session_id, turn_id),
    do: event("turn.started", session_id, %{}, turn_id)

  def map({:message_start, message}, session_id, turn_id),
    do: event("message.started", session_id, %{"message" => public_message(message)}, turn_id)

  def map({:message_update, message, delta}, session_id, turn_id) do
    event(
      "message.delta",
      session_id,
      Map.merge(
        %{"messageId" => message.id, "delta" => public_delta(delta)},
        delta_kind(delta)
      ),
      turn_id
    )
  end

  def map({:message_end, message}, session_id, turn_id),
    do: event("message.completed", session_id, %{"message" => public_message(message)}, turn_id)

  def map({:subagent, attrs}, session_id, turn_id) do
    case Subagents.event(attrs) do
      {:ok, fact} -> event("subagents.changed", session_id, Subagents.to_map(fact), turn_id)
      {:error, _} -> {nil, turn_id}
    end
  end

  def map({:async_interactions_updated, snapshot}, session_id, turn_id) do
    case async_interaction_payload(snapshot, session_id) do
      {:ok, payload} -> event("async_interactions.updated", session_id, payload, turn_id)
      {:error, reason} -> {session_error(session_id, turn_id, reason), turn_id}
    end
  end

  def map({:metrics, fact, attrs}, session_id, turn_id)
      when fact in [
             :request_started,
             :request_finished,
             :request_usage,
             :turn_started,
             :turn_finished,
             :tool_finished,
             :compaction,
             :operation_started,
             :operation_finished
           ] and is_map(attrs) do
    attrs =
      if fact in [:request_started, :request_finished, :request_usage],
        do: Metrics.sanitize_request_fact(attrs),
        else: attrs

    event(
      "metrics.changed",
      session_id,
      %{
        "schemaVersion" => Metrics.version(),
        "fact" => Atom.to_string(fact),
        "data" => public_value(attrs)
      },
      turn_id
    )
  end

  def map({:tool_execution_start, id, name, arguments}, session_id, turn_id) do
    event(
      "tool.started",
      session_id,
      %{"toolCallId" => id, "name" => name, "arguments" => public_value(arguments)},
      turn_id
    )
  end

  def map({:tool_execution_update, id, name, _arguments, update}, session_id, turn_id) do
    event(
      "tool.update",
      session_id,
      %{
        "toolCallId" => id,
        "name" => name,
        "sequence" => Map.get(update, :sequence),
        "content" => public_value(Map.get(update, :content))
      },
      turn_id
    )
  end

  def map({:tool_execution_end, id, name, content, is_error}, session_id, turn_id) do
    event(
      "tool.completed",
      session_id,
      %{
        "toolCallId" => id,
        "name" => name,
        "content" => public_value(content),
        "isError" => is_error
      },
      turn_id
    )
  end

  def map({:ask_user_question, request_id, %{kind: :permission} = request}, session_id, turn_id) do
    event(
      "permission.required",
      session_id,
      %{"requestId" => request_id, "request" => public_value(request)},
      turn_id
    )
  end

  def map({:ask_user_question, request_id, request}, session_id, turn_id) do
    case Questions.request(request_id, request) do
      {:ok, payload} -> event("question.required", session_id, payload, turn_id)
      {:error, _} -> {session_error(session_id, turn_id, :invalid_question_request), turn_id}
    end
  end

  def map({:ask_user_question_resolved, request_id}, session_id, turn_id),
    do: event("question.resolved", session_id, %{"requestId" => request_id}, turn_id)

  def map({:turn_completed, event_turn_id}, session_id, _turn_id),
    do: event("turn.completed", session_id, %{}, event_turn_id)

  def map({:turn_failed, event_turn_id}, session_id, _turn_id),
    do: event("turn.failed", session_id, %{}, event_turn_id)

  def map({:upstream_cancel_status, scope, result}, session_id, turn_id) do
    {envelope, _} =
      event(
        "provider.cancellation",
        session_id,
        Sigma.Ai.CancellationFeedback.payload(scope, result),
        scope[:turn_id]
      )

    {envelope, turn_id}
  end

  def map({:turn_cancelled}, session_id, turn_id),
    do: event("turn.cancelled", session_id, %{"scope" => "local"}, turn_id)

  def map({:prompt_consumed, :follow_up, %{turn_id: turn_id}}, _session_id, _active_turn_id),
    do: {nil, turn_id}

  def map({:recovery_started, %{turn_id: id}}, _session_id, _active_turn_id),
    do: {nil, id}

  def map({:approval_required, tool_call_id, tool_name}, session_id, turn_id) do
    error = Error.new("approval_required", "Approval is required before execution can continue.")

    case Envelope.event(
           "session.error",
           session_id,
           %{"toolCallId" => tool_call_id, "toolName" => tool_name},
           turn_id: turn_id,
           error: error
         ) do
      {:ok, event} -> {event, turn_id}
      {:error, _reason} -> {nil, turn_id}
    end
  end

  def map(_event, _session_id, turn_id), do: {nil, turn_id}

  def session_error(session_id, turn_id, reason) do
    error = public_error(reason)

    case Envelope.event("session.error", session_id, %{}, turn_id: turn_id, error: error) do
      {:ok, event} -> event
      {:error, _reason} -> nil
    end
  end

  def public_error(reason) do
    code = reason_code(reason)
    Error.new(code, error_message(code), public_error_details(reason))
  end

  defp public_error_details({_reason, details}) when is_map(details), do: public_value(details)

  defp public_error_details({:prompt_rejected, reason}) when is_atom(reason),
    do: %{"reason" => Atom.to_string(reason)}

  defp public_error_details({:turn_diff_fork_failed, {:ok, %{session_id: id}}, _reason}),
    do: %{"targetSessionId" => id, "created" => true}

  defp public_error_details(_reason), do: %{}

  def public_message(message, capabilities \\ [], messages \\ nil) do
    projected = %{
      "id" => message.id,
      "role" => to_string(message.role),
      "content" => public_value(message.content),
      "timestamp" => message.timestamp,
      "provider" => message.provider,
      "model" => message.model,
      "stopReason" => atom_string(message.stop_reason),
      "toolCallId" => message.tool_call_id,
      "toolName" => message.tool_name,
      "isError" => message.is_error
    }

    projected =
      if Enum.any?(~w(provider_hosted.v1 provider_hosted.pages.v1), &(&1 in capabilities)) do
        case Hosted.project_metadata(message) do
          {:ok, metadata} ->
            if "provider_hosted.pages.v1" in capabilities,
              do: Map.put(projected, "providerHosted", true),
              else: Map.put(projected, "metadata", %{hosted_metadata_key(metadata) => metadata})

          :none ->
            projected

          {:error, _} ->
            Map.put(projected, "providerHostedError", true)
        end
      else
        projected
      end

    memory_message(projected, message, messages, capabilities)
  end

  @doc false
  def memory_citation_message?(%{role: :assistant, content: content}, capabilities) do
    "memory.v1" in capabilities and
      Enum.any?(List.wrap(content), fn
        %{type: :text, text: text} when is_binary(text) ->
          String.contains?(text, "<oai-mem-citation>")

        text when is_binary(text) ->
          String.contains?(text, "<oai-mem-citation>")

        _ ->
          false
      end)
  end

  def memory_citation_message?(_message, _capabilities), do: false

  defp memory_message(projected, message, messages, capabilities) when is_list(messages) do
    if memory_citation_message?(message, capabilities) do
      memory = Sigma.Agent.MemoryCitations.project_message(message, messages)

      Map.merge(projected, %{
        "displayText" => bounded_text(memory.text),
        "memoryCitations" => public_value(memory.citations),
        "unresolvedMemoryCitations" => memory.unresolved_count,
        "unresolvedMemoryCitationReasons" => memory.unresolved_reasons
      })
    else
      projected
    end
  end

  defp memory_message(projected, _message, _messages, _capabilities), do: projected

  defp hosted_metadata_key(%{"searches" => _}), do: "provider_hosted_search"
  defp hosted_metadata_key(_), do: "openai_responses_hosted"

  @history_text_bytes 8_192

  @doc """
  Projects the newest conversational messages for history display.

  Only `user` and `assistant` messages are kept; each carries `id`, `role` and
  plain `text` (text blocks joined, bounded to #{@history_text_bytes} bytes on a
  UTF-8 boundary with `truncated: true`), plus `tools` (tool-call names) for
  assistant turns. Thinking, images and tool results are omitted. Options:
  `:limit` (newest entries kept) and `:max_bytes` (JSON budget; oldest entries
  are dropped until it fits). `:capabilities` enables observed memory citation
  display fields for `memory.v1`. Returns `{entries, truncated?}`.
  """
  def history(messages, opts) when is_list(messages) do
    limit = Keyword.fetch!(opts, :limit)
    capabilities = Keyword.get(opts, :capabilities, [])
    entries = Enum.flat_map(messages, &history_entry/1)

    # Resolve references only for the requested page. Tool results outside
    # that page can still provide evidence for an answer on it.
    newest =
      entries
      |> Enum.take(-limit)
      |> Enum.map(fn {entry, message} ->
        memory_message(entry, message, messages, capabilities)
      end)

    fitted = fit_history(newest, Keyword.get(opts, :max_bytes))
    {fitted, length(fitted) < length(entries)}
  end

  defp history_entry(%{role: role, id: id, content: content} = message)
       when role in [:user, :assistant] do
    blocks = if is_binary(content), do: [%{type: :text, text: content}], else: List.wrap(content)

    text =
      blocks
      |> Enum.flat_map(fn
        %{type: :text, text: text} when is_binary(text) and text != "" -> [text]
        _block -> []
      end)
      |> Enum.join("\n\n")

    tools =
      if role == :assistant,
        do: for(%{type: :tool_call, name: name} when is_binary(name) <- blocks, do: name),
        else: []

    if text == "" and tools == [] do
      []
    else
      entry =
        %{"id" => to_string(id), "role" => Atom.to_string(role)}
        |> put_history_text(text)
        |> then(&if(tools == [], do: &1, else: Map.put(&1, "tools", tools)))

      [{entry, message}]
    end
  end

  defp history_entry(_message), do: []

  defp put_history_text(entry, text) when byte_size(text) <= @history_text_bytes,
    do: Map.put(entry, "text", text)

  defp put_history_text(entry, text),
    do: Map.merge(entry, %{"text" => utf8_prefix(text, @history_text_bytes), "truncated" => true})

  defp fit_history(entries, nil), do: entries

  defp fit_history(entries, max_bytes) do
    if entries == [] or byte_size(Formata.JSON.encode!(entries)) <= max_bytes,
      do: entries,
      else: fit_history(tl(entries), max_bytes)
  end

  def snapshot_payload(snapshot, session_id \\ nil, capabilities \\ []) do
    message_count = length(snapshot.messages)

    messages =
      snapshot.messages
      |> Enum.take(-5)
      |> Enum.map(&snapshot_message(&1, capabilities, snapshot.messages))

    payload = %{
      "sessionId" => snapshot_value(snapshot.session_id),
      "cwd" => snapshot_value(snapshot.cwd),
      "activeLeafId" => snapshot_value(snapshot.active_leaf_id),
      "branchEntryIds" => Enum.take(snapshot.branch_entry_ids, -50),
      "messages" => messages,
      "messageCount" => message_count,
      "messagesTruncated" => message_count > length(messages),
      "providerId" => snapshot_value(snapshot.provider_id),
      "modelId" => snapshot_value(snapshot.model_id),
      "reasoningLevel" => snapshot_value(snapshot.reasoning_level),
      "serviceTier" => snapshot_value(snapshot.service_tier),
      "mcpServerIds" => snapshot.mcp_server_ids |> Enum.take(20) |> Enum.map(&snapshot_value/1),
      "mode" => snapshot_value(snapshot.mode),
      "modeData" => snapshot_value(snapshot.mode_data),
      "metrics" => metrics_snapshot(snapshot.metrics, session_id),
      "protocolVersion" => Envelope.version(),
      "capabilities" => Envelope.capabilities(),
      "diagnostics" => snapshot.diagnostics |> Enum.take(10) |> Enum.map(&snapshot_value/1)
    }

    payload
    |> maybe_title_snapshot(snapshot, capabilities)
    |> maybe_subagents_snapshot(snapshot, capabilities)
    |> maybe_questions_snapshot(snapshot, capabilities)
    |> maybe_async_snapshot(snapshot, session_id || snapshot.session_id, capabilities)
    |> maybe_hosted_results(snapshot, session_id || snapshot.session_id, capabilities)
    |> fit_snapshot_payload(snapshot.session_id)
  end

  defp maybe_title_snapshot(payload, snapshot, capabilities) do
    if "session_titles.v1" in capabilities,
      do: Map.merge(payload, Map.get(snapshot, :session_title, %{})),
      else: payload
  end

  @doc false
  def encode_hosted_event(%Envelope{payload: payload} = event) do
    messages = [payload["message"] | payload["messages"] || []]

    cond do
      Map.has_key?(payload, "providerHostedError") or
          Enum.any?(messages, &(is_map(&1) and Map.has_key?(&1, "providerHostedError"))) ->
        {:error, :provider_hosted_payload_rejected}

      true ->
        case Codec.encode(event) do
          {:error, reason} = error ->
            if hosted_payload?(payload) do
              if reason == :payload_too_large,
                do: {:error, :provider_hosted_payload_too_large},
                else: {:error, :provider_hosted_payload_rejected}
            else
              error
            end

          result ->
            result
        end
    end
  end

  defp hosted_payload?(payload) do
    (payload["capability"] == "web_search" and Map.has_key?(payload, "event")) or
      Enum.any?([payload["message"] | payload["messages"] || []], fn
        %{"metadata" => %{"openai_responses_hosted" => _}} -> true
        %{"metadata" => %{"provider_hosted_search" => _}} -> true
        %{"providerHostedError" => _} -> true
        _ -> false
      end)
  end

  defp maybe_hosted_results(payload, snapshot, session_id, capabilities) do
    if "provider_hosted.pages.v1" in capabilities do
      case HostedResultPages.descriptor(Map.get(snapshot, :provider_hosted_view), session_id) do
        {:ok, descriptor} -> Map.put(payload, "providerHostedResults", descriptor)
        {:error, _} -> Map.put(payload, "providerHostedError", true)
      end
    else
      payload
    end
  end

  @doc "Validates complete async cards without truncating their questions, replies or identities."
  def async_interaction_payload(snapshot, session_id),
    do: AsyncInteractions.project(snapshot, session_id)

  defp maybe_async_snapshot(payload, snapshot, session_id, capabilities) do
    if Enum.any?(~w(async_interactions.v1 async_interactions.pages.v1), &(&1 in capabilities)) do
      async =
        Map.get(snapshot, :async_interaction_snapshot) ||
          %{
            items:
              snapshot
              |> Map.get(:async_interactions, AsyncInteractions.new())
              |> AsyncInteractions.snapshot(snapshot.branch_entry_ids)
              |> Enum.map(&Map.put(&1, "can_reply", false)),
            leaf_id: snapshot.active_leaf_id
          }

      projection =
        if "async_interactions.pages.v1" in capabilities,
          do: AsyncInteractionPages.descriptor(async, session_id),
          else: async_interaction_payload(async, session_id)

      case projection do
        {:ok, descriptor} when is_map_key(descriptor, "revision") ->
          Map.put(payload, "asyncInteractionInbox", descriptor)

        {:ok, projected} ->
          payload
          |> Map.put("asyncInteractions", projected["items"])
          |> Map.put("asyncInteractionLeafId", projected["leafId"])

        {:error, _} ->
          Map.put(payload, "asyncInteractionError", "async_payload_rejected")
      end
    else
      payload
    end
  end

  defp maybe_questions_snapshot(payload, snapshot, capabilities) do
    if "questions.v1" in capabilities,
      do: Map.put(payload, "pendingQuestions", Map.get(snapshot, :pending_questions, [])),
      else: payload
  end

  defp maybe_subagents_snapshot(payload, snapshot, capabilities) do
    if "subagents.v1" in capabilities do
      case Subagents.snapshot(Map.get(snapshot, :subagents)) do
        {:ok, roster} ->
          payload
          |> Map.put("subagents", Subagents.to_map(roster))
          |> Map.put("subagentsAvailable", Map.get(snapshot, :subagents_available, false))

        {:error, _} ->
          payload
      end
    else
      payload
    end
  end

  defp fit_snapshot_payload(payload, session_id) do
    if hosted_payload?(payload) do
      payload
    else
      fit_legacy_snapshot_payload(payload, session_id)
    end
  end

  defp fit_legacy_snapshot_payload(payload, session_id) do
    with {:ok, event} <- Envelope.event("session.snapshot", session_id || "unknown", payload),
         {:ok, _encoded} <- Codec.encode(event) do
      payload
    else
      _too_large ->
        payload
        |> Map.put("messages", [])
        |> Map.put("messagesTruncated", true)
        |> Map.put("branchEntryIds", [])
        |> Map.put("mcpServerIds", [])
        |> Map.put("diagnostics", [])
        |> Map.put("modeData", nil)
    end
  end

  defp snapshot_message(message, capabilities, messages) do
    message
    |> public_message(capabilities, messages)
    |> Map.update!("content", &snapshot_value/1)
  end

  def metrics_snapshot(metrics, session_id \\ nil)

  def metrics_snapshot(nil, _session_id),
    do: %{"schemaVersion" => Metrics.version(), "available" => false}

  def metrics_snapshot(%_struct{} = metrics, session_id) do
    metrics =
      if is_binary(session_id), do: Map.put(metrics, :session_id, session_id), else: metrics

    projection = apply(metrics.__struct__, :snapshot, [metrics])
    metrics_snapshot(projection, session_id)
  end

  def metrics_snapshot(metrics, session_id) when is_map(metrics) do
    %{
      "schemaVersion" => Metrics.version(),
      "available" => true,
      "sessionId" => session_id || metric_value(metrics, :session_id),
      "startedAt" => metric_value(metrics, :started_at),
      "ownUsage" => public_value(metric_value(metrics, :own_usage) || %{}),
      "activeLineageUsage" => public_value(metric_value(metrics, :active_lineage_usage) || %{}),
      "inheritedUsage" => public_value(metric_value(metrics, :inherited_usage) || %{}),
      "requestCount" => metric_value(metrics, :request_count),
      "coverage" => public_value(metric_value(metrics, :coverage) || %{}),
      "averageLlmTokS" => metric_value(metrics, :average_llm_tok_s),
      "successfulCompactions" => metric_value(metrics, :successful_compactions),
      "lastCompaction" => public_value(metric_value(metrics, :last_compaction)),
      "requestSummaries" => metric_summaries(metrics, :requests, "request_id"),
      "turnSummaries" => metric_summaries(metrics, :turns, "turn_id")
    }
  end

  defp metric_value(metrics, key),
    do: Map.get(metrics, key, Map.get(metrics, Atom.to_string(key)))

  defp metric_summaries(metrics, key, identity_field) do
    case metric_value(metrics, key) do
      summaries when is_map(summaries) ->
        summaries
        |> Enum.sort_by(
          fn {identity, summary} ->
            {metric_summary_timestamp(summary), to_string(identity)}
          end,
          :desc
        )
        |> Enum.take(@max_metric_summaries)
        |> Enum.map(fn {identity, summary} ->
          summary
          |> metric_summary_value()
          |> Map.put_new(identity_field, to_string(identity))
        end)

      _summaries ->
        []
    end
  end

  defp metric_summary_timestamp(summary) when is_map(summary),
    do:
      Map.get(summary, :finished_at) || Map.get(summary, "finished_at") ||
        Map.get(summary, :started_at) || Map.get(summary, "started_at") || ""

  defp metric_summary_timestamp(_summary), do: ""

  defp metric_summary_value(value), do: metric_summary_value(value, 0)

  defp metric_summary_value(value, _depth) when is_binary(value) do
    if byte_size(value) <= @max_metric_summary_text_bytes,
      do: value,
      else: utf8_prefix(value, @max_metric_summary_text_bytes)
  end

  defp metric_summary_value(value, _depth)
       when is_nil(value) or is_boolean(value) or is_number(value),
       do: value

  defp metric_summary_value(value, _depth) when is_atom(value), do: Atom.to_string(value)
  defp metric_summary_value(_value, depth) when depth >= 2, do: nil

  defp metric_summary_value(value, depth) when is_list(value),
    do:
      value
      |> Enum.take(@max_metric_summaries)
      |> Enum.map(&metric_summary_value(&1, depth + 1))

  defp metric_summary_value(%_struct{} = value, depth),
    do: value |> Map.from_struct() |> metric_summary_value(depth)

  defp metric_summary_value(value, depth) when is_map(value) do
    value
    |> Enum.sort_by(fn {key, _item} -> to_string(key) end)
    |> Enum.take(@max_metric_summary_parts)
    |> Map.new(fn {key, item} -> {public_key(key), metric_summary_value(item, depth + 1)} end)
  end

  defp metric_summary_value(_value, _depth), do: nil

  defp utf8_prefix(value, max_bytes) do
    case value |> binary_part(0, max_bytes) |> :unicode.characters_to_binary() do
      prefix when is_binary(prefix) -> prefix
      {:incomplete, prefix, _remainder} -> prefix
      {:error, prefix, _remainder} -> prefix
    end
  end

  defp snapshot_value(value), do: snapshot_value(value, 0)

  defp snapshot_value(value, _depth) when is_binary(value) do
    if byte_size(value) <= 256, do: value, else: String.slice(value, 0, 64)
  end

  defp snapshot_value(value, _depth) when is_nil(value) or is_boolean(value) or is_number(value),
    do: value

  defp snapshot_value(value, _depth) when is_atom(value), do: Atom.to_string(value)
  defp snapshot_value(_value, depth) when depth >= 2, do: nil

  defp snapshot_value(value, depth) when is_list(value),
    do: value |> Enum.take(5) |> Enum.map(&snapshot_value(&1, depth + 1))

  defp snapshot_value(value, depth) when is_map(value),
    do:
      value
      |> Enum.take(5)
      |> Map.new(fn {key, item} -> {key, snapshot_value(item, depth + 1)} end)

  defp snapshot_value(_value, _depth), do: nil

  defp event(type, session_id, payload, turn_id) do
    case Envelope.event(type, session_id, payload, turn_id: turn_id) do
      {:ok, event} -> {event, turn_id}
      {:error, _reason} -> {nil, turn_id}
    end
  end

  defp delta_kind({:text_delta, _index, _delta, _message}), do: %{"deltaKind" => "text"}
  defp delta_kind({:thinking_delta, _index, _delta, _message}), do: %{"deltaKind" => "thinking"}
  defp delta_kind({:toolcall_delta, _index, _delta, _message}), do: %{"deltaKind" => "toolcall"}
  defp delta_kind(delta) when is_binary(delta), do: %{"deltaKind" => "text"}
  defp delta_kind(_delta), do: %{}

  defp public_delta({:text_delta, _index, delta, _message}), do: bounded_text(delta)
  defp public_delta({:thinking_delta, _index, delta, _message}), do: bounded_text(delta)
  defp public_delta({:toolcall_delta, _index, delta, _message}), do: bounded_text(delta)
  defp public_delta(delta) when is_binary(delta), do: bounded_text(delta)
  defp public_delta(_delta), do: ""

  defp public_map(map),
    do: Map.new(map, fn {key, value} -> {Atom.to_string(key), public_value(value)} end)

  @doc "Converts domain values to bounded protocol-safe values without exposing processes or refs."
  def public_value(nil), do: nil
  def public_value(value) when is_boolean(value) or is_number(value), do: value
  def public_value(value) when is_binary(value), do: bounded_text(value)
  def public_value(value) when is_atom(value), do: Atom.to_string(value)

  def public_value(value) when is_list(value) do
    value |> Enum.take(@max_parts) |> Enum.map(&public_value/1)
  end

  def public_value(%_struct{} = value), do: value |> Map.from_struct() |> public_value()

  def public_value(value) when is_map(value) do
    value
    |> Enum.take(@max_parts)
    |> Map.new(fn {key, item} -> {public_key(key), public_value(item)} end)
  end

  def public_value(_value), do: nil

  defp public_key(key) when is_binary(key), do: key
  defp public_key(key) when is_atom(key), do: Atom.to_string(key)
  defp public_key(key), do: inspect(key, limit: 5)

  defp bounded_text(value) do
    if byte_size(value) <= @max_text_bytes,
      do: value,
      else: String.slice(value, 0, div(@max_text_bytes, 4))
  end

  defp atom_string(nil), do: nil
  defp atom_string(value) when is_atom(value), do: Atom.to_string(value)
  defp atom_string(value) when is_binary(value), do: bounded_text(value)
  defp atom_string(_value), do: nil

  defp reason_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_code({reason, _details}) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_code({reason, _one, _two}) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_code(_reason), do: "runtime_error"

  defp error_message("approval_required"),
    do: "Approval is required before execution can continue."

  defp error_message("session_busy"), do: "The session is busy."
  defp error_message("session_not_running"), do: "The session is not running."
  defp error_message("no_active_turn"), do: "There is no active turn."
  defp error_message("turn_mismatch"), do: "That turn is no longer active."

  defp error_message("queue_changed"),
    do: "The queue changed. Review the current messages and try again."

  defp error_message("prompt_not_found"), do: "That message is no longer queued."
  defp error_message("prompt_not_editable"), do: "This message cannot be edited in the queue."
  defp error_message("managed_prompt"), do: "Manage this request through its skill invocation."
  defp error_message("invalid_queue_move"), do: "That message cannot move any further."
  defp error_message("invalid_queue_text"), do: "Enter a message of up to 1,024 bytes."
  defp error_message("invalid_queue_request"), do: "The queue request is invalid."
  defp error_message("prompt_rejected"), do: "The prompt could not be delivered."

  defp error_message("turn_diff_fork_failed"),
    do: "The fork was created, but its per-turn diffs could not be copied."

  defp error_message("revision_conflict"), do: "The session changed; refresh before retrying."

  defp error_message("leaf_conflict"),
    do: "The conversation branch changed; refresh before retrying."

  defp error_message("resync_required"),
    do: "Updates were dropped; fetch a fresh session snapshot."

  defp error_message("unsupported_capabilities"),
    do: "The requested protocol capabilities are not supported."

  defp error_message(_code), do: "The session command failed."
end
