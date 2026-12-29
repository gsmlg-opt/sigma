defmodule Sigma.Agent.PublicRuntime do
  @moduledoc """
  Stable direct Elixir command boundary shared by headless and UI clients.

  The boundary accepts Protocol V1 command envelopes and returns Protocol V1
  event envelopes. Context contains trusted runtime dependencies such as the
  repository path, sessions directory, provider resolver, and subscriber PID;
  none of those internal terms enter protocol payloads.
  """

  alias Sigma.Agent.{ProtocolEventMapper, ProtocolHostedResults, ProtocolSubscription, Runtime}
  alias Sigma.Agent.PluginInstallations, as: PluginInstallationHost

  alias Sigma.Protocol.{
    AsyncInteractionPages,
    Codec,
    Envelope,
    HostedResultPages,
    PluginInstallations,
    PromptQueue,
    Questions
  }

  @queue_commands PromptQueue.commands()

  @skill_callbacks %{
    "skill.invoke" => :skill_invoke,
    "skill.invocation.status" => :skill_invocation_status,
    "skill.invocation.cancel" => :skill_invocation_cancel
  }

  @doc """
  Builds the bounded runtime/session projection shared by protocol clients.

  The projection deliberately accepts already-read status values and a durable
  session snapshot so callers can use it without exposing runtime process terms.
  A supplied `watermark` is the owning subscription's cursor. Without one, the
  projection uses a process-local monotonic query marker; neither is persisted.
  """
  def runtime_snapshot(runtime_status, turn_status, session_snapshot, watermark \\ nil)
      when is_map(runtime_status) and is_map(turn_status) and is_map(session_snapshot) do
    metrics = Map.get(session_snapshot, :metrics) || Map.get(session_snapshot, "metrics")
    watermark = watermark || System.monotonic_time(:microsecond)

    %{
      "phase" =>
        public_atom(Map.get(turn_status, :phase) || Map.get(turn_status, "phase"), "stopped"),
      "turnId" => Map.get(turn_status, :turn_id) || Map.get(turn_status, "turnId"),
      "model" => %{
        "providerId" =>
          Map.get(session_snapshot, :provider_id) || Map.get(session_snapshot, "providerId"),
        "modelId" => Map.get(session_snapshot, :model_id) || Map.get(session_snapshot, "modelId")
      },
      "sessionStatus" =>
        public_atom(
          Map.get(runtime_status, :status) || Map.get(runtime_status, "status"),
          "unknown"
        ),
      "metrics" => runtime_metrics(metrics, turn_status),
      "contextSnapshot" =>
        ProtocolEventMapper.public_value(
          Map.get(turn_status, :context_snapshot) || Map.get(turn_status, "contextSnapshot")
        ),
      "contextPolicy" =>
        ProtocolEventMapper.public_value(
          Map.get(turn_status, :context_policy) || Map.get(turn_status, "contextPolicy")
        ),
      "watermark" => watermark
    }
  end

  def execute(command, context \\ %{})

  def execute(%Envelope{kind: :command} = command, context) when is_map(context) do
    case dispatch(command, context) do
      {:ok, %Envelope{type: "session.snapshot"} = event} ->
        case encode_async_event(event) do
          {:ok, _encoded} ->
            {:ok, event}

          {:error, reason} ->
            detach_failed_attachment(command, context, event)
            {:error, error_event(command, reason)}
        end

      {:ok, %Envelope{} = event} ->
        {:ok, event}

      {:error, %Envelope{} = event} ->
        {:error, event}

      {:error, reason} ->
        {:error, error_event(command, reason)}
    end
  rescue
    exception -> {:error, error_event(command, {:command_exception, exception.__struct__})}
  catch
    kind, reason -> {:error, error_event(command, {:command_failure, kind, reason})}
  end

  def execute(%Envelope{} = envelope, _context),
    do: {:error, error_event(envelope, :command_required)}

  def execute(_command, _context), do: {:error, :invalid_command}

  defp detach_failed_attachment(%Envelope{type: "subscription.attach"}, context, event) do
    ProtocolSubscription.detach(event.payload["subscriptionId"], context[:subscriber] || self())
  end

  defp detach_failed_attachment(_command, _context, _event), do: :ok

  defp dispatch(%Envelope{type: "session.create"} = command, context) do
    with :ok <- validate_capabilities(command),
         {:ok, repo_path, sessions_dir} <- paths(command, context),
         {:ok, cwd} <- create_cwd(command.payload["cwd"] || repo_path, repo_path, context),
         {:ok, storage_path} <- session_path(sessions_dir, command.session_id),
         metadata <- Map.put(command.payload["metadata"] || %{}, "cwd", cwd),
         create_snapshot <- create_snapshot(command.payload, cwd),
         {:ok, session_opts} <-
           runtime_session_opts(context, create_snapshot, storage_path, repo_path),
         :ok <-
           apply(Sigma.Session.SessionFiles, :create, [
             sessions_dir,
             command.session_id,
             metadata,
             cwd,
             initial_model_opts(command.payload)
           ]) do
      result =
        resume(command, Map.put(context, :session_opts, session_opts), repo_path, storage_path)

      case result do
        {:ok, _event} ->
          result

        {:error, _reason} = error ->
          rollback_failed_create(sessions_dir, command.session_id, error)
      end
    end
  end

  defp dispatch(%Envelope{type: "session.resume"} = command, context) do
    with :ok <- validate_capabilities(command),
         {:ok, repo_path, sessions_dir} <- paths(command, context),
         {:ok, storage_path} <- session_path(sessions_dir, command.session_id) do
      resume(command, context, repo_path, storage_path)
    end
  end

  defp dispatch(%Envelope{type: "session.status"} = command, context) do
    with :ok <- validate_capabilities(command),
         {:ok, history_limit} <- history_limit(command.payload),
         {:ok, repo_path, sessions_dir} <- paths(command, context),
         {:ok, storage_path} <- session_path(sessions_dir, command.session_id),
         {:ok, event} <- status_snapshot(command, context, repo_path, storage_path) do
      with_history(event, history_limit, command, context, repo_path, storage_path)
    end
  end

  defp dispatch(%Envelope{type: "session.switch"} = command, context) do
    with :ok <- validate_capabilities(command),
         {:ok, repo_path, sessions_dir} <- paths(command, context),
         target_id when is_binary(target_id) and target_id != "" <-
           command.payload["targetSessionId"],
         {:ok, %{snapshot: snapshot}} <-
           Runtime.switch_session(
             repo_path,
             command.session_id,
             target_id,
             sessions_dir,
             operation_opts(command)
           ),
         {:ok, target_path} <- session_path(sessions_dir, target_id),
         {:ok, target_command} <-
           Envelope.command(
             "session.resume",
             target_id,
             Map.take(command.payload, ["requiredCapabilities"])
           ),
         {:ok, target_event} <- resume(target_command, context, repo_path, target_path) do
      if "provider_hosted.pages.v1" in requested_capabilities(command),
        do: {:ok, target_event},
        else: snapshot_event(target_id, snapshot, %{}, requested_capabilities(command))
    else
      nil -> {:error, :missing_target_session_id}
      false -> {:error, :missing_target_session_id}
      {:error, _reason} = error -> error
    end
  end

  defp dispatch(%Envelope{type: "session.fork"} = command, context) do
    with :ok <- validate_capabilities(command),
         {:ok, repo_path, sessions_dir} <- paths(command, context),
         target_id when is_binary(target_id) and target_id != "" <-
           command.payload["targetSessionId"],
         {:ok, %{session_id: ^target_id}} <-
           Runtime.fork_session(
             repo_path,
             command.session_id,
             target_id,
             sessions_dir,
             command.payload["messageId"] || :all,
             Keyword.merge([fallback_cwd: repo_path], operation_opts(command))
           ),
         {:ok, target_path} <- session_path(sessions_dir, target_id),
         {:ok, snapshot} <-
           protocol_session_snapshot(
             repo_path,
             target_id,
             target_path,
             context,
             requested_capabilities(command)
           ) do
      snapshot_event(target_id, snapshot, %{}, requested_capabilities(command))
    else
      nil -> {:error, :missing_target_session_id}
      false -> {:error, :missing_target_session_id}
      {:error, _reason} = error -> error
    end
  end

  defp dispatch(%Envelope{type: "session.retry"} = command, context) do
    with {:ok, repo_path, sessions_dir} <- paths(command, context),
         {:ok, agent} <- running_agent(command, context),
         message_id when is_binary(message_id) and message_id != "" <-
           command.payload["messageId"],
         {:ok, result} <-
           Runtime.retry_turn(
             repo_path,
             command.session_id,
             sessions_dir,
             message_id,
             Keyword.put(operation_opts(command), :prompt_opts, prompt_opts(context, agent))
           ),
         {:ok, event} <-
           Envelope.event(
             "session.snapshot",
             command.session_id,
             %{
               "retry" => %{
                 "status" => "accepted",
                 "messageId" => result.message_id,
                 "turnId" => result.turn_id,
                 "retryOfTurnId" => result.retry_of_turn_id,
                 "sourceEntryId" => result.source_entry_id,
                 "checkpointEntryId" => result.checkpoint_entry_id
               }
             },
             turn_id: result.turn_id
           ) do
      {:ok, event}
    else
      nil -> {:error, :missing_message_id}
      false -> {:error, :missing_message_id}
      {:error, _reason} = error -> error
    end
  end

  defp dispatch(%Envelope{type: "session.dump"} = command, context) do
    read_only_artifact(command, context, :dump)
  end

  defp dispatch(%Envelope{type: "session.export"} = command, context) do
    read_only_artifact(command, context, :export)
  end

  defp dispatch(%Envelope{type: "prompt.submit"} = command, context),
    do: admit_prompt(command, context, :submit)

  defp dispatch(%Envelope{type: "prompt.steer"} = command, context),
    do: admit_prompt(command, context, :steer)

  defp dispatch(%Envelope{type: "prompt.follow_up"} = command, context),
    do: admit_prompt(command, context, :follow_up)

  defp dispatch(%Envelope{type: type} = command, context) when type in @queue_commands do
    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- "prompt_queue.v1" in capabilities,
         # Codec normalizes atoms to strings. Direct callers must supply the
         # same fields that the queue operation will actually read.
         :ok <- PromptQueue.validate_request(type, command.payload),
         {:ok, _} <- Codec.encode(command),
         {:ok, agent} <- running_agent(command, context),
         {:ok, event} <- queue_command(agent, command),
         {:ok, _} <- Codec.encode(event) do
      {:ok, event}
    else
      false -> {:error, {:required_capability_missing, "prompt_queue.v1"}}
      {:error, _} = error -> error
    end
  end

  defp dispatch(%Envelope{type: "turn.cancel"} = command, context) do
    with {:ok, agent} <- running_agent(command, context),
         result <- cancel_session(agent, command, context),
         {:ok, payload} <- cancel_payload(result),
         {:ok, event} <-
           Envelope.event("session.snapshot", command.session_id, %{"cancellation" => payload},
             turn_id: payload["turnId"]
           ) do
      {:ok, event}
    end
  end

  defp dispatch(%Envelope{type: "permission.resolve"} = command, context) do
    with {:ok, agent} <- running_agent(command, context),
         request_id when is_binary(request_id) <- command.payload["requestId"],
         {:ok, reply} <- permission_reply(command.payload["decision"]),
         {:ok, request} <- pending_question(command, context, request_id),
         true <- Questions.permission?(request),
         :ok <- answer_question(agent, command, context, request_id, reply) do
      status_event(command.session_id, agent)
    else
      nil -> {:error, :missing_request_id}
      false -> {:error, :question_kind_mismatch}
      {:error, _reason} = error -> error
    end
  end

  defp dispatch(%Envelope{type: "question.resolve"} = command, context) do
    with {:ok, agent} <- running_agent(command, context),
         request_id when is_binary(request_id) and request_id != "" <-
           command.payload["requestId"],
         {:ok, request} <- pending_question(command, context, request_id),
         {:ok, reply} <- Questions.reply(command.payload, request),
         :ok <- answer_question(agent, command, context, request_id, reply) do
      status_event(command.session_id, agent)
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_question_response}
    end
  end

  defp dispatch(%Envelope{type: type} = command, context)
       when type in ~w(memory.status memory.read memory.mode.set memory.reset) do
    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- "memory.v1" in capabilities,
         {:ok, _encoded} <- encode_async_event(command),
         {:ok, _repo_path, sessions_dir} <- paths(command, context),
         {:ok, storage_path} <- session_path(sessions_dir, command.session_id),
         {:ok, snapshot} <- apply(Sigma.Session.Log, :snapshot, [storage_path]),
         :ok <- require_session_header(snapshot),
         {:ok, event} <- memory_response(command, storage_path),
         {:ok, _encoded} <- encode_async_event(event) do
      {:ok, event}
    else
      false -> {:error, {:required_capability_missing, "memory.v1"}}
      {:error, _} = error -> error
    end
  end

  defp dispatch(%Envelope{type: type} = command, context)
       when type in ~w(plugins.requests plugins.install) do
    result =
      with {:ok, capabilities} <- negotiate_capabilities(command),
           true <- "plugins.install.v1" in capabilities,
           {:ok, _encoded} <- encode_async_event(command),
           {:ok, agent} <- running_agent(command, context),
           {:ok, host} <- Sigma.Agent.plugin_installation_host(agent) do
        case type do
          "plugins.requests" ->
            with {:ok, page} <-
                   PluginInstallationHost.list(
                     host,
                     Map.take(command.payload, ~w(offset limit expectedRevision))
                   ),
                 do: PluginInstallations.page(command.session_id, page)

          "plugins.install" ->
            with {:ok, receipt} <-
                   PluginInstallationHost.install(host, command.payload["requestId"], :protocol),
                 do: PluginInstallations.installed(command.session_id, receipt)
        end
      else
        false -> {:error, {:required_capability_missing, "plugins.install.v1"}}
        {:error, _} = error -> error
      end

    case result do
      {:error, %Backplane.AgentRuntime.Error{} = error} ->
        {:ok, event} =
          Envelope.event("session.error", command.session_id, %{},
            turn_id: command.turn_id,
            error: Sigma.Protocol.Error.new(Atom.to_string(error.class), error.message)
          )

        {:error, event}

      result ->
        result
    end
  end

  defp dispatch(%Envelope{type: type} = command, context)
       when type in ~w(provider_hosted.list provider_hosted.read) do
    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- "provider_hosted.pages.v1" in capabilities,
         {:ok, _encoded} <- encode_async_event(command),
         {:ok, repo_path, sessions_dir} <- paths(command, context),
         {:ok, storage_path} <- session_path(sessions_dir, command.session_id),
         {:ok, %{view: view}} <-
           ProtocolHostedResults.load(repo_path, command.session_id, storage_path) do
      case type do
        "provider_hosted.list" ->
          HostedResultPages.list(view, command.session_id, command.payload)

        "provider_hosted.read" ->
          HostedResultPages.read(view, command.session_id, command.payload)
      end
    else
      false -> {:error, {:required_capability_missing, "provider_hosted.pages.v1"}}
      {:error, _} = error -> error
    end
  end

  defp dispatch(%Envelope{type: type} = command, context)
       when type in ~w(async_interactions.list async_interaction.read) do
    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- "async_interactions.pages.v1" in capabilities,
         {:ok, _encoded} <- encode_async_event(command),
         {:ok, agent} <- running_agent(command, context),
         {:ok, snapshot} <- async_snapshot(agent, context) do
      case type do
        "async_interactions.list" ->
          AsyncInteractionPages.list(snapshot, command.session_id, command.payload)

        "async_interaction.read" ->
          AsyncInteractionPages.read(snapshot, command.session_id, command.payload)
      end
    else
      false -> {:error, {:required_capability_missing, "async_interactions.pages.v1"}}
      {:error, _} = error -> error
    end
  end

  defp dispatch(%Envelope{type: type} = command, context)
       when type in ~w(async_interaction.reply_chunk async_interaction.reply_commit async_interaction.reply_cancel) do
    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- "async_interactions.uploads.v1" in capabilities,
         {:ok, _encoded} <- encode_async_event(command),
         {:ok, agent} <- running_agent(command, context) do
      case type do
        "async_interaction.reply_commit" ->
          result = Sigma.Agent.commit_async_reply_upload(agent, command.payload)

          with {:ok, acknowledgement} <- async_reply_ack(result, command.payload["itemId"]) do
            async_ack_response(command, agent, context, capabilities, acknowledgement)
          else
            {:error, {:async_reply_accepted, acknowledgement, reason}} ->
              async_acceptance_error(command, acknowledgement, reason)

            {:error, _} = error ->
              error
          end

        _ ->
          result =
            if type == "async_interaction.reply_chunk",
              do: Sigma.Agent.upload_async_reply_chunk(agent, command.payload),
              else: Sigma.Agent.cancel_async_reply_upload(agent, command.payload)

          with {:ok, progress} <- result,
               {:ok, event} <-
                 Envelope.event("async_interaction.uploaded", command.session_id, progress),
               {:ok, _encoded} <- encode_async_event(event) do
            {:ok, event}
          end
      end
    else
      false -> {:error, {:required_capability_missing, "async_interactions.uploads.v1"}}
      {:error, _} = error -> error
    end
  end

  defp dispatch(%Envelope{type: type} = command, context)
       when type in ~w(async_interaction.reply async_interaction.dismiss) do
    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- async_capable?(capabilities),
         {:ok, _encoded} <- encode_async_event(command),
         {:ok, agent} <- running_agent(command, context),
         {:ok, acknowledgement} <- execute_async_command(agent, command, context) do
      async_ack_response(command, agent, context, capabilities, acknowledgement)
    else
      false ->
        {:error, {:required_capability_missing, "async_interactions.v1"}}

      {:error, {:async_reply_accepted, acknowledgement, reason}} ->
        async_acceptance_error(command, acknowledgement, reason)

      {:error, _} = error ->
        error
    end
  end

  defp dispatch(%Envelope{type: "mcp.elicitation.resolve"} = command, context) do
    with {:ok, agent} <- running_agent(command, context),
         request_id when is_binary(request_id) <- command.payload["requestId"],
         {:ok, reply} <- elicitation_reply(command.payload),
         :ok <- Sigma.Agent.answer_mcp_elicitation(agent, request_id, reply) do
      status_event(command.session_id, agent)
    else
      nil -> {:error, :missing_request_id}
      {:error, _reason} = error -> error
    end
  end

  defp dispatch(%Envelope{type: "model.select"} = command, context) do
    resolver = context[:model_resolver]

    with true <- is_function(resolver, 2),
         provider_id when is_binary(provider_id) <- command.payload["providerId"],
         model_id when is_binary(model_id) <- command.payload["modelId"],
         {:ok, provider, model, options} <- resolver.(provider_id, model_id),
         {:ok, repo_path, _sessions_dir} <- paths(command, context),
         :ok <-
           Runtime.change_model(
             repo_path,
             command.session_id,
             provider_id,
             model_id,
             provider,
             model,
             options
           ) do
      status_event(command.session_id, Runtime.lookup(repo_path, command.session_id, :agent))
    else
      false -> {:error, :model_resolver_unavailable}
      nil -> {:error, :invalid_model_selection}
      {:error, _reason} = error -> error
    end
  end

  defp dispatch(%Envelope{type: type} = command, context)
       when is_map_key(@skill_callbacks, type) do
    callback_key = Map.fetch!(@skill_callbacks, type)

    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- "skills.v1" in capabilities,
         callback when is_function(callback, 1) <- context[callback_key],
         result <- callback.(Map.put_new(command.payload, "sessionId", command.session_id)),
         {:ok, %Envelope{kind: :event, session_id: session_id} = event}
         when session_id == command.session_id <- result do
      {:ok, event}
    else
      false -> {:error, {:required_capability_missing, "skills.v1"}}
      nil -> {:error, :skill_callback_unavailable}
      {:error, _reason} = error -> error
      _result -> {:error, :invalid_skill_callback_result}
    end
  end

  defp dispatch(%Envelope{type: "subscription.attach"} = command, context) do
    sink = context[:subscriber] || self()

    with {:ok, capabilities} <- negotiate_capabilities(command),
         true <- is_pid(sink),
         {:ok, repo_path, sessions_dir} <- paths(command, context),
         {:ok, storage_path} <- session_path(sessions_dir, command.session_id),
         {:ok, agent} <- running_agent(command, context),
         {:ok, _subscription_id, _cursor, _turn_snapshot, _session_snapshot, event} <-
           ProtocolSubscription.attach_snapshot(agent, command.session_id, sink,
             title_directory: sessions_dir,
             max_sink_queue: context[:max_subscriber_queue] || 256,
             capabilities: capabilities,
             snapshot_loader: fn ->
               protocol_session_snapshot(
                 repo_path,
                 command.session_id,
                 storage_path,
                 context,
                 capabilities
               )
             end,
             snapshot_validator: fn subscription_id, cursor, turn_snapshot, session_snapshot ->
               attachment_event(
                 command,
                 repo_path,
                 capabilities,
                 subscription_id,
                 cursor,
                 turn_snapshot,
                 session_snapshot
               )
             end
           ) do
      {:ok, event}
    else
      false -> {:error, :subscriber_required}
      {:error, _reason} = error -> error
    end
  end

  defp dispatch(%Envelope{type: "subscription.detach"} = command, context) do
    sink = context[:subscriber] || self()

    with subscription_id when is_binary(subscription_id) <- command.payload["subscriptionId"],
         :ok <- ProtocolSubscription.detach(subscription_id, sink),
         {:ok, event} <-
           Envelope.event("session.snapshot", command.session_id, %{
             "subscriptionId" => subscription_id,
             "attached" => false
           }) do
      {:ok, event}
    else
      nil -> {:error, :missing_subscription_id}
      {:error, _reason} = error -> error
    end
  end

  defp attachment_event(
         command,
         repo_path,
         capabilities,
         subscription_id,
         cursor,
         turn_snapshot,
         session_snapshot
       ) do
    with {:ok, event} <-
           Envelope.event(
             "session.snapshot",
             command.session_id,
             session_snapshot
             |> ProtocolEventMapper.snapshot_payload(command.session_id, capabilities)
             |> Map.merge(%{
               "subscriptionId" => subscription_id,
               "attached" => true,
               "enabledCapabilities" => capabilities,
               "cursor" => cursor,
               "watermark" => cursor,
               "turn" => public_turn_snapshot(turn_snapshot, capabilities),
               "metrics" =>
                 ProtocolEventMapper.metrics_snapshot(
                   session_snapshot.metrics,
                   command.session_id
                 ),
               "runtimeSnapshot" =>
                 runtime_snapshot(
                   Runtime.session_status(repo_path, command.session_id),
                   turn_snapshot,
                   session_snapshot,
                   cursor
                 )
             })
           ),
         {:ok, _encoded} <- encode_async_event(event) do
      {:ok, event}
    end
  end

  defp resume(command, context, repo_path, storage_path) do
    with {:ok, snapshot} <- apply(Sigma.Session.Log, :snapshot, [storage_path]),
         :ok <- require_session_header(snapshot),
         :ok <- recover_skill_invocations(context, command.session_id),
         :ok <- ensure_runtime_session(command, context, repo_path, storage_path, snapshot),
         {:ok, snapshot} <-
           protocol_session_snapshot(
             repo_path,
             command.session_id,
             storage_path,
             context,
             requested_capabilities(command)
           ) do
      snapshot_event(command.session_id, snapshot, %{}, requested_capabilities(command))
    end
  end

  defp recover_skill_invocations(context, session_id) do
    case context[:sessions_dir] do
      sessions_dir when is_binary(sessions_dir) ->
        case apply(Sigma.Session.SkillInvocationStore, :recover, [sessions_dir, session_id]) do
          {:ok, _records} -> :ok
          {:error, reason} -> {:error, {:skill_invocation_recovery_failed, reason}}
        end

      _ ->
        :ok
    end
  end

  defp ensure_runtime_session(command, context, repo_path, storage_path, snapshot) do
    if is_pid(Runtime.lookup(repo_path, command.session_id, :agent)) do
      :ok
    else
      with {:ok, session_opts} <-
             runtime_session_opts(context, snapshot, storage_path, repo_path),
           {:ok, _handle} <- Runtime.get_session(repo_path, command.session_id, session_opts) do
        :ok
      end
    end
  end

  defp runtime_session_opts(context, snapshot, storage_path, repo_path) do
    opts =
      case context[:session_opts] do
        resolver when is_function(resolver, 1) -> resolver.(snapshot)
        opts when is_list(opts) -> opts
        nil -> []
        _opts -> :invalid
      end

    if is_list(opts) and is_map(opts[:model]) and is_atom(opts[:provider]) do
      {:ok,
       opts
       |> Keyword.put(:messages, snapshot.messages)
       |> Keyword.put(:context_messages, snapshot.context_messages)
       |> Keyword.put(:context_window, snapshot.context_window)
       |> Keyword.put(:active_leaf, Map.get(snapshot, :active_leaf_id))
       |> Keyword.put(:context_revision, length(Map.get(snapshot, :branch_entry_ids, [])))
       |> Keyword.put(:context_source, :journal_replay)
       |> Keyword.put(:cwd, opts[:cwd] || snapshot.cwd || repo_path)
       |> Keyword.put(:transcript_path, storage_path)}
    else
      {:error, :runtime_session_options_required}
    end
  end

  defp admit_prompt(command, context, mode) do
    with {:ok, agent} <- running_agent(command, context) do
      with content when is_binary(content) or is_list(content) <- command.payload["content"],
           {:ok, strict_opts} <- strict_prompt_opts(mode, command.payload),
           result <-
             call_prompt(agent, mode, content, prompt_opts(context, agent) ++ strict_opts),
           {:ok, status, info} <- admission_payload(result),
           {:ok, event} <-
             Envelope.event(
               "prompt.admitted",
               command.session_id,
               Map.put(info, "status", status),
               turn_id: info["turnId"]
             ) do
        {:ok, event}
      else
        nil ->
          release_prompt_resources(context)
          {:error, :missing_prompt_content}

        {:error, reason} = error when reason in [:invalid_admission, :invalid_expected_turn_id] ->
          release_prompt_resources(context)
          error

        {:error, _reason} = error ->
          error
      end
    else
      {:error, _reason} = error ->
        release_prompt_resources(context)
        error
    end
  end

  defp release_prompt_resources(context) do
    context
    |> Map.get(:prompt_opts, [])
    |> Keyword.get(:prepared_resources, [])
    |> Enum.each(fn
      %{release: release} when is_function(release, 0) -> release.()
      _resource -> :ok
    end)
  end

  defp queue_command(agent, %Envelope{type: "prompt_queue.list", payload: payload} = command) do
    with {:ok, page} <-
           Sigma.Agent.prompt_queue(
             agent,
             Map.get(payload, "offset", 0),
             payload["expectedRevision"]
           ) do
      Envelope.event("prompt_queue.page", command.session_id, PromptQueue.page(page))
    end
  end

  defp queue_command(agent, %Envelope{type: "turn.cancel_and_pause_queue"} = command) do
    turn_id = command.payload["expectedTurnId"]

    with {:ok, queue, status} <- Sigma.Agent.cancel_and_pause_queue(agent, turn_id) do
      payload = Map.put(PromptQueue.status(queue), "cancellation", Atom.to_string(status))
      Envelope.event("prompt_queue.changed", command.session_id, payload, turn_id: turn_id)
    end
  end

  defp queue_command(agent, command) do
    action = PromptQueue.action(command.type, command.payload)
    revision = command.payload["expectedRevision"]

    with {:ok, queue} <- Sigma.Agent.update_prompt_queue(agent, revision, action) do
      Envelope.event("prompt_queue.changed", command.session_id, PromptQueue.status(queue))
    end
  end

  defp cancel_session(agent, command, context) do
    case expected_turn_id(command.payload) do
      {:ok, nil} -> cancel_session_and_children(agent, command, context)
      {:ok, turn_id} -> Sigma.Agent.cancel(agent, expected_turn_id: turn_id)
      {:error, _reason} = error -> error
    end
  end

  defp cancel_session_and_children(agent, command, %{cancel_scope: :detached_children} = context) do
    case Sigma.Agent.status(agent).phase do
      phase when phase in [:idle, :completed, :failed, :cancelled] ->
        cancel_detached_children(command, context)

      _ ->
        {:error, :session_busy}
    end
  end

  defp cancel_session_and_children(agent, command, context) do
    case Sigma.Agent.cancel(agent) do
      {:error, :no_active_turn} ->
        cancel_detached_children(command, context)

      {:already_cancelled, _} = result ->
        case cancel_detached_children(command, context) do
          {:error, :no_active_turn} -> result
          other -> other
        end

      result ->
        result
    end
  end

  defp answer_question(agent, command, context, request_id, reply) do
    case paths(command, context) do
      {:ok, repo_path, _sessions_dir} ->
        Runtime.answer_question(repo_path, command.session_id, agent, request_id, reply)

      {:error, _} ->
        Sigma.Agent.answer_user_question(agent, request_id, reply)
    end
  end

  defp pending_question(command, context, request_id) do
    with {:ok, repo_path, _sessions_dir} <- paths(command, context) do
      case Enum.find(
             Runtime.pending_questions(repo_path, command.session_id),
             &(&1[:id] == request_id)
           ) do
        nil -> {:error, :not_found}
        request -> {:ok, request}
      end
    end
  end

  defp cancel_detached_children(command, context) do
    with {:ok, repo, _dir} <- paths(command, context),
         host when is_pid(host) <- Runtime.lookup(repo, command.session_id, :subagents),
         {:ok, %{subagents: roster}} <- Sigma.Agent.Subagents.snapshot(host),
         true <- roster.counts.executing + roster.counts.pending > 0,
         {:ok, %{status: :confirmed}} <- Sigma.Agent.Subagents.close_execution(host) do
      {:cancelled_children, nil}
    else
      false -> {:error, :no_active_turn}
      nil -> {:error, :no_active_turn}
      {:error, _} = error -> error
      _ -> {:error, :subagent_cleanup_unconfirmed}
    end
  end

  defp strict_prompt_opts(:submit, payload) do
    with {:ok, admission_opts} <- submit_admission_opts(payload),
         {:ok, correlation_opts} <- submit_correlation_opts(payload) do
      {:ok, admission_opts ++ correlation_opts}
    end
  end

  defp strict_prompt_opts(:steer, payload) do
    case expected_turn_id(payload) do
      {:ok, nil} -> {:ok, []}
      {:ok, turn_id} -> {:ok, [expected_turn_id: turn_id]}
      {:error, _reason} = error -> error
    end
  end

  defp strict_prompt_opts(:follow_up, _payload), do: {:ok, []}

  defp submit_admission_opts(payload) do
    case Map.get(payload, "admission") do
      nil -> {:ok, []}
      "reject_if_busy" -> {:ok, [admission: :reject_if_busy]}
      _admission -> {:error, :invalid_admission}
    end
  end

  defp submit_correlation_opts(payload) do
    case Map.get(payload, "correlationKey") do
      nil -> {:ok, []}
      key when is_binary(key) and byte_size(key) in 1..256 -> {:ok, [correlation_key: key]}
      _invalid -> {:error, :invalid_params}
    end
  end

  defp expected_turn_id(payload) do
    case Map.get(payload, "expectedTurnId") do
      nil -> {:ok, nil}
      turn_id when is_binary(turn_id) and turn_id != "" -> {:ok, turn_id}
      _turn_id -> {:error, :invalid_expected_turn_id}
    end
  end

  defp call_prompt(agent, :submit, content, opts), do: Sigma.Agent.prompt(agent, content, opts)
  defp call_prompt(agent, :steer, content, opts), do: Sigma.Agent.steer(agent, content, opts)

  defp call_prompt(agent, :follow_up, content, opts),
    do: Sigma.Agent.follow_up(agent, content, opts)

  @doc false
  def prompt_opts(context, agent) do
    permission_resolver =
      case context[:interactive_approvals] do
        true -> &request_tool_permission(agent, &1)
        _mode -> context[:permission_resolver]
      end

    dispatcher_opts =
      [interactive_approvals: context[:interactive_approvals] == true]
      |> maybe_put_resolver(:permission_request_fn, permission_resolver)
      |> maybe_put_resolver(:ask_user_question_fn, context[:question_resolver])

    context
    |> Map.get(:prompt_opts, [])
    |> Keyword.put(:dispatcher_opts, dispatcher_opts)
  end

  defp maybe_put_resolver(opts, _key, nil), do: opts

  defp maybe_put_resolver(opts, key, resolver) when is_function(resolver),
    do: Keyword.put(opts, key, resolver)

  defp maybe_put_resolver(opts, _key, _resolver), do: opts

  defp request_tool_permission(agent, tool_call) do
    request = %{
      kind: :permission,
      question: "Allow #{tool_call.name} for this tool call?",
      options: [
        %{label: "Allow once", value: "allow_once", description: "Run only this call"},
        %{label: "Deny once", value: "deny_once", description: "Do not run this call"}
      ],
      allow_freeform: false
    }

    case Sigma.Agent.ask_user_question(agent, request) do
      {:ok, "allow_once"} -> :allow
      {:ok, "deny_once"} -> {:deny, :denied_once}
      {:error, reason} -> {:deny, reason}
      _reply -> {:deny, :invalid_approval_response}
    end
  end

  defp admission_payload({status, info})
       when status in [:accepted, :already_admitted, :queued_as_steering, :queued_as_follow_up] and
              is_map(info) do
    {:ok, Atom.to_string(status), %{"messageId" => info.message_id, "turnId" => info.turn_id}}
  end

  defp admission_payload({:rejected, reason}), do: {:error, {:prompt_rejected, reason}}
  defp admission_payload(_result), do: {:error, :invalid_admission_result}

  defp cancel_payload({status, turn_id})
       when status in [:cancelling, :already_cancelling, :already_cancelled, :cancelled_children],
       do: {:ok, %{"status" => Atom.to_string(status), "turnId" => turn_id}}

  defp cancel_payload({:error, reason}), do: {:error, reason}
  defp cancel_payload(_result), do: {:error, :invalid_cancel_result}

  defp permission_reply("allow"), do: {:ok, {:ok, "allow_once"}}
  defp permission_reply("deny"), do: {:ok, {:ok, "deny_once"}}
  defp permission_reply(_decision), do: {:error, :invalid_permission_decision}

  defp elicitation_reply(%{"action" => "accept", "content" => content}) when is_map(content),
    do: {:ok, {:accept, content}}

  defp elicitation_reply(%{"action" => "decline"}), do: {:ok, :decline}
  defp elicitation_reply(%{"action" => "cancel"}), do: {:ok, :cancel}
  defp elicitation_reply(_payload), do: {:error, :invalid_elicitation_response}

  defp read_only_artifact(command, context, operation) do
    with {:ok, repo_path, sessions_dir} <- paths(command, context),
         {:ok, storage_path} <- session_path(sessions_dir, command.session_id),
         requested_path when is_binary(requested_path) <- command.payload["outputPath"],
         :ok <- validate_protocol_replace(command.payload["replace"], context),
         {:ok, output_path} <- protocol_output_path(requested_path, repo_path, context),
         {:ok, ^output_path} <-
           apply(Sigma.Session.Log, operation, [
             storage_path,
             output_path,
             [replace: command.payload["replace"] == true]
           ]),
         {:ok, event} <-
           Envelope.event("session.snapshot", command.session_id, %{
             "artifact" => Atom.to_string(operation),
             "outputPath" => output_path
           }) do
      {:ok, event}
    else
      nil -> {:error, :missing_output_path}
      {:error, _reason} = error -> error
    end
  end

  defp status_event(session_id, agent) when is_pid(agent) do
    {:ok, event} =
      Envelope.event("session.snapshot", session_id, %{"turn" => agent_status(agent)})

    {:ok, event}
  end

  defp status_event(_session_id, _agent), do: {:error, :session_not_running}

  defp operation_opts(%Envelope{} = command) do
    operation_id = command.payload["operationId"] || command.id

    opts =
      if is_binary(operation_id) and operation_id != "",
        do: [operation_id: operation_id],
        else: []

    opts
    |> maybe_operation_opt(:expected_source_revision, command.payload["expectedSourceRevision"])
    |> maybe_operation_opt_present(
      :expected_source_leaf,
      command.payload,
      "expectedSourceLeaf"
    )
    |> maybe_operation_opt(:provider_id, command.payload["providerId"])
    |> maybe_operation_opt(:model_id, command.payload["modelId"])
  end

  defp maybe_operation_opt(opts, _key, nil), do: opts

  defp maybe_operation_opt(opts, key, value) when is_integer(value) or is_binary(value),
    do: Keyword.put(opts, key, value)

  defp maybe_operation_opt(opts, _key, _value), do: opts

  defp maybe_operation_opt_present(opts, key, payload, payload_key) do
    if Map.has_key?(payload, payload_key) do
      Keyword.put(opts, key, Map.get(payload, payload_key))
    else
      opts
    end
  end

  defp snapshot_event(session_id, snapshot, extra, capabilities) do
    payload =
      Map.merge(ProtocolEventMapper.snapshot_payload(snapshot, session_id, capabilities), extra)

    case Envelope.event("session.snapshot", session_id, payload) do
      {:ok, event} -> {:ok, event}
      {:error, _reason} = error -> error
    end
  end

  defp protocol_session_snapshot(repo_path, session_id, storage_path, context, capabilities) do
    with {:ok, snapshot} <-
           Runtime.session_snapshot(repo_path, session_id, storage_path,
             questions: "questions.v1" in capabilities,
             selected_journal: "provider_hosted.pages.v1" in capabilities
           ) do
      snapshot =
        if "session_titles.v1" in capabilities do
          case apply(Sigma.Session.Titles, :read, [Path.dirname(storage_path), session_id]) do
            {:ok, metadata} ->
              Map.put(snapshot, :session_title, apply(Sigma.Session.Titles, :public, [metadata]))

            {:error, :enoent} ->
              snapshot

            {:error, reason} ->
              throw({:session_title_read_failed, reason})
          end
        else
          snapshot
        end

      agent = Runtime.lookup(repo_path, session_id, :agent)

      if async_capable?(capabilities) and is_pid(agent) do
        with {:ok, async} <- async_snapshot(agent, context),
             {:ok, _payload} <- ProtocolEventMapper.async_interaction_payload(async, session_id) do
          {:ok, Map.put(snapshot, :async_interaction_snapshot, async)}
        end
      else
        {:ok, snapshot}
      end
    end
  end

  defp execute_async_command(
         agent,
         %Envelope{type: "async_interaction.reply", payload: payload},
         context
       ) do
    callback = context[:reply_async_interaction] || (&Sigma.Agent.reply_async_interaction/4)

    result = callback.(agent, payload["itemId"], payload["reply"], payload["expectedLeafId"])
    async_reply_ack(result, payload["itemId"])
  end

  defp execute_async_command(
         agent,
         %Envelope{type: "async_interaction.dismiss", payload: payload},
         context
       ) do
    callback = context[:dismiss_async_interaction] || (&Sigma.Agent.dismiss_async_interaction/3)

    with :ok <- callback.(agent, payload["itemId"], payload["expectedLeafId"]) do
      {:ok, %{"itemId" => payload["itemId"], "status" => "dismissed"}}
    end
  end

  defp async_reply_status(status)
       when status in [:saved, :dispatching, :admitted, :consumed, :delivery_unknown],
       do: {:ok, Atom.to_string(status)}

  defp async_reply_status(status)
       when status in ~w(saved dispatching admitted consumed delivery_unknown),
       do: {:ok, status}

  defp async_reply_status(_), do: {:error, :invalid_async_reply_acknowledgement}

  defp async_reply_ack({:ok, result}, item_id) when is_map(result) do
    with {:ok, status} <- async_reply_status(result[:status]),
         do: {:ok, %{"itemId" => item_id, "status" => status}}
  end

  defp async_reply_ack({:error, {:async_reply_accepted, receipt, reason}}, item_id) do
    with {:ok, acknowledgement} <- async_reply_ack({:ok, receipt}, item_id),
         do: {:error, {:async_reply_accepted, acknowledgement, reason}}
  end

  defp async_reply_ack({:error, _} = error, _item_id), do: error
  defp async_reply_ack(_, _), do: {:error, :invalid_async_reply_acknowledgement}

  defp async_acceptance_error(command, acknowledgement, reason) do
    event = error_event(command, reason)

    event = %{
      event
      | payload: %{"acknowledgement" => acknowledgement, "snapshotRequired" => true},
        error: %{
          event.error
          | message:
              "The reply was accepted for dispatch, but its admission receipt could not be saved."
        }
    }

    with {:ok, _encoded} <- encode_async_event(event), do: {:error, event}
  end

  defp async_snapshot(agent, context) do
    callback = context[:async_interaction_snapshot] || (&Sigma.Agent.async_interaction_snapshot/1)
    callback.(agent)
  end

  defp async_capable?(capabilities),
    do: Enum.any?(~w(async_interactions.v1 async_interactions.pages.v1), &(&1 in capabilities))

  defp async_response(snapshot, session_id, capabilities) do
    if "async_interactions.pages.v1" in capabilities do
      with {:ok, descriptor} <- AsyncInteractionPages.descriptor(snapshot, session_id),
           do: {:ok, "async_interactions.changed", %{"inbox" => descriptor}}
    else
      with {:ok, payload} <- ProtocolEventMapper.async_interaction_payload(snapshot, session_id),
           do: {:ok, "async_interactions.updated", payload}
    end
  end

  # The mutation already returned a durable receipt. A later read/encoding
  # failure must not make that acceptance disappear from the client response.
  defp async_ack_response(command, agent, context, capabilities, acknowledgement) do
    result =
      try do
        with {:ok, snapshot} <- async_snapshot(agent, context),
             {:ok, type, payload} <- async_response(snapshot, command.session_id, capabilities),
             {:ok, event} <-
               Envelope.event(
                 type,
                 command.session_id,
                 Map.put(payload, "acknowledgement", acknowledgement)
               ),
             {:ok, _encoded} <- encode_async_event(event) do
          {:ok, event}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_async_snapshot}
        end
      rescue
        exception -> {:error, {:snapshot_refresh_exception, exception.__struct__}}
      catch
        kind, _reason -> {:error, {:snapshot_refresh_failure, kind}}
      end

    case result do
      {:ok, _} = success ->
        success

      {:error, reason} ->
        event = error_event(command, reason)

        event = %{
          event
          | payload: %{"acknowledgement" => acknowledgement, "snapshotRequired" => true},
            error: %{
              event.error
              | message: "The interaction was accepted, but its updated snapshot is unavailable."
            }
        }

        with {:ok, _encoded} <- encode_async_event(event), do: {:error, event}
    end
  end

  defp encode_async_event(%Envelope{payload: payload} = event) do
    if Map.has_key?(payload, "asyncInteractionError") do
      {:error, :async_payload_rejected}
    else
      case ProtocolEventMapper.encode_hosted_event(event) do
        {:error, :payload_too_large} ->
          if event.type in ~w(async_interactions.updated async_interaction.reply async_interaction.dismiss) or
               Map.has_key?(payload, "asyncInteractions"),
             do: {:error, :async_payload_too_large},
             else: {:error, :payload_too_large}

        result ->
          result
      end
    end
  end

  defp status_snapshot(command, context, repo_path, storage_path) do
    case command.payload["subscriptionId"] do
      subscription_id when is_binary(subscription_id) and subscription_id != "" ->
        sink = context[:subscriber] || self()

        with true <- is_pid(sink) do
          ProtocolSubscription.snapshot(
            subscription_id,
            sink,
            fn ->
              protocol_session_snapshot(
                repo_path,
                command.session_id,
                storage_path,
                context,
                requested_capabilities(command)
              )
            end,
            fn cursor, turn_snapshot, snapshot ->
              runtime_status = Runtime.session_status(repo_path, command.session_id)
              turn = public_turn_snapshot(turn_snapshot, requested_capabilities(command))

              with {:ok, event} <-
                     snapshot_event(
                       command.session_id,
                       snapshot,
                       %{
                         "subscriptionId" => subscription_id,
                         "cursor" => cursor,
                         "watermark" => cursor,
                         "runtime" => public_runtime_status(runtime_status),
                         "turn" => turn,
                         "metrics" =>
                           ProtocolEventMapper.metrics_snapshot(
                             snapshot.metrics,
                             command.session_id
                           ),
                         "runtimeSnapshot" =>
                           runtime_snapshot(runtime_status, turn_snapshot, snapshot, cursor)
                       },
                       requested_capabilities(command)
                     ),
                   {:ok, _encoded} <- encode_async_event(event) do
                {:ok, event}
              end
            end,
            %{
              session_id: command.session_id,
              agent: Runtime.lookup(repo_path, command.session_id, :agent),
              capabilities: requested_capabilities(command)
            }
          )
        else
          false -> {:error, :subscriber_required}
        end

      _subscription_id ->
        with {:ok, snapshot} <-
               protocol_session_snapshot(
                 repo_path,
                 command.session_id,
                 storage_path,
                 context,
                 requested_capabilities(command)
               ) do
          runtime_status = Runtime.session_status(repo_path, command.session_id)
          turn = agent_status(repo_path, command.session_id, requested_capabilities(command))

          snapshot_event(
            command.session_id,
            snapshot,
            %{
              "runtime" => public_runtime_status(runtime_status),
              "turn" => turn,
              "runtimeSnapshot" => runtime_snapshot(runtime_status, turn, snapshot)
            },
            requested_capabilities(command)
          )
        end
    end
  end

  @max_history_limit 200
  # Leaves room for the rest of the snapshot inside the 64 KiB Protocol V1 envelope.
  @default_history_bytes 32_768

  defp history_limit(payload) do
    case Map.fetch(payload, "history") do
      :error ->
        {:ok, nil}

      {:ok, %{"limit" => limit}} when is_integer(limit) and limit in 1..@max_history_limit ->
        {:ok, limit}

      {:ok, _invalid} ->
        {:error, :invalid_history_limit}
    end
  end

  defp with_history(event, nil, _command, _context, _repo_path, _storage_path), do: {:ok, event}

  # History is a read-only projection of the persisted snapshot; it never
  # touches the running Agent or replays anything.
  defp with_history(event, limit, command, context, repo_path, storage_path) do
    with {:ok, snapshot} <- Runtime.session_snapshot(repo_path, command.session_id, storage_path) do
      max_bytes = context[:history_max_bytes] || @default_history_bytes

      {history, truncated?} =
        ProtocolEventMapper.history(snapshot.messages,
          limit: limit,
          max_bytes: max_bytes,
          capabilities: requested_capabilities(command)
        )

      payload =
        Map.merge(event.payload, %{"history" => history, "historyTruncated" => truncated?})

      fit_history_event(%{event | payload: payload}, context[:history_max_bytes])
    end
  end

  # A trusted host that supplies its own byte budget (e.g. a transport with a
  # larger frame) is not held to the Protocol V1 codec bound.
  defp fit_history_event(event, max_bytes) when is_integer(max_bytes), do: {:ok, event}

  defp fit_history_event(%Envelope{payload: %{"history" => history}} = event, nil) do
    case Codec.encode(event) do
      {:ok, _encoded} ->
        {:ok, event}

      {:error, _reason} when history != [] ->
        dropped = Enum.drop(history, max(div(length(history), 2), 1))
        payload = Map.merge(event.payload, %{"history" => dropped, "historyTruncated" => true})
        fit_history_event(%{event | payload: payload}, nil)

      {:error, _reason} = error ->
        error
    end
  end

  defp requested_capabilities(command), do: command.payload["requiredCapabilities"] || []

  defp memory_response(%Envelope{type: "memory.status"} = command, storage_path) do
    Envelope.event(
      "memory.status.result",
      command.session_id,
      apply(Sigma.Agent.Memory, :status, [storage_path])
    )
  end

  defp memory_response(%Envelope{type: "memory.read"} = command, _storage_path) do
    with {:ok, summary} <- apply(Sigma.Agent.Memory, :read, []) do
      Envelope.event("memory.summary", command.session_id, %{"summary" => summary})
    end
  end

  defp memory_response(%Envelope{type: "memory.mode.set"} = command, storage_path) do
    mode = command.payload["mode"]

    with :ok <- apply(Sigma.Agent.Memory, :set_mode, [storage_path, mode]) do
      Envelope.event("memory.mode.changed", command.session_id, %{
        "mode" => mode,
        "status" => "updated"
      })
    end
  end

  defp memory_response(%Envelope{type: "memory.reset"} = command, _storage_path) do
    with :ok <- apply(Sigma.Agent.Memory, :reset, [command.payload["confirm"]]) do
      Envelope.event("memory.reset.complete", command.session_id, %{
        "scope" => "local",
        "status" => "reset"
      })
    end
  end

  defp validate_capabilities(%Envelope{payload: payload}) do
    case negotiate_capabilities(payload) do
      {:ok, _capabilities} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp negotiate_capabilities(%Envelope{payload: payload}), do: negotiate_capabilities(payload)

  defp negotiate_capabilities(payload) do
    case payload["requiredCapabilities"] do
      nil ->
        {:ok, []}

      capabilities when is_list(capabilities) ->
        if Enum.all?(capabilities, &(is_binary(&1) and &1 != "")) do
          capabilities = Enum.uniq(capabilities)
          missing = capabilities -- Envelope.capabilities()

          cond do
            missing != [] ->
              {:error,
               {:unsupported_capabilities,
                %{missing: missing, supported: Envelope.capabilities()}}}

            "async_interactions.v1" in capabilities and
                "async_interactions.pages.v1" in capabilities ->
              {:error, :incompatible_protocol_capabilities}

            "async_interactions.uploads.v1" in capabilities and
                "async_interactions.pages.v1" not in capabilities ->
              {:error, :incompatible_protocol_capabilities}

            "provider_hosted.v1" in capabilities and
                "provider_hosted.pages.v1" in capabilities ->
              {:error, :incompatible_protocol_capabilities}

            true ->
              {:ok, capabilities}
          end
        else
          {:error, :invalid_protocol_capabilities}
        end

      _capabilities ->
        {:error, :invalid_protocol_capabilities}
    end
  end

  defp running_agent(command, context) do
    with {:ok, repo_path, _sessions_dir} <- paths(command, context),
         agent when is_pid(agent) <- Runtime.lookup(repo_path, command.session_id, :agent) do
      {:ok, agent}
    else
      nil -> {:error, :session_not_running}
      {:error, _reason} = error -> error
    end
  end

  defp paths(command, context) do
    repo_path = context[:repo_path] || command.payload["repoPath"]
    sessions_dir = context[:sessions_dir] || command.payload["sessionsDir"]

    if is_binary(repo_path) and is_binary(sessions_dir) do
      {:ok, Path.expand(repo_path), Path.expand(sessions_dir)}
    else
      {:error, :session_paths_required}
    end
  end

  defp session_path(sessions_dir, session_id) do
    apply(Sigma.Session.SessionFiles, :jsonl_path, [sessions_dir, session_id])
  end

  defp initial_model_opts(%{"providerId" => provider_id, "modelId" => model_id})
       when is_binary(provider_id) and is_binary(model_id),
       do: [model: {provider_id, model_id}]

  defp initial_model_opts(_payload), do: []

  defp create_snapshot(payload, cwd) do
    %{
      cwd: cwd,
      provider_id: payload["providerId"],
      model_id: payload["modelId"],
      messages: [],
      context_messages: [],
      context_window: nil,
      mcp_server_ids: []
    }
  end

  defp rollback_failed_create(sessions_dir, session_id, error) do
    case apply(Sigma.Session.SessionFiles, :delete, [sessions_dir, session_id]) do
      :ok -> error
      cleanup_error -> {:error, {:session_create_rollback_failed, error, cleanup_error}}
    end
  end

  defp create_cwd(cwd, _repo_path, %{allow_external_cwd: true}) when is_binary(cwd),
    do: {:ok, Path.expand(cwd)}

  defp create_cwd(cwd, repo_path, _context) when is_binary(cwd) do
    case Sigma.Coding.Utils.PathUtils.safe_resolve(cwd, repo_path) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, _reason} -> {:error, :cwd_outside_repository}
    end
  end

  defp create_cwd(_cwd, _repo_path, _context), do: {:error, :invalid_cwd}

  defp validate_protocol_replace(true, %{allow_artifact_replace: true}), do: :ok
  defp validate_protocol_replace(true, _context), do: {:error, :artifact_replace_not_allowed}
  defp validate_protocol_replace(_replace, _context), do: :ok

  defp protocol_output_path(requested_path, repo_path, context) do
    root = Path.expand(context[:artifact_root] || repo_path)

    case Sigma.Coding.Utils.PathUtils.safe_resolve(requested_path, root) do
      {:ok, output_path} -> {:ok, output_path}
      {:error, _reason} -> {:error, :artifact_path_outside_root}
    end
  end

  defp require_session_header(%{header: header}) when is_map(header), do: :ok
  defp require_session_header(_snapshot), do: {:error, :missing_session_header}

  defp agent_status(repo_path, session_id, capabilities) do
    case Runtime.lookup(repo_path, session_id, :agent) do
      agent when is_pid(agent) -> agent_status(agent, capabilities)
      nil -> %{"phase" => "stopped"}
    end
  end

  defp agent_status(agent, capabilities \\ []),
    do: public_turn_snapshot(Sigma.Agent.status(agent), capabilities)

  defp public_turn_snapshot(status, capabilities) do
    turn = %{
      "phase" => Atom.to_string(status.phase),
      "turnId" => status.turn_id,
      "currentRequestId" => status.current_request_id,
      "contextSnapshot" => ProtocolEventMapper.public_value(status.context_snapshot),
      "contextPolicy" => ProtocolEventMapper.public_value(status.context_policy),
      "steeringQueueCount" => status.steering_queue_count,
      "followUpQueueCount" => status.follow_up_queue_count
    }

    if "prompt_queue.v1" in capabilities do
      Map.merge(turn, %{
        "followUpQueuePaused" => status.follow_up_queue_paused,
        "followUpQueueRevision" => status.follow_up_queue_revision
      })
    else
      turn
    end
  end

  defp public_runtime_status(status) do
    %{
      "status" => status |> Map.get(:status, :unknown) |> to_string(),
      "messageCount" => Map.get(status, :message_count),
      "eventCount" => Map.get(status, :event_count)
    }
  end

  defp public_atom(value, _default) when is_binary(value), do: value
  defp public_atom(value, _default) when is_atom(value), do: Atom.to_string(value)
  defp public_atom(_value, default), do: default

  defp runtime_metrics(nil, _turn_status), do: nil

  defp runtime_metrics(metrics, turn_status) do
    projection = ProtocolEventMapper.public_value(metrics)

    request_id =
      Map.get(turn_status, :current_request_id) || Map.get(turn_status, "currentRequestId")

    if is_binary(request_id) and request_id != "" do
      Map.put(projection, "activeRequest", %{
        "requestId" => request_id,
        "status" => "running"
      })
    else
      projection
    end
  end

  defp error_event(command, reason) do
    error = ProtocolEventMapper.public_error(reason)
    turn_id = if is_struct(command, Envelope), do: command.turn_id, else: nil
    session_id = if is_struct(command, Envelope), do: command.session_id, else: "unknown"

    {:ok, event} =
      Envelope.event("session.error", session_id, %{}, turn_id: turn_id, error: error)

    event
  end
end
