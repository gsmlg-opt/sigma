defmodule Sigma.Web.SessionLive do
  use Sigma.Web, :live_view

  alias Sigma.Ai.ReasoningEffort
  alias Sigma.Agent.{CodeReview, MemoryCitations, PluginInventory, SessionContext, ToolCallIndex}
  alias Sigma.Agent.Backplane.{PlanProjection, PluginSkills, TurnDiffStore}
  alias Sigma.Coding.GitWorkspace
  alias Sigma.Session.ConfigManager
  alias Sigma.Session.ConfigEvents
  alias Sigma.Session.Models
  alias Sigma.Session.RepoManager
  alias Sigma.Session.SessionFiles
  alias Sigma.Session.SkillExpander
  alias Sigma.Session.Skills
  alias Sigma.Session.Skills.Facade
  alias Sigma.Web.ImageAttachments
  alias Sigma.Web.Session.TerminalBinding
  alias Sigma.Web.SessionCommandComponents
  alias Sigma.Web.SessionComposerEffort
  alias Sigma.Web.SessionDiffComponents
  alias Sigma.Web.SessionObservability
  alias Sigma.Web.SessionPlan
  alias Sigma.Web.SessionReviewComponents
  alias Sigma.Web.SessionSubagents
  alias Sigma.Web.SessionTerminalComponents
  alias Phoenix.LiveView.AsyncResult

  @fork_id_attempts 5
  @steering_notice "Prompt queued as steering input."
  @follow_up_notice "Prompt queued as follow-up."
  # Agent startup initializes MCP clients serially; allow that bounded startup
  # window to finish before treating the session as unavailable.
  @session_start_timeout_ms 120_000

  @impl true
  def mount(%{"id" => session_id, "repository" => encoded_repository}, _session, socket) do
    case fetch_registered_repo(encoded_repository) do
      {:ok, workdir, _repo} ->
        mount_registered_session(session_id, encoded_repository, workdir, socket)

      {:error, :unknown_repository} ->
        {:ok, redirect_unknown_repository(socket)}
    end
  end

  defp mount_registered_session(session_id, encoded_repository, workdir, socket) do
    sessions_dir = get_sessions_dir(workdir)

    with {:ok, storage_path} <- SessionFiles.jsonl_path(sessions_dir, session_id),
         {:ok, meta_path} <- SessionFiles.meta_path(sessions_dir, session_id) do
      mount_valid_session(
        session_id,
        encoded_repository,
        workdir,
        sessions_dir,
        storage_path,
        meta_path,
        socket
      )
    else
      {:error, :invalid_session_id} ->
        {:ok, redirect_invalid_session(socket, encoded_repository)}
    end
  end

  defp mount_valid_session(
         session_id,
         encoded_repository,
         workdir,
         sessions_dir,
         storage_path,
         meta_path,
         socket
       ) do
    repo_key = ConfigManager.repository_key(workdir)
    log_session_id = Sigma.Logs.session_key(repo_key, session_id)

    if connected?(socket) do
      Sigma.Session.Titles.subscribe(sessions_dir)
      ConfigEvents.subscribe()
      ConfigEvents.subscribe_memory(storage_path)
      Phoenix.PubSub.subscribe(Sigma.Web.PubSub, logs_topic(repo_key, session_id))
      Phoenix.PubSub.subscribe(Sigma.Web.PubSub, review_topic(repo_key, session_id))
      Sigma.Logs.start_session(log_session_id)
    end

    socket =
      socket
      |> assign_session_defaults(
        session_id,
        encoded_repository,
        workdir,
        sessions_dir,
        meta_path,
        log_session_id
      )
      |> assign(:storage_path, storage_path)
      |> assign(:memory_mode, Sigma.Agent.Memory.mode(storage_path))
      |> load_saved_reviews()
      |> load_persisted_history()
      |> mount_chat_history()
      |> start_async(:session_load, fn ->
        load_session_data(
          session_id,
          workdir,
          sessions_dir,
          storage_path,
          meta_path,
          repo_key,
          log_session_id
        )
      end)
      |> start_async(:plugin_slash_skills, fn ->
        PluginInventory.skills(workdir).skills |> Enum.filter(& &1.enabled?)
      end)

    {:ok, socket}
  end

  defp load_session_data(
         session_id,
         workdir,
         sessions_dir,
         storage_path,
         meta_path,
         repo_key,
         log_session_id
       ) do
    with {:ok, snapshot} <-
           Sigma.Agent.Runtime.session_snapshot(workdir, session_id, storage_path) do
      load_session_data(
        snapshot,
        session_id,
        workdir,
        sessions_dir,
        storage_path,
        meta_path,
        repo_key,
        log_session_id
      )
    end
  end

  defp load_session_data(
         snapshot,
         session_id,
         workdir,
         sessions_dir,
         storage_path,
         meta_path,
         repo_key,
         log_session_id,
         selected_config \\ nil
       ) do
    session_meta = read_session_meta(meta_path)

    context_limit =
      case Sigma.Agent.ContextPolicy.parse_context_limit(session_meta["context_limit"]) do
        {:ok, limit} -> limit
        _ -> Sigma.Agent.ContextPolicy.default_context_limit()
      end

    effective_cwd = Map.get(session_meta, "cwd", workdir)
    session_branch = Map.get(session_meta, "branch")
    project_mcp_server_ids = RepoManager.mcp_server_ids(workdir)
    mcp_server_ids = Map.get(session_meta, "mcp_server_ids", project_mcp_server_ids)

    system_config = ConfigManager.get_config()

    config =
      selected_config || Application.get_env(:sigma_web, :test_provider_config) ||
        session_provider_config(snapshot, session_meta)

    global_agents = Map.get(system_config, "system_prompt")

    worktree_context =
      if effective_cwd != workdir and session_branch do
        "# Worktree Context\nYou are working in a git worktree for branch `#{session_branch}` at `#{effective_cwd}`. The project root is at `#{workdir}`."
      end

    mcp_servers = ConfigManager.mcp_servers_for(mcp_server_ids)
    context_discovery = Sigma.Session.ContextFiles.discover(nil, effective_cwd)

    session_context =
      SessionContext.new(
        skills: session_skills_context(effective_cwd),
        agents_context: [
          global_agents,
          {"Worktree Context", worktree_context},
          context_discovery.content
        ],
        current_date: Date.utc_today()
      )

    case resolve_provider(config) do
      {:error, :model_unavailable} ->
        load_unavailable_model(
          snapshot,
          session_id,
          workdir,
          sessions_dir,
          storage_path,
          context_limit,
          effective_cwd,
          mcp_server_ids,
          system_config,
          context_discovery
        )

      {:error, reason} ->
        {:error, {:provider_config, reason}}

      {:ok, {provider_mod, model_id, provider_id, provider_options}} ->
        selected_agent_model = agent_model(config, provider_id, model_id)

        provider_options =
          ReasoningEffort.options(
            provider_mod,
            selected_agent_model,
            snapshot.reasoning_level,
            provider_options
          )

        initial_messages = snapshot.messages
        resume_source = session_resume_source(snapshot, session_meta)

        terminal_capability = TerminalBinding.capability()

        with {:ok, runtime_session} <-
               Sigma.Agent.Runtime.get_session(workdir, session_id,
                 model: selected_agent_model,
                 context_limit: context_limit,
                 provider: provider_mod,
                 options: provider_options,
                 system_prompt: nil,
                 session_context: session_context,
                 on_event: session_event_handler(repo_key, session_id),
                 permission_config: ConfigManager.get_permissions(),
                 tools: [],
                 native_tools: true,
                 mcp_servers: mcp_servers,
                 messages: initial_messages,
                 context_messages: snapshot.context_messages,
                 context_window: snapshot.context_window,
                 resume_source: resume_source,
                 cwd: effective_cwd,
                 transcript_path: storage_path,
                 log_session_id: log_session_id,
                 terminal_backend: TerminalBinding.runtime_backend(terminal_capability)
               ),
             {:ok, sessions} <- Sigma.Session.Log.list_session_summaries(sessions_dir),
             {:ok, native_plan} <- load_native_plan(workdir, session_id) do
          agent = runtime_session.agent
          runtime_status = Sigma.Agent.Runtime.session_status(workdir, session_id)

          agent_status =
            ensure_agent_context_limit(agent, load_agent_status(agent), context_limit)

          pending_user_questions = load_pending_user_questions(agent)
          model_options = model_options(system_config, provider_id)
          current_model_value = model_option_value(provider_id, model_id)

          transcript =
            snapshot |> live_display_messages(agent) |> transcript_data()

          session_metrics_state = ensure_metrics_session(snapshot.metrics, session_id)
          session_metrics = Sigma.Session.Metrics.snapshot(session_metrics_state)
          context_snapshot = agent_status.context_snapshot
          context_policy = agent_status.context_policy
          branch_summaries = load_branch_summaries(snapshot, storage_path)

          {:ok,
           %{
             active_provider_id: provider_id,
             agent: agent,
             turn_id: agent_status.turn_id,
             context_snapshot: context_snapshot,
             current_request_id: agent_status.current_request_id,
             provider_retry: agent_status[:provider_retry],
             context_token_count: context_display_tokens(context_snapshot),
             context_window: context_policy[:context_window],
             context_limit: context_policy[:context_limit] || context_limit,
             session_metrics: session_metrics,
             session_metrics_state: session_metrics_state,
             context_policy: context_policy,
             branch_summaries: branch_summaries,
             parent_session_id: snapshot.parent_session_id,
             runtime_status:
               runtime_phase(
                 agent_status.phase,
                 session_process_runtime_status(runtime_status.status)
               ),
             current_model: model_id,
             current_model_value: current_model_value,
             effort_setting:
               SessionComposerEffort.setting(
                 provider_mod,
                 selected_agent_model,
                 agent_status.reasoning_effort
               ),
             context_diagnostics: context_discovery.diagnostics,
             context_trace: context_discovery.trace,
             effective_cwd: effective_cwd,
             mcp_server_ids: mcp_server_ids,
             model_options: model_options,
             subagents: snapshot.subagents,
             native_plan: native_plan,
             subagents_available: snapshot.subagents_available,
             subagents_recovery_error: Map.get(snapshot, :subagents_recovery_error),
             pending_user_questions: pending_user_questions,
             pending_mcp_elicitations: load_pending_mcp_elicitations(agent),
             sessions: sessions,
             transcript: transcript,
             terminal_capability: terminal_capability
           }}
        else
          {:error, reason} -> {:error, goal_recovery_error(reason, storage_path)}
          reason -> {:error, reason}
        end
    end
  end

  defp load_unavailable_model(
         snapshot,
         session_id,
         workdir,
         sessions_dir,
         storage_path,
         context_limit,
         effective_cwd,
         mcp_server_ids,
         system_config,
         context_discovery
       ) do
    agent = Sigma.Agent.Runtime.lookup(workdir, session_id, :agent)

    status =
      if is_pid(agent),
        do: load_agent_status(agent),
        else: %{
          phase: :idle,
          turn_id: nil,
          current_request_id: nil,
          context_snapshot: nil,
          context_policy: %{context_limit: context_limit}
        }

    with {:ok, sessions} <- Sigma.Session.Log.list_session_summaries(sessions_dir) do
      metrics = ensure_metrics_session(snapshot.metrics, session_id)
      context_policy = status.context_policy

      {:ok,
       %{
         active_provider_id: snapshot.provider_id,
         agent: agent,
         turn_id: status.turn_id,
         context_snapshot: status.context_snapshot,
         current_request_id: status.current_request_id,
         provider_retry: status[:provider_retry],
         context_token_count: context_display_tokens(status.context_snapshot),
         context_window: context_policy[:context_window],
         context_limit: context_policy[:context_limit] || context_limit,
         session_metrics: Sigma.Session.Metrics.snapshot(metrics),
         session_metrics_state: metrics,
         context_policy: context_policy,
         branch_summaries: load_branch_summaries(snapshot, storage_path),
         parent_session_id: snapshot.parent_session_id,
         runtime_status: status.phase,
         current_model: snapshot.model_id,
         current_model_value: model_option_value(snapshot.provider_id, snapshot.model_id),
         effort_setting: nil,
         context_diagnostics: context_discovery.diagnostics,
         context_trace: context_discovery.trace,
         effective_cwd: effective_cwd,
         mcp_server_ids: mcp_server_ids,
         model_options: model_options(system_config, snapshot.provider_id),
         subagents: snapshot.subagents,
         native_plan: PlanProjection.latest(snapshot.messages),
         subagents_available: snapshot.subagents_available,
         subagents_recovery_error: Map.get(snapshot, :subagents_recovery_error),
         pending_user_questions: load_pending_user_questions(agent),
         pending_mcp_elicitations: load_pending_mcp_elicitations(agent),
         sessions: sessions,
         transcript: transcript_data(display_messages(snapshot)),
         terminal_capability:
           if(is_pid(agent),
             do: TerminalBinding.capability(),
             else: %{status: :unavailable, reason: :model_unavailable, details: %{}}
           )
       }}
    end
  end

  @impl true
  def handle_async(:session_load, {:ok, {:ok, session_data}}, socket) do
    {:noreply, apply_loaded_session(socket, session_data)}
  end

  def handle_async(:session_load, {:ok, {:error, {:provider_config, :model_unavailable}}}, socket) do
    {:noreply,
     socket
     |> assign(:session_load, AsyncResult.failed(socket.assigns.session_load, :model_unavailable))
     |> assign(:model_unavailable, true)
     |> initialize_chat()
     |> put_flash(:error, "Model unavailable. Restore this session's model in Models settings.")}
  end

  def handle_async(:session_load, {:ok, {:error, {:provider_config, reason}}}, socket) do
    {:noreply,
     socket
     |> assign(:session_load, AsyncResult.failed(socket.assigns.session_load, reason))
     |> put_flash(:error, reason)
     |> push_navigate(to: ~p"/settings")}
  end

  def handle_async(:session_load, {:ok, {:error, {:goal_recovery, path, runs}}}, socket) do
    {:noreply,
     socket
     |> assign(:session_load, AsyncResult.failed(socket.assigns.session_load, :goal_recovery))
     |> assign(:goal_recovery, %{path: path, runs: runs})}
  end

  def handle_async(:session_load, {:ok, {:error, reason}}, socket) do
    {:noreply, load_failed_session(socket, reason)}
  end

  def handle_async(:session_load, {:exit, reason}, socket) do
    {:noreply, load_failed_session(socket, {:exit, reason})}
  end

  def handle_async(:plugin_slash_skills, {:ok, skills}, socket) when is_list(skills) do
    {:noreply,
     socket
     |> assign(:plugin_slash_skills, skills)
     |> refresh_chat_commands()}
  end

  def handle_async(:plugin_slash_skills, _other, socket), do: {:noreply, socket}

  def handle_async(:manual_compaction, {:ok, {:ok, _result}}, socket) do
    {:noreply,
     socket
     |> assign(pending_compaction: false, runtime_status: :idle)
     |> refresh_continue_button()
     |> put_flash(:info, "Context compacted.")}
  end

  def handle_async(:manual_compaction, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(pending_compaction: false, runtime_status: :idle)
     |> refresh_continue_button()
     |> put_flash(:error, compact_error_message(reason))}
  end

  def handle_async(:manual_compaction, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(pending_compaction: false, runtime_status: :idle)
     |> refresh_continue_button()
     |> put_flash(:error, "Compaction failed: #{inspect(reason)}")}
  end

  def handle_async(
        :agent_status,
        {:ok, %{turn_id: id}},
        %{assigns: %{turn_in_flight: running, turn_id: current, runtime_status: phase}} = socket
      )
      when is_binary(current) and id != current and
             (running or phase in [:completed, :failed, :cancelled]),
      do: {:noreply, socket}

  def handle_async(:agent_status, {:ok, %{phase: phase} = status}, socket) do
    phase =
      cond do
        socket.assigns.runtime_status in [:completed, :failed, :cancelled] and
            socket.assigns.turn_id == status[:turn_id] ->
          socket.assigns.runtime_status

        active_runtime_phase?(socket.assigns.runtime_status) and
            not active_runtime_phase?(phase) ->
          socket.assigns.runtime_status

        true ->
          phase
      end

    {:noreply, socket |> apply_agent_status(%{status | phase: phase}) |> queue_chat_state()}
  end

  def handle_async(:agent_status, _result, socket), do: {:noreply, socket}

  # The action receipt acknowledges the click. The Agent publishes the actual
  # turn state, which may already be terminal when the admission task returns.
  def handle_async(:continue_session, result, socket) do
    socket = socket |> assign(:pending_continue, false) |> queue_chat_state()

    case result do
      {:ok, {:accepted, _}} ->
        {:noreply, socket}

      {:ok, {:rejected, _} = admission} ->
        {:rejected, socket} = prompt_admission(socket, admission)
        {:noreply, socket}

      {:ok, admission} ->
        {:accepted, _status, socket} = prompt_admission(socket, admission)
        {:noreply, socket}

      {:exit, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not confirm continuation. Check the session before trying again."
         )}
    end
  end

  def handle_async(:retry_branches, {:ok, {:ok, branches}}, socket),
    do: {:noreply, assign(socket, :branch_summaries, branches)}

  def handle_async(:retry_branches, _result, socket), do: {:noreply, socket}

  def handle_async(:workspace_diff_summary, {:ok, {:ok, summary}}, socket) do
    selected = reconcile_selected_diff_file(socket.assigns.diff_selected_file, summary)

    socket =
      socket
      |> assign(:diff_summary, summary)
      |> assign(:diff_summary_loading, false)
      |> assign(:diff_selected_file, selected)
      |> maybe_clear_diff_patch(selected)

    socket =
      if socket.assigns.diff_drawer_open and is_map(selected) and
           not socket.assigns.diff_patch_loading do
        load_workspace_diff_patch(socket, selected)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_async(:workspace_diff_summary, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:diff_summary_loading, false)
     |> assign(:diff_summary, %{
       status: :error,
       cwd: socket.assigns.effective_cwd,
       repo_root: nil,
       branch: nil,
       head_sha: nil,
       empty_repo: false,
       is_worktree: false,
       staged: [],
       unstaged: [],
       untracked: [],
       counts: %{staged: 0, unstaged: 0, untracked: 0, total_entries: 0, unique_files: 0},
       total_additions: 0,
       total_deletions: 0,
       truncated_files: false,
       omitted_files: 0,
       fingerprint: nil,
       error: "Workspace diff check crashed: #{inspect(reason)}"
     })}
  end

  def handle_async(:workspace_diff_summary, _other, socket),
    do: {:noreply, assign(socket, :diff_summary_loading, false)}

  def handle_async(:workspace_diff_patch, {:ok, {seq, {:ok, patch}}}, socket) do
    if seq == socket.assigns.diff_request_seq do
      {:noreply, socket |> assign(:diff_patch, patch) |> assign(:diff_patch_loading, false)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:workspace_diff_patch, {:exit, reason}, socket) do
    selected = socket.assigns.diff_selected_file

    patch =
      if selected do
        %{
          status: :error,
          scope: selected.scope,
          path: selected.path,
          old_path: selected[:old_path],
          patch: "",
          lines: [],
          additions: 0,
          deletions: 0,
          truncated: false,
          binary: false,
          large: false,
          byte_size: nil,
          message: "Patch loading failed: #{inspect(reason)}"
        }
      end

    {:noreply, socket |> assign(:diff_patch, patch) |> assign(:diff_patch_loading, false)}
  end

  def handle_async(:workspace_diff_patch, _other, socket),
    do: {:noreply, assign(socket, :diff_patch_loading, false)}

  def handle_async(:review_branches, {:ok, {:ok, branches}}, socket),
    do: {:noreply, assign(socket, :review_branches, branches)}

  def handle_async(:review_branches, _other, socket), do: {:noreply, socket}

  defp load_failed_session(socket, reason) do
    socket
    |> assign(:session_load, AsyncResult.failed(socket.assigns.session_load, reason))
    |> assign(runtime_status: :failed, session_ready: false, turn_in_flight: false, agent: nil)
    |> put_flash(:error, "Could not load session: #{format_load_error(reason)}")
    |> load_persisted_history()
    |> initialize_chat()
  end

  # Readable history is available before Runtime attachment and remains available
  # when recovery fails. Admission stays gated by the independent Runtime load.
  defp load_persisted_history(socket) do
    case Sigma.Session.Log.snapshot(socket.assigns.storage_path) do
      {:ok, snapshot} ->
        sessions =
          case Sigma.Session.Log.list_session_summaries(socket.assigns.sessions_dir) do
            {:ok, sessions} -> sessions
            {:error, _} -> []
          end

        metrics = ensure_metrics_session(snapshot.metrics, socket.assigns.session_id)

        socket
        |> assign(transcript_data(display_messages(snapshot)))
        |> assign(
          sessions: sessions,
          active_provider_id: snapshot.provider_id,
          current_model: snapshot.model_id,
          current_model_value: model_option_value(snapshot.provider_id, snapshot.model_id),
          session_metrics_state: metrics,
          session_metrics: Sigma.Session.Metrics.snapshot(metrics),
          parent_session_id: snapshot.parent_session_id
        )
        |> assign_history_preview()

      {:error, _} ->
        socket
    end
  end

  defp mount_chat_history(socket) do
    # The React hook reads data-chat on mount. Pushing the same initial
    # snapshot would send every recorded tool result twice on connection.
    if connected?(socket),
      do: assign(socket, :chat_initial, chat_snapshot(socket, chat_metadata(socket))),
      else: socket
  end

  defp assign_history_preview(socket) do
    preview =
      socket.assigns.chat_order
      |> Enum.map(&socket.assigns.display_messages[&1])
      |> Enum.reject(&hidden_chat_message?/1)
      |> Enum.take(-12)
      |> Enum.map(fn message ->
        turn_status =
          get_in(socket.assigns.session_metrics, [:turns, message_turn_id(message), :status])

        tools =
          for %{type: :tool_call, id: id, name: name} = block <- List.wrap(message.content) do
            key = ToolCallIndex.key(message, id)
            {status, _} = tool_presentation(block, socket.assigns.tool_results[key], turn_status)
            %{name: name, status: if(status == "pending", do: "result unconfirmed", else: status)}
          end

        %{
          id: message.id,
          author: message_author(message.role),
          text: String.slice(user_content(message.content), 0, 2000),
          tools: Enum.take(tools, 8)
        }
      end)

    assign(socket, :history_preview, preview)
  end

  defp apply_loaded_session(socket, session_data, chat_metadata \\ nil) do
    agent = session_data.agent
    status = if is_pid(agent), do: Sigma.Agent.subscribe_snapshot(agent), else: %{}
    # The subscription snapshot and subsequent events share the Agent's ordering.
    # The async session load can already be one turn behind at this point.
    if not socket.assigns.session_ready do
      :ok =
        Phoenix.PubSub.subscribe(
          Sigma.Web.PubSub,
          session_topic(
            ConfigManager.repository_key(socket.assigns.workdir),
            socket.assigns.session_id
          )
        )
    end

    session_data =
      refresh_loaded_transcript(
        session_data,
        socket.assigns.storage_path,
        socket.assigns.session_id,
        socket.assigns.workdir
      )

    agent_ref = if is_pid(agent), do: Process.monitor(agent)

    socket =
      socket
      |> assign(:session_load, AsyncResult.ok(socket.assigns.session_load, true))
      |> assign(:active_provider_id, session_data.active_provider_id)
      |> assign(:agent, session_data.agent)
      |> assign(:prompt_counts, %{
        steering: status[:steering_queue_count] || 0,
        follow_up: status[:follow_up_queue_count] || 0,
        paused: status[:follow_up_queue_paused] || false,
        revision: status[:follow_up_queue_revision]
      })
      |> assign(:agent_ref, agent_ref)
      |> assign(:context_token_count, session_data.context_token_count)
      |> assign(:context_window, session_data.context_window)
      |> assign(:context_limit, session_data.context_limit)
      |> assign(:context_snapshot, session_data.context_snapshot)
      |> assign(:current_request_id, session_data.current_request_id)
      |> assign(:provider_retry, Map.get(status, :provider_retry, session_data.provider_retry))
      |> assign(:session_metrics, session_data.session_metrics)
      |> assign(:session_metrics_state, session_data.session_metrics_state)
      |> assign(:context_policy, session_data.context_policy)
      |> assign(:branch_summaries, session_data.branch_summaries)
      |> assign(:parent_session_id, session_data.parent_session_id)
      |> assign(:runtime_status, session_data.runtime_status)
      |> assign(:current_model, session_data.current_model)
      |> assign(:current_model_value, session_data.current_model_value)
      |> assign(:effort_setting, session_data.effort_setting)
      |> assign(:context_diagnostics, session_data.context_diagnostics)
      |> assign(:context_trace, session_data.context_trace)
      |> assign(:effective_cwd, session_data.effective_cwd)
      |> assign(:mcp_server_ids, session_data.mcp_server_ids)
      |> assign(:model_options, session_data.model_options)
      |> assign(
        :model_unavailable,
        not (is_pid(agent) and
               configured_model?(session_data.active_provider_id, session_data.current_model))
      )
      |> assign(:subagents, session_data.subagents)
      |> assign(:native_plan, session_data.native_plan)
      |> assign(:subagents_available, session_data.subagents_available)
      |> assign(:subagents_recovery_error, session_data.subagents_recovery_error)
      |> assign(:pending_user_questions, session_data.pending_user_questions)
      |> assign(:async_interactions, load_async_interactions(agent))
      |> assign(:pending_mcp_elicitations, session_data.pending_mcp_elicitations)
      |> assign(:sessions, session_data.sessions)
      |> assign(:session_ready, true)
      |> assign(:turn_id, session_data.turn_id)
      |> assign(:turn_in_flight, active_runtime_phase?(session_data.runtime_status))
      |> assign(session_data.transcript)
      |> initialize_terminals(session_data.terminal_capability)

    socket = if is_pid(agent), do: apply_agent_status(socket, status), else: socket

    socket = socket |> refresh_turn_diffs() |> refresh_workspace_diff_summary()

    if chat_metadata,
      do: replace_chat_snapshot(socket, chat_metadata),
      else: initialize_chat(socket)
  end

  defp refresh_loaded_transcript(session_data, storage_path, session_id, workdir) do
    # Recover messages committed between the async load and this subscription.
    case Sigma.Agent.Runtime.session_snapshot(workdir, session_id, storage_path) do
      {:ok, snapshot} ->
        transcript =
          snapshot
          |> live_display_messages(session_data.agent)
          |> transcript_data()

        metrics = ensure_metrics_session(snapshot.metrics, session_id)

        %{
          session_data
          | transcript: transcript,
            session_metrics_state: metrics,
            session_metrics: Sigma.Session.Metrics.snapshot(metrics),
            subagents: snapshot.subagents,
            native_plan: refreshed_native_plan(workdir, session_id, session_data.native_plan),
            subagents_available: snapshot.subagents_available,
            subagents_recovery_error: Map.get(snapshot, :subagents_recovery_error),
            pending_user_questions:
              load_session_questions(session_data.agent, workdir, session_id)
        }

      {:error, _reason} ->
        session_data
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign_new(assigns, :goal_recovery, fn -> nil end)
    assigns = assign_new(assigns, :subagents_recovery_error, fn -> nil end)
    assigns = assign_new(assigns, :history_preview, fn -> [] end)
    assigns = assign_new(assigns, :prompt_counts, &empty_prompt_counts/0)

    ~H"""
    <div id="session-panels" phx-hook="SessionPanels" class="sigma-session-shell relative flex h-[calc(100vh-64px)] overflow-hidden bg-surface text-on-surface font-sans">
      <aside id="session-navigation" data-session-panel="navigation" aria-label="Session navigation" class="sigma-session-sidebar hidden w-64 shrink-0 flex-col border-r border-outline-variant bg-surface-container-low text-on-surface md:flex">
        <div class="border-b border-outline-variant p-4">
          <div class="mb-1 flex items-center gap-2">
            <.dm_icon name="ui:folder" class="h-4 w-4 opacity-70" />
            <span class="text-xs font-bold uppercase tracking-widest opacity-70">Workspace</span>
          </div>
          <h2 class="truncate text-sm font-semibold" title={@workdir}>{Path.basename(@workdir)}</h2>
          <details class="mt-2 text-xs text-on-surface-variant">
            <summary class="cursor-pointer">Project paths</summary>
            <p class="mt-2 font-semibold">Project root</p>
            <code class="block break-all font-mono">{@workdir}</code>
            <button type="button" data-session-copy={@workdir} aria-label="Copy project root" class="mt-1 rounded px-2 py-1 text-primary focus-visible:outline">Copy</button>
            <span data-copy-status role="status" aria-live="polite"></span>
            <p :if={@effective_cwd != @workdir} class="mt-2 font-semibold">Execution directory</p>
            <code :if={@effective_cwd != @workdir} class="block break-all font-mono">{@effective_cwd}</code>
            <button :if={@effective_cwd != @workdir} type="button" data-session-copy={@effective_cwd} aria-label="Copy execution directory" class="mt-1 rounded px-2 py-1 text-primary focus-visible:outline">Copy</button>
            <span :if={@effective_cwd != @workdir} data-copy-status role="status" aria-live="polite"></span>
          </details>

          <nav class="mt-4 flex flex-col gap-1.5">
            <.dm_link
              id="session-sidebar-settings"
              navigate={~p"/repository/#{@encoded_repository}/settings"}
              class="btn btn-ghost w-full justify-start"
            >
              <.dm_icon name="ui:settings" class="mr-1 h-4 w-4" /> Settings
            </.dm_link>
            <.dm_link
              id="session-sidebar-skills"
              navigate={~p"/repository/#{@encoded_repository}/skills"}
              class="btn btn-ghost w-full justify-start"
            >
              <.dm_icon name="ui:sparkles" class="mr-1 h-4 w-4" /> Skills
            </.dm_link>
            <.dm_link
              id="session-sidebar-new-session"
              navigate={~p"/repository/#{@encoded_repository}/sessions/new"}
              class="btn btn-primary w-full justify-start"
            >
              <.dm_icon name="ui:add" class="mr-1 h-4 w-4" /> New Session
            </.dm_link>
            <.dm_link
              id="session-sidebar-session-list"
              navigate={~p"/repository/#{@encoded_repository}"}
              class="btn btn-ghost w-full justify-start"
            >
              <.dm_icon name="ui:list" class="mr-1 h-4 w-4" /> Session List
            </.dm_link>
            <.dm_btn
              id="session-terminal-sidebar-open-btn"
              type="button"
              phx-click="terminal_open"
              variant="ghost"
              class="w-full justify-start"
            >
              <.dm_icon name="ui:terminal" class="mr-1 h-4 w-4" /> Terminal
            </.dm_btn>
          </nav>
        </div>

        <div class="flex-1 overflow-y-auto">
          <div class="px-4 py-3 text-xs font-bold uppercase tracking-widest text-on-surface-variant">
            Sessions
          </div>
          <ul class="flex flex-col gap-0.5 px-2">
            <li :for={s <- @sessions} class="group relative flex items-center rounded-xl">
              <% session_id = s.session_id %>
              <% is_renaming = @renaming_session == session_id %>
              <% menu_button_id = session_menu_button_id(session_id) %>
              <% menu_id = session_menu_id(session_id) %>
              <form :if={is_renaming} id={"rename-session-#{session_dom_id(session_id)}"} phx-submit="rename_session" class="flex-1 flex items-center gap-1 px-2 py-1">
                <input type="hidden" name="old_id" value={session_id} />
                <input
                  type="text"
                  name="new_name"
                  value={s.title || session_id}
                  maxlength="120"
                  autofocus
                  class="flex-1 text-sm bg-surface text-on-surface rounded px-2 py-1 border border-primary focus:outline-none"
                />
              </form>
              <.dm_link
                :if={not is_renaming and session_id == @session_id}
                navigate={~p"/repository/#{@encoded_repository}/sessions/#{session_id}"}
                class={["flex min-w-0 flex-1 items-center gap-2 truncate rounded-lg px-3 py-2 transition-colors",
                  "bg-primary text-primary-content font-bold"]}
                aria-current="page"
              >
                <.dm_icon name="ui:chat" class="h-4 w-4 shrink-0 opacity-70" />
                <span class="min-w-0 truncate text-xs" title={session_id}>{session_display_title(s.title, session_id)}</span>
                <span :if={unnamed_session?(s.title, session_id)} class="font-mono text-[10px] opacity-70">{short_session_id(session_id)}</span>
                <.dm_icon
                  :if={s[:parent_session_id]}
                  name="ui:git-branch"
                  class="h-3 w-3 shrink-0 opacity-70"
                  title={"Forked from #{s.parent_session_id}"}
                />
              </.dm_link>
              <.dm_link
                :if={not is_renaming and session_id != @session_id}
                id={"switch-session-#{session_dom_id(session_id)}"}
                navigate={~p"/repository/#{@encoded_repository}/sessions/#{session_id}"}
                class="flex min-w-0 flex-1 items-center justify-start gap-2 truncate rounded-lg px-3 py-2 text-on-surface transition-colors hover:bg-surface-container-high"
              >
                <.dm_icon name="ui:chat" class="h-4 w-4 shrink-0 opacity-70" />
                <span class="min-w-0 truncate text-xs" title={session_id}>{session_display_title(s.title, session_id)}</span>
                <span :if={unnamed_session?(s.title, session_id)} class="font-mono text-[10px] opacity-70">{short_session_id(session_id)}</span>
                <.dm_icon
                  :if={s[:parent_session_id]}
                  name="ui:git-branch"
                  class="h-3 w-3 shrink-0 opacity-70"
                  title={"Forked from #{s.parent_session_id}"}
                />
              </.dm_link>
              <.dm_btn
                :if={not is_renaming}
                id={menu_button_id}
                type="button"
                popovertarget={menu_id}
                aria-haspopup="menu"
                variant="ghost"
                size="xs"
                class="mr-1 shrink-0 opacity-70 transition-opacity hover:opacity-100 focus-visible:opacity-100"
                aria-label={"Actions for #{session_display_title(s.title, session_id)}"}
              >
                <.dm_icon name="ui:more-vertical" class="h-4 w-4" />
              </.dm_btn>
              <.dm_menu
                :if={not is_renaming}
                id={menu_id}
                anchor={"##{menu_button_id}"}
                placement="bottom-end"
              >
                <.dm_menu_item value="rename" icon="ui:edit" phx-click="session_menu_action" phx-value-session={session_id}>Rename</.dm_menu_item>
                <.dm_menu_item value="fork" icon="ui:git-branch" phx-click="session_menu_action" phx-value-session={session_id}>Fork</.dm_menu_item>
                <.dm_menu_item value="archive" icon="ui:archive" phx-click="session_menu_action" phx-value-session={session_id}>Archive</.dm_menu_item>
                <.dm_menu_item value="delete" icon="ui:trash" phx-click="session_menu_action" phx-value-session={session_id}>Delete</.dm_menu_item>
              </.dm_menu>
            </li>
          </ul>
        </div>

        <button type="button" data-session-panel-close class="m-3 rounded px-3 py-2 text-xs focus-visible:outline md:hidden" aria-label="Close navigation">Close navigation</button>
      </aside>

      <section class="sigma-session-main grid min-w-0 flex-1 grid-cols-1 bg-surface-container-lowest">
        <header class="sigma-session-header border-b border-outline-variant bg-surface px-4 py-2">
          <div class="flex min-w-0 flex-wrap items-center justify-between gap-3">
            <div class="flex min-w-0 items-center gap-3">
              <button type="button" data-session-panel-toggle="navigation" aria-label="Toggle navigation" aria-controls="session-navigation" aria-expanded="false" class="rounded p-2 focus-visible:outline">
                <.dm_icon name="ui:menu" class="h-5 w-5" />
              </button>
              <span class={["sigma-session-status-dot", session_status_class(@session_ready, @turn_in_flight)]} />
              <div class="min-w-0">
                <h1 class="truncate text-sm font-semibold text-on-surface" title={@session_id}>
                  {current_session_title(@sessions, @session_id)}
                </h1>
                <p :if={current_session_unnamed?(@sessions, @session_id)} class="font-mono text-[10px] text-on-surface-variant">{short_session_id(@session_id)}</p>
              </div>
              <span id="session-runtime-phase" class="sigma-session-chip" role="status">{runtime_label(@runtime_status, @provider_retry)}</span>
              <SessionObservability.context_warning policy={assigns[:context_policy] || %{}} />
            </div>

            <div class="flex min-w-0 flex-wrap items-center justify-end gap-2">
              <button
                id="session-subagents-open-btn"
                type="button"
                data-session-panel-toggle="details"
                data-session-subagents-open
                aria-controls="session-details"
                aria-expanded="false"
                class="rounded px-2 py-1 text-xs focus-visible:outline"
              >
                <%= if @subagents_available do %>
                  Subagents · {@subagents.counts.created} created · {@subagents.counts.executing} executing
                <% else %>
                  Subagents unavailable
                <% end %>
              </button>
              <.dm_btn
                :if={not @turn_in_flight and subagent_execution?(@subagents_available, @subagents)}
                id="stop-subagents-btn"
                type="button"
                phx-click="cancel_turn"
                variant="error"
                size="xs"
              >Stop subagents</.dm_btn>

              <SessionDiffComponents.diff_trigger
                summary={@diff_summary}
                open?={@diff_drawer_open}
                loading?={@diff_summary_loading}
              />

              <SessionReviewComponents.review_trigger
                reviews={@reviews}
                open?={@review_drawer_open}
              />

              <SessionTerminalComponents.terminal_trigger
                catalog={@terminal_catalog}
                session={@terminal_session}
                panel_open?={@terminal_panel_open}
              />

              <button
                id="session-observability-open-btn"
                type="button"
                data-session-panel-toggle="details"
                aria-controls="session-details"
                aria-expanded="false"
                aria-label="Toggle session details"
                class="rounded p-2 focus-visible:outline"
              >
                <.dm_icon name="ui:chart-bar" class="h-4 w-4" />
              </button>
            </div>
          </div>
        </header>

        <svg width="0" height="0" aria-hidden="true" class="absolute pointer-events-none">
          <defs>
            <.dm_icon :for={icon <- ~w(copy edit git-branch refresh play folder laptop shield-alert)} id={"message-icon-#{icon}"} name={"ui:#{icon}"} width="24" height="24" />
          </defs>
        </svg>
        <div class="sigma-session-transcript flex min-h-0 flex-col overflow-hidden">
          <section :if={@history_preview != []} id="session-history-preview" aria-label="Saved conversation" class="h-full overflow-y-auto px-4 py-5 md:px-6">
            <p class="mb-4 text-xs text-on-surface-variant" role="status">Loading complete history…</p>
            <article :for={message <- @history_preview} data-history-message-id={message.id} class="mb-5 text-sm">
              <p class="mb-1 font-semibold">{message.author}</p>
              <p :if={message.text != ""} class="whitespace-pre-wrap break-words">{message.text}</p>
              <p :for={tool <- message.tools} class="mt-1 font-mono text-xs">{tool.name} · {tool.status}</p>
            </article>
          </section>
          <.dm_react_chat
            id="messages"
            hook="SigmaReactChat"
            conversation_id={@session_id}
            messages={@chat_initial.messages}
            metadata={@chat_initial.metadata}
            actions={%{setting: "chat.setting"}}
            runtime={@chat_initial.runtime}
            admission={@chat_initial.admission}
            label="Session conversation"
            class="h-full min-h-0 overflow-hidden px-4 py-5 md:px-6"
          />
          <.live_component
            :if={@prompt_counts.follow_up > 0 or @prompt_counts.paused}
            module={Sigma.Web.SessionPromptQueue}
            id="session-prompt-queue"
            session_id={@session_id}
            workdir={@workdir}
            sessions_dir={@sessions_dir}
            revision={@prompt_counts.revision}
            active_turn_id={if @turn_in_flight, do: @turn_id}
            can_resume={not @turn_in_flight and can_submit?(assigns)}
          />
        </div>

        <footer class="sigma-session-composer px-4 py-3 md:px-6">
          <section
            :if={@provider_retry}
            id="session-provider-retry"
            role="status"
            aria-live="polite"
            class="mb-3 rounded-lg border border-error bg-error-container p-3 text-sm text-on-error-container"
          >
            <p class="font-semibold">Retrying model request…</p>
            <p>Retry {@provider_retry.retry_count} · retry delay {retry_delay_label(@provider_retry.delay_ms)}</p>
            <p class="mt-1 break-words">{Sigma.Ai.ProviderError.display_message(@provider_retry.error)}</p>
          </section>
          <section
            :if={subagent_recovery_required?(@subagents_recovery_error)}
            id="subagent-recovery"
            role="alert"
            class="mb-3 rounded-lg border border-error bg-error-container p-4 text-sm text-on-error-container"
          >
            <h2 class="font-semibold">Subagent recovery is incomplete</h2>
            <p class="mt-1">
              Sigma could not confirm cleanup of a previous subagent. Sending, continuing, and retrying
              are unavailable while recovery is incomplete. Your conversation and draft are preserved.
            </p>
            <p class="mt-1">Fork this conversation into an independent session to continue.</p>
            <.dm_btn
              id="fork-recovery-session"
              type="button"
              variant="primary"
              size="sm"
              class="mt-3"
              phx-click="fork_session"
              disabled={not @session_ready or @turn_in_flight}
            >
              Fork to continue
            </.dm_btn>
          </section>
          <section
            :if={@goal_recovery}
            id="goal-recovery"
            role="alert"
            class="mb-3 rounded-lg border border-error bg-error-container p-4 text-sm text-on-error-container"
          >
            <h2 class="font-semibold">This session needs recovery before it can start</h2>
            <p class="mt-1">
              These turns were registered but never reached the Runtime store, usually because they failed
              during preparation. Sigma cannot prove they ran nothing. Discarding them lets the session
              start; anything they did (files, commands) stays as is and is not reconciled.
            </p>
            <ul class="mt-2 list-inside list-disc font-mono text-xs">
              <li :for={run <- @goal_recovery.runs}>{run.run_id}</li>
            </ul>
            <.dm_btn id="discard-unrecorded-runs" type="button" variant="error" size="sm" class="mt-3" phx-click="discard_unrecorded_runs">
              Discard and reload
            </.dm_btn>
          </section>
          <div class="relative">
            <p :if={@session_load.failed && is_nil(@goal_recovery) && not @model_unavailable} id="session-load-error" role="alert" class="mb-3 text-sm text-error">
              Could not load session: {format_load_error(@session_load.failed)}
            </p>
            <div :if={not @session_ready and is_nil(@session_load.failed)} class="mb-3 flex items-center gap-3 text-sm text-on-surface-variant">
              <.dm_loading_spinner size="sm" />
              <span>Loading session...</span>
            </div>

            <.pending_user_questions questions={@pending_user_questions} />
            <.async_interactions_view snapshot={@async_interactions} />
            <.pending_mcp_elicitations elicitations={@pending_mcp_elicitations} />

            <details
              :if={@context_diagnostics != []}
              id="context-rule-diagnostics"
              class="mb-3 rounded-lg border border-warning/30 bg-warning/5 px-3 py-2 text-xs text-on-surface-variant"
            >
              <summary class="cursor-pointer font-semibold text-warning">
                Context rules: {length(@context_diagnostics)} diagnostic(s)
              </summary>
              <ul class="mt-2 space-y-1 font-mono">
                <li :for={diagnostic <- @context_diagnostics}>
                  {context_diagnostic_label(diagnostic)}
                </li>
              </ul>
              <details :if={@context_trace != []} id="context-rule-trace" class="mt-2">
                <summary class="cursor-pointer">Composition trace</summary>
                <ol class="mt-1 space-y-1 font-mono">
                  <li :for={entry <- @context_trace}>{context_trace_label(entry)}</li>
                </ol>
              </details>
            </details>

            <p :if={@model_unavailable} id="session-model-unavailable" class="mb-2 text-xs text-error" role="status">
              Model unavailable. Choose another configured model to continue.
              <.link navigate={~p"/settings/models"} class="underline">Models settings</.link>
            </p>
            <div id="chat-input-area" phx-update="ignore" class="relative">
              <div id="prompt-input" aria-label="Message">Loading composer…</div>
            </div>
          </div>
        </footer>

        <SessionTerminalComponents.terminal_panel
          :if={@terminal_panel_open}
          catalog={terminal_catalog_view(assigns)}
          session={@terminal_session}
          panel_open?={@terminal_panel_open}
        />
      </section>

      <aside id="session-details" data-session-panel="details" aria-label="Session details" class="sigma-session-rail hidden w-72 shrink-0 flex-col overflow-y-auto border-l border-outline-variant bg-surface-container-low p-4 xl:flex">
        <div class="mb-4 flex items-center justify-between gap-2">
          <h2 class="text-sm font-semibold text-on-surface">Session details</h2>
          <button type="button" data-session-panel-close aria-label="Close session details" class="rounded p-2 focus-visible:outline">
            <.dm_icon name="ui:close" class="h-4 w-4" />
          </button>
        </div>
        <SessionSubagents.subagents
          id="session-subagents"
          snapshot={@subagents}
          available={@subagents_available}
          filter={@subagent_filter}
        />
        <SessionPlan.plan id="session-plan" snapshot={@native_plan} />
        <SessionObservability.session_overview_rail snapshot={session_observability_snapshot(assigns)} />
        <section id="session-context-details" class="mt-4" tabindex="-1" aria-label="Context details">
          <form id="context-limit-form" phx-change="select_context_limit" class="mb-2">
            <.dm_select id="context-limit-select" name="context_limit" label="Context limit"
              value={to_string(@context_limit)} size="sm"
              disabled={not @session_ready or @turn_in_flight or @model_unavailable}>
              <option :for={{label, limit} <- context_limit_options(@context_limit)}
                value={limit} selected={limit == @context_limit}>{label}</option>
            </.dm_select>
          </form>
          <form id="custom-context-limit-form" phx-submit="select_context_limit" class="mb-2 flex items-end gap-2">
            <.dm_input id="custom-context-limit" type="number" name="context_limit" label="Custom budget (tokens)"
              value={@context_limit} min="1" step="1" disabled={not @session_ready or @turn_in_flight or @model_unavailable} />
            <.dm_btn native_submit size="sm" disabled={not @session_ready or @turn_in_flight or @model_unavailable}>Apply</.dm_btn>
          </form>
          <p :if={@session_ready and is_nil(@context_policy[:context_limit])} class="mb-2 text-xs text-on-surface-variant">
            Context limit applies after the current turn finishes.
          </p>
          <SessionObservability.context_budget_card
            policy={context_budget_view(assigns)}
            successful_compactions={get_in(assigns, [:session_metrics, :successful_compactions])}
            last_compaction={get_in(assigns, [:session_metrics, :last_compaction])}
          />
          <.dm_btn
            id="compact-session-btn"
            type="button"
            phx-click="compact_session"
            variant="ghost"
            size="sm"
            disabled={not @session_ready or @turn_in_flight or @pending_compaction or @model_unavailable}
            class="mt-2"
          >
            Compact context
          </.dm_btn>
        </section>
        <section id="session-memory" class="mt-4 rounded-md border border-outline-variant bg-surface-container p-3 text-xs" aria-label="Session memory">
          <form id="session-memory-form" phx-change="set_memory_mode">
            <.dm_select id="session-memory-mode" name="memory_mode" label="Session memory"
              value={@memory_mode} size="sm" disabled={not @session_ready or @turn_in_flight}>
              <option :for={{label, mode} <- [{"Use global settings", "inherit"}, {"Read only", "read_only"}, {"Off", "disabled"}]}
                value={mode} selected={mode == @memory_mode}>{label}</option>
            </.dm_select>
          </form>
          <p class="mt-2 text-on-surface-variant">
            Read only disables memory writes and capture. Off also hides memory tools and summaries.
            Existing conversation history is kept.
          </p>
          <.dm_link navigate={~p"/settings/memory"} class="mt-2 inline-block font-medium underline underline-offset-2">Memory settings</.dm_link>
        </section>
        <section class="mt-4 rounded-md border border-outline-variant bg-surface-container p-3 text-xs" aria-label="Connections and metadata">
          <h3 class="font-semibold">Connections and metadata</h3>
          <dl class="mt-2 grid grid-cols-[auto_minmax(0,1fr)] gap-x-2 gap-y-2">
            <dt>Provider</dt><dd class="break-all font-mono">{assigns[:active_provider_id] || "unknown"}</dd>
            <dt>Session ID</dt><dd class="break-all font-mono">{@session_id}</dd>
            <dt :if={@parent_session_id}>Lineage</dt>
            <dd :if={@parent_session_id}>
              <.link navigate={parent_session_path(assigns)} class="break-all font-mono text-primary underline">
                forked from: {@parent_session_id}
              </.link>
            </dd>
            <dt>MCP</dt><dd>{length(assigns[:mcp_server_ids] || [])} configured servers · connection status unavailable</dd>
          </dl>
          <button type="button" data-session-copy={@session_id} aria-label="Copy session ID" class="mt-2 rounded px-2 py-1 text-primary focus-visible:outline">Copy session ID</button>
          <span data-copy-status role="status" aria-live="polite"></span>
          <.dm_link navigate={~p"/settings/mcp"} class="mt-2 inline-block text-primary">MCP settings</.dm_link>
        </section>
        <div class="mt-4 pb-4">
          <SessionObservability.branch_alternatives branches={@branch_summaries} />
        </div>
      </aside>
      <button id="session-panels-backdrop" type="button" data-session-panel-backdrop hidden class="sigma-session-panel-backdrop absolute inset-0 z-20 bg-scrim/40" aria-label="Close open session panel" />

      <.dm_modal :if={@pending_edit} id="edit-message-modal" phx-hook="ModalHook">
        <:title>Edit message</:title>
        <:body>
          <form id="edit-message-form" phx-submit="submit_edit" class="space-y-3">
            <.dm_textarea id="edit-message-text" name="text" label="Message" value={@pending_edit.text} rows={5} />
            <img :for={src <- user_images(@pending_edit.images)} src={src} alt="Attached image" class="max-h-24 rounded" />
            <p class="text-sm text-on-surface-variant">
              {if @pending_edit.checkpoint,
                do: "Send from this checkpoint. The original branch stays in history.",
                else: "Send the edited message as a new turn."}
            </p>
            <p :if={get_in(@pending_edit, [:checkpoint, :replacement_model])}>
              Send with {@pending_edit.checkpoint.replacement_model[:provider_id]}/{@pending_edit.checkpoint.replacement_model[:model_id]}.
            </p>
            <div class="flex justify-end gap-2">
              <.dm_btn type="button" phx-click="cancel_edit" variant="ghost">Cancel</.dm_btn>
              <.dm_btn type="submit" variant="primary" phx-disable-with="Sending…">Send</.dm_btn>
            </div>
          </form>
        </:body>
      </.dm_modal>

      <.dm_modal :if={@pending_retry} id="retry-turn-modal" phx-hook="ModalHook">
        <:title>
          <div class="flex items-center gap-2">
            <.dm_icon name="ui:refresh" class="h-5 w-5" />
            <span>Retry turn</span>
          </div>
        </:title>
        <:body>
          <p class="text-sm text-on-surface">
            Start one replacement turn from the selected prompt checkpoint? The original branch remains in the journal.
          </p>
          <p :if={@pending_retry[:replacement_model]}>
            Retry with {@pending_retry.replacement_model[:provider_id]}/{@pending_retry.replacement_model[:model_id]}.
          </p>
          <div class="mt-3">
            <SessionObservability.side_effect_warning />
          </div>
        </:body>
        <:footer>
          <.dm_btn
            id="cancel-retry-turn-btn"
            type="button"
            phx-click="cancel_retry"
            variant="ghost"
          >
            Cancel
          </.dm_btn>
          <.dm_btn
            id="confirm-retry-turn-btn"
            type="button"
            phx-click="confirm_retry"
            variant="primary"
          >
            Retry once
          </.dm_btn>
        </:footer>
      </.dm_modal>

      <.dm_modal :if={@pending_fork} id="fork-session-modal" phx-hook="ModalHook">
        <:title>
          <div class="flex items-center gap-2">
            <.dm_icon name="ui:git-branch" class="h-5 w-5" />
            <span>Fork session</span>
          </div>
        </:title>
        <:body>
          <form id="fork-session-form" phx-submit="confirm_fork" class="space-y-4">
            <dl class="grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-2 text-xs">
              <dt class="text-on-surface-variant">Source</dt>
              <dd class="truncate font-mono" title={@pending_fork.source_session_id}>
                {@pending_fork.source_session_id}
              </dd>
              <dt class="text-on-surface-variant">Boundary</dt>
              <dd class="break-all font-mono">{fork_boundary_label(@pending_fork)}</dd>
              <dt class="text-on-surface-variant">Model</dt>
              <dd class="break-all font-mono">{display_model(@pending_fork.provider_id, @pending_fork.model_id)}</dd>
              <dt class="text-on-surface-variant">Workdir</dt>
              <dd class="break-all font-mono">{@pending_fork.cwd}</dd>
            </dl>

            <label class="block text-sm font-medium text-on-surface" for="fork-target-title">
              Target title
            </label>
            <input
              id="fork-target-title"
              name="title"
              value={@pending_fork.target_title}
              maxlength="120"
              required
              class="w-full rounded-md border border-outline-variant bg-surface-container-low px-3 py-2 text-sm text-on-surface focus:border-primary focus:outline-none"
            />

            <label class="flex items-center gap-2 text-sm text-on-surface" for="fork-switch">
              <input id="fork-switch" type="checkbox" name="switch" value="true" checked />
              Switch to the new session after creating it
            </label>

            <SessionObservability.side_effect_warning />

            <div class="flex justify-end gap-2">
              <.dm_btn
                id="cancel-fork-session-btn"
                type="button"
                phx-click="cancel_fork"
                variant="ghost"
              >
                Cancel
              </.dm_btn>
              <.dm_btn
                id="confirm-fork-session-btn"
                type="submit"
                variant="primary"
              >
                Create fork
              </.dm_btn>
            </div>
          </form>
        </:body>
      </.dm_modal>

      <SessionDiffComponents.diff_drawer
        open?={@diff_drawer_open}
        mode={@diff_mode}
        summary={@diff_summary}
        summary_loading?={@diff_summary_loading}
        scope={@diff_scope}
        selected_file={@diff_selected_file}
        patch={@diff_patch}
        patch_loading?={@diff_patch_loading}
        turn_diffs={@turn_diffs}
        selected_turn_id={@selected_turn_diff_id}
        workdir={@workdir}
        effective_cwd={@effective_cwd}
      />

      <SessionReviewComponents.review_drawer
        open?={@review_drawer_open}
        reviews={@reviews}
        selected_review_id={@selected_review_id}
        form={@review_form}
        branches={@review_branches}
        diff_summary={@diff_summary}
        model_unavailable={@model_unavailable}
        effective_cwd={@effective_cwd}
      />

      <SessionCommandComponents.status_drawer
        open?={@status_drawer_open}
        provider_id={@active_provider_id}
        model_id={@current_model}
        model_unavailable={@model_unavailable}
        effort_setting={@effort_setting}
        context_token_count={@context_token_count}
        context_limit={@context_limit}
        context_window={@context_window}
        context_trace={@context_trace}
        context_diagnostics={@context_diagnostics}
        mcp_server_ids={@mcp_server_ids}
        plugin_count={@status_plugin_count}
        workdir={@workdir}
        effective_cwd={@effective_cwd}
        diff_summary={@diff_summary}
        subagents={@subagents}
        subagents_available={@subagents_available}
        worktree_lifecycle={@worktree_lifecycle}
        session_id={@session_id}
      />

      <SessionCommandComponents.ps_drawer
        open?={@ps_drawer_open}
        terminal_catalog={terminal_catalog_view(assigns)}
        subagents={@subagents}
        subagents_available={@subagents_available}
      />

      <SessionCommandComponents.model_picker_modal
        open?={@model_picker_open}
        model_options={@model_options}
        current_model_value={@current_model_value}
        disabled?={not @session_ready or @turn_in_flight}
      />

      <SessionCommandComponents.effort_picker_modal
        open?={@effort_picker_open}
        effort_setting={@effort_setting}
        disabled?={not @session_ready or @turn_in_flight or @model_unavailable}
      />

      <.live_component
        :if={@show_logs}
        module={Sigma.Web.LogDrawerLive}
        id="log-drawer"
        entries={@log_entries}
        filter={@log_filter}
        search={@log_search}
      />
    </div>
    """
  end

  defp pending_user_questions(assigns) do
    questions =
      Enum.map(assigns.questions, fn question ->
        question
        |> normalize_user_question_request()
        |> Map.merge(Map.take(question, [:id, :reply_to]))
      end)

    assigns = assign(assigns, :questions, questions)

    ~H"""
    <div
      :if={@questions != []}
      id="ask-user-questions"
      class="mb-4 space-y-3"
      role="group"
      aria-label="Questions from the agent"
    >
      <div
        :for={question <- @questions}
        id={"ask-user-question-#{question.id}"}
        class="rounded-lg border border-primary/30 bg-primary/5 p-4 shadow-sm"
      >
        <div class="mb-3 flex items-start gap-3">
          <div class="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-primary text-primary-content">
            <.dm_icon name="ui:help-circle" class="h-4 w-4" />
          </div>
          <div class="min-w-0">
            <p class="text-xs font-semibold uppercase text-on-surface-variant">Agent question</p>
            <p :if={question[:source]} class="break-all font-mono text-xs text-on-surface-variant" data-question-source={question.source.agent_id}>
              From {question.source.agent_path}
            </p>
            <p class="text-sm font-medium text-on-surface">{question.question}</p>
          </div>
        </div>

        <form
          id={"ask-user-question-form-#{question.id}"}
          phx-submit="answer_user_question"
          class="space-y-3"
        >
          <input type="hidden" name="question_id" value={question.id} />

          <div
            class="space-y-2"
            role="radiogroup"
            aria-label={"Answers for #{question.question}"}
          >
            <label
              :for={{option, index} <- Enum.with_index(question.options, 1)}
              id={"ask-user-question-option-#{question.id}-#{index}"}
              class="group flex cursor-pointer items-center gap-3 rounded-lg border border-outline-variant bg-surface-container-low px-3 py-2 transition-colors hover:border-primary/70 hover:bg-primary/10 has-[:checked]:border-primary has-[:checked]:bg-primary/15"
            >
              <input
                type="radio"
                name="selected_answer"
                value={option.value}
                class="peer sr-only"
              />
              <span class="flex h-7 w-7 shrink-0 items-center justify-center rounded-md bg-surface-container-high text-sm font-semibold text-on-surface-variant peer-checked:bg-primary peer-checked:text-primary-content">
                {index}
              </span>
              <span class="min-w-0">
                <span class="block text-sm font-medium text-on-surface">{option.label}</span>
                <span :if={option.description} class="block text-xs text-on-surface-variant">
                  {option.description}
                </span>
              </span>
            </label>

            <label
              :if={question.allow_freeform}
              id={"ask-user-question-custom-#{question.id}"}
              class="flex items-center gap-3 rounded-lg border border-outline-variant bg-surface-container-low px-3 py-2 focus-within:border-primary focus-within:bg-primary/10"
            >
              <span class="flex h-7 w-7 shrink-0 items-center justify-center rounded-md bg-surface-container-high text-sm font-semibold text-on-surface-variant">
                {length(question.options) + 1}
              </span>
              <input
                id={"ask-user-question-input-#{question.id}"}
                name="answer"
                value=""
                placeholder={question.placeholder || "Tell Sigma Agent what to do instead"}
                class="min-w-0 flex-1 bg-transparent text-sm text-on-surface placeholder:text-on-surface-variant focus:outline-none"
              />
            </label>
          </div>

          <div class="flex justify-end gap-2">
            <.dm_btn
              id={"ask-user-question-cancel-#{question.id}"}
              type="button"
              phx-click="cancel_user_question"
              phx-value-question-id={question.id}
              variant="ghost"
              size="sm"
            >
              Cancel
            </.dm_btn>
            <.dm_btn
              id={"ask-user-question-submit-#{question.id}"}
              type="submit"
              variant="primary"
              size="sm"
            >
              Send answer
            </.dm_btn>
          </div>
        </form>
      </div>
    </div>
    """
  end

  defp async_interactions_view(assigns) do
    ~H"""
    <section :if={@snapshot.items != [] or @snapshot[:error]} id="async-interactions" class="mb-3 max-h-80 space-y-3 overflow-y-auto" aria-label="Agent messages and questions">
      <p :if={@snapshot[:error]} role="status" class="text-sm text-error">Async messages are unavailable. Reconnect to refresh.</p>
      <details :for={item <- @snapshot.items} id={"async-interaction-#{item["item_id"]}"} open={item["can_reply"]} data-status={item["status"]} class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
        <summary class="cursor-pointer text-sm font-medium">
          {if item["questions"], do: "Agent questions", else: "Agent message"}
          <.dm_badge size="sm">{async_status_label(item["status"])}</.dm_badge>
        </summary>
        <p :if={item["message"]} class="mt-2 whitespace-pre-wrap break-words">{item["message"]}</p>
        <form :if={item["can_reply"]} id={"async-reply-#{item["item_id"]}"} phx-submit="reply_async_interaction" class="mt-3 space-y-3">
          <input type="hidden" name="item_id" value={item["item_id"]} />
          <input type="hidden" name="expected_leaf" value={@snapshot.leaf_id} />
          <input type="hidden" name="reply_id" value={get_in(item, ["reply", "reply_id"]) || "web_#{item["item_id"]}"} />
          <fieldset :for={{question, index} <- Enum.with_index(item["questions"] || [])} class="space-y-2">
            <legend class="whitespace-pre-wrap text-sm font-medium">{question["title"]}</legend>
            <label :for={{option, option_index} <- Enum.with_index(question["options"] || [])} class="flex items-start gap-2 text-sm">
              <input type="radio" name={"answers[#{index}][selected]"} value={option} checked={option_index == 0} />
              <span class="whitespace-pre-wrap break-words">{option}</span>
            </label>
            <.dm_textarea id={"async-answer-#{item["item_id"]}-#{index}"} name={"answers[#{index}][text]"} value="" label="Your answer" rows={2} />
          </fieldset>
          <.dm_textarea :if={item["message"]} id={"async-text-#{item["item_id"]}"} name="text" value="" label="Optional reply" rows={2} />
          <div class="flex justify-end gap-2">
            <.dm_btn id={"async-dismiss-#{item["item_id"]}"} type="button" variant="ghost" size="sm" phx-click="dismiss_async_interaction" phx-value-item-id={item["item_id"]} phx-value-expected-leaf={@snapshot.leaf_id}>Dismiss</.dm_btn>
            <.dm_btn id={"async-submit-#{item["item_id"]}"} type="submit" variant="primary" size="sm">Send reply</.dm_btn>
          </div>
        </form>
        <div :if={not item["can_reply"]} class="mt-2 space-y-2 text-sm">
          <p :for={question <- item["questions"] || []} class="whitespace-pre-wrap">{question["title"]}</p>
          <p :if={item["reply"]} class="whitespace-pre-wrap break-words">{item["reply"]["content"]}</p>
        </div>
      </details>
    </section>
    """
  end

  defp async_status_label("open"), do: "Awaiting your reply"
  defp async_status_label("notice"), do: "Reply optional"
  defp async_status_label("saved"), do: "Reply saved"
  defp async_status_label(status) when status in ["dispatching", "admitted"], do: "Reply queued"
  defp async_status_label("consumed"), do: "Reply received"
  defp async_status_label("delivery_unknown"), do: "Delivery unconfirmed"
  defp async_status_label("dismissed"), do: "Closed"
  defp async_status_label(_), do: "Unavailable"

  defp pending_mcp_elicitations(assigns) do
    ~H"""
    <div
      :if={@elicitations != []}
      id="mcp-elicitations"
      class="mb-4 space-y-3"
      role="group"
      aria-label="MCP elicitation requests"
    >
      <div
        :for={elicitation <- @elicitations}
        id={"mcp-elicitation-#{elicitation.id}"}
        class="rounded-lg border border-primary/30 bg-primary/5 p-4 shadow-sm"
      >
        <div class="mb-3 flex items-start gap-3">
          <div class="mt-0.5 flex h-7 w-7 shrink-0 items-center justify-center rounded-full bg-primary text-primary-content">
            <.dm_icon name="ui:form-input" class="h-4 w-4" />
          </div>
          <div class="min-w-0">
            <p class="text-xs font-semibold uppercase text-on-surface-variant">MCP request</p>
            <p class="text-sm font-medium text-on-surface">{elicitation.message}</p>
          </div>
        </div>

        <form
          id={"mcp-elicitation-form-#{elicitation.id}"}
          phx-submit="answer_mcp_elicitation"
          class="space-y-3"
        >
          <input type="hidden" name="elicitation_id" value={elicitation.id} />

          <div :for={field <- elicitation.fields} class="space-y-1">
            <label class="block text-xs font-medium text-on-surface-variant" for={"mcp-field-#{elicitation.id}-#{field.name}"}>
              {field.title}
            </label>
            <p :if={field.description} class="text-xs text-on-surface-variant">{field.description}</p>

            <input
              :if={field.type in ["string", "number", "integer"]}
              id={"mcp-field-#{elicitation.id}-#{field.name}"}
              type={if field.type == "string", do: "text", else: "number"}
              name={"fields[#{field.name}]"}
              class="w-full rounded-md border border-outline-variant bg-surface-container-low px-3 py-2 text-sm text-on-surface focus:border-primary focus:outline-none"
            />

            <label
              :if={field.type == "boolean"}
              class="flex items-center gap-2 text-sm text-on-surface"
            >
              <input
                id={"mcp-field-#{elicitation.id}-#{field.name}"}
                type="checkbox"
                name={"fields[#{field.name}]"}
                value="true"
              />
              {field.title}
            </label>
          </div>

          <div class="flex justify-end gap-2">
            <.dm_btn
              id={"mcp-elicitation-decline-#{elicitation.id}"}
              type="button"
              phx-click="decline_mcp_elicitation"
              phx-value-elicitation-id={elicitation.id}
              variant="ghost"
              size="sm"
            >
              Decline
            </.dm_btn>
            <.dm_btn
              id={"mcp-elicitation-submit-#{elicitation.id}"}
              type="submit"
              variant="primary"
              size="sm"
            >
              Submit
            </.dm_btn>
          </div>
        </form>
      </div>
    </div>
    """
  end

  defp initialize_chat(socket), do: replace_chat_snapshot(socket, chat_metadata(socket))

  defp chat_metadata(socket) do
    full_access? = ConfigManager.get_permissions() == %{default: :allow, rules: %{}}

    %{
      cwd: socket.assigns.effective_cwd,
      host:
        case :inet.gethostname() do
          {:ok, hostname} -> List.to_string(hostname)
          _ -> nil
        end,
      accessLabel: if(full_access?, do: "Full access", else: "Configured access"),
      accessDescription:
        if(full_access?,
          do: "Runs commands without asking.",
          else: "Uses the configured tool rules."
        ),
      settings: composer_settings(socket.assigns),
      settings_revision: 0,
      commands: slash_commands(socket),
      remoteSources: Facade.remote_sources(),
      remoteSkillsUrl:
        "/api/v1/skills?repositoryId=#{socket.assigns.encoded_repository}&view=remote",
      workspaceFilesUrl:
        "/api/v1/workspace/files?repositoryId=#{socket.assigns.encoded_repository}&sessionId=#{URI.encode_www_form(socket.assigns.session_id)}",
      draftKey:
        "sigma:composer-draft:/repository/#{socket.assigns.encoded_repository}/sessions/#{socket.assigns.session_id}"
    }
  end

  defp refresh_chat_commands(socket) do
    metadata = socket.assigns.chat_initial.metadata

    if Map.has_key?(metadata, :commands) do
      replace_chat_snapshot(socket, %{metadata | commands: slash_commands(socket)})
    else
      socket
    end
  end

  defp composer_settings(assigns) do
    choices = Enum.map(assigns.model_options, &Map.take(&1, [:value, :label, :description]))

    model = %{
      id: "model",
      label: "Model",
      value: if(assigns.model_unavailable, do: "", else: assigns.current_model_value),
      choices: choices
    }

    model =
      if choices == [],
        do: Map.put(model, :unavailableReason, "No configured models"),
        else: model

    [model | List.wrap(if !assigns.model_unavailable, do: assigns.effort_setting)]
  end

  defp refresh_composer_settings(socket) do
    metadata = socket.assigns.chat_initial.metadata
    settings = composer_settings(socket.assigns)

    if Map.has_key?(metadata, :settings) and metadata.settings != settings do
      replace_chat_snapshot(socket, %{
        metadata
        | settings: settings,
          settings_revision: metadata.settings_revision + 1
      })
    else
      socket
    end
  end

  defp empty_prompt_counts, do: %{steering: 0, follow_up: 0, paused: false, revision: nil}

  defp chat_runtime(socket) do
    counts = socket.assigns[:prompt_counts] || empty_prompt_counts()
    label = runtime_label(socket.assigns.runtime_status, socket.assigns.provider_retry)

    %{
      active: socket.assigns.turn_in_flight,
      turnId: if(socket.assigns.turn_in_flight, do: socket.assigns.turn_id),
      phase: socket.assigns.runtime_status,
      steeringCount: counts.steering,
      followUpCount: counts.follow_up,
      label:
        [
          label,
          if(counts.steering > 0, do: "#{counts.steering} steering"),
          if(counts.follow_up > 0, do: "#{counts.follow_up} queued")
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" · ")
    }
  end

  defp chat_admission(socket),
    do: %{canSubmit: can_submit?(socket.assigns), allowWhileStreaming: true}

  defp can_submit?(assigns) do
    assigns[:session_ready] == true and not assigns.pending_compaction and
      not assigns.model_unavailable and assigns[:pending_continue] != true and
      not subagent_recovery_required?(assigns[:subagents_recovery_error])
  end

  defp subagent_recovery_required?(reason),
    do: reason in [:recovery_required, :cleanup_unconfirmed]

  defp subagent_recovery_message,
    do:
      "Subagent recovery is incomplete. This session cannot continue until recovery is confirmed."

  defp chat_messages(socket),
    do: socket |> chat_groups() |> Enum.map(&chat_item(socket, &1))

  # Chat items, as Codex shows a conversation: host hook feedback/context never
  # renders as a user turn, and the model's consecutive messages within one turn
  # render as one item. React-chat has no removal event, so an item is keyed by
  # its first message id, which stays stable while the turn grows.
  defp chat_groups(socket) do
    messages = socket.assigns.display_messages

    socket.assigns.chat_order
    |> Enum.map(&Map.get(messages, &1))
    |> Enum.reject(&(is_nil(&1) or hidden_chat_message?(&1)))
    |> Enum.chunk_while(
      [],
      fn message, acc ->
        case acc do
          [] ->
            {:cont, [message]}

          [previous | _] ->
            if same_turn_reply?(previous, message),
              do: {:cont, [message | acc]},
              else: {:cont, Enum.reverse(acc), [message]}
        end
      end,
      fn
        [] -> {:cont, []}
        acc -> {:cont, Enum.reverse(acc), []}
      end
    )
  end

  defp same_turn_reply?(%{role: :assistant} = previous, %{role: :assistant} = message) do
    turn_id = message_turn_id(message)
    is_binary(turn_id) and turn_id == message_turn_id(previous)
  end

  defp same_turn_reply?(_previous, _message), do: false

  @doc false
  # Sigma persists hook output as user-role provider context. It is model input,
  # not something the user said, so the chat does not render it as a turn.
  def hidden_chat_message?(%{role: :user, metadata: %{host_feedback: _}}), do: true
  def hidden_chat_message?(%{role: :user, metadata: %{"host_feedback" => _}}), do: true

  def hidden_chat_message?(%{role: :user, content: content}),
    do: content |> user_content() |> String.starts_with?("[Developer context from hook]\n")

  def hidden_chat_message?(_message), do: false

  @hook_context_marker "\n\n[Additional context from hook]\n"

  # UserPromptSubmit hook output is appended to the prompt for the model; the
  # chat shows what the user typed.
  defp prompt_text(text) do
    case :binary.match(text, @hook_context_marker) do
      {index, _length} -> binary_part(text, 0, index)
      :nomatch -> text
    end
  end

  defp chat_item(socket, [message]) do
    socket
    |> chat_message(message)
    |> Map.put(:messageIds, [message.id])
    |> target_actions(message.id)
  end

  defp chat_item(socket, [first | _] = group) do
    last = List.last(group)
    payloads = Enum.map(group, &chat_message(socket, &1))
    requests = Enum.flat_map(group, &request_metrics_for(&1, socket.assigns.session_metrics))

    summary = Enum.find_value(group, &turn_summary_for(&1, socket))

    footer =
      [SessionObservability.requests_footer(%{__changed__: nil, requests: requests})] ++
        if(summary,
          do: [SessionObservability.turn_summary(%{__changed__: nil, summary: summary})],
          else: []
        )

    last_payload = List.last(payloads)

    reasons =
      Enum.reduce(payloads, %{}, fn item, counts ->
        Map.merge(counts, item.metadata.unresolvedMemoryCitationReasons, fn _, a, b -> a + b end)
      end)

    %{
      List.first(payloads)
      | id: first.id,
        content:
          payloads
          |> Enum.map(& &1.content)
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join("\n\n"),
        blocks: Enum.flat_map(payloads, & &1.blocks),
        tools: Enum.flat_map(payloads, & &1.tools),
        status:
          if(Enum.any?(payloads, &(&1.status == "streaming")), do: "streaming", else: "complete"),
        actions: last_payload.actions,
        metadata: %{
          last_payload.metadata
          | timestamp: first.timestamp,
            sources: payloads |> Enum.flat_map(& &1.metadata.sources) |> Enum.uniq(),
            memoryCitations:
              payloads |> Enum.flat_map(& &1.metadata.memoryCitations) |> Enum.uniq(),
            unresolvedMemoryCitations: Enum.sum(Map.values(reasons)),
            unresolvedMemoryCitationReasons: reasons,
            footerHtml:
              footer |> Enum.map(&Phoenix.HTML.Safe.to_iodata/1) |> IO.iodata_to_binary()
        }
    }
    |> Map.put(:messageIds, Enum.map(group, & &1.id))
    |> target_actions(last.id)
  end

  # Grouped items act on their newest message; the client sends `messageId`.
  defp target_actions(item, message_id),
    do:
      Map.update!(item, :actions, fn actions ->
        Enum.map(actions, &Map.put(&1, :messageId, message_id))
      end)

  defp chat_message(socket, message) do
    summary = turn_summary_for(message, socket)

    requests =
      if message.role == :assistant,
        do: request_metrics_for(message, socket.assigns.session_metrics),
        else: []

    footer =
      Enum.map(requests, fn request ->
        SessionObservability.message_metrics_footer(%{
          __changed__: nil,
          metrics: request,
          elapsed_ms: request[:elapsed_ms],
          status: request[:status]
        })
      end)

    footer =
      if summary,
        do: footer ++ [SessionObservability.turn_summary(%{__changed__: nil, summary: summary})],
        else: footer

    original_content = user_content(message.content)

    memory_projection =
      if message.role == :assistant and String.contains?(original_content, "<oai-mem-citation>") do
        MemoryCitations.project(original_content, memory_sources(socket, message))
      else
        MemoryCitations.plain(original_content)
      end

    blocks =
      if message.role == :assistant do
        message.content
        |> assistant_content_blocks()
        |> visible_blocks(original_content, memory_projection.text)
      else
        []
      end

    turn_status =
      get_in(socket.assigns.session_metrics, [:turns, message_turn_id(message), :status])

    turn_status =
      if is_nil(turn_status) and socket.assigns.streaming_message_id == message.id and
           socket.assigns.turn_in_flight,
         do: :running,
         else: turn_status

    tools =
      for %{type: :tool_call} = block <- blocks,
          do: tool_view(socket, message, block, turn_status)

    # Ordered projection of an assistant message: text and tool calls keep the
    # exact order of the content blocks. Tool results only fill their own block.
    ordered_blocks =
      if message.role == :assistant,
        do: ordered_blocks(socket, message, blocks, turn_status),
        else: []

    fork = %{id: "fork_at", label: "Fork", domId: "fork-at-#{message.id}"}

    actions =
      case message.role do
        :user ->
          retry =
            if retryable_message?(message),
              do: %{id: "prepare_retry", label: "Retry", domId: "retry-turn-#{message.id}"},
              else: %{id: "retry_message", label: "Retry", domId: "retry-#{message.id}"}

          [%{id: "edit_message", label: "Edit", domId: "edit-#{message.id}"}, fork, retry]

        :assistant ->
          if message.id == socket.assigns.last_assistant_message_id,
            do: [
              fork,
              %{id: "continue_session", label: "Continue", domId: "continue-at-#{message.id}"}
            ],
            else: [fork]

        _ ->
          []
      end

    content = memory_projection.text

    %{
      id: message.id,
      role: message.role,
      author: message_author(message.role),
      content: if(message.role == :user, do: prompt_text(content), else: content),
      blocks: ordered_blocks,
      status:
        if(message.id == socket.assigns.streaming_message_id, do: "streaming", else: "complete"),
      tools: tools,
      actions: actions,
      turnStatus: turn_status && to_string(turn_status),
      metadata: %{
        timestamp: message.timestamp,
        images: user_images(message.content),
        sources: Sigma.Web.HostedCitations.sources(message),
        memoryCitations: memory_projection.citations,
        unresolvedMemoryCitations: memory_projection.unresolved_count,
        unresolvedMemoryCitationReasons: memory_projection.unresolved_reasons,
        footerHtml: footer |> Enum.map(&Phoenix.HTML.Safe.to_iodata/1) |> IO.iodata_to_binary()
      }
    }
  end

  # The model may split the trailing citation across text blocks. Apply the
  # visible prefix once, preserving earlier examples, tool order and block IDs.
  defp visible_blocks(blocks, text, text), do: blocks

  defp visible_blocks(blocks, _original, visible) do
    {blocks, _} =
      Enum.map_reduce(blocks, byte_size(visible), fn
        %{type: :text, text: text} = block, left when is_binary(text) ->
          size = min(byte_size(text), left)
          # user_content/1 joins successive text blocks with a newline.
          {%{block | text: binary_part(text, 0, size)}, max(left - size - 1, 0)}

        block, left ->
          {block, left}
      end)

    blocks
  end

  defp memory_sources(socket, message) do
    messages =
      socket.assigns.chat_order
      |> Enum.take_while(&(&1 != message.id))
      |> Enum.map(&Map.get(socket.assigns.display_messages, &1))
      |> Enum.reject(&is_nil/1)

    turn = message_turn_id(message)

    messages =
      if turn do
        Enum.filter(messages, &(message_turn_id(&1) == turn))
      else
        messages |> Enum.reverse() |> Enum.take_while(&(&1.role != :user)) |> Enum.reverse()
      end

    for %{role: :assistant} = owner <- messages,
        %{type: :tool_call, id: id, name: name} = block <- List.wrap(owner.content),
        {text, false, _images} <- [socket.assigns.tool_results[ToolCallIndex.key(owner, id)]],
        source <-
          MemoryCitations.sources(name, text, %{
            message_id: owner.id,
            tool_call_id: id,
            arguments: block[:arguments]
          }),
        do: source
  end

  defp tool_view(socket, message, %{type: :tool_call, id: id} = block, turn_status) do
    key = ToolCallIndex.key(message, id)
    result = socket.assigns.tool_results[key]
    {status, patch_preview} = tool_presentation(block, result, turn_status)

    text = if(result, do: elem(result, 0))
    {output, exit_code} = tool_output(block.name, text)
    {summary_title, detail} = tool_summary(block.name, Map.get(block, :arguments))
    title = tool_status_title(block.name, summary_title, status)

    %{
      id: id,
      name: block.name,
      memoryAnchor: MemoryCitations.anchor(%{message_id: message.id, tool_call_id: id}),
      input: format_tool_call_args(block),
      result: text,
      images: if(result, do: elem(result, 2), else: []),
      status: status,
      statusLabel:
        case {status, turn_status} do
          {"pending", :cancelled} -> "turn cancelled"
          {"pending", _} -> "result unconfirmed"
          _ -> status
        end,
      # Codex-style one-line row: "Ran git status", plus parsed command output.
      title: title,
      detail: detail,
      output: output,
      exitCode: exit_code,
      plan: tool_plan(block.name, Map.get(block, :arguments)),
      patchPreview: patch_preview
    }
  end

  @doc false
  def tool_summary("apply_patch", patch) when is_binary(patch), do: {"Edited", patch_paths(patch)}

  def tool_summary(name, args) do
    args = if is_map(args), do: args, else: %{}

    case name do
      "exec_command" ->
        {"Ran", command_text(args["cmd"])}

      "write_stdin" ->
        session = summary_text(args["session_id"])

        case args["chars"] do
          chars when chars in [nil, ""] ->
            {"Waited for session", session}

          chars when is_binary(chars) ->
            {"Sent input to session", "#{session}: #{String.trim(chars)}"}

          _ ->
            {"Sent input to session", session}
        end

      "apply_patch" ->
        {"Edited", patch_paths(args["input"] || args["patch"])}

      "update_plan" ->
        {"Updated plan", ""}

      "view_image" ->
        {"Viewed image", summary_text(args["path"])}

      "exec" ->
        {"Ran JavaScript", ""}

      "wait" ->
        {"Waited for cell", summary_text(args["cell_id"])}

      "tool_search" ->
        {"Searched tools", summary_text(args["query"])}

      "memory::search" ->
        {"Search shared memory", summary_text(args["query"])}

      "memory::recent" ->
        {"Recent shared worklogs", summary_text(args["agent"])}

      "memory::get" ->
        {"Read shared memory", summary_text(args["id"])}

      "memory::remember" ->
        {"Save shared memory", summary_text(args["kind"])}

      "memory::forget" ->
        {"Forget shared memory", summary_text(args["id"])}

      "clock::sleep" ->
        {"Waited",
         args
         |> Map.drop(["reason"])
         |> Enum.map_join(" ", fn {k, v} -> "#{k}=#{summary_text(v)}" end)}

      "mcp__" <> rest ->
        case String.split(rest, "__", parts: 2) do
          [server, tool] -> {"Called", "#{server} · #{tool}"}
          _ -> {"Called", rest}
        end

      _ ->
        {name, ""}
    end
  end

  defp summary_text(value) when is_binary(value), do: value
  defp summary_text(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp summary_text(_value), do: ""

  defp command_text(cmd) when is_list(cmd), do: Enum.map_join(cmd, " ", &summary_text/1)
  defp command_text(cmd) when is_binary(cmd), do: cmd
  defp command_text(_cmd), do: ""

  defp patch_paths(patch) when is_binary(patch) do
    ~r/^\*\*\* (?:Add|Update|Delete) File: (.+)$/m
    |> Regex.scan(patch, capture: :all_but_first)
    |> Enum.map_join(", ", &hd/1)
  end

  defp patch_paths(_patch), do: ""

  defp tool_plan("update_plan", %{"plan" => plan}) when is_list(plan) do
    for %{"step" => step} = item <- plan, do: %{step: step, status: item["status"] || "pending"}
  end

  defp tool_plan(_name, _args), do: nil

  defp tool_presentation(block, result, turn_status) do
    status =
      case result do
        nil when turn_status == :running -> "running"
        nil -> "pending"
        {_, true, _} -> "error"
        _ -> "success"
      end

    case apply_patch_preview(block, result && elem(result, 0), status, turn_status) do
      %{confirmation: "unconfirmed"} = preview -> {"pending", preview}
      %{confirmation: "failed"} = preview -> {"error", preview}
      preview -> {status, preview}
    end
  end

  defp tool_status_title("apply_patch", _, "error"), do: "Patch failed"
  defp tool_status_title("apply_patch", _, "running"), do: "Patching"
  defp tool_status_title("apply_patch", _, "pending"), do: "Patch unconfirmed"
  defp tool_status_title(_, summary_title, _), do: summary_title

  @doc false
  def apply_patch_preview(%{name: "apply_patch"} = block, result_text, status, turn_status) do
    raw_patch =
      case Map.get(block, :arguments) do
        patch when is_binary(patch) -> patch
        %{"input" => patch} when is_binary(patch) -> patch
        %{"patch" => patch} when is_binary(patch) -> patch
        _ -> nil
      end

    requested_files = GitWorkspace.parse_apply_patch(raw_patch)

    {confirmation, confirmed_files, confirmed_message} =
      case status do
        outcome when outcome in ["success", "error"] ->
          parse_confirmed_patch_result(result_text, outcome == "error")

        "running" ->
          {"running", [], "Applying requested patch…"}

        "pending" ->
          msg =
            if turn_status == :cancelled,
              do: "Turn cancelled before patch application was confirmed.",
              else: "Result unconfirmed — requested patch was not confirmed as applied."

          {"unconfirmed", [], msg}

        _ ->
          {"unconfirmed", [], "Patch outcome is unconfirmed."}
      end

    %{
      requested: requested_files,
      confirmation: confirmation,
      confirmedFiles: confirmed_files,
      confirmedMessage: confirmed_message
    }
  end

  def apply_patch_preview(_block, _result_text, _status, _turn_status), do: nil

  defp parse_confirmed_patch_result(text, error?) do
    case TurnDiffStore.decode_patch_result(text, error?) do
      {:ok, files} ->
        normalized =
          Enum.map(files, fn file ->
            %{
              kind: file["action"] || file["kind"] || "update",
              path: file["from"] || file["path"],
              destination:
                if(is_binary(file["from"]),
                  do: file["path"],
                  else: file["destination"]
                )
            }
          end)

        {"confirmed", normalized, "Confirmed applied to #{length(normalized)} file(s)."}

      {:error, message} ->
        {"failed", [], message}

      {:unconfirmed, message} ->
        {"unconfirmed", [], message}
    end
  end

  # Keep the original result for replay and present memory as plain text in the tool card.
  defp tool_output("memory::" <> _, text) when is_binary(text) do
    case Formata.JSON.decode(text) do
      {:ok, %{} = result} -> {memory_output(result), nil}
      _ -> {text, nil}
    end
  end

  # Native command results are JSON with `output` and `exit_code`.
  defp tool_output(_name, text) when is_binary(text) do
    case Formata.JSON.decode(text) do
      {:ok, %{"output" => output} = result} when is_binary(output) ->
        {output, result["exit_code"]}

      _ ->
        {text, nil}
    end
  end

  defp tool_output(_name, _text), do: {nil, nil}

  defp memory_output(result) do
    records =
      case result do
        %{"results" => []} ->
          "No matching records."

        %{"results" => rows} when is_list(rows) ->
          Enum.map_join(rows, "\n\n", &memory_record/1)

        %{"record" => row, "history" => [_ | _] = history} ->
          memory_record(row) <>
            "\n\nHistory\n" <> Enum.map_join(history, "\n\n", &memory_record/1)

        %{"record" => row} ->
          memory_record(row)

        row ->
          memory_record(row)
      end

    if result["offline"] == true, do: "Offline · local cache\n\n" <> records, else: records
  end

  defp memory_record(%{"provenance" => %{} = source} = row) do
    origin =
      [
        if(is_binary(source["host"]), do: "Host " <> source["host"]),
        if(is_binary(source["agent"]), do: "Agent " <> source["agent"])
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" · ")

    details =
      [
        row["kind"],
        row["observed_at"],
        row["status"],
        memory_sync_label(row["sync"])
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" · ")

    [origin, details, row["title"], row["content"], row["id"]]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("\n")
  end

  defp memory_record(%{"sync" => sync} = row) when sync in ~w(pending failed synced),
    do: memory_sync_label(sync) <> "\n" <> Formata.JSON.encode!(row, pretty: true)

  defp memory_record(other), do: Formata.JSON.encode!(other, pretty: true)

  defp memory_sync_label("pending"), do: "Sync pending"
  defp memory_sync_label("failed"), do: "Sync failed"
  defp memory_sync_label("synced"), do: "Synced"
  defp memory_sync_label(_), do: nil

  defp ordered_blocks(socket, message, blocks, turn_status) do
    blocks
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{type: :text, text: text}, index} when is_binary(text) and text != "" ->
        [%{type: "text", id: "#{message.id}:text:#{index}", text: text}]

      {%{type: :thinking, thinking: text}, index} when is_binary(text) and text != "" ->
        [%{type: "reasoning", id: "#{message.id}:reasoning:#{index}", text: text}]

      {%{type: :tool_call} = block, _index} ->
        [socket |> tool_view(message, block, turn_status) |> Map.put(:type, "tool")]

      _other ->
        []
    end)
  end

  # Only the explicit `:compaction_summary` role is a context compaction.
  defp message_author(:user), do: "You"
  defp message_author(:assistant), do: "Sigma"
  defp message_author(:compaction_summary), do: "Context compaction"
  defp message_author(:tool_result), do: "Tool result"
  defp message_author(:system), do: "System"
  defp message_author(:branch_summary), do: "Branch summary"

  defp message_author(role) when is_atom(role) and not is_nil(role),
    do: role |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  defp message_author(_role), do: "Message"

  defp queue_chat_message(socket, message) do
    order = socket.assigns.chat_order

    order =
      if Map.has_key?(socket.assigns.display_messages, message.id) and message.id in order,
        do: order,
        else: order ++ [message.id]

    socket
    |> assign(:chat_order, order)
    |> update(:display_messages, &Map.put(&1, message.id, message))
    |> update(:chat_pending, &MapSet.put(&1, message.id))
    |> schedule_chat_flush()
  end

  defp queue_chat_state(socket) do
    case List.last(socket.assigns.chat_order) do
      nil -> schedule_chat_flush(socket)
      id -> queue_chat_message(socket, socket.assigns.display_messages[id])
    end
  end

  defp schedule_chat_flush(%{assigns: %{chat_flush_timer: nil}} = socket),
    do: assign(socket, :chat_flush_timer, Process.send_after(self(), :flush_chat, 40))

  defp schedule_chat_flush(socket), do: socket

  defp flush_chat(socket) do
    socket |> assign(:chat_flush_timer, nil) |> push_pending_chat()
  end

  defp push_pending_chat(socket) do
    pending = socket.assigns.chat_pending
    socket = assign(socket, :chat_pending, MapSet.new())

    if socket.assigns.chat_order == [] do
      push_chat_snapshot(socket)
    else
      # A changed message re-sends its whole item, keyed by the item's first id.
      Enum.reduce(chat_groups(socket), socket, fn [%{id: id} | _] = group, socket ->
        if Enum.any?(group, &MapSet.member?(pending, &1.id)) do
          sequence = Map.get(socket.assigns.chat_sequences, id, 0) + 1

          socket
          |> update(:chat_sequences, &Map.put(&1, id, sequence))
          |> push_event("chat:event", %{
            id: "messages",
            conversation_id: socket.assigns.session_id,
            type: "chat.message",
            message_id: id,
            sequence: sequence,
            message: chat_item(socket, group),
            runtime: chat_runtime(socket),
            admission: chat_admission(socket)
          })
        else
          socket
        end
      end)
    end
  end

  defp chat_snapshot(socket, metadata) do
    %{
      id: "messages",
      conversation_id: socket.assigns.session_id,
      type: "chat.snapshot",
      messages: chat_messages(socket),
      sequences: socket.assigns.chat_sequences,
      metadata: metadata,
      runtime: chat_runtime(socket),
      admission: chat_admission(socket)
    }
  end

  defp push_chat_snapshot(socket) do
    push_event(socket, "chat:event", chat_snapshot(socket, socket.assigns.chat_initial.metadata))
  end

  defp replace_chat_snapshot(socket, metadata) do
    snapshot = chat_snapshot(socket, metadata)
    socket |> assign(:chat_initial, snapshot) |> push_event("chat:event", snapshot)
  end

  defp finish_chat_message(socket, id) do
    if socket.assigns.streaming_message_id == id,
      do: assign(socket, :streaming_message_id, nil),
      else: socket
  end

  defp chat_scope?(socket, params) do
    params["id"] == "messages" and params["conversation_id"] == socket.assigns.session_id
  end

  defp assistant_content_blocks(content) when is_binary(content),
    do: [%{type: :text, text: content}]

  defp assistant_content_blocks(content) when is_list(content), do: content

  defp turn_summary_for(message, socket) do
    turn_id = message_turn_id(message)

    if socket.assigns.turn_last_message_ids[turn_id] == message.id do
      metrics = socket.assigns.session_metrics

      turns = metrics[:turns] || metrics["turns"] || %{}

      case turns[turn_id] do
        %{status: :failed, terminal_reason: reason, request_ids: ids} = summary
        when is_binary(reason) and is_list(ids) ->
          requests = metrics[:requests] || metrics["requests"] || %{}

          failed_providers =
            for id <- ids,
                %{status: :failed, provider: provider} <- [requests[id]],
                uniq: true,
                do: provider

          case failed_providers do
            [provider] -> Map.put(summary, :provider, provider_label(socket, provider))
            _ -> summary
          end

        summary ->
          summary
      end
    end
  end

  defp provider_label(socket, provider_id) do
    Enum.find_value(socket.assigns.model_options, provider_id, fn model ->
      if model.provider_id == provider_id, do: model.provider_name
    end)
  end

  defp message_turn_id(message), do: ToolCallIndex.turn_id(message)

  defp user_content(content) when is_binary(content), do: content

  defp user_content(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{type: :text, text: text} -> text
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp user_content(_), do: ""

  defp user_images(content) when is_list(content) do
    images = Enum.filter(content, &match?(%{type: :image}, &1))

    case ImageAttachments.data_urls(images) do
      {:ok, urls} -> urls
      {:error, _reason} -> []
    end
  end

  defp user_images(_), do: []

  defp format_tool_args(args) when is_map(args) do
    Formata.JSON.encode!(args, pretty: true)
  rescue
    _ -> inspect(args)
  end

  defp format_tool_args(args), do: inspect(args)

  defp format_tool_call_args(%{arguments: args}), do: format_tool_args(args)

  defp format_tool_call_args(%{partial_json: partial_json}) when is_binary(partial_json),
    do: partial_json

  defp format_tool_call_args(_), do: ""

  defp render_tool_result_content(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{type: :text, text: text} -> text
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp render_tool_result_content(content) when is_binary(content), do: content
  defp render_tool_result_content(_), do: ""

  defp tool_result_view(message) do
    images = message.content |> List.wrap() |> Enum.filter(&match?(%{type: :image}, &1))

    urls =
      case ImageAttachments.tool_data_urls(images) do
        {:ok, urls} -> urls
        {:error, _reason} -> []
      end

    {render_tool_result_content(message.content), message.is_error, urls}
  end

  @doc false
  def split_messages(messages) do
    pairs = ToolCallIndex.history(messages)

    {visible, results} =
      Enum.reduce(pairs.entries, {[], %{}}, fn
        {msg, {:matched, key}}, {visible, results} ->
          {visible, Map.put(results, key, tool_result_view(msg))}

        {_, :duplicate}, acc ->
          acc

        {msg, _}, {visible, results} ->
          {[msg | visible], results}
      end)

    {Enum.reverse(visible), results, pairs.owners}
  end

  defp live_display_messages(snapshot, agent) do
    status = Sigma.Agent.status(agent)

    if active_runtime_phase?(status.phase) do
      # The Agent starts with repaired Provider messages. Keep saved historical
      # calls in the display while its current turn supplies live message frames.
      saved = display_messages(snapshot)
      live = Sigma.Agent.messages(agent)
      by_id = Map.new(live, &{&1.id, &1})
      saved_ids = MapSet.new(saved, & &1.id)

      Enum.map(saved, fn message ->
        case by_id[message.id] do
          nil -> message
          current -> if message_turn_id(current) == status.turn_id, do: current, else: message
        end
      end) ++ Enum.reject(live, &MapSet.member?(saved_ids, &1.id))
    else
      display_messages(snapshot)
    end
  catch
    :exit, _reason -> display_messages(snapshot)
  end

  defp display_messages(snapshot), do: Map.get(snapshot, :display_messages) || snapshot.messages

  defp load_native_plan(workdir, session_id) do
    case Sigma.Agent.Runtime.lookup(workdir, session_id, :writer) do
      nil ->
        {:error, :plan_journal_unavailable}

      writer ->
        with {:ok, selected} <- Sigma.Session.Writer.selected_journal(writer) do
          PlanProjection.latest_entries(selected.entries, leaf_id: selected.leaf_id)
        end
    end
  catch
    :exit, _ -> {:error, :plan_journal_unavailable}
  end

  defp refreshed_native_plan(workdir, session_id, previous) do
    case load_native_plan(workdir, session_id) do
      {:ok, snapshot} -> snapshot
      {:error, _} -> previous
    end
  end

  defp transcript_data(messages) do
    {visible, tool_results, tool_call_to_msg} = split_messages(messages)
    {display_messages, turn_last_message_ids} = index_display_messages(visible)

    %{
      chat_order: Enum.map(visible, & &1.id),
      display_messages: display_messages,
      turn_last_message_ids: turn_last_message_ids,
      tool_results: tool_results,
      tool_call_to_msg: tool_call_to_msg,
      last_assistant_message_id:
        Enum.find_value(Enum.reverse(visible), fn
          %{role: :assistant, id: id} -> id
          _ -> nil
        end)
    }
  end

  defp index_display_messages(messages) do
    Enum.reduce(messages, {%{}, %{}}, fn message, {by_id, last_by_turn} ->
      turn_id = message_turn_id(message)

      last_by_turn =
        if is_binary(turn_id) and message.role in [:user, :assistant] and
             not hidden_chat_message?(message),
           do: Map.put(last_by_turn, turn_id, message.id),
           else: last_by_turn

      {Map.put(by_id, message.id, message), last_by_turn}
    end)
  end

  # Only message_end settles a tool. A start or progress frame cannot prove success.
  defp stream_display_message(socket, %{role: :tool_result}), do: socket

  defp stream_display_message(socket, message) do
    previous_id = Map.get(socket.assigns.turn_last_message_ids, message_turn_id(message))
    previous_assistant_id = socket.assigns.last_assistant_message_id

    new_assistant? =
      message.role == :assistant and not Map.has_key?(socket.assigns.display_messages, message.id)

    {by_id, last_by_turn} = index_display_messages([message])
    turn_id = message_turn_id(message)

    socket =
      socket
      |> assign(:display_messages, Map.merge(socket.assigns.display_messages, by_id))
      |> assign(
        :turn_last_message_ids,
        Map.merge(socket.assigns.turn_last_message_ids, last_by_turn)
      )
      |> queue_chat_message(message)

    socket =
      if new_assistant? do
        socket = assign(socket, :last_assistant_message_id, message.id)

        case Map.get(socket.assigns.display_messages, previous_assistant_id) do
          nil -> socket
          previous -> queue_chat_message(socket, previous)
        end
      else
        socket
      end

    if previous_id && previous_id != message.id && is_binary(turn_id) do
      case Map.get(socket.assigns.display_messages, previous_id) do
        nil -> socket
        previous -> queue_chat_message(socket, previous)
      end
    else
      socket
    end
  end

  # Keep the first settled result, as in ToolCallIndex.history/1. An early
  # result waits in tool_results until the owning assistant is projected.
  defp record_tool_result(socket, %{tool_call_id: call_id} = message) when is_binary(call_id) do
    key = ToolCallIndex.result_key(socket.assigns.tool_call_to_msg, message)

    if Map.has_key?(socket.assigns.tool_results, key) do
      socket
    else
      socket =
        socket
        |> update(:tool_results, &Map.put(&1, key, tool_result_view(message)))
        |> queue_tool_parent(key)

      case PlanProjection.latest([message]) do
        nil -> socket
        plan -> assign(socket, :native_plan, plan)
      end
    end
  end

  defp record_tool_result(socket, _message), do: socket

  defp queue_tool_parent(socket, call_id) do
    case Map.get(socket.assigns.tool_call_to_msg, call_id) do
      nil ->
        socket

      %{id: parent_id} = parent ->
        queue_chat_message(socket, Map.get(socket.assigns.display_messages, parent_id, parent))
    end
  end

  defp finish_live_turn(socket, phase) do
    socket
    |> assign(
      turn_in_flight: false,
      streaming_message_id: nil,
      runtime_status: phase,
      provider_retry: nil
    )
    |> refresh_continue_button()
    |> refresh_turn_diffs()
    |> refresh_workspace_diff_summary()
  end

  defp refresh_continue_button(socket) do
    socket = queue_chat_state(socket)

    case Map.get(socket.assigns.display_messages, socket.assigns.last_assistant_message_id) do
      nil -> socket
      message -> queue_chat_message(socket, message)
    end
  end

  defp refresh_metric_messages(socket, fact, attrs, metrics_state) do
    turn_id = attrs[:turn_id] || attrs["turn_id"]
    request_id = attrs[:request_id] || attrs["request_id"]
    request = Map.get(metrics_state.requests, request_id) || %{}
    message_id = attrs[:message_id] || attrs["message_id"] || request[:message_id]

    tool_message_ids =
      if fact == :turn_finished do
        socket.assigns.tool_call_to_msg
        |> Map.values()
        |> Enum.map(& &1.id)
        |> Enum.uniq()
        |> Enum.filter(fn id ->
          message_turn_id(socket.assigns.display_messages[id]) == turn_id
        end)
      else
        []
      end

    ids =
      [
        if(
          fact in [
            :turn_started,
            :turn_finished,
            :request_finished,
            :request_usage,
            :tool_finished
          ],
          do: Map.get(socket.assigns.turn_last_message_ids, turn_id || request[:turn_id])
        ),
        if(fact in [:request_finished, :request_usage], do: message_id)
      ]
      |> Kernel.++(tool_message_ids)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Enum.reduce(ids, socket, fn id, socket ->
      case Map.get(socket.assigns.display_messages, id) do
        nil -> socket
        message -> queue_chat_message(socket, message)
      end
    end)
  end

  defp message_metrics(usage) when is_map(usage) do
    %{
      input_tokens_total: Map.get(usage, :input) || Map.get(usage, "input"),
      output_tokens_total: Map.get(usage, :output) || Map.get(usage, "output")
    }
  end

  defp request_metrics_for(message, session_metrics) when is_map(session_metrics) do
    requests = session_metrics[:requests] || session_metrics["requests"] || %{}

    durable =
      requests
      |> Map.values()
      |> Enum.filter(&(&1.message_id == message.id))
      |> Enum.sort_by(&{&1.started_at || "", &1.request_id})

    case {durable, message.usage} do
      {[], usage} when is_map(usage) ->
        [
          message_metrics(usage)
          |> Map.put(:status, :unknown)
          |> Map.put(:usage_status, :legacy)
        ]

      _ ->
        durable
    end
  end

  defp request_metrics_for(_message, _session_metrics), do: []

  defp runtime_phase_label(:loading), do: "Loading…"
  defp runtime_phase_label(:idle), do: "Ready"
  defp runtime_phase_label(:completed), do: "Completed"
  defp runtime_phase_label(:failed), do: "Failed"
  defp runtime_phase_label(:cancelled), do: "Cancelled"
  defp runtime_phase_label(:interrupted), do: "Interrupted"
  defp runtime_phase_label(:waiting_provider), do: "Waiting for provider…"
  defp runtime_phase_label(:streaming_provider), do: "Receiving model output…"
  defp runtime_phase_label(:running_tools), do: "Running tools…"
  defp runtime_phase_label(:waiting_permission), do: "Waiting for approval…"
  defp runtime_phase_label(:waiting_elicitation), do: "Waiting for input…"
  defp runtime_phase_label(:session_operation), do: "Preparing recovery…"
  defp runtime_phase_label(:cancelling), do: "Cancelling…"
  defp runtime_phase_label(:compacting), do: "Compacting context…"
  defp runtime_phase_label(:queued), do: "Queued…"
  defp runtime_phase_label(_phase), do: "Working…"

  defp runtime_label(:streaming_provider, %{}), do: "Retrying model request…"
  defp runtime_label(phase, _retry), do: runtime_phase_label(phase)

  defp retry_delay_label(delay_ms) when rem(delay_ms, 1_000) == 0,
    do: "#{div(delay_ms, 1_000)} s"

  defp retry_delay_label(delay_ms), do: "#{delay_ms / 1_000} s"

  defp fork_boundary_label(%{message_id: :all}), do: "latest completed turn"

  defp fork_boundary_label(%{message_id: message_id, boundary_turn_id: turn_id}) do
    if is_binary(turn_id), do: "turn #{turn_id}", else: "message #{message_id}"
  end

  defp display_model(provider_id, model_id) when is_binary(provider_id) and is_binary(model_id),
    do: "#{provider_id}/#{model_id}"

  defp display_model(_provider_id, _model_id), do: "unknown"

  defp fork_boundary_turn_id(_messages, :all), do: nil

  defp fork_boundary_turn_id(messages, message_id) do
    Enum.find_value(messages, fn message ->
      if message.id == message_id and is_map(message.metadata) do
        message.metadata[:turn_id] || message.metadata["turn_id"]
      end
    end)
  end

  defp session_status_class(false, _turn_in_flight), do: "is-loading"
  defp session_status_class(true, true), do: "is-running"
  defp session_status_class(true, false), do: "is-ready"

  defp current_session_title(sessions, session_id) do
    title =
      Enum.find_value(sessions, fn session ->
        if session.session_id == session_id, do: session.title
      end)

    session_display_title(title, session_id)
  end

  defp current_session_unnamed?(sessions, session_id) do
    title =
      Enum.find_value(sessions, fn session ->
        if session.session_id == session_id, do: session.title
      end)

    unnamed_session?(title, session_id)
  end

  defp session_display_title(title, session_id) do
    if unnamed_session?(title, session_id), do: "Untitled session", else: title
  end

  defp unnamed_session?(title, session_id), do: title in [nil, "", session_id]

  defp short_session_id(session_id) when is_binary(session_id), do: String.slice(session_id, 0, 8)
  defp short_session_id(_session_id), do: ""

  defp non_negative_integer(value) when is_integer(value) and value >= 0, do: value

  defp non_negative_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number >= 0 -> number
      _ -> nil
    end
  end

  defp non_negative_integer(_value), do: nil

  defp positive_integer(value) do
    case non_negative_integer(value) do
      number when is_integer(number) and number > 0 -> number
      _ -> nil
    end
  end

  defp model_options(system_config, active_provider_id) do
    system_config
    |> Models.available()
    |> Enum.sort_by(fn model ->
      {model.provider_id != active_provider_id, model.provider_name, model.provider_id}
    end)
    |> Enum.map(fn model ->
      %{
        value: model_option_value(model.provider_id, model.model_id),
        label: model.name,
        description: model.provider_name,
        provider_name: model.provider_name,
        provider_id: model.provider_id,
        model_id: model.model_id
      }
    end)
  end

  defp context_limit_options(current) do
    quick = [
      {"256k", 256_000},
      {"384k", 384_000},
      {"500k", 500_000},
      {"768k", 768_000},
      {"1M", 1_000_000}
    ]

    if Enum.any?(quick, &(elem(&1, 1) == current)),
      do: quick,
      else: [{"#{current} tokens", current} | quick]
  end

  defp model_option_value(provider_id, model_id) do
    Formata.JSON.encode!(%{"provider_id" => provider_id, "model_id" => model_id})
  end

  defp agent_model(provider_config, provider_id, model_id) do
    metadata =
      provider_config
      |> Map.get("models", [])
      |> List.wrap()
      |> Enum.find(%{}, &(to_model_id(&1) == model_id))

    metadata =
      case metadata do
        model when is_map(model) -> model
        _ -> %{}
      end

    Map.merge(metadata, %{id: model_id, api: provider_id, provider: provider_id})
  end

  defp model_context_window(model) when is_map(model) do
    [
      :context_window,
      "context_window",
      :contextWindow,
      "contextWindow",
      :context_length,
      "context_length",
      :contextLength,
      "contextLength",
      :max_context_tokens,
      "max_context_tokens",
      :maxContextTokens,
      "maxContextTokens",
      :input_token_limit,
      "input_token_limit",
      :inputTokenLimit,
      "inputTokenLimit"
    ]
    |> Enum.find_value(fn key -> positive_integer(Map.get(model, key)) end)
  end

  defp parse_model_option_value(value) when is_binary(value) do
    case Formata.JSON.decode(value) do
      {:ok, %{"provider_id" => provider_id, "model_id" => model_id}}
      when is_binary(provider_id) and is_binary(model_id) ->
        {:ok, provider_id, model_id}

      _ ->
        :error
    end
  end

  defp parse_model_option_value(_), do: :error

  defp to_model_id(%{"id" => id}) when is_binary(id), do: id
  defp to_model_id(%{id: id}) when is_binary(id), do: id
  defp to_model_id(id) when is_binary(id), do: id
  defp to_model_id(_), do: ""

  defp normalize_user_question_request(request) do
    options = request |> Map.get(:options, []) |> normalize_user_question_options()
    placeholder = Map.get(request, :placeholder)

    {options, placeholder} =
      maybe_promote_user_question_placeholder_examples(options, placeholder)

    %{
      question: Map.get(request, :question, ""),
      options: options,
      allow_freeform: Map.get(request, :allow_freeform, true),
      placeholder: placeholder,
      source: request[:source],
      tool_call_id: request[:tool_call_id],
      arguments: request[:arguments]
    }
  end

  defp normalize_user_question_options(options) when is_list(options) do
    options
    |> Enum.map(&normalize_user_question_option/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_user_question_options(_options), do: []

  defp normalize_user_question_option(option) when is_binary(option) do
    label = String.trim(option)
    if label == "", do: nil, else: %{label: label, value: label, description: nil}
  end

  defp normalize_user_question_option(option) when is_map(option) do
    label =
      option |> Map.get(:label, Map.get(option, "label", "")) |> to_string() |> String.trim()

    value = option |> Map.get(:value, Map.get(option, "value", label)) |> to_string()
    description = Map.get(option, :description, Map.get(option, "description"))

    if label == "" do
      nil
    else
      %{label: label, value: value, description: description}
    end
  end

  defp normalize_user_question_option(_option), do: nil

  defp maybe_promote_user_question_placeholder_examples([], placeholder)
       when is_binary(placeholder) do
    case user_question_example_options_from_placeholder(placeholder) do
      [] -> {[], placeholder}
      options -> {options, nil}
    end
  end

  defp maybe_promote_user_question_placeholder_examples(options, placeholder),
    do: {options, placeholder}

  defp user_question_example_options_from_placeholder(placeholder) do
    placeholder
    |> String.trim()
    |> String.replace(~r/^(e\.g\.?|eg\.?|for example|examples?)[:,]?\s*/i, "")
    |> String.split(~r/\s*(?:,|;|\||\/|\bor\b)\s*/u, trim: true)
    |> Enum.map(&String.trim(&1, " \"'`"))
    |> Enum.reject(&(&1 == ""))
    |> case do
      [_single] -> []
      examples -> Enum.map(examples, &%{label: &1, value: &1, description: nil})
    end
  end

  defp upsert_user_question(questions, question) do
    questions
    |> remove_user_question(question.id)
    |> Kernel.++([question])
  end

  defp remove_user_question(questions, question_id) do
    Enum.reject(questions, &(&1.id == question_id))
  end

  defp reply_to_user_question(socket, question_id, reply) do
    case Sigma.Agent.Runtime.answer_question(
           socket.assigns.workdir,
           socket.assigns.session_id,
           socket.assigns.agent,
           question_id,
           reply
         ) do
      :ok ->
        {:noreply,
         update(socket, :pending_user_questions, &remove_user_question(&1, question_id))}

      {:error, reason} ->
        {:noreply,
         put_flash(socket, :error, "Could not answer question: #{format_load_error(reason)}")}
    end
  end

  defp user_question_answer(params) do
    [params["answer"], params["selected_answer"]]
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.find("", &(&1 != ""))
  end

  defp submit_prompt(socket, prompt, delivery \\ {"prompt.submit", %{}})

  defp submit_prompt(socket, %{content: content, prepared_resources: resources}, delivery) do
    submit_prompt(socket, content, delivery, prepared_resources: resources)
  end

  defp submit_prompt(socket, prompt, delivery), do: submit_prompt(socket, prompt, delivery, [])

  defp interactive_prompt_context(socket) do
    agent = socket.assigns.agent

    %{
      repo_path: socket.assigns.workdir,
      sessions_dir: socket.assigns.sessions_dir,
      interactive_approvals: true,
      question_resolver: fn request, tool_opts ->
        Sigma.Agent.ask_user_question(agent, request, tool_opts)
      end
    }
  end

  defp submit_prompt(socket, prompt, delivery, prompt_opts) do
    context = Map.put(interactive_prompt_context(socket), :prompt_opts, prompt_opts)

    submit_agent_prompt(
      socket.assigns.agent,
      socket.assigns.session_id,
      context,
      prompt,
      delivery
    )
  end

  defp submit_agent_prompt(agent, session_id, context, prompt, {type, payload}) do
    with :ok <- Sigma.Web.ProtocolSessionOptions.validate_agent_model(agent),
         {:ok, command} <-
           Sigma.Protocol.Envelope.command(type, session_id, Map.put(payload, "content", prompt)),
         {:ok, %{payload: payload}} <- Sigma.Agent.PublicRuntime.execute(command, context) do
      protocol_admission(payload)
    else
      {:error, %{error: %{code: "prompt_rejected", details: %{"reason" => "turn_mismatch"}}}} ->
        {:rejected, :turn_mismatch}

      {:error, %{error: %{code: "prompt_rejected", details: %{"reason" => "turn_active"}}}} ->
        {:rejected, :turn_active}

      {:error, %{error: %{code: "prompt_rejected", details: %{"message" => message}}}}
      when is_binary(message) ->
        {:rejected, {:runtime_message, message}}

      {:error, %{error: error}} ->
        {:rejected, error.code}

      {:error, reason} ->
        {:rejected, reason}
    end
  end

  defp protocol_admission(%{
         "status" => status,
         "messageId" => message_id,
         "turnId" => turn_id
       })
       when status in [
              "accepted",
              "already_admitted",
              "queued_as_steering",
              "queued_as_follow_up"
            ] do
    {String.to_existing_atom(status), %{message_id: message_id, turn_id: turn_id}}
  end

  defp protocol_admission(_payload), do: {:rejected, :invalid_protocol_admission}

  defp edit_checkpoint(socket, message) do
    if retryable_message?(message), do: pending_checkpoint(socket, message.id), else: {:ok, nil}
  end

  defp pending_checkpoint(socket, message_id) do
    with {:ok, checkpoint} <-
           Sigma.Session.Log.retry_checkpoint(socket.assigns.storage_path, message_id) do
      replacement_model =
        if is_binary(checkpoint.current_provider_id) and is_binary(checkpoint.current_model_id) and
             {checkpoint.provider_id, checkpoint.model_id} !=
               {checkpoint.current_provider_id, checkpoint.current_model_id} do
          [provider_id: checkpoint.current_provider_id, model_id: checkpoint.current_model_id]
        end

      {:ok,
       %{
         message_id: message_id,
         replacement_model: replacement_model,
         operation_id: new_operation_id("retry"),
         expected_source_revision: checkpoint.source_revision,
         expected_source_leaf: checkpoint.source_leaf_id
       }}
    end
  end

  defp start_checkpoint_retry(socket, pending, opts) do
    result =
      with :ok <- Sigma.Web.ProtocolSessionOptions.validate_agent_model(socket.assigns.agent) do
        Sigma.Agent.Runtime.retry_turn(
          socket.assigns.workdir,
          socket.assigns.session_id,
          socket.assigns.sessions_dir,
          pending.message_id,
          opts ++
            (pending[:replacement_model] || []) ++
            [
              prompt_opts:
                Sigma.Agent.PublicRuntime.prompt_opts(
                  interactive_prompt_context(socket),
                  socket.assigns.agent
                ),
              operation_id: pending.operation_id,
              expected_source_revision: pending.expected_source_revision,
              expected_source_leaf: pending.expected_source_leaf
            ]
        )
      end

    case result do
      {:ok, _retry} ->
        {:noreply,
         socket
         |> assign(pending_retry: nil, pending_edit: nil)
         |> put_flash(:info, "Started a new turn from the selected checkpoint.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:pending_retry, nil)
         |> put_flash(:error, retry_error_message(reason))}
    end
  end

  defp retry_message(socket, msg_id) do
    with {:ok, messages} <- Sigma.Session.Log.replay(socket.assigns.storage_path),
         {:ok, prompt} <- find_retry_prompt(messages, msg_id) do
      case prompt_admission(socket, submit_prompt(socket, prompt)) do
        {:accepted, _status, socket} -> {:noreply, socket}
        {:rejected, socket} -> {:noreply, socket}
      end
    else
      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Could not find that message to retry.")}

      {:error, :not_retryable} ->
        {:noreply, put_flash(socket, :error, "Only text or image messages can be retried.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not retry that message.")}
    end
  end

  defp find_retry_prompt(messages, msg_id) do
    case Enum.find(messages, &(&1.id == msg_id)) do
      %{role: :user, content: content} ->
        retry_prompt_content(content)

      nil ->
        {:error, :not_found}

      _message ->
        {:error, :not_retryable}
    end
  end

  defp retryable_message?(%{role: :user, metadata: metadata}) when is_map(metadata) do
    turn_id = metadata[:turn_id] || metadata["turn_id"]
    is_binary(turn_id) and turn_id != ""
  end

  defp retryable_message?(_message), do: false

  defp retry_prompt_content(content) when is_binary(content) do
    case String.trim(content) do
      "" -> {:error, :not_retryable}
      prompt -> {:ok, prompt}
    end
  end

  defp retry_prompt_content(content) when is_list(content) do
    text_and_images =
      Enum.filter(content, fn
        %{type: :text, text: text} when is_binary(text) -> String.trim(text) != ""
        %{type: :image} -> true
        _ -> false
      end)

    images = Enum.filter(text_and_images, &match?(%{type: :image}, &1))

    with :ok <- if(images == [], do: :ok, else: validate_retry_images(images)),
         false <- text_and_images == [] do
      {:ok, text_and_images}
    else
      _ -> {:error, :not_retryable}
    end
  end

  defp retry_prompt_content(_content), do: {:error, :not_retryable}

  defp validate_retry_images(images) do
    case ImageAttachments.validate_images(images) do
      {:ok, _images} -> :ok
      {:error, _reason} -> {:error, :not_retryable}
    end
  end

  @impl true
  def handle_event(
        event,
        _params,
        %{assigns: %{subagents_recovery_error: reason}} = socket
      )
      when event in [
             "send_prompt",
             "continue_session",
             "retry_message",
             "prepare_retry",
             "confirm_retry",
             "submit_edit",
             "compact_session"
           ] and reason in [:recovery_required, :cleanup_unconfirmed] do
    socket = put_flash(socket, :error, subagent_recovery_message())

    if event == "send_prompt",
      do: {:reply, %{status: "rejected"}, socket},
      else: {:noreply, socket}
  end

  def handle_event("chat.sync", params, socket) do
    if chat_scope?(socket, params),
      do: {:reply, %{status: "ok"}, push_chat_snapshot(socket)},
      else: {:reply, %{status: "error", message: "Conversation is unavailable."}, socket}
  end

  def handle_event("chat.send", params, socket) do
    if chat_scope?(socket, params) and is_binary(params["text"]) do
      prompt =
        params
        |> Map.take(["images", "intent", "target_turn_id"])
        |> Map.put("value", params["text"])

      case handle_event("send_prompt", prompt, socket) do
        {:reply, %{status: status}, socket}
        when status in ["accepted", "queued_as_steering", "queued_as_follow_up"] ->
          {:reply, %{status: "ok", admission: status, request_id: params["request_id"]},
           queue_chat_state(socket)}

        {:reply, _, socket} ->
          {:reply,
           %{
             status: "error",
             message:
               socket.assigns.flash["error"] || socket.assigns.flash["info"] || "Prompt rejected."
           }, socket}
      end
    else
      {:reply, %{status: "error", message: "Conversation is unavailable."}, socket}
    end
  end

  # A late click can arrive after the last item started and the queue panel
  # unmounted. Keep the target and any conflict notice on the session itself.
  def handle_event("queue.remove", %{"message" => id, "revision" => revision}, socket) do
    case Sigma.Web.SessionPromptQueue.remove(socket, id, revision) do
      {:ok, _} -> {:noreply, socket}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("chat.stop", params, socket) do
    with true <- chat_scope?(socket, params),
         id when is_binary(id) and id != "" <- params["target_turn_id"],
         {:ok, socket} <- request_cancel(socket, %{"expectedTurnId" => id}, :turn) do
      {:reply, %{status: "ok"}, queue_chat_state(socket)}
    else
      {:error, message} -> {:reply, %{status: "error", message: message}, socket}
      _ -> {:reply, %{status: "error", message: "Turn is unavailable."}, socket}
    end
  end

  def handle_event("chat.action", %{"message_id" => id, "action" => action} = params, socket) do
    message = socket.assigns.display_messages[id]

    if (chat_scope?(socket, params) and message) &&
         Enum.any?(chat_message(socket, message).actions, &(&1.id == action)) do
      {:noreply, socket} = handle_event(action, %{"msg-id" => id}, socket)
      {:reply, %{status: "ok"}, queue_chat_state(socket)}
    else
      {:reply, %{status: "error", message: "Message action is unavailable."}, socket}
    end
  end

  def handle_event("chat.action", _params, socket),
    do: {:reply, %{status: "error", message: "Message action is unavailable."}, socket}

  def handle_event("chat.retry", params, socket),
    do: handle_event("chat.action", Map.put(params, "action", "prepare_retry"), socket)

  @impl true
  def handle_event("theme_changed", _, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("fork_session", _, socket) do
    prepare_fork(socket, socket.assigns.session_id, :all)
  end

  @impl true
  def handle_event("fork_at", %{"msg-id" => msg_id}, socket) do
    prepare_fork(socket, socket.assigns.session_id, {:at, msg_id})
  end

  def handle_event("cancel_fork", _params, socket) do
    {:noreply, assign(socket, :pending_fork, nil)}
  end

  def handle_event("confirm_fork", _params, %{assigns: %{pending_fork: nil}} = socket) do
    {:noreply, socket}
  end

  def handle_event("confirm_fork", params, socket) do
    pending = socket.assigns.pending_fork
    title = params |> Map.get("title", "") |> String.trim()

    if title == "" do
      {:noreply, put_flash(socket, :error, "Enter a title for the new session.")}
    else
      opts = [
        operation_id: pending.operation_id,
        expected_source_revision: pending.expected_source_revision,
        expected_source_leaf: pending.expected_source_leaf,
        recovery: pending[:recovery] == true,
        title: title,
        session_start_source: "fork",
        fork_boundary_leaf: pending.expected_source_leaf
      ]

      case fork_with_new_id(socket, pending.source_session_id, pending.message_id, opts) do
        {:ok, new_id} ->
          socket = assign(socket, :pending_fork, nil)

          if params["switch"] == "true" do
            {:noreply, handle_fork_result(socket, {:ok, new_id})}
          else
            {:noreply,
             socket
             |> refresh_session_list()
             |> put_flash(:info, "Fork created without starting a model request.")}
          end

        {:error, reason} ->
          {:noreply,
           socket
           |> assign(:pending_fork, nil)
           |> handle_fork_result({:error, reason})}
      end
    end
  end

  @impl true
  def handle_event("session_menu_action", %{"value" => action, "session" => s}, socket) do
    case action do
      "rename" ->
        {:noreply, assign(socket, :renaming_session, s)}

      "fork" ->
        prepare_fork(socket, s, :all)

      "archive" ->
        case Sigma.Web.WorktreeLifecycle.archive_session(
               socket.assigns.workdir,
               s,
               socket.assigns.sessions_dir
             ) do
          {:ok, _result} ->
            {:ok, sessions} =
              Sigma.Session.Log.list_session_summaries(socket.assigns.sessions_dir)

            socket =
              socket
              |> assign(:sessions, sessions)
              |> maybe_refresh_worktree_lifecycle(s)
              |> put_flash(:info, "Session archived. Worktree directory was kept.")

            {:noreply, socket}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, Sigma.Web.OperationError.message(reason))}
        end

      "delete" ->
        case Sigma.Agent.Runtime.delete_session(
               socket.assigns.workdir,
               s,
               socket.assigns.sessions_dir
             ) do
          {:ok, _deleted} ->
            {:ok, sessions} =
              Sigma.Session.Log.list_session_summaries(socket.assigns.sessions_dir)

            socket = assign(socket, :sessions, sessions)

            if s == socket.assigns.session_id do
              {:noreply,
               push_navigate(socket, to: ~p"/repository/#{socket.assigns.encoded_repository}")}
            else
              {:noreply, socket}
            end

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, Sigma.Web.OperationError.message(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("archive_current_session", _params, socket) do
    case Sigma.Web.WorktreeLifecycle.archive_session(
           socket.assigns.workdir,
           socket.assigns.session_id,
           socket.assigns.sessions_dir
         ) do
      {:ok, _result} ->
        {:ok, sessions} =
          Sigma.Session.Log.list_session_summaries(socket.assigns.sessions_dir)

        {:noreply,
         socket
         |> assign(:sessions, sessions)
         |> assign(:worktree_lifecycle, load_worktree_lifecycle(socket))
         |> put_flash(:info, "Session archived. Worktree directory was kept.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Sigma.Web.OperationError.message(reason))}
    end
  end

  @impl true
  def handle_event("cleanup_current_worktree", _params, socket) do
    case Sigma.Web.WorktreeLifecycle.cleanup_worktree(
           socket.assigns.workdir,
           socket.assigns.session_id,
           socket.assigns.sessions_dir
         ) do
      {:ok, _result} ->
        {:noreply,
         socket
         |> assign(:worktree_lifecycle, load_worktree_lifecycle(socket))
         |> put_flash(:info, "Worktree removed safely.")}

      {:error, %{message: message}} ->
        {:noreply,
         socket
         |> assign(:worktree_lifecycle, load_worktree_lifecycle(socket))
         |> put_flash(:error, message)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Sigma.Web.OperationError.message(reason))}
    end
  end

  @impl true
  def handle_event("rename_session", %{"old_id" => old_id, "new_name" => new_name}, socket) do
    new_name = new_name |> String.trim() |> String.slice(0, 120)
    socket = assign(socket, :renaming_session, nil)

    if new_name == "" do
      {:noreply, socket}
    else
      case Sigma.Session.Titles.set_manual(socket.assigns.sessions_dir, old_id, new_name) do
        :ok ->
          {:ok, sessions} =
            Sigma.Session.Log.list_session_summaries(socket.assigns.sessions_dir)

          {:noreply, assign(socket, :sessions, sessions)}

        {:error, :invalid_session_id} ->
          {:noreply, put_flash(socket, :error, "Invalid session id")}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Unable to rename session")}
      end
    end
  end

  @impl true
  def handle_event("cancel_rename", _, socket) do
    {:noreply, assign(socket, :renaming_session, nil)}
  end

  @impl true
  def handle_event("filter_subagents", %{"filter" => filter}, socket)
      when filter in ["all", "running", "stopped", "unknown"] do
    {:noreply, assign(socket, :subagent_filter, filter)}
  end

  @impl true
  def handle_event("cancel_turn", _, socket) do
    case request_cancel(socket, %{}, :detached_children) do
      {:ok, socket} -> {:noreply, socket}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  @impl true
  def handle_event("answer_user_question", params, socket) do
    case user_question_answer(params) do
      "" ->
        {:noreply, put_flash(socket, :error, "Select an answer or type a response.")}

      answer ->
        reply_to_user_question(socket, params["question_id"], {:ok, answer})
    end
  end

  @impl true
  def handle_event("cancel_user_question", %{"question-id" => question_id}, socket) do
    reply_to_user_question(socket, question_id, {:error, "User cancelled the question."})
  end

  def handle_event("reply_async_interaction", params, socket) do
    result =
      with true <- is_pid(socket.assigns.agent),
           %{} = item <-
             Enum.find(
               socket.assigns.async_interactions.items,
               &(&1["item_id"] == params["item_id"])
             ),
           {:ok, reply} <- async_form_reply(item, params) do
        call_async_interaction(fn ->
          Sigma.Agent.reply_async_interaction(
            socket.assigns.agent,
            item["item_id"],
            reply,
            params["expected_leaf"]
          )
        end)
      else
        _ -> {:error, :invalid_async_reply}
      end

    socket = refresh_async_view(socket)

    case result do
      {:ok, _} ->
        {:noreply, socket}

      {:error, {:async_reply_accepted, _receipt, _reason}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Reply accepted for dispatch, but its admission receipt could not be saved. Check the updated card."
         )}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not confirm reply delivery. Check the updated card before retrying."
         )}
    end
  end

  def handle_event(
        "dismiss_async_interaction",
        %{"item-id" => id, "expected-leaf" => leaf},
        socket
      ) do
    result =
      if is_pid(socket.assigns.agent),
        do:
          call_async_interaction(fn ->
            Sigma.Agent.dismiss_async_interaction(socket.assigns.agent, id, leaf)
          end),
        else: {:error, :unavailable}

    socket = refresh_async_view(socket)

    if result == :ok,
      do: {:noreply, socket},
      else: {:noreply, put_flash(socket, :error, "The card changed. Review it and try again.")}
  end

  @impl true
  def handle_event("answer_mcp_elicitation", params, socket) do
    elicitation_id = params["elicitation_id"]
    content = coerce_mcp_elicitation_fields(params["fields"] || %{})

    reply_to_mcp_elicitation(socket, elicitation_id, {:accept, content})
  end

  @impl true
  def handle_event("decline_mcp_elicitation", %{"elicitation-id" => elicitation_id}, socket) do
    reply_to_mcp_elicitation(socket, elicitation_id, :decline)
  end

  @impl true
  def handle_event("attachment_error", %{"code" => code}, socket) do
    case ImageAttachments.client_error(code) do
      {:ok, message} -> {:noreply, put_flash(socket, :error, message)}
      :error -> {:noreply, socket}
    end
  end

  @impl true
  def handle_event("send_prompt", %{"value" => prompt} = params, socket) do
    images = Map.get(params, "images", [])

    case dispatch_ui_command(prompt, images, socket) do
      {:handled, socket} ->
        {:reply, %{status: "accepted"}, socket}

      {:rejected, socket} ->
        {:reply, %{status: "rejected"}, socket}

      :passthrough ->
        cond do
          socket.assigns.model_unavailable ->
            {:reply, %{status: "rejected"},
             put_flash(socket, :error, "Choose a configured model before sending a message.")}

          not session_ready?(socket) ->
            {:reply, %{status: "rejected"}, put_flash(socket, :info, "Session is still loading.")}

          true ->
            with {:ok, delivery} <- composer_delivery(params),
                 {:ok, content} <- ImageAttachments.normalize(prompt, images),
                 {:accepted, status, socket} <- handle_prompt(content, socket, delivery) do
              {:reply, %{status: status}, socket}
            else
              {:rejected, socket} ->
                {:reply, %{status: "rejected"}, socket}

              {:error, :invalid_delivery} ->
                {:reply, %{status: "rejected"},
                 put_flash(socket, :error, "Choose how to send this message again.")}

              {:error, reason} ->
                {:reply, %{status: "rejected"},
                 put_flash(socket, :error, ImageAttachments.error_message(reason))}
            end
        end
    end
  end

  def handle_event("open_diff_drawer", _params, socket) do
    {:noreply, open_workspace_diff_drawer(socket)}
  end

  def handle_event("close_diff_drawer", _params, socket) do
    {:noreply, assign(socket, :diff_drawer_open, false)}
  end

  def handle_event("diff_drawer_keydown", %{"key" => "Escape"}, socket) do
    if socket.assigns.diff_drawer_open do
      {:noreply, assign(socket, :diff_drawer_open, false)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("diff_drawer_keydown", _params, socket), do: {:noreply, socket}

  def handle_event("refresh_diff", _params, socket) do
    {:noreply, socket |> refresh_turn_diffs() |> refresh_workspace_diff_summary()}
  end

  def handle_event("select_diff_scope", %{"scope" => scope}, socket)
      when scope in ["all", "staged", "unstaged", "untracked"] do
    {:noreply, assign(socket, :diff_scope, scope)}
  end

  def handle_event("select_diff_scope", _params, socket), do: {:noreply, socket}

  def handle_event("select_diff_mode", %{"mode" => mode}, socket)
      when mode in ["workspace", "turns"] do
    socket =
      socket
      |> assign(:diff_mode, mode)
      |> refresh_turn_diffs()

    {:noreply, socket}
  end

  def handle_event("select_diff_mode", _params, socket), do: {:noreply, socket}

  def handle_event("select_turn_diff", %{"turn-id" => turn_id}, socket)
      when is_binary(turn_id) and turn_id != "" do
    {:noreply, assign(socket, :selected_turn_diff_id, turn_id)}
  end

  def handle_event("select_turn_diff", _params, socket), do: {:noreply, socket}

  def handle_event("select_diff_file", %{"scope" => scope, "path" => path} = params, socket)
      when scope in ["staged", "unstaged", "untracked"] and is_binary(path) and path != "" do
    old_path =
      case Map.get(params, "old-path") || Map.get(params, "old_path") do
        v when is_binary(v) and v != "" -> v
        _ -> nil
      end

    selected = %{scope: String.to_existing_atom(scope), path: path, old_path: old_path}
    {:noreply, load_workspace_diff_patch(socket, selected)}
  end

  def handle_event("select_diff_file", _params, socket), do: {:noreply, socket}

  def handle_event("open_review_drawer", _params, socket) do
    {:noreply, open_review_drawer(socket)}
  end

  def handle_event("close_review_drawer", _params, socket) do
    {:noreply, assign(socket, :review_drawer_open, false)}
  end

  def handle_event("review_drawer_keydown", %{"key" => "Escape"}, socket) do
    if socket.assigns.review_drawer_open,
      do: {:noreply, assign(socket, :review_drawer_open, false)},
      else: {:noreply, socket}
  end

  def handle_event("review_drawer_keydown", _params, socket), do: {:noreply, socket}

  def handle_event("review_form_change", params, socket) do
    next =
      socket.assigns.review_form
      |> Map.merge(
        Map.take(params, ["target_type", "branch", "sha", "custom_scope", "instructions"])
      )

    {:noreply, assign(socket, :review_form, next)}
  end

  def handle_event("start_review", params, socket) do
    form =
      socket.assigns.review_form
      |> Map.merge(
        Map.take(params, ["target_type", "branch", "sha", "custom_scope", "instructions"])
      )

    socket = assign(socket, :review_form, form)
    target = review_target_from_form(form)
    {:noreply, launch_standalone_review(socket, target)}
  end

  def handle_event("select_review", %{"id" => review_id}, socket) do
    {:noreply, assign(socket, :selected_review_id, review_id)}
  end

  def handle_event("cancel_review", %{"id" => review_id}, socket) do
    case CodeReview.cancel(review_id) do
      :ok ->
        {:noreply, put_flash(socket, :info, "Cancelling review…")}

      {:error, :not_running} ->
        {:noreply, load_saved_reviews(socket)}
    end
  end

  def handle_event("review_open_finding_file", %{"path" => path}, socket)
      when is_binary(path) and path != "" do
    scope = find_file_scope(socket.assigns.diff_summary, path)
    old_path = find_file_old_path(socket.assigns.diff_summary, scope, path)

    socket =
      socket
      |> assign(:review_drawer_open, false)
      |> open_workspace_diff_drawer()
      |> load_workspace_diff_patch(%{scope: scope, path: path, old_path: old_path})

    {:noreply, socket}
  end

  def handle_event("review_open_finding_file", _params, socket), do: {:noreply, socket}

  def handle_event("close_command_overlays", _params, socket) do
    {:noreply, close_command_overlays(socket)}
  end

  def handle_event("command_drawer_keydown", %{"key" => "Escape"}, socket) do
    {:noreply, close_command_overlays(socket)}
  end

  def handle_event("command_drawer_keydown", _params, socket), do: {:noreply, socket}

  def handle_event("command_select_model", %{"model" => selected}, socket) do
    cond do
      not session_ready?(socket) ->
        {:noreply, put_flash(socket, :info, "Session is still loading.")}

      socket.assigns.turn_in_flight ->
        {:noreply,
         put_flash(socket, :error, "Wait for the current turn to finish before switching models.")}

      true ->
        case change_composer_setting("model", selected, socket) do
          {:ok, socket} ->
            {:noreply,
             socket
             |> refresh_composer_settings()
             |> assign(:model_picker_open, false)
             |> put_flash(:info, "Model updated.")}

          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}
        end
    end
  end

  def handle_event("command_select_effort", %{"effort" => selected}, socket) do
    cond do
      socket.assigns.model_unavailable ->
        {:noreply, put_flash(socket, :error, "Choose a configured model before changing effort.")}

      not session_ready?(socket) ->
        {:noreply, put_flash(socket, :info, "Session is still loading.")}

      socket.assigns.turn_in_flight ->
        {:noreply,
         put_flash(socket, :error, "Wait for the current turn to finish before changing effort.")}

      true ->
        case change_composer_setting("effort", selected, socket) do
          {:ok, socket} ->
            {:noreply,
             socket
             |> refresh_composer_settings()
             |> assign(:effort_picker_open, false)
             |> put_flash(:info, "Reasoning effort updated.")}

          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}
        end
    end
  end

  @impl true
  def handle_event(
        "discard_unrecorded_runs",
        _params,
        %{assigns: %{goal_recovery: recovery}} = socket
      )
      when is_map(recovery) do
    run_ids = Enum.map(recovery.runs, & &1.run_id)

    case Sigma.Agent.Backplane.GoalRecovery.discard_unrecorded(recovery.path, run_ids) do
      {:ok, _discarded} ->
        {:noreply,
         push_navigate(socket,
           to:
             "/repository/#{socket.assigns.encoded_repository}/sessions/#{URI.encode(socket.assigns.session_id, &URI.char_unreserved?/1)}"
         )}

      {:error, error} ->
        {:noreply,
         put_flash(socket, :error, "Could not discard runs: #{format_load_error(error)}")}
    end
  end

  def handle_event("discard_unrecorded_runs", _params, socket), do: {:noreply, socket}

  def handle_event(
        "continue_session",
        _params,
        %{assigns: %{session_ready: false, session_load: %{failed: reason}}} = socket
      )
      when not is_nil(reason) do
    {:noreply,
     put_flash(socket, :error, "Could not continue session: #{format_load_error(reason)}")}
  end

  def handle_event("continue_session", %{"msg-id" => msg_id}, socket) do
    cond do
      not session_ready?(socket) ->
        {:noreply, put_flash(socket, :info, "Session is still loading.")}

      socket.assigns.turn_in_flight or socket.assigns.pending_compaction or
          socket.assigns[:pending_continue] == true ->
        {:noreply, put_flash(socket, :info, "Agent is still working.")}

      msg_id != socket.assigns.last_assistant_message_id ->
        {:noreply, put_flash(socket, :info, "Continue from the latest assistant message.")}

      true ->
        prompt =
          "Continue the current task from where it stopped, using the existing conversation context. " <>
            "Check any uncertain tool outcomes before repeating actions."

        message = socket.assigns.display_messages[msg_id]
        source = if message, do: message_turn_id(message)

        context =
          Map.put(interactive_prompt_context(socket), :prompt_opts, continuation_source: source)

        agent = socket.assigns.agent
        session_id = socket.assigns.session_id

        {:noreply,
         socket
         |> assign(:pending_continue, true)
         |> queue_chat_state()
         |> start_async(:continue_session, fn ->
           submit_agent_prompt(agent, session_id, context, prompt, {"prompt.submit", %{}})
         end)}
    end
  end

  @impl true
  def handle_event("retry_message", %{"msg-id" => msg_id}, socket) do
    cond do
      not session_ready?(socket) ->
        {:noreply, put_flash(socket, :info, "Session is still loading.")}

      socket.assigns.turn_in_flight ->
        {:noreply, put_flash(socket, :info, "Agent is still working.")}

      true ->
        retry_message(socket, msg_id)
    end
  end

  def handle_event("edit_message", %{"msg-id" => id}, socket) do
    with true <- session_ready?(socket) and not socket.assigns.turn_in_flight,
         %{role: :user} = message <- socket.assigns.display_messages[id],
         {:ok, checkpoint} <- edit_checkpoint(socket, message) do
      edit = %{
        checkpoint: checkpoint,
        text: message.content |> user_content() |> prompt_text(),
        images: Enum.filter(List.wrap(message.content), &match?(%{type: :image}, &1))
      }

      {:noreply, assign(socket, :pending_edit, edit)}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, retry_error_message(reason))}
      _ -> {:noreply, put_flash(socket, :info, "Message editing is unavailable.")}
    end
  end

  def handle_event("cancel_edit", _params, socket),
    do: {:noreply, assign(socket, :pending_edit, nil)}

  def handle_event("submit_edit", %{"text" => text}, %{assigns: %{pending_edit: edit}} = socket)
      when is_map(edit) and is_binary(text) do
    socket = assign(socket, :pending_edit, %{edit | text: text})
    images = Enum.map(edit.images, &%{"mime_type" => &1[:mime_type], "data" => &1[:data]})

    case ImageAttachments.normalize(text, images) do
      {:ok, :empty} ->
        {:noreply, put_flash(socket, :error, "Enter a message.")}

      {:ok, content} ->
        cond do
          not session_ready?(socket) or socket.assigns.turn_in_flight or
              socket.assigns.pending_compaction ->
            {:noreply, put_flash(socket, :info, "Agent is still working.")}

          edit.checkpoint ->
            start_checkpoint_retry(socket, edit.checkpoint, replacement_content: content)

          true ->
            case prompt_admission(socket, submit_prompt(socket, content)) do
              {:accepted, _status, socket} -> {:noreply, assign(socket, :pending_edit, nil)}
              {:rejected, socket} -> {:noreply, socket}
            end
        end

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, ImageAttachments.error_message(reason))}
    end
  end

  def handle_event("submit_edit", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("prepare_retry", %{"msg-id" => msg_id}, socket) do
    cond do
      not session_ready?(socket) ->
        {:noreply, put_flash(socket, :info, "Session is still loading.")}

      socket.assigns.turn_in_flight ->
        {:noreply, put_flash(socket, :info, "Agent is still working.")}

      true ->
        case pending_checkpoint(socket, msg_id) do
          {:ok, pending} ->
            {:noreply, assign(socket, :pending_retry, pending)}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, retry_error_message(reason))}
        end
    end
  end

  def handle_event("cancel_retry", _params, socket) do
    {:noreply, assign(socket, :pending_retry, nil)}
  end

  def handle_event("confirm_retry", _params, %{assigns: %{pending_retry: nil}} = socket) do
    {:noreply, socket}
  end

  def handle_event("confirm_retry", _params, socket) do
    start_checkpoint_retry(socket, socket.assigns.pending_retry, [])
  end

  @impl true
  def handle_event("terminal_open", params, socket) do
    socket = assign(socket, :terminal_panel_open, true)

    case requested_terminal(socket, params["terminal_id"]) do
      nil -> terminal_create(socket, :ensure_initial)
      terminal_id -> {:noreply, open_existing_terminal(socket, terminal_id, 0, true)}
    end
  end

  def handle_event("terminal_restore", params, socket) do
    with false <- socket.assigns.terminal_panel_open,
         true <- socket.assigns.terminal_session.incarnation_id == params["incarnation_id"],
         terminal_id when is_binary(terminal_id) <-
           requested_terminal(socket, params["terminal_id"]) do
      socket = assign(socket, :terminal_panel_open, true)
      {:noreply, open_existing_terminal(socket, terminal_id, 0, false)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("terminal_create", _params, socket), do: terminal_create(socket, :create)

  def handle_event("terminal_collapse", _params, socket) do
    {:noreply, socket |> detach_all_terminals() |> assign(:terminal_panel_open, false)}
  end

  def handle_event("terminal_select", %{"terminal_id" => terminal_id} = params, socket) do
    with true <- socket.assigns.terminal_panel_open,
         {:ok, entry} <- terminal_entry(socket, terminal_id),
         generation when generation == entry.generation <- parse_integer(params["generation"]),
         sequence when is_integer(sequence) and sequence >= 0 <-
           parse_integer(params["rendered_sequence"]) do
      {:noreply,
       open_existing_terminal(socket, terminal_id, sequence, params["acquire_control"] == true)}
    else
      _stale -> {:noreply, socket}
    end
  end

  def handle_event("terminal_take_control", %{"terminal_id" => terminal_id}, socket) do
    with {:ok, attachment} <- terminal_attachment(socket, terminal_id),
         {:ok, control} <-
           TerminalBinding.acquire_control(
             socket.assigns.workdir,
             socket.assigns.session_id,
             attachment,
             true
           ) do
      {:noreply,
       put_terminal_attachment(socket, terminal_id, control_attachment(attachment, control))}
    else
      {:error, :stale_browser_frame} ->
        {:noreply, socket}

      {:error,
       %Sigma.Agent.Terminals.Error{
         code: :session_unavailable,
         details: %{reason: :terminal_exited}
       } = error} ->
        {:noreply, revoke_terminal_authority(socket, terminal_id, error)}

      {:error, error} ->
        {:noreply,
         socket
         |> revoke_terminal_authority(terminal_id, error)
         |> terminal_error(error)}
    end
  end

  def handle_event("terminal_input", params, socket) do
    with {:ok, attachment} <- terminal_request_attachment(socket, params),
         :ok <-
           TerminalBinding.input(
             socket.assigns.workdir,
             socket.assigns.session_id,
             socket.assigns.terminal_session,
             attachment,
             socket.assigns.terminal_catalog.revision,
             params["data_base64"]
           ) do
      terminal_input_reply(params, true, socket)
    else
      {:error, :stale_browser_frame} ->
        terminal_input_reply(params, false, socket)

      {:error,
       %Sigma.Agent.Terminals.Error{
         code: :session_unavailable,
         details: %{reason: :terminal_exited}
       } = error} ->
        terminal_input_reply(
          params,
          false,
          revoke_terminal_authority(socket, params["terminal_id"], error)
        )

      {:error, error} ->
        socket =
          socket
          |> revoke_terminal_authority(params["terminal_id"], error)
          |> terminal_error(error)

        terminal_input_reply(params, false, socket)
    end
  end

  def handle_event("terminal_resize", %{"cols" => cols, "rows" => rows} = params, socket) do
    with {:ok, attachment} <- terminal_request_attachment(socket, params),
         :ok <-
           TerminalBinding.resize(
             socket.assigns.workdir,
             socket.assigns.session_id,
             socket.assigns.terminal_session,
             attachment,
             socket.assigns.terminal_catalog.revision,
             parse_integer(cols),
             parse_integer(rows)
           ) do
      {:noreply, socket}
    else
      {:error, :stale_browser_frame} ->
        {:noreply, socket}

      {:error,
       %Sigma.Agent.Terminals.Error{
         code: :session_unavailable,
         details: %{reason: :terminal_exited}
       } = error} ->
        {:noreply, revoke_terminal_authority(socket, params["terminal_id"], error)}

      {:error, error} ->
        {:noreply,
         socket
         |> revoke_terminal_authority(params["terminal_id"], error)
         |> terminal_error(error)}
    end
  end

  def handle_event("terminal_rendered", %{"sequence" => sequence} = params, socket) do
    with {:ok, attachment} <- terminal_request_attachment(socket, params),
         :ok <-
           TerminalBinding.acknowledge(
             socket.assigns.workdir,
             socket.assigns.session_id,
             attachment,
             parse_integer(sequence)
           ) do
      rendered_sequence = parse_integer(sequence)

      resynced? =
        params["recovery_id"] == attachment.recovery_id and
          rendered_sequence >= attachment.recovery_boundary

      updated = %{attachment | rendered_sequence: rendered_sequence, resynced?: resynced?}

      socket =
        if attachment.resynced? == resynced? do
          update_terminal_attachment(socket, attachment.terminal_id, fn _ -> updated end)
        else
          socket
          |> put_terminal_attachment(attachment.terminal_id, updated)
          |> push_terminal_authority(updated)
        end

      {:noreply, socket}
    else
      {:error, _error} -> {:noreply, socket}
    end
  end

  def handle_event("terminal_resync_request", params, socket) do
    with {:ok, attachment} <- terminal_request_attachment(socket, params),
         {:ok, recovery} <-
           TerminalBinding.resync(
             socket.assigns.workdir,
             socket.assigns.session_id,
             attachment,
             attachment.rendered_sequence
           ) do
      attachment = recovery_attachment(attachment, recovery)

      {:noreply,
       socket
       |> put_terminal_attachment(attachment.terminal_id, attachment)
       |> push_terminal_authority(attachment)}
    else
      {:error, _error} -> {:noreply, socket}
    end
  end

  def handle_event("terminal_heartbeat", params, socket) do
    with {:ok, attachment} <- terminal_request_attachment(socket, params),
         :ok <-
           TerminalBinding.touch(socket.assigns.workdir, socket.assigns.session_id, attachment),
         {:ok, control} <- maybe_renew_terminal(socket, attachment) do
      {:noreply, put_terminal_attachment(socket, attachment.terminal_id, control)}
    else
      {:error, :stale_browser_frame} ->
        {:noreply, socket}

      {:error, error} ->
        {:noreply, revoke_terminal_authority(socket, params["terminal_id"], error)}
    end
  end

  def handle_event("terminal_rename", %{"terminal_id" => terminal_id}, socket),
    do:
      {:noreply, update_terminal_attachment(socket, terminal_id, &Map.put(&1, :renaming?, true))}

  def handle_event("terminal_rename_validate", %{"terminal_id" => id, "label" => label}, socket) do
    error =
      if String.trim(label) == "" or byte_size(String.trim(label)) > 80,
        do: "Name must be 1 to 80 bytes",
        else: nil

    {:noreply,
     update_terminal_attachment(
       socket,
       id,
       &Map.merge(&1, %{rename_value: label, rename_error: error})
     )}
  end

  def handle_event("terminal_rename_cancel", %{"terminal_id" => id}, socket),
    do:
      {:noreply,
       update_terminal_attachment(
         socket,
         id,
         &Map.drop(&1, [:renaming?, :rename_value, :rename_error])
       )}

  def handle_event("terminal_rename_submit", %{"terminal_id" => id, "label" => label}, socket) do
    case TerminalBinding.rename(
           socket.assigns.workdir,
           socket.assigns.session_id,
           id,
           label,
           socket.assigns.terminal_catalog.revision
         ) do
      {:ok, _terminal} ->
        {:noreply,
         socket
         |> update_terminal_attachment(
           id,
           &Map.drop(&1, [:renaming?, :rename_value, :rename_error])
         )
         |> refresh_terminal_catalog()}

      {:error, error} ->
        {:noreply, terminal_error(socket, error)}
    end
  end

  def handle_event("terminal_restart", %{"terminal_id" => id}, socket) do
    with {:ok, entry} <- terminal_entry(socket, id),
         {:ok, _terminal} <-
           TerminalBinding.restart(
             socket.assigns.workdir,
             socket.assigns.session_id,
             entry,
             socket.assigns.effective_cwd,
             self()
           ) do
      {:noreply, socket |> detach_terminal(id) |> refresh_terminal_catalog()}
    else
      {:error, error} -> {:noreply, terminal_error(socket, error)}
    end
  end

  def handle_event("terminal_close", %{"terminal_id" => id}, socket),
    do: terminal_close(socket, id, false)

  def handle_event("terminal_cleanup_retry", %{"terminal_id" => id}, socket),
    do: terminal_close(socket, id, true)

  @impl true
  def handle_event("toggle_logs", _params, socket) do
    {:noreply, assign(socket, :show_logs, !socket.assigns.show_logs)}
  end

  def handle_event("toggle_observability", _params, socket) do
    {:noreply, assign(socket, :show_observability, !socket.assigns.show_observability)}
  end

  def handle_event("compact_session", _params, socket) do
    cond do
      socket.assigns.model_unavailable ->
        {:noreply, put_flash(socket, :error, "Choose a configured model before compacting.")}

      not socket.assigns.session_ready ->
        {:noreply, put_flash(socket, :error, "Wait for the session to finish loading.")}

      socket.assigns.turn_in_flight or socket.assigns.pending_compaction ->
        {:noreply, put_flash(socket, :error, "Wait for the active operation to finish first.")}

      true ->
        operation_id = new_operation_id("compact")
        workdir = socket.assigns.workdir
        session_id = socket.assigns.session_id
        sessions_dir = socket.assigns.sessions_dir

        with :ok <- Sigma.Web.ProtocolSessionOptions.validate_agent_model(socket.assigns.agent),
             {:ok, snapshot} <- Sigma.Session.Log.snapshot(socket.assigns.storage_path) do
          expected_revision =
            length(snapshot.branch_entry_ids) + if(is_map(snapshot.header), do: 1, else: 0)

          socket =
            socket
            |> assign(pending_compaction: true, runtime_status: :compacting)
            |> refresh_continue_button()
            |> start_async(:manual_compaction, fn ->
              Sigma.Agent.Runtime.compact_session(
                workdir,
                session_id,
                sessions_dir,
                operation_id: operation_id,
                expected_source_revision: expected_revision,
                expected_source_leaf: snapshot.active_leaf_id
              )
            end)

          {:noreply, socket}
        else
          {:error, reason} ->
            {:noreply, put_flash(socket, :error, compact_error_message(reason))}
        end
    end
  end

  @impl true
  def handle_event("set_log_filter", %{"category" => cat}, socket) do
    category =
      case cat do
        "" -> nil
        c when c in ~w(llm tool permission) -> String.to_existing_atom(c)
        _ -> socket.assigns.log_filter
      end

    entries =
      Sigma.Logs.search(socket.assigns.log_session_id,
        category: category,
        text: socket.assigns.log_search
      )
      |> Enum.reverse()

    {:noreply, socket |> assign(:log_filter, category) |> assign(:log_entries, entries)}
  end

  @impl true
  def handle_event("set_log_search", %{"value" => q}, socket) do
    entries =
      Sigma.Logs.search(socket.assigns.log_session_id,
        category: socket.assigns.log_filter,
        text: q
      )
      |> Enum.reverse()

    {:noreply, socket |> assign(:log_search, q) |> assign(:log_entries, entries)}
  end

  @impl true
  def handle_event("set_memory_mode", %{"memory_mode" => mode}, socket) do
    if session_ready?(socket) and not socket.assigns.turn_in_flight do
      case Sigma.Agent.Memory.set_mode(socket.assigns.storage_path, mode) do
        :ok ->
          {:noreply, assign(socket, :memory_mode, mode)}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Could not save the session memory setting.")}
      end
    else
      {:noreply,
       put_flash(socket, :info, "Wait for the current turn before changing memory settings.")}
    end
  end

  @impl true
  def handle_event("select_context_limit", %{"context_limit" => selected}, socket) do
    if session_ready?(socket) and not socket.assigns.model_unavailable do
      sessions_dir = socket.assigns.sessions_dir
      session_id = socket.assigns.session_id

      with {:ok, limit} <- Sigma.Agent.ContextPolicy.parse_context_limit(selected),
           :ok <-
             Sigma.Agent.change_context_limit(socket.assigns.agent, limit, fn ->
               SessionFiles.update_metadata(sessions_dir, session_id, %{"context_limit" => limit})
             end) do
        {:noreply, apply_agent_status(socket, Sigma.Agent.status(socket.assigns.agent))}
      else
        {:error, :session_busy} ->
          {:noreply,
           put_flash(
             socket,
             :info,
             "Wait for the current turn to finish before changing context limit."
           )}

        {:error, :invalid_context_limit} ->
          {:noreply, put_flash(socket, :error, "Unknown context limit.")}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Could not persist context limit.")}
      end
    else
      message =
        if socket.assigns.model_unavailable,
          do: "Choose a configured model before changing context limit.",
          else: "Session is still loading."

      {:noreply, put_flash(socket, :info, message)}
    end
  catch
    :exit, _reason -> {:noreply, put_flash(socket, :error, "Session is unavailable.")}
  end

  # Disabled fields are omitted when LiveView recovers a form after reconnecting.
  def handle_event("select_context_limit", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("chat.setting", params, socket) do
    with true <- chat_scope?(socket, params) and session_ready?(socket),
         false <- socket.assigns.turn_in_flight,
         %{settings_revision: revision} <- socket.assigns.chat_initial.metadata,
         true <- params["expectedRevision"] == revision,
         {:ok, socket} <- change_composer_setting(params["settingId"], params["value"], socket) do
      socket = refresh_composer_settings(socket)

      {:reply,
       %{
         status: "ok",
         value: params["value"],
         revision: socket.assigns.chat_initial.metadata.settings_revision
       }, socket}
    else
      {:error, message} ->
        {:reply, %{status: "error", message: message}, socket}

      _ ->
        {:reply,
         %{
           status: "error",
           message: "Session settings changed or are unavailable. Review the current settings."
         }, socket}
    end
  end

  defp change_composer_setting("model", selected, socket) do
    with {:ok, provider_id, model_id} <- parse_model_option_value(selected),
         {:ok, selected_config} <- Models.resolve(provider_id, model_id),
         model = agent_model(selected_config, provider_id, model_id),
         {:ok, {provider, _model_id, _provider_id, options}} <- resolve_provider(selected_config),
         options =
           ReasoningEffort.options(
             provider,
             model,
             get_in(socket.assigns, [:effort_setting, :value]),
             options
           ),
         {:ok, session_data} <- start_selected_model_session(socket, selected_config),
         {:ok, _entry_id} <-
           persist_selected_model(
             socket,
             provider_id,
             model_id,
             provider,
             model,
             Keyword.put_new(options, :reasoning_effort, nil)
           ) do
      socket =
        if session_data,
          do: apply_loaded_session(socket, session_data, socket.assigns.chat_initial.metadata),
          else: socket

      selection = [
        active_provider_id: provider_id,
        current_model: model_id,
        current_model_value: selected,
        model_unavailable: false,
        effort_setting:
          SessionComposerEffort.setting(provider, model, options[:reasoning_effort]),
        context_window: model_context_window(model),
        context_token_count: nil
      ]

      Phoenix.PubSub.broadcast_from(
        Sigma.Web.PubSub,
        self(),
        session_topic(socket.assigns.encoded_repository, socket.assigns.session_id),
        {:session_model_selected, selection}
      )

      {:ok, assign(socket, selection)}
    else
      {:error, {:model_change_persistence_failed, _reason}} ->
        {:error, "Could not persist model selection."}

      {:error, {:selected_model_start_failed, reason}} ->
        {:error, "Could not start the selected model's session: #{format_load_error(reason)}"}

      _ ->
        {:error, "Unknown model selection."}
    end
  end

  defp change_composer_setting("effort", value, socket) when is_binary(value) do
    with false <- socket.assigns.model_unavailable,
         %{choices: choices} = setting <- socket.assigns.effort_setting,
         true <- Enum.any?(choices, &(&1.value == value)),
         result when result == :ok or elem(result, 0) == :ok <-
           Sigma.Agent.Runtime.change_reasoning_effort(
             socket.assigns.workdir,
             socket.assigns.session_id,
             if(value != "", do: value)
           ) do
      {:ok, assign(socket, :effort_setting, %{setting | value: value})}
    else
      {:error, _reason} -> {:error, "Could not change reasoning effort."}
      _ -> {:error, "Unknown reasoning effort."}
    end
  end

  defp change_composer_setting(_, _, _), do: {:error, "Unknown session setting."}

  defp start_selected_model_session(%{assigns: %{agent: agent}}, _config) when is_pid(agent),
    do: {:ok, nil}

  defp start_selected_model_session(socket, config) do
    assigns = socket.assigns
    repo_key = ConfigManager.repository_key(assigns.workdir)

    result =
      with {:ok, snapshot} <-
             Sigma.Agent.Runtime.session_snapshot(
               assigns.workdir,
               assigns.session_id,
               assigns.storage_path
             ) do
        load_session_data(
          snapshot,
          assigns.session_id,
          assigns.workdir,
          assigns.sessions_dir,
          assigns.storage_path,
          assigns.meta_path,
          repo_key,
          assigns.log_session_id,
          config
        )
      end

    case result do
      {:ok, session_data} -> {:ok, session_data}
      {:error, reason} -> {:error, {:selected_model_start_failed, reason}}
    end
  end

  defp persist_selected_model(
         socket,
         provider_id,
         model_id,
         provider_mod,
         selected_agent_model,
         provider_options
       ) do
    case Sigma.Agent.Runtime.change_model(
           socket.assigns.workdir,
           socket.assigns.session_id,
           provider_id,
           model_id,
           provider_mod,
           selected_agent_model,
           provider_options
         ) do
      {:ok, _entry_id} = success -> success
      {:error, reason} -> {:error, {:model_change_persistence_failed, reason}}
    end
  end

  defp request_cancel(socket, payload, scope) do
    context = %{
      repo_path: socket.assigns.workdir,
      sessions_dir: socket.assigns.sessions_dir,
      cancel_scope: scope
    }

    with {:ok, command} <-
           Sigma.Protocol.Envelope.command("turn.cancel", socket.assigns.session_id, payload),
         {:ok, %{payload: %{"cancellation" => %{"status" => status}}}} <-
           Sigma.Agent.PublicRuntime.execute(command, context) do
      case status do
        "cancelled_children" -> {:ok, socket}
        "already_cancelled" -> {:ok, assign(socket, :runtime_status, :cancelled)}
        _ -> {:ok, assign(socket, :runtime_status, :cancelling)}
      end
    else
      {:error, %{error: error}} -> {:error, error.message}
      _ -> {:error, "Turn is unavailable."}
    end
  end

  defp composer_delivery(%{"intent" => "steer", "target_turn_id" => id})
       when is_binary(id) and id != "",
       do: {:ok, {"prompt.steer", %{"expectedTurnId" => id}}}

  defp composer_delivery(%{"intent" => "follow_up"}), do: {:ok, {"prompt.follow_up", %{}}}

  defp composer_delivery(%{"intent" => "send"}),
    do: {:ok, {"prompt.submit", %{"admission" => "reject_if_busy"}}}

  defp composer_delivery(%{"intent" => _}), do: {:error, :invalid_delivery}
  defp composer_delivery(_params), do: {:ok, {"prompt.submit", %{}}}

  @command_prefixes ~w(/diff /review /status /ps /model /effort /compact /fork /clear /new-context)

  defp dispatch_ui_command(prompt, images, socket) when is_binary(prompt) do
    trimmed = String.trim(prompt)

    cond do
      command_match?(trimmed) and images != [] ->
        {:rejected, put_flash(socket, :error, "Images cannot be combined with slash commands.")}

      trimmed == "/diff" ->
        {:handled, open_workspace_diff_drawer(socket)}

      trimmed == "/status" ->
        {:handled, open_status_drawer(socket)}

      trimmed == "/ps" ->
        {:handled, open_ps_drawer(socket)}

      trimmed == "/model" ->
        {:handled, socket |> close_command_overlays() |> assign(:model_picker_open, true)}

      trimmed == "/effort" ->
        {:handled, socket |> close_command_overlays() |> assign(:effort_picker_open, true)}

      trimmed == "/compact" ->
        {:noreply, next_socket} = handle_event("compact_session", %{}, socket)
        {:handled, next_socket}

      trimmed == "/fork" ->
        {:noreply, next_socket} = handle_event("fork_session", %{}, socket)
        {:handled, next_socket}

      trimmed == "/clear" ->
        handle_clear_command(socket)

      trimmed == "/new-context" ->
        handle_new_context_command(socket)

      trimmed == "/review" or String.starts_with?(trimmed, "/review ") ->
        case CodeReview.parse_command(trimmed) do
          :open_drawer ->
            {:handled, open_review_drawer(socket)}

          {:start, target} ->
            {:handled, socket |> open_review_drawer() |> launch_standalone_review(target)}

          {:error, message} ->
            {:rejected, put_flash(socket, :error, message)}
        end

      true ->
        :passthrough
    end
  end

  defp dispatch_ui_command(_prompt, _images, _socket), do: :passthrough

  defp command_match?(trimmed) do
    trimmed in @command_prefixes or String.starts_with?(trimmed, "/review ")
  end

  defp close_command_overlays(socket) do
    socket
    |> assign(:status_drawer_open, false)
    |> assign(:ps_drawer_open, false)
    |> assign(:model_picker_open, false)
    |> assign(:effort_picker_open, false)
  end

  defp open_status_drawer(socket) do
    plugin_count =
      try do
        if agent = socket.assigns[:agent], do: Sigma.Agent.active_plugin_count(agent), else: 0
      catch
        :exit, _ -> nil
      end

    wt_lifecycle = load_worktree_lifecycle(socket)

    socket
    |> close_command_overlays()
    |> assign(:status_drawer_open, true)
    |> assign(:status_plugin_count, plugin_count)
    |> assign(:worktree_lifecycle, wt_lifecycle)
    |> refresh_workspace_diff_summary()
  end

  defp load_worktree_lifecycle(socket) do
    case Sigma.Web.WorktreeLifecycle.status(
           socket.assigns.workdir,
           socket.assigns.session_id,
           socket.assigns.sessions_dir
         ) do
      {:ok, status} -> status
      _ -> nil
    end
  end

  defp maybe_refresh_worktree_lifecycle(socket, session_id) do
    if session_id == socket.assigns.session_id do
      assign(socket, :worktree_lifecycle, load_worktree_lifecycle(socket))
    else
      socket
    end
  end

  defp open_ps_drawer(socket) do
    socket
    |> close_command_overlays()
    |> assign(:ps_drawer_open, true)
  end

  defp handle_clear_command(socket) do
    cond do
      socket.assigns.turn_in_flight or socket.assigns.pending_compaction ->
        {:rejected,
         put_flash(
           socket,
           :error,
           "Wait for the active operation to finish before starting a cleared session."
         )}

      true ->
        old_meta = read_session_meta(socket.assigns.meta_path)
        new_id = "clear_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))

        new_meta =
          old_meta
          |> Map.take([
            "cwd",
            "branch",
            "worktree",
            "provider_id",
            "model_id",
            "mcp_server_ids",
            "context_limit"
          ])
          |> Map.put("cwd", socket.assigns.effective_cwd)
          |> Map.put("session_start_source", "clear")
          |> then(fn meta ->
            if old_meta["worktree"] == true or old_meta["worktree_origin"] == "sigma_created" do
              Map.put(meta, "worktree_origin", "inherited")
            else
              meta
            end
          end)

        case SessionFiles.create(
               socket.assigns.sessions_dir,
               new_id,
               new_meta,
               socket.assigns.effective_cwd
             ) do
          :ok ->
            {:handled,
             push_navigate(socket,
               to: ~p"/repository/#{socket.assigns.encoded_repository}/sessions/#{new_id}"
             )}

          {:error, reason} ->
            {:rejected,
             put_flash(socket, :error, "Could not create cleared session: #{inspect(reason)}")}
        end
    end
  end

  defp handle_new_context_command(socket) do
    cond do
      not session_ready?(socket) or not is_pid(socket.assigns.agent) ->
        {:rejected, put_flash(socket, :info, "Session is still loading or unavailable.")}

      socket.assigns.turn_in_flight or socket.assigns.pending_compaction ->
        {:rejected,
         put_flash(
           socket,
           :error,
           "Wait for the active operation to finish before starting a new context window."
         )}

      true ->
        case Sigma.Agent.start_new_context(socket.assigns.agent) do
          {:ok, window} ->
            {:handled,
             socket
             |> assign(:context_window, window)
             |> assign(:context_token_count, nil)
             |> put_flash(
               :info,
               "Started new context window (##{window.window}). Display history is preserved."
             )}

          {:error, :session_busy} ->
            {:rejected,
             put_flash(
               socket,
               :error,
               "Wait for the active operation to finish before starting a new context window."
             )}

          {:error, reason} ->
            {:rejected,
             put_flash(socket, :error, "Could not start new context window: #{inspect(reason)}")}
        end
    end
  end

  defp session_resume_source(snapshot, session_meta) do
    case session_meta["session_start_source"] do
      "clear" when snapshot.messages == [] ->
        :clear

      "fork" ->
        boundary_leaf = session_meta["fork_boundary_leaf"]

        if is_nil(boundary_leaf) or snapshot.active_leaf_id == boundary_leaf do
          :fork
        else
          :resume
        end

      _ ->
        if snapshot.messages == [], do: :startup, else: :resume
    end
  end

  defp open_review_drawer(socket) do
    cwd = socket.assigns.effective_cwd

    socket
    |> assign(:review_drawer_open, true)
    |> load_saved_reviews()
    |> refresh_workspace_diff_summary()
    |> start_async(:review_branches, fn -> GitWorkspace.branches(cwd) end)
  end

  defp load_saved_reviews(socket) do
    reviews = CodeReview.list(socket.assigns.storage_path)

    selected =
      cond do
        is_binary(socket.assigns[:selected_review_id]) and
            Enum.any?(reviews, &(&1["review_id"] == socket.assigns.selected_review_id)) ->
          socket.assigns.selected_review_id

        reviews != [] ->
          hd(reviews)["review_id"]

        true ->
          nil
      end

    socket
    |> assign(:reviews, reviews)
    |> assign(:selected_review_id, selected)
  end

  defp launch_standalone_review(socket, target) do
    cond do
      socket.assigns.model_unavailable ->
        put_flash(socket, :error, "Choose a configured model before starting a review.")

      true ->
        case resolve_review_provider(socket) do
          {:ok, {provider_mod, model_spec, provider_options}} ->
            repo_key = ConfigManager.repository_key(socket.assigns.workdir)
            topic = review_topic(repo_key, socket.assigns.session_id)
            effective_cwd = socket.assigns.effective_cwd
            system_config = ConfigManager.get_config()
            global_agents = Map.get(system_config, "system_prompt")
            context_discovery = Sigma.Session.ContextFiles.discover(nil, effective_cwd)
            review_input_opts = Application.get_env(:sigma_web, :code_review_input_opts, [])

            case CodeReview.start(
                   parent_session_id: socket.assigns.session_id,
                   transcript_path: socket.assigns.storage_path,
                   cwd: effective_cwd,
                   target: target,
                   provider: provider_mod,
                   model: model_spec,
                   provider_options: provider_options,
                   agents_context: [global_agents, context_discovery.content],
                   review_input_opts: review_input_opts,
                   on_update: fn record ->
                     Phoenix.PubSub.broadcast(
                       Sigma.Web.PubSub,
                       topic,
                       {:code_review_updated, record}
                     )
                   end
                 ) do
              {:ok, record} ->
                socket
                |> upsert_review_in_assigns(record)
                |> assign(:selected_review_id, record["review_id"])
                |> put_flash(:info, "Started standalone review (#{record["target"]["label"]}).")

              {:error, message} ->
                put_flash(socket, :error, message)
            end

          {:error, message} ->
            put_flash(socket, :error, message)
        end
    end
  end

  defp resolve_review_provider(socket) do
    session_meta = read_session_meta(socket.assigns.meta_path)

    config =
      Application.get_env(:sigma_web, :test_provider_config) ||
        cond do
          is_binary(socket.assigns.active_provider_id) and is_binary(socket.assigns.current_model) ->
            case Models.resolve(socket.assigns.active_provider_id, socket.assigns.current_model) do
              {:ok, resolved} -> resolved
              _ -> session_provider_config(session_meta)
            end

          true ->
            session_provider_config(session_meta)
        end

    case resolve_provider(config) do
      {:ok, {provider_mod, model_id, provider_id, provider_options}} ->
        {:ok, {provider_mod, agent_model(config, provider_id, model_id), provider_options}}

      {:error, :model_unavailable} ->
        {:error, "Choose a configured model before starting a review."}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, "Could not resolve model for review: #{inspect(reason)}"}
    end
  end

  defp review_target_from_form(%{"target_type" => "base_branch"} = form),
    do: %{"type" => "base_branch", "branch" => form["branch"] || ""}

  defp review_target_from_form(%{"target_type" => "commit"} = form),
    do: %{"type" => "commit", "sha" => form["sha"] || ""}

  defp review_target_from_form(%{"target_type" => "custom"} = form) do
    scope =
      case form["custom_scope"] do
        "base_branch" -> %{"type" => "base_branch", "branch" => form["branch"] || ""}
        "commit" -> %{"type" => "commit", "sha" => form["sha"] || ""}
        _ -> %{"type" => "uncommitted"}
      end

    %{
      "type" => "custom",
      "instructions" => form["instructions"] || "",
      "scope" => scope
    }
  end

  defp review_target_from_form(_form), do: %{"type" => "uncommitted"}

  defp upsert_review_in_assigns(socket, %{"review_id" => id} = record) do
    reviews = socket.assigns.reviews

    updated =
      case Enum.find_index(reviews, &(&1["review_id"] == id)) do
        nil -> [record | reviews]
        idx -> List.replace_at(reviews, idx, record)
      end

    assign(socket, :reviews, updated)
  end

  defp find_file_scope(%{status: :ok} = summary, path) do
    cond do
      Enum.any?(summary.unstaged, &(&1.path == path)) -> :unstaged
      Enum.any?(summary.staged, &(&1.path == path)) -> :staged
      Enum.any?(summary.untracked, &(&1.path == path)) -> :untracked
      true -> :unstaged
    end
  end

  defp find_file_scope(_summary, _path), do: :unstaged

  defp find_file_old_path(%{status: :ok} = summary, scope, path) do
    case Enum.find(Map.get(summary, scope, []), &(&1.path == path)) do
      %{old_path: old_path} -> old_path
      _ -> nil
    end
  end

  defp find_file_old_path(_summary, _scope, _path), do: nil

  defp open_workspace_diff_drawer(socket) do
    socket
    |> assign(:diff_drawer_open, true)
    |> refresh_turn_diffs()
    |> refresh_workspace_diff_summary()
  end

  defp refresh_turn_diffs(socket) do
    ordered_messages =
      socket.assigns.chat_order
      |> Enum.map(&Map.get(socket.assigns.display_messages, &1))
      |> Enum.reject(&is_nil/1)

    turn_diffs =
      TurnDiffStore.project_turns(
        socket.assigns.storage_path,
        ordered_messages,
        socket.assigns.tool_results
      )

    # A nil choice follows the latest turn in the drawer. Only pin a turn
    # after an explicit selection, and only while it belongs to this branch.
    selected = socket.assigns.selected_turn_diff_id
    selected = if Enum.any?(turn_diffs, &(&1["turn_id"] == selected)), do: selected

    socket
    |> assign(:turn_diffs, turn_diffs)
    |> assign(:selected_turn_diff_id, selected)
  end

  defp refresh_workspace_diff_summary(socket) do
    cwd = socket.assigns.effective_cwd
    opts = Application.get_env(:sigma_web, :git_workspace_summary_opts, [])

    socket
    |> assign(:diff_summary_loading, true)
    |> start_async(:workspace_diff_summary, fn -> GitWorkspace.summary(cwd, opts) end)
  end

  defp load_workspace_diff_patch(socket, %{scope: scope, path: path} = selected) do
    cwd = socket.assigns.effective_cwd
    seq = socket.assigns.diff_request_seq + 1
    patch_opts = Application.get_env(:sigma_web, :git_workspace_patch_opts, [])

    opts =
      if selected[:old_path],
        do: Keyword.put(patch_opts, :old_path, selected.old_path),
        else: patch_opts

    socket
    |> assign(:diff_selected_file, selected)
    |> assign(:diff_patch_loading, true)
    |> assign(:diff_request_seq, seq)
    |> start_async(:workspace_diff_patch, fn ->
      {seq, GitWorkspace.file_patch(cwd, scope, path, opts)}
    end)
  end

  defp reconcile_selected_diff_file(nil, _summary), do: nil

  defp reconcile_selected_diff_file(%{scope: scope, path: path}, %{status: :ok} = summary) do
    entries = Map.get(summary, scope, [])

    case Enum.find(entries, &(&1.path == path)) do
      nil -> nil
      entry -> %{scope: scope, path: entry.path, old_path: entry.old_path}
    end
  end

  defp reconcile_selected_diff_file(_selected, _summary), do: nil

  defp maybe_clear_diff_patch(socket, nil),
    do: assign(socket, diff_patch: nil, diff_patch_loading: false)

  defp maybe_clear_diff_patch(socket, _selected), do: socket

  defp handle_prompt(:empty, socket, _delivery), do: {:accepted, "accepted", socket}

  defp handle_prompt(cmd, socket, _delivery) when cmd in ["/reload-tools", "/reload_tools"] do
    case Sigma.Agent.reload_mcp_tools(socket.assigns.agent) do
      {:ok, count} ->
        {:accepted, "accepted",
         put_flash(socket, :info, "Reloaded MCP tools (#{count} available).")}

      _ ->
        {:rejected, put_flash(socket, :error, "Failed to reload MCP tools.")}
    end
  end

  defp handle_prompt(content, socket, delivery) when is_list(content) do
    prompt_admission(socket, submit_prompt(socket, content, delivery))
  end

  defp handle_prompt(prompt, socket, delivery) do
    case SkillExpander.expand(prompt,
           cwd: socket.assigns.effective_cwd,
           plugin_preparer: &PluginInventory.prepare_skill/3
         ) do
      :not_command ->
        prompt_admission(socket, submit_prompt(socket, prompt, delivery))

      {:ok, expanded_prompt} ->
        {content, resources} =
          case expanded_prompt do
            %{content: content, prepared_resources: resources} -> {content, resources}
            content -> {content, []}
          end

        options = [
          prepared_resources: resources,
          original_user_text: Sigma.Session.Titles.truncate(prompt)
        ]

        prompt_admission(socket, submit_prompt(socket, content, delivery, options))

      {:error, reason} ->
        {:rejected, put_flash(socket, :error, reason)}
    end
  end

  defp prompt_admission(socket, {:accepted, %{turn_id: id}}) do
    {:accepted, "accepted",
     socket |> assign(turn_in_flight: true, turn_id: id) |> refresh_continue_button()}
  end

  defp prompt_admission(socket, {:already_admitted, _info}) do
    {:accepted, "already_admitted", put_flash(socket, :info, "This continuation already exists.")}
  end

  defp prompt_admission(socket, {:queued_as_steering, %{message_id: id}}) do
    {:accepted, "queued_as_steering",
     socket
     |> assign(:turn_in_flight, true)
     |> update(:sent_steering, &MapSet.put(&1, id))
     |> put_flash(:info, @steering_notice)}
  end

  defp prompt_admission(socket, {:queued_as_follow_up, _info}) do
    {:accepted, "queued_as_follow_up", put_flash(socket, :info, @follow_up_notice)}
  end

  defp prompt_admission(socket, {:rejected, :model_unavailable}) do
    {:rejected, put_flash(socket, :error, "Choose a configured model before sending a message.")}
  end

  defp prompt_admission(socket, {:rejected, :turn_active}) do
    {:rejected,
     put_flash(
       socket,
       :error,
       "A turn is already running. Steer it or queue your draft for the next turn."
     )}
  end

  defp prompt_admission(socket, {:rejected, :turn_mismatch}) do
    {:rejected,
     put_flash(
       socket,
       :error,
       "That turn is no longer active. Review your draft and send it again."
     )}
  end

  defp prompt_admission(socket, {:rejected, {:runtime_message, message}}) do
    {:rejected, put_flash(socket, :error, message)}
  end

  defp prompt_admission(socket, {:rejected, reason}) do
    {:rejected, put_flash(socket, :error, "Prompt rejected: #{inspect(reason)}")}
  end

  @impl true
  def handle_info({:prompt_queue_changed, counts}, socket) do
    socket =
      case Phoenix.Flash.get(socket.assigns.flash, :info) do
        @steering_notice when counts.steering == 0 -> clear_flash(socket, :info)
        @follow_up_notice when counts.follow_up == 0 -> clear_flash(socket, :info)
        _ -> socket
      end

    {:noreply, socket |> assign(:prompt_counts, counts) |> queue_chat_state()}
  end

  def handle_info({:prompt_consumed, :steering, %{message_id: id}}, socket) do
    {:noreply, update(socket, :sent_steering, &MapSet.delete(&1, id))}
  end

  def handle_info({:prompt_rejected, id, reason}, socket)
      when reason == :turn_mismatch or is_binary(reason) do
    if MapSet.member?(socket.assigns.sent_steering, id) do
      notice =
        if reason == :turn_mismatch,
          do:
            "Your steering message was not delivered before the turn ended. Send it again to continue.",
          else: "A prompt hook stopped your steering message before it was delivered."

      {:noreply,
       socket
       |> update(:sent_steering, &MapSet.delete(&1, id))
       |> put_flash(:error, notice)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:code_review_updated, %{"review_id" => _id} = record}, socket) do
    socket = upsert_review_in_assigns(socket, record)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:session_title_updated, _title}, socket) do
    {:noreply, refresh_session_list(socket)}
  end

  def handle_info(:memory_mode_changed, socket) do
    {:noreply, assign(socket, :memory_mode, Sigma.Agent.Memory.mode(socket.assigns.storage_path))}
  end

  @impl true
  def handle_info({:models_changed, _agent_dir}, socket) do
    options = model_options(ConfigManager.get_config(), socket.assigns.active_provider_id)

    socket =
      assign(socket,
        model_options: options,
        model_unavailable:
          not (is_pid(socket.assigns.agent) and
                 configured_model?(
                   socket.assigns.active_provider_id,
                   socket.assigns.current_model
                 ))
      )

    {:noreply, refresh_composer_settings(socket)}
  end

  def handle_info({:session_model_selected, selection}, socket) do
    socket = socket |> assign(selection) |> refresh_composer_settings()

    socket =
      if is_pid(socket.assigns.agent) do
        socket
      else
        assigns = socket.assigns

        socket
        |> assign(:session_ready, false)
        |> start_async(:session_load, fn ->
          load_session_data(
            assigns.session_id,
            assigns.workdir,
            assigns.sessions_dir,
            assigns.storage_path,
            assigns.meta_path,
            ConfigManager.repository_key(assigns.workdir),
            assigns.log_session_id
          )
        end)
      end

    {:noreply, socket}
  end

  def handle_info(
        {:reasoning_effort_changed, effort},
        %{assigns: %{effort_setting: %{} = setting}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:effort_setting, %{setting | value: effort || ""})
     |> refresh_composer_settings()}
  end

  @impl true
  def handle_info({:context_limit_changed, _limit}, socket) do
    agent = socket.assigns.agent
    {:noreply, start_async(socket, :agent_status, fn -> Sigma.Agent.status(agent) end)}
  end

  @impl true
  def handle_info({:context_window_started, window}, socket) do
    {:noreply, assign(socket, context_window: window, context_token_count: nil)}
  end

  @impl true
  def handle_info(:flush_chat, socket), do: {:noreply, flush_chat(socket)}

  @impl true
  def handle_info({:agent_start, _cwd}, socket) do
    {:noreply,
     socket
     |> assign(turn_in_flight: true, runtime_status: :streaming_provider, provider_retry: nil)
     |> refresh_continue_button()}
  end

  @impl true
  def handle_info({:recovery_started, %{source_run_id: source} = info}, socket) do
    {:noreply,
     socket
     |> assign(
       turn_in_flight: true,
       turn_id: Map.get(info, :turn_id, source),
       runtime_status: :session_operation,
       streaming_message_id: nil,
       provider_retry: nil
     )
     |> refresh_continue_button()}
  end

  @impl true
  def handle_info({:turn_start}, socket) do
    {:noreply,
     socket
     |> assign(turn_in_flight: true, runtime_status: :streaming_provider)
     |> refresh_continue_button()}
  end

  def handle_info({:provider_retry_scheduled, %{turn_id: turn_id} = retry}, socket) do
    if socket.assigns.turn_in_flight and socket.assigns.turn_id == turn_id and
         socket.assigns.runtime_status == :streaming_provider do
      {:noreply, socket |> assign(:provider_retry, retry) |> queue_chat_state()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:tool_execution_start, _id, _name, _arguments}, socket) do
    {:noreply,
     socket |> assign(runtime_status: :running_tools, provider_retry: nil) |> queue_chat_state()}
  end

  @impl true
  def handle_info({:approval_required, _id, _name}, socket) do
    {:noreply, socket |> assign(:runtime_status, :waiting_permission) |> queue_chat_state()}
  end

  # The unscoped :agent_end follows a terminal event. It may already belong
  # to the previous turn when the page admits another prompt.
  @impl true
  def handle_info({fact, id}, %{assigns: %{turn_id: current}} = socket)
      when fact in [:turn_completed, :turn_failed] and is_binary(current) and current != id,
      do: {:noreply, socket}

  def handle_info({:turn_completed, _turn_id}, socket),
    do: {:noreply, finish_live_turn(socket, :completed)}

  def handle_info({:turn_failed, _turn_id}, socket),
    do: {:noreply, finish_live_turn(socket, :failed)}

  def handle_info({:turn_cancelled}, socket), do: {:noreply, finish_live_turn(socket, :cancelled)}

  @impl true
  def handle_info({:upstream_cancel_status, scope, result}, socket) do
    {:noreply, put_flash(socket, :info, Sigma.Ai.CancellationFeedback.message(scope, result))}
  end

  @impl true
  def handle_info({:turn_error, reason}, socket) do
    msg =
      case reason do
        %Sigma.Ai.ProviderError{message: message} when is_binary(message) -> message
        %{message: message} when is_binary(message) -> message
        binary when is_binary(binary) -> binary
        other -> inspect(other)
      end

    msg =
      Sigma.Ai.ProviderError.display_message(
        msg,
        provider_label(socket, socket.assigns.active_provider_id)
      )

    {:noreply,
     socket
     |> put_flash(:error, "Turn failed: #{Sigma.Web.OperationError.turn_message(msg)}")
     |> assign(
       turn_in_flight: false,
       streaming_message_id: nil,
       runtime_status: :failed,
       provider_retry: nil
     )
     |> refresh_continue_button()}
  end

  @impl true
  def handle_info({:async_interactions_updated, snapshot}, socket) do
    {:noreply, assign(socket, :async_interactions, snapshot)}
  end

  def handle_info({:ask_user_question, question_id, request}, socket) do
    question =
      request
      |> normalize_user_question_request()
      |> Map.put(:id, question_id)

    socket = update(socket, :pending_user_questions, &upsert_user_question(&1, question))

    if question.source do
      {:noreply, socket}
    else
      {:noreply, socket |> assign(:runtime_status, :waiting_permission) |> queue_chat_state()}
    end
  end

  @impl true
  def handle_info({:ask_user_question_resolved, question_id}, socket) do
    child? =
      String.starts_with?(question_id, "subagent_question_") or
        Enum.any?(
          socket.assigns.pending_user_questions,
          &(&1.id == question_id and &1[:source] != nil)
        )

    socket = update(socket, :pending_user_questions, &remove_user_question(&1, question_id))

    if child? do
      {:noreply, socket}
    else
      {:noreply,
       socket |> assign(:runtime_status, resumed_runtime_status(socket)) |> queue_chat_state()}
    end
  end

  @impl true
  def handle_info({:subagent, _fact}, socket) do
    # These events are commit notifications. Read the authoritative projection
    # without rebuilding either React island or resetting the conversation.
    case Sigma.Agent.Runtime.session_snapshot(
           socket.assigns.workdir,
           socket.assigns.session_id,
           socket.assigns.storage_path
         ) do
      {:ok, snapshot} ->
        recovery_error = Map.get(snapshot, :subagents_recovery_error)
        changed? = recovery_error != socket.assigns[:subagents_recovery_error]

        socket =
          assign(socket,
            subagents: snapshot.subagents,
            subagents_available: snapshot.subagents_available,
            subagents_recovery_error: recovery_error
          )

        {:noreply, if(changed?, do: queue_chat_state(socket), else: socket)}

      {:error, _reason} ->
        {:noreply, assign(socket, :subagents_available, false)}
    end
  end

  @impl true
  def handle_info({:mcp_elicitation, elicitation_id, request}, socket) do
    elicitation = Map.put(request, :id, elicitation_id)

    {:noreply,
     socket
     |> assign(:runtime_status, :waiting_elicitation)
     |> update(:pending_mcp_elicitations, &upsert_mcp_elicitation(&1, elicitation))
     |> queue_chat_state()}
  end

  @impl true
  def handle_info({:mcp_elicitation_resolved, elicitation_id}, socket) do
    {:noreply,
     socket
     |> assign(:runtime_status, resumed_runtime_status(socket))
     |> update(:pending_mcp_elicitations, &remove_mcp_elicitation(&1, elicitation_id))
     |> queue_chat_state()}
  end

  @impl true
  def handle_info({:message_start, %{role: :assistant} = message}, socket) do
    socket =
      socket
      |> stream_display_message(message)
      |> assign(:streaming_message_id, message.id)

    {:noreply, socket}
  end

  def handle_info({:message_start, %{role: :user, metadata: %{retry_of_turn_id: turn}}}, socket)
      when is_binary(turn),
      do: {:noreply, socket}

  @impl true
  def handle_info({:message_start, %{role: :user} = message}, socket) do
    {:noreply, socket |> stream_display_message(message) |> push_pending_chat()}
  end

  @impl true
  def handle_info({:message_start, message}, socket) do
    {:noreply, stream_display_message(socket, message)}
  end

  @impl true
  def handle_info({:message_update, message, _event}, socket) do
    socket =
      if message.role == :assistant and
           get_in(message.metadata || %{}, [:turn_id]) == socket.assigns.turn_id,
         do: assign(socket, :provider_retry, nil),
         else: socket

    {:noreply, socket |> stream_display_message(message) |> queue_chat_state()}
  end

  @impl true
  def handle_info({:message_end, %{role: :tool_result} = message}, socket),
    do: {:noreply, record_tool_result(socket, message)}

  @impl true
  def handle_info({:message_end, %{role: :assistant, content: content} = message}, socket)
      when is_list(content) do
    owners = ToolCallIndex.put_calls(socket.assigns.tool_call_to_msg, message)

    # A live result without turn metadata can arrive before its parent.
    # Consume that one pending value as soon as the call becomes known.
    results =
      Enum.reduce(content, socket.assigns.tool_results, fn
        %{type: :tool_call, id: id}, results when is_map_key(results, id) ->
          {early, results} = Map.pop(results, id)
          Map.put_new(results, ToolCallIndex.key(message, id), early)

        _, results ->
          results
      end)

    socket =
      socket
      |> assign(tool_call_to_msg: owners, tool_results: results)
      |> stream_display_message(message)
      |> finish_chat_message(message.id)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:message_end, %{role: :assistant} = message}, socket) do
    {:noreply, socket |> stream_display_message(message) |> finish_chat_message(message.id)}
  end

  def handle_info({:message_end, %{role: :user, metadata: %{retry_of_turn_id: turn}}}, socket)
      when is_binary(turn),
      do: {:noreply, socket}

  # Retry changes the selected branch. Deliver the canonical Agent transcript
  # in one update so neither a blank list nor the superseded reply is rendered.
  def handle_info({:retry_committed, turn_id, messages}, socket) do
    socket =
      socket
      |> assign(transcript_data(messages))
      |> refresh_turn_diffs()
      |> assign(
        turn_id: turn_id,
        turn_in_flight: true,
        chat_pending: MapSet.new(),
        streaming_message_id: nil,
        native_plan: PlanProjection.latest(messages)
      )
      |> replace_chat_snapshot(socket.assigns.chat_initial.metadata)

    path = socket.assigns.storage_path

    {:noreply,
     start_async(socket, :retry_branches, fn -> Sigma.Session.Log.branch_summaries(path) end)}
  end

  @impl true
  def handle_info({:message_end, message}, socket) do
    {:noreply, stream_display_message(socket, message)}
  end

  @impl true
  def handle_info({:metrics, fact, attrs}, socket) when is_map(attrs) do
    metrics_state =
      case socket.assigns[:session_metrics_state] do
        %Sigma.Session.Metrics{} = state ->
          ensure_metrics_session(state, socket.assigns[:session_id])

        _ ->
          Sigma.Session.Metrics.new(socket.assigns[:session_id])
      end

    metrics_state = Sigma.Session.Metrics.reduce(metrics_state, {fact, attrs})
    runtime_status = metrics_runtime_status(fact, attrs, socket)

    socket =
      if fact == :turn_started,
        do: assign(socket, turn_id: attrs.turn_id, provider_retry: nil),
        else: socket

    socket =
      socket
      |> assign(:session_metrics_state, metrics_state)
      |> assign(:session_metrics, Sigma.Session.Metrics.snapshot(metrics_state))
      |> assign(:runtime_status, runtime_status)
      |> refresh_metric_messages(fact, attrs, metrics_state)
      |> queue_chat_state()

    socket =
      if fact in [:request_finished, :request_usage, :turn_finished, :compaction] and
           is_pid(socket.assigns.agent) do
        agent = socket.assigns.agent
        start_async(socket, :agent_status, fn -> Sigma.Agent.status(agent) end)
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:compact, summary_msg, _first_kept_id}, socket) do
    socket =
      socket
      |> stream_display_message(summary_msg)
      |> put_flash(
        :info,
        "Context compacted — older messages summarized to stay within token limits."
      )

    {:noreply, socket}
  end

  @impl true
  def handle_info({:terminal_catalog_changed, session, _revision}, socket) do
    if session == socket.assigns.terminal_session do
      socket = refresh_terminal_catalog(socket)

      socket =
        if socket.assigns.terminal_panel_open do
          case selected_terminal_after_refresh(socket) do
            nil ->
              socket

            terminal_id ->
              if MapSet.member?(socket.assigns.terminal_pending_creators, terminal_id),
                do: socket,
                else: select_terminal(socket, terminal_id)
          end
        else
          socket
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:terminal_creator_attachment, run, {:ok, result}}, socket) do
    if run.terminal.session == socket.assigns.terminal_session do
      attachment = TerminalBinding.attachment(result, socket.assigns.effective_cwd)

      socket =
        assign(
          socket,
          :terminal_pending_creators,
          MapSet.delete(socket.assigns.terminal_pending_creators, attachment.terminal_id)
        )

      if socket.assigns.terminal_panel_open and
           socket.assigns.terminal_selected_id == attachment.terminal_id do
        {:noreply,
         socket
         |> put_terminal_attachment(attachment.terminal_id, attachment)
         |> push_terminal_authority(attachment)
         |> refresh_terminal_catalog()}
      else
        _ = TerminalBinding.detach(socket.assigns.workdir, socket.assigns.session_id, attachment)
        {:noreply, refresh_terminal_catalog(socket)}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:terminal_creator_attachment, _run, {:error, error}}, socket),
    do: {:noreply, terminal_error(socket, error)}

  def handle_info({:terminal_stream, attachment_id, {:snapshot, snapshot}}, socket),
    do: {:noreply, push_terminal_frame(socket, attachment_id, snapshot, "terminal_snapshot")}

  def handle_info({:terminal_stream, attachment_id, {:event, event}}, socket),
    do: {:noreply, push_terminal_frame(socket, attachment_id, event, nil)}

  def handle_info({:terminal_control, attachment_id, control}, socket) do
    case attachment_by_id(socket, attachment_id) do
      {:ok, attachment} ->
        attachment = control_attachment(attachment, control)

        {:noreply,
         socket
         |> put_terminal_attachment(attachment.terminal_id, attachment)
         |> push_terminal_authority(attachment)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_info(
        {:terminal_recovery, attachment_id, recovery_id, boundary, requires_render?},
        socket
      ) do
    case attachment_by_id(socket, attachment_id) do
      {:ok, attachment} ->
        attachment = %{
          attachment
          | recovery_id: recovery_id,
            recovery_boundary: boundary,
            resynced?: not requires_render?
        }

        {:noreply,
         socket
         |> put_terminal_attachment(attachment.terminal_id, attachment)
         |> push_terminal_authority(attachment)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_info(
        {:terminal_stream, attachment_id, {:resync_required, recovery_id, _reason}},
        socket
      ) do
    case attachment_by_id(socket, attachment_id) do
      {:ok, %{recovery_id: ^recovery_id} = attachment} ->
        socket =
          socket
          |> put_terminal_attachment(attachment.terminal_id, %{attachment | resynced?: false})
          |> push_terminal_authority(%{attachment | resynced?: false})

        case TerminalBinding.resync(
               socket.assigns.workdir,
               socket.assigns.session_id,
               attachment,
               attachment.rendered_sequence
             ) do
          {:ok, recovery} ->
            attachment = recovery_attachment(attachment, recovery)

            {:noreply,
             socket
             |> put_terminal_attachment(attachment.terminal_id, attachment)
             |> push_terminal_authority(attachment)}

          {:error, error} ->
            {:noreply, terminal_error(socket, error)}
        end

      _stale_or_missing ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    cond do
      ref == socket.assigns.agent_ref ->
        socket =
          socket
          |> put_flash(
            :error,
            "The agent process crashed. Your session history is preserved — refresh to reconnect."
          )
          |> assign(
            turn_in_flight: false,
            streaming_message_id: nil,
            prompt_counts: empty_prompt_counts()
          )

        {:noreply, queue_chat_state(socket)}

      true ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:log_entry, entry}, socket) do
    %{log_filter: filter, log_search: search, log_entries: entries} = socket.assigns

    entries =
      if entry_matches?(entry, filter, search) do
        [entry | entries] |> Enum.take(500)
      else
        entries
      end

    {:noreply, assign(socket, :log_entries, entries)}
  end

  @impl true
  def handle_info({:toggle_logs}, socket) do
    {:noreply, assign(socket, :show_logs, !socket.assigns.show_logs)}
  end

  @impl true
  def handle_info(_event, socket) do
    {:noreply, socket}
  end

  defp prepare_fork(socket, source_session_id, mode) do
    message_id = if mode == :all, do: :all, else: elem(mode, 1)

    cond do
      not session_ready?(socket) ->
        {:noreply, put_flash(socket, :info, "Session is still loading.")}

      socket.assigns.turn_in_flight ->
        {:noreply, put_flash(socket, :info, "Wait for the active turn to finish before forking.")}

      true ->
        with {:ok, source_path} <-
               Sigma.Session.SessionFiles.jsonl_path(
                 socket.assigns.sessions_dir,
                 source_session_id
               ),
             {:ok, snapshot} <- Sigma.Session.Log.snapshot(source_path) do
          boundary_turn_id = fork_boundary_turn_id(snapshot.messages, message_id)

          pending = %{
            source_session_id: source_session_id,
            message_id: message_id,
            recovery:
              message_id == :all and source_session_id == socket.assigns.session_id and
                subagent_recovery_required?(socket.assigns[:subagents_recovery_error]),
            boundary_turn_id: boundary_turn_id,
            target_title: "Fork of #{source_session_id}",
            provider_id: snapshot.provider_id,
            model_id: snapshot.model_id,
            cwd: snapshot.cwd || socket.assigns.workdir,
            operation_id: new_operation_id("fork"),
            expected_source_revision:
              length(snapshot.branch_entry_ids) + if(is_map(snapshot.header), do: 1, else: 0),
            expected_source_leaf: snapshot.active_leaf_id
          }

          {:noreply, assign(socket, :pending_fork, pending)}
        else
          {:error, reason} ->
            {:noreply, put_flash(socket, :error, fork_error_message(reason))}
        end
    end
  end

  defp fork_with_new_id(socket, source_id, message_id, opts) do
    fork_with_new_id(socket, source_id, message_id, opts, @fork_id_attempts)
  end

  defp fork_with_new_id(_socket, _source_id, _message_id, _opts, 0),
    do: {:error, :already_exists}

  defp fork_with_new_id(socket, source_id, message_id, opts, attempts_left) do
    new_id = new_fork_id()
    checkpoint_opts = if opts == [], do: fork_checkpoint_opts(socket, source_id), else: opts
    operation_id = Keyword.get(checkpoint_opts, :operation_id, "fork-#{source_id}")
    attempt_opts = Keyword.put(checkpoint_opts, :operation_id, "#{operation_id}-target-#{new_id}")

    case Sigma.Agent.Runtime.fork_session(
           socket.assigns.workdir,
           source_id,
           new_id,
           socket.assigns.sessions_dir,
           message_id,
           Keyword.merge(
             [fallback_cwd: socket.assigns.workdir],
             attempt_opts
           )
         ) do
      {:ok, %{session_id: ^new_id}} ->
        {:ok, new_id}

      {:error, :already_exists} ->
        fork_with_new_id(socket, source_id, message_id, opts, attempts_left - 1)

      {:error, _reason} = error ->
        error
    end
  end

  defp fork_checkpoint_opts(socket, source_id) do
    with {:ok, source_path} <-
           Sigma.Session.SessionFiles.jsonl_path(socket.assigns.sessions_dir, source_id),
         {:ok, snapshot} <- Sigma.Session.Log.snapshot(source_path) do
      [
        expected_source_revision:
          length(snapshot.branch_entry_ids) + if(is_map(snapshot.header), do: 1, else: 0),
        expected_source_leaf: snapshot.active_leaf_id
      ]
    else
      _ -> []
    end
  end

  defp new_fork_id do
    case Application.get_env(:sigma_web, :session_live_fork_id_generator) do
      generator when is_function(generator, 0) ->
        generator.()

      _ ->
        "fork_#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"
    end
  end

  defp new_operation_id(prefix) do
    suffix = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    "#{prefix}-#{suffix}"
  end

  defp retry_error_message(:message_not_found),
    do: "The original prompt is no longer available."

  defp retry_error_message(:missing_retry_history),
    do: "This legacy turn has no retry checkpoint. Use Resend or Fork instead."

  defp retry_error_message(:retry_attachments_unavailable),
    do: "The original attachments are no longer available. Use Resend or Fork instead."

  defp retry_error_message(:session_busy),
    do: "Wait for the active turn to finish before retrying."

  defp retry_error_message(:model_unavailable),
    do: "Choose a configured model before retrying."

  defp retry_error_message({:retry_model_selection_required, _details}),
    do: "Choose a model for this session and open Retry again."

  defp retry_error_message({:retry_replacement_model_unavailable, _details}),
    do: "The selected model changed. Open Retry again to confirm the current model."

  defp retry_error_message({:revision_conflict, _details}),
    do: "The session changed before retrying. Refresh and choose Retry again."

  defp retry_error_message({:leaf_conflict, _details}),
    do: "The conversation branch changed before retrying. Refresh and choose Retry again."

  defp retry_error_message(_reason), do: "Unable to retry from that checkpoint."

  defp fork_error_message(:invalid_fork_boundary),
    do: "Choose a completed turn boundary before forking."

  defp fork_error_message(:unpaired_tool_exchange),
    do: "That boundary splits a tool call from its result. Choose a completed turn instead."

  defp fork_error_message(:message_not_found),
    do: "The selected fork boundary is no longer available."

  defp fork_error_message(_reason), do: "Unable to prepare that fork."

  defp refresh_session_list(socket) do
    case Sigma.Session.Log.list_session_summaries(socket.assigns.sessions_dir) do
      {:ok, sessions} -> assign(socket, :sessions, sessions)
      {:error, _} -> socket
    end
  end

  defp handle_fork_result(socket, {:ok, new_id}) do
    push_navigate(socket,
      to: ~p"/repository/#{socket.assigns.encoded_repository}/sessions/#{new_id}"
    )
  end

  defp handle_fork_result(socket, {:error, :invalid_session_id}) do
    put_flash(socket, :error, "Invalid session id")
  end

  defp handle_fork_result(socket, {:error, :session_busy}) do
    put_flash(socket, :error, "Wait for the active turn to finish before forking this session.")
  end

  defp handle_fork_result(socket, {:error, {:revision_conflict, _details}}) do
    put_flash(
      socket,
      :error,
      "The session changed before forking. Refresh and choose Fork again."
    )
  end

  defp handle_fork_result(socket, {:error, {:leaf_conflict, _details}}) do
    put_flash(
      socket,
      :error,
      "The conversation branch changed before forking. Refresh and try again."
    )
  end

  defp handle_fork_result(socket, {:error, {:turn_diff_fork_failed, {:ok, %{session_id: id}}, _}}) do
    put_flash(
      refresh_session_list(socket),
      :error,
      "Fork #{id} was created, but its per-turn diffs could not be copied."
    )
  end

  defp handle_fork_result(socket, {:error, _reason}) do
    put_flash(socket, :error, "Unable to fork session")
  end

  defp session_dom_id(session_id) do
    Base.url_encode64(session_id, padding: false)
  end

  defp initialize_terminals(socket, capability) do
    case TerminalBinding.subscribe_and_list(
           socket.assigns.workdir,
           socket.assigns.session_id,
           capability
         ) do
      {:ok, catalog, session} ->
        socket
        |> assign(:terminal_capability, capability)
        |> assign(:terminal_catalog, catalog)
        |> assign(:terminal_session, session)

      {:unavailable, catalog, nil} ->
        socket
        |> assign(:terminal_capability, capability)
        |> assign(:terminal_catalog, catalog)
    end
  end

  defp terminal_create(socket, kind) do
    if socket.assigns.terminal_capability.status == :available do
      case TerminalBinding.create(
             socket.assigns.workdir,
             socket.assigns.session_id,
             kind,
             socket.assigns.effective_cwd,
             self()
           ) do
        {:ok, terminal} ->
          terminal_id = terminal.identity.terminal_id

          {:noreply,
           socket
           |> assign(:terminal_selected_id, terminal_id)
           |> assign(
             :terminal_pending_creators,
             MapSet.put(socket.assigns.terminal_pending_creators, terminal_id)
           )
           |> refresh_terminal_catalog()
           |> push_event("terminal_selection", %{
             terminal_id: terminal_id,
             generation: terminal.run_generation
           })}

        {:error, error} ->
          {:noreply, terminal_error(socket, error)}
      end
    else
      {:noreply, terminal_error(socket, socket.assigns.terminal_capability.reason)}
    end
  end

  defp terminal_close(socket, terminal_id, retry?) do
    with {:ok, entry} <- terminal_entry(socket, terminal_id),
         {:ok, _result} <-
           TerminalBinding.close(
             socket.assigns.workdir,
             socket.assigns.session_id,
             entry,
             retry?
           ) do
      {:noreply, socket |> detach_terminal(terminal_id) |> refresh_terminal_catalog()}
    else
      {:error, error} -> {:noreply, terminal_error(socket, error)}
    end
  end

  defp terminal_input_reply(%{"input_batch" => true}, accepted?, socket),
    do: {:reply, %{accepted: accepted?}, socket}

  defp terminal_input_reply(_params, _accepted?, socket), do: {:noreply, socket}

  defp requested_terminal(socket, terminal_id) do
    case terminal_entry(socket, terminal_id) do
      {:ok, entry} -> entry.terminal_id
      {:error, _} -> selected_terminal_after_refresh(socket)
    end
  end

  defp open_existing_terminal(socket, terminal_id, sequence, acquire_control?) do
    socket = select_terminal(socket, terminal_id, sequence)

    with true <- acquire_control?,
         {:ok, %{state: :running}} <- terminal_entry(socket, terminal_id),
         {:ok, %{controller?: false} = attachment} <- terminal_attachment(socket, terminal_id),
         {:ok, control} <-
           TerminalBinding.acquire_control(
             socket.assigns.workdir,
             socket.assigns.session_id,
             attachment
           ) do
      attachment = control_attachment(attachment, control)

      socket
      |> put_terminal_attachment(terminal_id, attachment)
      |> push_terminal_authority(attachment)
    else
      _ -> socket
    end
  end

  defp select_terminal(socket, terminal_id, rendered_sequence \\ 0) do
    socket =
      case socket.assigns.terminal_selected_id do
        nil -> socket
        ^terminal_id -> socket
        previous -> detach_terminal(socket, previous)
      end

    socket = assign(socket, :terminal_selected_id, terminal_id)

    case {terminal_attachment(socket, terminal_id), terminal_entry(socket, terminal_id)} do
      {{:ok, _attachment}, _entry} ->
        socket

      {{:error, _}, {:ok, %{state: state} = entry}}
      when state in [:running, :stopping, :exited, :failed] ->
        case TerminalBinding.attach(
               socket.assigns.workdir,
               socket.assigns.session_id,
               entry,
               self(),
               rendered_sequence
             ) do
          {:ok, result} ->
            attachment = TerminalBinding.attachment(result, socket.assigns.effective_cwd)

            socket
            |> put_terminal_attachment(terminal_id, attachment)
            |> push_terminal_authority(attachment)

          {:error, error} ->
            terminal_error(socket, error)
        end

      _other ->
        socket
    end
  end

  defp detach_all_terminals(socket) do
    Enum.reduce(Map.keys(socket.assigns.terminal_attachments), socket, &detach_terminal(&2, &1))
  end

  defp detach_terminal(socket, terminal_id) do
    case terminal_attachment(socket, terminal_id) do
      {:ok, attachment} ->
        _ =
          TerminalBinding.release_control(
            socket.assigns.workdir,
            socket.assigns.session_id,
            attachment
          )

        _ = TerminalBinding.detach(socket.assigns.workdir, socket.assigns.session_id, attachment)

        assign(
          socket,
          :terminal_attachments,
          Map.delete(socket.assigns.terminal_attachments, terminal_id)
        )

      {:error, _reason} ->
        socket
    end
  end

  defp refresh_terminal_catalog(socket) do
    case TerminalBinding.refresh(
           socket.assigns.workdir,
           socket.assigns.session_id,
           socket.assigns.terminal_attachments,
           socket.assigns.terminal_capability
         ) do
      {:ok, catalog} -> assign(socket, :terminal_catalog, catalog)
      {:error, catalog} -> assign(socket, :terminal_catalog, catalog)
    end
  end

  defp terminal_catalog_view(assigns) do
    selected_id =
      if Enum.any?(
           assigns.terminal_catalog.entries,
           &(&1.terminal_id == assigns.terminal_selected_id)
         ),
         do: assigns.terminal_selected_id,
         else: assigns.terminal_catalog.selected_id

    Map.put(assigns.terminal_catalog, :selected_id, selected_id)
  end

  defp terminal_entries(socket), do: socket.assigns.terminal_catalog.entries

  defp selected_terminal_after_refresh(socket) do
    ids = Enum.map(terminal_entries(socket), & &1.terminal_id)

    if socket.assigns.terminal_selected_id in ids,
      do: socket.assigns.terminal_selected_id,
      else: List.first(ids)
  end

  defp terminal_entry(socket, terminal_id) do
    case Enum.find(terminal_entries(socket), &(&1.terminal_id == terminal_id)) do
      nil -> {:error, Sigma.Agent.Terminals.Error.new(:terminal_not_found)}
      entry -> {:ok, entry}
    end
  end

  defp terminal_attachment(socket, terminal_id) do
    case socket.assigns.terminal_attachments[terminal_id] do
      %{attachment_id: attachment_id} = attachment when is_binary(attachment_id) ->
        {:ok, attachment}

      _missing ->
        {:error, Sigma.Agent.Terminals.Error.new(:not_controller)}
    end
  end

  defp attachment_by_id(socket, attachment_id) do
    case Enum.find(socket.assigns.terminal_attachments, fn {_terminal_id, attachment} ->
           attachment.attachment_id == attachment_id
         end) do
      {_terminal_id, attachment} -> {:ok, attachment}
      nil -> :error
    end
  end

  defp terminal_request_attachment(socket, params) do
    session = socket.assigns.terminal_session

    if params["repository_id"] == session.repository_id and
         params["session_id"] == session.session_id and
         params["incarnation_id"] == session.incarnation_id do
      case terminal_attachment(socket, params["terminal_id"]) do
        {:ok, attachment} ->
          if parse_integer(params["generation"]) == attachment.generation and
               params["attachment_id"] == attachment.attachment_id and
               parse_integer(params["control_epoch"]) == attachment.control_epoch and
               params["recovery_id"] == attachment.recovery_id and
               parse_integer(params["catalog_revision"]) ==
                 socket.assigns.terminal_catalog.revision,
             do: {:ok, attachment},
             else: {:error, :stale_browser_frame}

        {:error, _missing} ->
          {:error, :stale_browser_frame}
      end
    else
      {:error, Sigma.Agent.Terminals.Error.new(:session_scope_mismatch)}
    end
  end

  defp put_terminal_attachment(socket, terminal_id, attachment) do
    socket
    |> assign(
      :terminal_attachments,
      Map.put(socket.assigns.terminal_attachments, terminal_id, attachment)
    )
    |> refresh_terminal_catalog()
  end

  defp update_terminal_attachment(socket, terminal_id, update) do
    attachment = Map.get(socket.assigns.terminal_attachments, terminal_id, %{})

    assign(
      socket,
      :terminal_attachments,
      Map.put(socket.assigns.terminal_attachments, terminal_id, update.(attachment))
    )
  end

  defp update_terminal_catalog_dimensions(socket, terminal_id, dimensions) do
    catalog = socket.assigns.terminal_catalog

    entries =
      Enum.map(Map.get(catalog, :entries, []), fn entry ->
        if Map.get(entry, :terminal_id) == terminal_id,
          do: Map.put(entry, :dimensions, dimensions),
          else: entry
      end)

    assign(socket, :terminal_catalog, Map.put(catalog, :entries, entries))
  end

  defp control_attachment(attachment, control) do
    %{attachment | controller?: control.controller, control_epoch: control.control_epoch}
  end

  defp maybe_renew_terminal(socket, %{controller?: true} = attachment) do
    case TerminalBinding.renew(socket.assigns.workdir, socket.assigns.session_id, attachment) do
      {:ok, control} -> {:ok, control_attachment(attachment, control)}
      error -> error
    end
  end

  defp maybe_renew_terminal(_socket, attachment), do: {:ok, attachment}

  defp push_terminal_authority(socket, attachment) do
    scope = %{
      repository_id: socket.assigns.terminal_session.repository_id,
      session_id: socket.assigns.terminal_session.session_id,
      incarnation_id: socket.assigns.terminal_session.incarnation_id,
      terminal_id: attachment.terminal_id,
      generation: attachment.generation,
      attachment_id: attachment.attachment_id,
      recovery_id: attachment.recovery_id
    }

    socket
    |> push_event(
      "terminal_control",
      Map.merge(scope, %{
        control_epoch: attachment.control_epoch,
        controller: attachment.controller?
      })
    )
    |> push_event(
      "terminal_resync",
      Map.merge(scope, %{
        resynced: attachment.resynced?
      })
    )
  end

  defp push_terminal_frame(socket, attachment_id, frame, event) do
    case attachment_by_id(socket, attachment_id) do
      {:ok, attachment}
      when frame.attachment_id == attachment.attachment_id and
             frame.recovery_id == attachment.recovery_id and
             frame.run.generation == attachment.generation and
             frame.run.terminal.session == socket.assigns.terminal_session and
             frame.run.terminal.terminal_id == attachment.terminal_id ->
        {columns, rows} =
          Map.get(frame, :dimensions) || Map.get(frame, :resize) || attachment.dimensions

        socket =
          if attachment.dimensions != {columns, rows} do
            socket
            |> update_terminal_attachment(attachment.terminal_id, fn current ->
              %{current | dimensions: {columns, rows}}
            end)
            |> update_terminal_catalog_dimensions(attachment.terminal_id, {columns, rows})
          else
            socket
          end

        data = Map.get(frame, :bytes)

        payload = %{
          repository_id: socket.assigns.terminal_session.repository_id,
          session_id: socket.assigns.terminal_session.session_id,
          incarnation_id: socket.assigns.terminal_session.incarnation_id,
          terminal_id: attachment.terminal_id,
          generation: attachment.generation,
          catalog_revision: socket.assigns.terminal_catalog.revision,
          attachment_id: attachment.attachment_id,
          control_epoch: attachment.control_epoch,
          recovery_id: attachment.recovery_id,
          sequence: frame.sequence,
          columns: columns,
          rows: rows
        }

        payload =
          if is_binary(data),
            do: Map.put(payload, :data_base64, Base.encode64(data)),
            else: payload

        event =
          event ||
            if(Map.has_key?(frame, :resize), do: "terminal_resize", else: "terminal_output")

        push_event(socket, event, payload)

      :error ->
        socket

      {:ok, _stale_attachment} ->
        socket
    end
  end

  defp recovery_attachment(attachment, recovery) do
    %{
      attachment
      | recovery_id: recovery.recovery_id,
        recovery_boundary: recovery.recovery_boundary,
        dimensions: recovery.dimensions,
        resynced?: false
    }
  end

  defp terminal_error(socket, %Sigma.Agent.Terminals.Error{code: code}),
    do: put_flash(socket, :error, "Terminal request failed: #{code}")

  defp terminal_error(socket, reason),
    do: put_flash(socket, :error, "Terminal is unavailable: #{terminal_reason(reason)}")

  defp terminal_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp terminal_reason(_reason), do: "unknown"

  defp revoke_terminal_authority(socket, terminal_id, %Sigma.Agent.Terminals.Error{
         code: :session_unavailable,
         details: %{reason: :terminal_exited}
       }) do
    revoke_terminal_attachment(socket, terminal_id)
  end

  defp revoke_terminal_authority(socket, terminal_id, %Sigma.Agent.Terminals.Error{
         code: code
       })
       when code in [
              :control_conflict,
              :controller_lease_expired,
              :not_controller,
              :stale_catalog_revision,
              :stale_control_epoch,
              :stale_run_generation,
              :stale_session_incarnation
            ] do
    revoke_terminal_attachment(socket, terminal_id)
  end

  defp revoke_terminal_authority(socket, _terminal_id, _error), do: socket

  defp revoke_terminal_attachment(socket, terminal_id) do
    case terminal_attachment(socket, terminal_id) do
      {:ok, attachment} ->
        attachment = %{attachment | controller?: false, resynced?: false}

        socket
        |> put_terminal_attachment(terminal_id, attachment)
        |> push_terminal_authority(attachment)

      {:error, _missing} ->
        socket
    end
  end

  defp parse_integer(value) when is_integer(value), do: value

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _other -> nil
    end
  end

  defp parse_integer(_value), do: nil

  defp assign_session_defaults(
         socket,
         session_id,
         encoded_repository,
         workdir,
         sessions_dir,
         meta_path,
         log_session_id
       ) do
    initial_effective_cwd =
      case read_session_meta(meta_path) do
        %{"cwd" => cwd} when is_binary(cwd) and cwd != "" -> cwd
        _ -> workdir
      end

    socket
    |> assign(:active_tab, :repository)
    |> assign(:session_id, session_id)
    |> assign(:log_session_id, log_session_id)
    |> assign(:meta_path, meta_path)
    |> assign(:workdir, workdir)
    |> assign(:effective_cwd, initial_effective_cwd)
    |> assign(:diff_drawer_open, false)
    |> assign(:diff_mode, "workspace")
    |> assign(:diff_scope, "all")
    |> assign(:diff_summary, nil)
    |> assign(:diff_summary_loading, false)
    |> assign(:diff_selected_file, nil)
    |> assign(:diff_patch, nil)
    |> assign(:diff_patch_loading, false)
    |> assign(:diff_request_seq, 0)
    |> assign(:turn_diffs, [])
    |> assign(:selected_turn_diff_id, nil)
    |> assign(:review_drawer_open, false)
    |> assign(:reviews, [])
    |> assign(:selected_review_id, nil)
    |> assign(:review_branches, [])
    |> assign(:review_form, %{
      "target_type" => "uncommitted",
      "branch" => "main",
      "sha" => "HEAD",
      "custom_scope" => "uncommitted",
      "instructions" => ""
    })
    |> assign(:status_drawer_open, false)
    |> assign(:status_plugin_count, 0)
    |> assign(:worktree_lifecycle, nil)
    |> assign(:ps_drawer_open, false)
    |> assign(:model_picker_open, false)
    |> assign(:effort_picker_open, false)
    |> assign(:encoded_repository, encoded_repository)
    |> assign(:sessions_dir, sessions_dir)
    |> assign(:agent, nil)
    |> assign(:agent_ref, nil)
    |> assign(:turn_in_flight, false)
    |> assign(:prompt_counts, empty_prompt_counts())
    |> assign(:sent_steering, MapSet.new())
    |> assign(:turn_id, nil)
    |> assign(:streaming_message_id, nil)
    |> assign(:tool_results, %{})
    |> assign(:display_messages, %{})
    |> assign(:chat_order, [])
    |> assign(:chat_sequences, %{})
    |> assign(:chat_pending, MapSet.new())
    |> assign(:chat_flush_timer, nil)
    |> assign(:chat_initial, %{
      messages: [],
      metadata: %{},
      runtime: %{active: false},
      admission: %{canSubmit: false}
    })
    |> assign(:last_assistant_message_id, nil)
    |> assign(:turn_last_message_ids, %{})
    |> assign(:tool_call_to_msg, %{})
    |> assign(:sessions, [])
    |> assign(:renaming_session, nil)
    |> assign(:pending_retry, nil)
    |> assign(:pending_edit, nil)
    |> assign(:pending_fork, nil)
    |> assign(:pending_compaction, false)
    |> assign(:parent_session_id, nil)
    |> assign(:runtime_status, :loading)
    |> assign(:provider_retry, nil)
    |> assign(:active_provider_id, nil)
    |> assign(:current_model, nil)
    |> assign(:current_model_value, nil)
    |> assign(:model_options, [])
    |> assign(:effort_setting, nil)
    |> assign(:model_unavailable, false)
    |> assign(:goal_recovery, nil)
    |> assign(:context_token_count, nil)
    |> assign(:context_window, nil)
    |> assign(:context_limit, Sigma.Agent.ContextPolicy.default_context_limit())
    |> assign(:context_snapshot, nil)
    |> assign(:current_request_id, nil)
    |> assign(:branch_summaries, [])
    |> assign(:session_metrics, %{})
    |> assign(:session_metrics_state, Sigma.Session.Metrics.new(session_id))
    |> assign(:context_policy, %{})
    |> assign(:context_diagnostics, [])
    |> assign(:context_trace, [])
    |> assign(:subagents, Sigma.Session.Subagents.snapshot(Sigma.Session.Subagents.new()))
    |> assign(:subagents_available, false)
    |> assign(:subagents_recovery_error, nil)
    |> assign(:native_plan, nil)
    |> assign(:subagent_filter, "all")
    |> assign(:pending_user_questions, [])
    |> assign(:async_interactions, %{items: [], leaf_id: nil})
    |> assign(:pending_mcp_elicitations, [])
    |> assign(:logs_available, true)
    |> assign(:mcp_server_ids, [])
    |> assign(:plugin_slash_skills, [])
    |> assign(:show_logs, false)
    |> assign(:show_observability, false)
    |> assign(:log_entries, [])
    |> assign(:log_filter, nil)
    |> assign(:log_search, "")
    |> assign(:terminal_capability, %{status: :loading, reason: nil, details: %{}})
    |> assign(:terminal_catalog, %{
      status: :unavailable,
      reason: :loading,
      entries: [],
      retained_count: nil,
      state_counts: %{},
      revision: 0,
      selected_id: nil
    })
    |> assign(
      :terminal_session,
      Sigma.Agent.Terminals.Identity.session(
        Sigma.Agent.Runtime.normalize_repo_path(workdir),
        session_id,
        "loading"
      )
    )
    |> assign(:terminal_attachments, %{})
    |> assign(:terminal_pending_creators, MapSet.new())
    |> assign(:terminal_selected_id, nil)
    |> assign(:terminal_panel_open, false)
    |> assign(:session_ready, false)
    |> assign(:session_load, AsyncResult.loading())
  end

  defp session_observability_snapshot(assigns) do
    status =
      cond do
        not assigns[:session_ready] and assigns[:runtime_status] != :failed -> :loading
        true -> assigns[:runtime_status] || :idle
      end

    (assigns[:session_metrics] || %{})
    |> Map.put(:status, status)
    |> Map.put(:model, assigns[:current_model])
    |> Map.put(:context, assigns[:context_token_count])
    |> Map.put(:parent_session_id, assigns[:parent_session_id])
    |> Map.put(:parent_path, parent_session_path(assigns))
    |> Map.put(:current_request, current_request(assigns))
  end

  defp load_branch_summaries(%{header: header}, storage_path) when is_map(header) do
    case Sigma.Session.Log.branch_summaries(storage_path) do
      {:ok, summaries} -> summaries
      {:error, _reason} -> []
    end
  end

  defp load_branch_summaries(_snapshot, _storage_path), do: []

  defp context_budget_view(assigns) do
    snapshot = assigns[:context_snapshot]

    (assigns[:context_policy] || %{})
    |> Map.put(:estimate, snapshot && snapshot.next_request_estimated_input_tokens)
    |> Map.put(:last_measured, snapshot && snapshot.last_request_input_tokens)
    |> Map.put(:estimate_source, snapshot && snapshot.source)
    |> Map.put(:measurement_source, snapshot && snapshot.last_measurement_source)
    |> Map.put(:context_revision, snapshot && snapshot.context_revision)
    |> Map.put(:active_leaf, snapshot && snapshot.active_leaf)
    |> Map.put(:model, snapshot && snapshot.model)
    |> Map.put(:generated_at, snapshot && snapshot.generated_at)
  end

  defp apply_agent_status(socket, status) do
    status =
      ensure_agent_context_limit(socket.assigns.agent, status, socket.assigns.context_limit)

    context_snapshot = status[:context_snapshot]
    context_policy = status[:context_policy] || %{}

    assign(socket,
      runtime_status: status.phase,
      turn_id: status[:turn_id],
      turn_in_flight: active_runtime_phase?(status.phase),
      context_snapshot: context_snapshot,
      current_request_id: status[:current_request_id],
      context_policy: context_policy,
      context_limit: context_policy[:context_limit] || socket.assigns.context_limit,
      context_token_count: context_display_tokens(context_snapshot),
      context_window: context_policy[:context_window]
    )
  end

  defp ensure_agent_context_limit(agent, status, limit) do
    if is_nil(get_in(status, [:context_policy, :context_limit])) do
      case Sigma.Agent.ensure_context_limit(agent, limit) do
        :ok -> load_agent_status(agent)
        {:error, _reason} -> status
      end
    else
      status
    end
  catch
    :exit, _reason -> status
  end

  defp context_display_tokens(%{next_request_estimated_input_tokens: estimate})
       when is_integer(estimate),
       do: estimate

  defp context_display_tokens(%{last_request_input_tokens: measured}) when is_integer(measured),
    do: measured

  defp context_display_tokens(_snapshot), do: nil

  defp runtime_phase(phase, _fallback) when is_atom(phase), do: phase
  defp runtime_phase(_phase, fallback), do: fallback

  defp current_request(assigns) do
    requests = get_in(assigns, [:session_metrics, :requests]) || %{}
    Map.get(requests, assigns[:current_request_id])
  end

  defp parent_session_path(%{parent_session_id: parent_id, encoded_repository: repository})
       when is_binary(parent_id),
       do: "/repository/#{repository}/sessions/#{URI.encode(parent_id)}"

  defp parent_session_path(_assigns), do: nil

  defp active_runtime_phase?(phase),
    do:
      phase in [
        :streaming_provider,
        :running_tools,
        :waiting_permission,
        :waiting_elicitation,
        :cancelling,
        :session_operation,
        :compacting
      ]

  defp session_process_runtime_status(:turn_running), do: :streaming_provider
  defp session_process_runtime_status(:starting), do: :loading
  defp session_process_runtime_status(:stopped), do: :interrupted
  defp session_process_runtime_status(_status), do: :idle

  defp resumed_runtime_status(socket) do
    if socket.assigns.turn_in_flight, do: :running_tools, else: :idle
  end

  defp metrics_runtime_status(:compaction, attrs, socket) do
    case attrs[:status] || attrs["status"] do
      status when status in [:started, "started"] -> :compacting
      _terminal -> resumed_runtime_status(socket)
    end
  end

  defp metrics_runtime_status(_fact, _attrs, socket), do: socket.assigns.runtime_status

  defp compact_error_message(:session_busy),
    do: "The session became busy before compaction started."

  defp compact_error_message(:session_not_running),
    do: "The session is not available for compaction."

  defp compact_error_message(:model_unavailable),
    do: "Choose a configured model before compacting."

  defp compact_error_message(reason), do: "Compaction failed: #{inspect(reason)}"

  defp ensure_metrics_session(%Sigma.Session.Metrics{} = state, session_id),
    do: %{state | session_id: session_id}

  defp session_event_handler(repo_key, session_id) do
    fn event ->
      Phoenix.PubSub.broadcast(Sigma.Web.PubSub, session_topic(repo_key, session_id), event)
    end
  end

  defp context_diagnostic_label(diagnostic) do
    kind = diagnostic.kind |> to_string() |> String.replace("_", " ")
    source = diagnostic.source || "unknown source"
    "#{kind}: #{source}"
  end

  defp context_trace_label(entry) do
    "#{entry.action} #{entry.kind}: #{entry.source} (#{entry.reason})"
  end

  defp session_ready?(socket), do: Map.get(socket.assigns, :session_ready, false)

  # Startup failed: if the session's Goal index names runs the Runtime Store never
  # recorded, offer the explicit, user-confirmed discard instead of a dead end.
  defp goal_recovery_error(reason, storage_path) do
    case Sigma.Agent.Backplane.GoalRecovery.unrecorded_runs(storage_path) do
      {:ok, [_ | _] = runs} -> {:goal_recovery, storage_path, runs}
      _ -> reason
    end
  end

  defp format_load_error(
         {:shutdown, {:failed_to_start_child, :agent, %Backplane.AgentRuntime.Error{} = error}}
       ),
       do: format_load_error(error)

  defp format_load_error(%Backplane.AgentRuntime.Error{
         message: "root recovery requires all host retirement receipts"
       }),
       do:
         "Sigma could not confirm that the previous session host finished shutting down. Its execution state is still unconfirmed."

  defp format_load_error(%Backplane.AgentRuntime.Error{message: message}) when is_binary(message),
    do: message

  defp format_load_error(reason) when is_binary(reason), do: reason
  defp format_load_error(reason), do: inspect(reason)

  defp subagent_execution?(true, roster),
    do: roster.counts.executing + roster.counts.pending > 0

  defp subagent_execution?(_available, _roster), do: false

  defp load_session_questions(agent, workdir, session_id) do
    (load_pending_user_questions(agent) ++
       Sigma.Agent.Runtime.pending_subagent_questions(workdir, session_id))
    |> Enum.map(fn request ->
      request |> normalize_user_question_request() |> Map.put(:id, request.id)
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp load_pending_user_questions(agent) do
    Sigma.Agent.pending_user_questions(agent, 100)
  catch
    :exit, _reason -> []
  end

  defp load_async_interactions(agent) do
    case call_async_interaction(fn -> Sigma.Agent.async_interaction_snapshot(agent) end) do
      {:ok, snapshot} -> snapshot
      {:error, _} -> %{items: [], leaf_id: nil, error: true}
    end
  end

  defp refresh_async_view(%{assigns: %{agent: agent}} = socket) when not is_pid(agent), do: socket

  defp refresh_async_view(socket) do
    case call_async_interaction(fn ->
           Sigma.Agent.async_interaction_snapshot(socket.assigns.agent)
         end) do
      {:ok, snapshot} ->
        assign(socket, :async_interactions, snapshot)

      {:error, _} ->
        assign(
          socket,
          :async_interactions,
          socket.assigns.async_interactions
          |> Map.update!(:items, &Enum.map(&1, fn item -> Map.put(item, "can_reply", false) end))
          |> Map.put(:error, true)
        )
    end
  end

  defp call_async_interaction(fun) do
    fun.()
  catch
    :exit, _ -> {:error, :async_interactions_unavailable}
  end

  defp async_form_reply(%{"questions" => questions}, params) do
    answers = params["answers"]
    expected = Enum.map(0..(length(questions) - 1), &Integer.to_string/1)

    if is_map(answers) and Enum.sort(Map.keys(answers)) == Enum.sort(expected) do
      replies =
        Enum.with_index(questions, fn _question, index ->
          answer = answers[Integer.to_string(index)]
          text = if is_map(answer), do: answer["text"]
          selected = if is_map(answer), do: answer["selected"]
          value = if is_binary(text) and String.trim(text) != "", do: text, else: selected
          %{"questionIndex" => index, "answer" => value}
        end)

      {:ok, %{"replyId" => params["reply_id"], "answers" => replies}}
    else
      {:error, :invalid_async_reply}
    end
  end

  defp async_form_reply(%{"message" => _}, params),
    do: {:ok, %{"replyId" => params["reply_id"], "text" => params["text"]}}

  defp load_agent_status(agent) do
    GenServer.call(agent, :status, @session_start_timeout_ms)
  end

  defp load_pending_mcp_elicitations(agent) do
    Sigma.Agent.pending_mcp_elicitations(agent, 100)
  catch
    :exit, _reason -> []
  end

  defp upsert_mcp_elicitation(elicitations, elicitation) do
    elicitations
    |> remove_mcp_elicitation(elicitation.id)
    |> Kernel.++([elicitation])
  end

  defp remove_mcp_elicitation(elicitations, elicitation_id) do
    Enum.reject(elicitations, &(&1.id == elicitation_id))
  end

  defp reply_to_mcp_elicitation(socket, elicitation_id, reply) do
    Sigma.Agent.answer_mcp_elicitation(socket.assigns.agent, elicitation_id, reply)

    {:noreply,
     update(socket, :pending_mcp_elicitations, &remove_mcp_elicitation(&1, elicitation_id))}
  end

  defp coerce_mcp_elicitation_fields(fields) when is_map(fields) do
    Map.new(fields, fn {key, value} ->
      {to_string(key), coerce_mcp_field_value(value)}
    end)
  end

  defp coerce_mcp_elicitation_fields(_), do: %{}

  defp coerce_mcp_field_value("true"), do: true
  defp coerce_mcp_field_value("false"), do: false

  defp coerce_mcp_field_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} ->
        int

      _ ->
        case Float.parse(value) do
          {float, ""} -> float
          _ -> value
        end
    end
  end

  defp coerce_mcp_field_value(value), do: value

  defp resolve_provider({:error, :model_unavailable}), do: {:error, :model_unavailable}

  defp resolve_provider(nil) do
    case Application.get_env(:sigma_web, :test_provider_config) do
      nil -> {:error, "No provider configured. Go to Settings to add one."}
      config -> resolve_provider(config)
    end
  end

  defp resolve_provider(config) do
    provider_mod =
      case config["api_type"] do
        "anthropic" -> Sigma.Ai.Providers.Anthropic
        "openai" -> Sigma.Ai.Providers.OpenAIResponses
        "openai-responses" -> Sigma.Ai.Providers.OpenAIResponses
        _ -> Application.get_env(:sigma_web, :mock_provider_module)
      end

    cond do
      is_nil(provider_mod) ->
        {:error, "Unknown provider type: #{config["api_type"]}"}

      config["model"] in [nil, ""] ->
        {:error,
         "No model configured for provider #{config["name"]}. Go to Settings to configure one."}

      true ->
        options = Sigma.Web.ProtocolSessionOptions.provider_options(config)
        {:ok, {provider_mod, config["model"], config["id"], options}}
    end
  end

  defp session_menu_button_id(session_id) do
    "session-menu-btn-#{session_dom_token(session_id)}"
  end

  defp session_menu_id(session_id) do
    "session-menu-#{session_dom_token(session_id)}"
  end

  defp session_dom_token(session_id) do
    session_id
    |> to_string()
    |> Base.url_encode64(padding: false)
  end

  defp get_sessions_dir(workdir) do
    ConfigManager.ensure_sessions_dir(workdir)
  end

  defp fetch_registered_repo(encoded_repository) do
    with {:ok, workdir} <- Base.url_decode64(encoded_repository, padding: false),
         %{} = repo <- RepoManager.get_repo(workdir) do
      {:ok, Path.expand(repo["path"]), repo}
    else
      _ -> {:error, :unknown_repository}
    end
  end

  defp redirect_unknown_repository(socket) do
    socket
    |> put_flash(:error, "Repository is not registered.")
    |> redirect(to: ~p"/")
  end

  defp redirect_invalid_session(socket, encoded_repository) do
    socket
    |> put_flash(:error, "Invalid session id.")
    |> redirect(to: ~p"/repository/#{encoded_repository}")
  end

  defp session_topic(repo_key, session_id), do: "session:#{repo_key}:#{session_id}"
  defp logs_topic(repo_key, session_id), do: "sigma:logs:#{repo_key}:#{session_id}"
  defp review_topic(repo_key, session_id), do: "sigma:reviews:#{repo_key}:#{session_id}"

  defp session_skills_context(effective_cwd) do
    (effective_cwd |> Skills.Catalog.build() |> Skills.Catalog.automatic()) ++
      Skills.RemoteAdapter.automatic()
  end

  defp slash_commands(socket) do
    cwd = socket.assigns.effective_cwd

    builtins = [
      %{value: "/diff", label: "/diff", description: "Inspect workspace Git changes"},
      %{
        value: "/review",
        label: "/review",
        description: "Start a standalone read-only code review"
      },
      %{
        value: "/status",
        label: "/status",
        description: "Inspect model, effort, context budget, rules, and connections"
      },
      %{
        value: "/ps",
        label: "/ps",
        description: "Inspect background terminals, Code Mode, and subagents"
      },
      %{value: "/model", label: "/model", description: "Select active model"},
      %{
        value: "/effort",
        label: "/effort",
        description: "Select reasoning effort (Sigma shortcut)"
      },
      %{value: "/compact", label: "/compact", description: "Compact conversation context"},
      %{value: "/fork", label: "/fork", description: "Fork session from the current branch"},
      %{
        value: "/clear",
        label: "/clear",
        description: "Start a fresh empty session in this workspace"
      },
      %{
        value: "/new-context",
        label: "/new-context",
        description: "Start a new model context window in this session (Sigma)"
      },
      %{value: "/init", label: "/init", description: "Create or update AGENTS.md"},
      %{
        value: "/reload-tools",
        label: "/reload-tools",
        description: "Reconnect MCP servers and refresh their tools"
      }
    ]

    skills =
      cwd
      |> Kernel.||(".")
      |> Facade.catalog()
      |> Map.fetch!(:items)
      |> Enum.filter(& &1.enabled?)
      |> Enum.map(fn skill ->
        %{
          kind: "skill",
          sourceId: skill.source_id,
          skillId: skill.skill_id,
          value: "/skill #{skill.reference}",
          reference: skill.reference,
          name: skill.name,
          label: skill.name,
          description: skill.description,
          source: skill.source_kind,
          manual_only: skill.manual_only?,
          argument_hint: skill.argument_hint,
          status: skill.status
        }
      end)

    plugin_skills =
      socket.assigns.plugin_slash_skills
      |> Enum.map(fn skill ->
        ref = PluginSkills.reference(skill)

        %{
          kind: "skill",
          sourceId: skill.source_id,
          skillId: skill.skill_id,
          value: "/skill #{ref}",
          reference: ref,
          name: skill.name,
          label: skill.name,
          description: skill.description,
          source: "Plugin: #{skill.plugin_name}",
          manual_only: skill.disable_model_invocation?,
          argument_hint: skill.argument_hint,
          status: "available"
        }
      end)

    builtins ++ skills ++ plugin_skills
  end

  defp read_session_meta(meta_path) do
    case File.read(meta_path) do
      {:ok, content} ->
        case Formata.JSON.decode(content) do
          {:ok, meta} -> meta
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  defp session_provider_config(%{"provider_id" => provider_id, "model_id" => model_id})
       when is_binary(provider_id) and is_binary(model_id) do
    case Models.resolve(provider_id, model_id) do
      {:ok, config} -> config
      error -> error
    end
  end

  defp session_provider_config(_session_meta), do: ConfigManager.get_active_provider_config()

  defp session_provider_config(
         %{model_source: :journal, provider_id: provider_id, model_id: model_id},
         _session_meta
       )
       when is_binary(provider_id) and is_binary(model_id) do
    session_provider_config(%{"provider_id" => provider_id, "model_id" => model_id})
  end

  defp session_provider_config(%{model_source: :journal}, _session_meta),
    do: ConfigManager.get_active_provider_config()

  defp session_provider_config(_snapshot, session_meta),
    do: session_provider_config(session_meta)

  defp configured_model?(provider_id, model_id) do
    case Application.get_env(:sigma_web, :test_provider_config) do
      %{"id" => ^provider_id, "model" => ^model_id} -> true
      _ -> match?({:ok, _}, Models.resolve(provider_id, model_id))
    end
  end

  defp entry_matches?(_entry, nil, ""), do: true

  defp entry_matches?(entry, category, "") when not is_nil(category),
    do: entry.category == category

  defp entry_matches?(entry, nil, text), do: String.contains?(inspect(entry.metadata), text)

  defp entry_matches?(entry, category, text),
    do: entry.category == category and String.contains?(inspect(entry.metadata), text)

  @impl true
  def terminate(_reason, socket) do
    if agent = socket.assigns[:agent] do
      try do
        Sigma.Agent.unsubscribe(agent)
      catch
        :exit, _reason -> :ok
      end
    end

    if socket.assigns[:log_session_id] do
      Sigma.Logs.stop_session(socket.assigns.log_session_id)
    end

    :ok
  end
end
