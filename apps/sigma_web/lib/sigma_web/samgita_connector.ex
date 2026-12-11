defmodule Sigma.Web.SamgitaConnector do
  @moduledoc """
  Outbound Samgita Management Connector for Sigma.

  Supports two strictly separate connection modes:

    * `"websocket"` (default for intranet nodes): initiates a WebSocket to the
      upstream Samgita `/app-server`, exchanges the `agent/connect` ->
      `agent/pending` / `agent/connected` bootstrap using a locally persisted
      32-byte base64url `device_token`, negotiates native `project_events.v1`
      over the same socket, and reuses the returned `connection.id` as
      `x-agent-connection` (with the device token as Bearer credential) for all
      REST management callbacks. It NEVER calls REST `POST /api/agent/connect`
      on a WebSocket connection.
    * `"rest_only"`: pre-configured REST-only mode that calls
      `POST /api/agent/connect` via `Sigma.Ai.HTTP` (`http_fetch`) and executes
      all management callbacks over HTTP without opening a WebSocket.

  All claimed Attempts are persisted durably in `AttemptStore`. On disconnect,
  reconnect, or process restart, existing Attempts are reconciled against their
  durable local session journal, rebound via `POST .../rebind`, and resumed for
  reporting without ever launching a second local task for the same `attempt_id`.
  """

  use GenServer

  alias HTTP.WebSocket, as: Socket
  alias HTTP.WebSocket.Event.{Close, Frame, Message, Open}
  alias HTTP.WebSocket.Event.Error, as: SocketError
  alias SamgitaProtocol.{Client, Codec}
  alias Sigma.Agent.PublicRuntime
  alias Sigma.Protocol.Envelope
  alias Sigma.Session.{ConfigManager, SessionFiles}
  alias Sigma.Session.Storage.JsonlFile
  alias Sigma.Web.ProtocolContext
  alias Sigma.Web.SamgitaConnector.{AttemptStore, ManagementClient}
  alias Sigma.Web.SamgitaHost.{EventInbox, ThreadId, TurnOutcome}

  @default_connect_timeout_ms 5_000
  @default_send_timeout_ms 5_000
  @default_reconnect_delay_ms 1_000
  @max_reconnect_delay_ms 30_000
  @control_payload_bytes 125
  @max_frame_bytes 1_048_576

  # --- Public API ---

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Updates and persists connector configuration."
  @spec configure(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def configure(server \\ __MODULE__, attrs) when is_map(attrs) do
    GenServer.call(server, {:configure, attrs})
  end

  @doc "Starts or connects the connector according to its configured mode."
  @spec start_connector(GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def start_connector(server \\ __MODULE__, opts \\ []) do
    GenServer.call(server, {:start_connector, opts}, 30_000)
  end

  @doc "Cleanly stops the active connection and cancels timers."
  @spec stop_connector(GenServer.server()) :: {:ok, map()}
  def stop_connector(server \\ __MODULE__) do
    GenServer.call(server, :stop_connector, 15_000)
  end

  @doc "Explicitly disconnects and establishes a fresh connection generation, then rebinds active attempts."
  @spec reconnect(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def reconnect(server \\ __MODULE__) do
    GenServer.call(server, :reconnect, 30_000)
  end

  @doc "Returns sanitized connector diagnostics (never exposes tokens or lease proofs)."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  end

  @doc """
  Claims, fetches proof, starts, and executes ONE local turn for a Samgita Task,
  renewing its lease periodically and reporting the terminal outcome.
  """
  @spec execute_task(GenServer.server(), map()) :: {:ok, map()} | {:error, term()}
  def execute_task(server \\ __MODULE__, task_spec) when is_map(task_spec) do
    GenServer.call(server, {:execute_task, task_spec}, 30_000)
  end

  @doc "Explicitly renews the lease for an active Attempt."
  @spec renew_lease(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def renew_lease(server \\ __MODULE__, attempt_id) when is_binary(attempt_id) do
    GenServer.call(server, {:renew_lease, attempt_id}, 15_000)
  end

  @doc "Explicitly rebinds an existing unexpired Attempt to the current connection generation."
  @spec rebind_attempt(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def rebind_attempt(server \\ __MODULE__, attempt_id) when is_binary(attempt_id) do
    GenServer.call(server, {:rebind_attempt, attempt_id}, 15_000)
  end

  @doc "Idempotently reports an Attempt outcome using its stable persisted `report_command_id`."
  @spec report_attempt(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def report_attempt(server \\ __MODULE__, attempt_id, opts \\ []) when is_binary(attempt_id) do
    GenServer.call(server, {:report_attempt, attempt_id, opts}, 15_000)
  end

  @doc "Reconciles and rebinds all persisted in-flight or unreported attempts."
  @spec reconcile_attempts(GenServer.server()) :: {:ok, map()}
  def reconcile_attempts(server \\ __MODULE__) do
    GenServer.call(server, :reconcile_attempts, 30_000)
  end

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    store_dir_opt = Keyword.get(opts, :store_dir)
    http_opts = Keyword.get(opts, :http_opts, [])
    event_inbox = Keyword.get(opts, :event_inbox, EventInbox)
    auto_connect = Keyword.get(opts, :auto_connect, false)
    after_event_persisted_hook = Keyword.get(opts, :after_event_persisted_hook)

    dir = AttemptStore.store_dir(store_dir: store_dir_opt)
    config = AttemptStore.load_config(dir)
    attempts = AttemptStore.load_attempts(dir)
    leases = AttemptStore.load_leases(dir)

    state = %{
      store_dir_opt: store_dir_opt,
      store_dir: dir,
      http_opts: http_opts,
      event_inbox: event_inbox,
      after_event_persisted_hook: after_event_persisted_hook,
      config: config,
      attempts: attempts,
      leases: leases,
      execution_sessions: %{},
      status: :stopped,
      conn: nil,
      core: nil,
      ws_phase: :closed,
      init_request_id: nil,
      connection_id: nil,
      agent_id: nil,
      generation: nil,
      connection_expires_at: nil,
      pending_request_id: nil,
      last_error: nil,
      last_connected_at: nil,
      ws_connect_calls: 0,
      rest_connect_calls: 0,
      reconnect_count: 0,
      backoff_ms: @default_reconnect_delay_ms,
      keepalive: nil,
      reconnect_timer: nil,
      lease_timers: %{},
      watchers: %{},
      connect_waiters: []
    }

    if auto_connect and config["enabled"] == true do
      send(self(), :auto_start)
    end

    {:ok, state}
  end

  @impl true
  def format_status(status) do
    Sigma.Agent.CrashRedaction.format_status(status)
  end

  @impl true
  def handle_call({:configure, attrs}, _from, state) do
    state = ensure_store_synced(state)
    merged = merge_config(state.config, attrs)

    case validate_config(merged) do
      :ok ->
        case AttemptStore.save_config(state.store_dir, merged) do
          :ok ->
            state = %{state | config: merged}
            {:reply, {:ok, sanitized_status(state)}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:start_connector, opts}, from, state) do
    state = ensure_store_synced(state)

    with {:ok, state} <- maybe_apply_opts(state, opts),
         :ok <- validate_config(state.config) do
      case state.config["mode"] do
        "rest_only" ->
          case connect_rest_only(state) do
            {:ok, state} ->
              state = reconcile_persisted_attempts(state)
              {:reply, {:ok, sanitized_status(state)}, state}

            {:error, reason, state} ->
              {:reply, {:error, reason}, state}
          end

        "websocket" ->
          case start_websocket_connect(state, from) do
            {:noreply, state} -> {:noreply, state}
            {:reply, reply, state} -> {:reply, reply, state}
          end
      end
    else
      {:error, reason, err_state} ->
        {:reply, {:error, reason}, err_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:stop_connector, _from, state) do
    state = close_transport(state, :stopped, nil, schedule_reconnect?: false)
    {:reply, {:ok, sanitized_status(state)}, state}
  end

  def handle_call(:reconnect, from, state) do
    state = ensure_store_synced(state)
    state = close_transport(state, :reconnecting, nil, schedule_reconnect?: false)
    state = %{state | reconnect_count: state.reconnect_count + 1}

    case state.config["mode"] do
      "rest_only" ->
        case connect_rest_only(state) do
          {:ok, state} ->
            state = reconcile_persisted_attempts(state)
            {:reply, {:ok, sanitized_status(state)}, state}

          {:error, reason, state} ->
            {:reply, {:error, reason}, state}
        end

      "websocket" ->
        start_websocket_connect(state, from)
    end
  end

  def handle_call(:status, _from, state) do
    state = ensure_store_synced(state)
    {:reply, sanitized_status(state), state}
  end

  def handle_call({:execute_task, task_spec}, _from, state) do
    state = ensure_store_synced(state)

    task_spec =
      Map.put(
        task_spec,
        "repository",
        task_spec["repository"] || state.config["default_repository"]
      )

    {reply, state} = do_execute_task(state, task_spec)
    {:reply, reply, state}
  end

  def handle_call({:renew_lease, attempt_id}, _from, state) do
    state = ensure_store_synced(state)
    {reply, state} = do_renew_lease(state, attempt_id)
    {:reply, reply, state}
  end

  def handle_call({:rebind_attempt, attempt_id}, _from, state) do
    state = ensure_store_synced(state)
    {reply, state} = do_rebind_attempt(state, attempt_id)
    {:reply, reply, state}
  end

  def handle_call({:report_attempt, attempt_id, opts}, _from, state) do
    state = ensure_store_synced(state)
    {reply, state} = do_report_attempt(state, attempt_id, opts)
    {:reply, reply, state}
  end

  def handle_call(:reconcile_attempts, _from, state) do
    state = ensure_store_synced(state)
    state = reconcile_persisted_attempts(state)
    {:reply, {:ok, sanitized_status(state)}, state}
  end

  # --- Async / transport messages ---

  @impl true
  def handle_info(:auto_start, state) do
    state = ensure_store_synced(state)

    case state.config["mode"] do
      "rest_only" ->
        case connect_rest_only(state) do
          {:ok, state} -> {:noreply, reconcile_persisted_attempts(state)}
          {:error, _reason, state} -> {:noreply, state}
        end

      "websocket" ->
        case start_websocket_connect(state, nil) do
          {:noreply, state} -> {:noreply, state}
          {:reply, _reply, state} -> {:noreply, state}
        end
    end
  end

  def handle_info(:reconnect_backoff, state) do
    state = %{state | reconnect_timer: nil}

    if state.status in [:disconnected, :reconnecting] and state.config["mode"] == "websocket" do
      state = %{state | reconnect_count: state.reconnect_count + 1}

      case start_websocket_connect(state, nil) do
        {:noreply, state} -> {:noreply, state}
        {:reply, _reply, state} -> {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:keepalive, token}, %{keepalive: %{token: token}, conn: socket} = state)
      when not is_nil(socket) do
    state = %{state | keepalive: nil}

    case send_ws_ping(socket) do
      :ok ->
        {:noreply, schedule_keepalive(state)}

      :error ->
        {:noreply, handle_ws_disconnect(state, :keepalive_failed, true)}
    end
  end

  def handle_info(
        {Socket, socket, %Frame{opcode: :text, data: text}, ref},
        %{conn: socket} = state
      ) do
    state = handle_ws_text(state, text)
    :ok = Socket.acknowledge(socket, ref)
    {:noreply, state}
  end

  def handle_info({Socket, socket, %Message{data: text}, ref}, %{conn: socket} = state)
      when is_binary(text) do
    state = handle_ws_text(state, text)
    :ok = Socket.acknowledge(socket, ref)
    {:noreply, state}
  end

  def handle_info({Socket, socket, %Frame{opcode: opcode}, ref}, %{conn: socket} = state)
      when opcode in [:ping, :pong] do
    :ok = Socket.acknowledge(socket, ref)
    {:noreply, state}
  end

  def handle_info({Socket, socket, %Close{code: code, reason: reason}}, %{conn: socket} = state) do
    {:noreply, handle_ws_close_code(state, code, reason)}
  end

  def handle_info({Socket, socket, %SocketError{} = err}, %{conn: socket} = state) do
    {:noreply, handle_ws_disconnect(state, {:socket_error, err}, true)}
  end

  def handle_info({:renew_lease_timer, attempt_id}, state) do
    state = %{state | lease_timers: Map.delete(state.lease_timers, attempt_id)}

    case Map.get(state.attempts, attempt_id) do
      %{"state" => "running"} ->
        {_reply, state} = do_renew_lease(state, attempt_id)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:attempt_local_completed, attempt_id, outcome}, state) do
    state = cancel_lease_timer(state, attempt_id)
    state = %{state | watchers: Map.delete(state.watchers, attempt_id)}

    case Map.get(state.attempts, attempt_id) do
      nil ->
        {:noreply, state}

      %{"state" => terminal} when terminal in ["reported", "lease_expired"] ->
        {:noreply, state}

      attempt ->
        updated =
          attempt
          |> Map.put("state", "completed_unreported")
          |> Map.put("outcome", outcome)
          |> Map.put("completed_at", now_iso8601())

        case put_and_save_attempt(state, attempt_id, updated) do
          {:ok, state} ->
            state =
              if updated["auto_report"] != false and state.status == :connected and
                   updated["connection_id"] == state.connection_id do
                {_reply, next_state} = do_report_attempt(state, attempt_id, [])
                next_state
              else
                state
              end

            {:noreply, state}

          {:error, _reason, err_state} ->
            {:noreply, err_state}
        end
    end
  end

  def handle_info({:dispatch_event_task, task_spec}, state) do
    {_reply, state} = do_execute_task(state, task_spec)
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    watchers =
      state.watchers
      |> Enum.reject(fn {_id, watcher_pid} -> watcher_pid == pid end)
      |> Map.new()

    {:noreply, %{state | watchers: watchers}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.watchers, fn {_id, pid} ->
      if is_pid(pid) and Process.alive?(pid), do: Process.exit(pid, :shutdown)
    end)

    _ = close_transport(state, :stopped, nil, schedule_reconnect?: false)
    :ok
  end

  # --- Connection Modes ---

  defp connect_rest_only(state) do
    base_url = state.config["base_url"]
    token = state.config["token"] || state.config["device_token"]

    case ManagementClient.rest_connect(base_url, token, uuid_v4(), state.http_opts) do
      {:ok, conn_data} ->
        conn_id = conn_data["id"] || conn_data["connection_id"]

        state = %{
          state
          | status: :connected,
            connection_id: conn_id,
            agent_id: conn_data["agent_id"],
            generation: conn_data["generation"],
            connection_expires_at: conn_data["expires_at"],
            execution_sessions: %{},
            last_error: nil,
            last_connected_at: now_iso8601(),
            rest_connect_calls: state.rest_connect_calls + 1
        }

        {:ok, state}

      {:error, reason} ->
        state = %{state | status: :error, last_error: format_error(reason)}
        {:error, reason, state}
    end
  end

  defp start_websocket_connect(state, caller_from) do
    ws_url = state.config["ws_url"]

    with {:ok, uri} <- validate_ws_url(ws_url, state.config["allow_insecure"] == true),
         {:ok, device_token, updated_config} <-
           AttemptStore.ensure_device_token(state.store_dir, state.config),
         state = %{state | config: updated_config},
         {:ok, socket} <- open_websocket(uri) do
      bootstrap = %{
        "type" => "agent/connect",
        "name" => state.config["name"] || "Sigma",
        "implementation" => "sigma",
        "device_token" => device_token
      }

      case send_ws_json(socket, bootstrap) do
        :ok ->
          waiters =
            if caller_from, do: [caller_from | state.connect_waiters], else: state.connect_waiters

          state = %{
            state
            | conn: socket,
              status: :connecting,
              ws_phase: :bootstrapping,
              last_error: nil,
              connect_waiters: waiters
          }

          {:noreply, state}

        {:error, reason} ->
          safe_close_socket(socket)
          state = %{state | status: :disconnected, last_error: format_error(reason)}
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} ->
        state = %{state | status: :error, last_error: format_error(reason)}
        {:reply, {:error, reason}, state}
    end
  end

  defp handle_ws_text(%{ws_phase: :bootstrapping} = state, text) do
    case Formata.JSON.decode(text) do
      {:ok, %{"type" => "agent/pending", "request_id" => request_id}} ->
        state = %{
          state
          | status: :pending_confirmation,
            pending_request_id: request_id,
            last_error: nil
        }

        reply_connect_waiters(state, {:ok, sanitized_status(state)})

      {:ok, %{"type" => "agent/connected", "connection" => conn}} when is_map(conn) ->
        state = %{
          state
          | connection_id: conn["id"],
            agent_id: conn["agent_id"],
            generation: conn["generation"],
            connection_expires_at: conn["expires_at"],
            pending_request_id: nil,
            ws_connect_calls: state.ws_connect_calls + 1,
            ws_phase: :initializing
        }

        start_native_initialize(state)

      {:ok, %{"type" => "agent/rejected"} = msg} ->
        reason = msg["reason"] || "rejected"
        state = close_transport(state, :rejected, reason, schedule_reconnect?: false)
        reply_connect_waiters(state, {:error, {:rejected, reason}})

      _other ->
        state =
          close_transport(state, :error, "invalid_bootstrap_frame", schedule_reconnect?: false)

        reply_connect_waiters(state, {:error, :invalid_bootstrap_frame})
    end
  end

  defp handle_ws_text(%{ws_phase: phase, core: core} = state, text)
       when phase in [:initializing, :ready] and not is_nil(core) do
    case Client.receive(core, text) do
      {:ok, effects, next_core} ->
        state = %{state | core: next_core}
        apply_native_effects(state, effects)

      {:error, error, next_core} ->
        state = %{state | core: next_core}
        handle_ws_disconnect(state, error, true)
    end
  end

  defp handle_ws_text(state, _text), do: state

  defp start_native_initialize(state) do
    {:ok, core} = Client.new(capabilities: ["project_events.v1"])

    params = %{
      "versions" => ["1.0"],
      "capabilities" => ["project_events.v1"],
      "required_capabilities" => ["project_events.v1"]
    }

    with {:ok, message, next_core} <- Client.request(core, "connection/initialize", params),
         :ok <- send_ws_native(state.conn, message) do
      %{state | core: next_core, init_request_id: message["id"]}
    else
      {:error, reason, _core} ->
        state = close_transport(state, :error, format_error(reason), schedule_reconnect?: false)
        reply_connect_waiters(state, {:error, reason})

      {:error, reason} ->
        state = close_transport(state, :error, format_error(reason), schedule_reconnect?: false)
        reply_connect_waiters(state, {:error, reason})
    end
  end

  defp apply_native_effects(state, effects) do
    Enum.reduce(effects, state, fn
      {:response, id, _result}, %{init_request_id: id} = acc ->
        acc = %{
          acc
          | status: :connected,
            ws_phase: :ready,
            init_request_id: nil,
            last_error: nil,
            last_connected_at: now_iso8601(),
            backoff_ms: @default_reconnect_delay_ms
        }

        acc = schedule_keepalive(acc)
        acc = reconcile_persisted_attempts(acc)
        reply_connect_waiters(acc, {:ok, sanitized_status(acc)})

      {:error, id, error}, %{init_request_id: id} = acc ->
        acc = close_transport(acc, :error, format_error(error), schedule_reconnect?: false)
        reply_connect_waiters(acc, {:error, error})

      {:request, request}, acc ->
        handle_inbound_native_request(acc, request)

      _other, acc ->
        acc
    end)
  end

  # --- Inbound Native Event Requests (C3 + C4 Shared Path) ---

  defp handle_inbound_native_request(
         state,
         %{"method" => "project/event.receive", "params" => %{"event" => event}} = request
       ) do
    # For events that dispatch a managed Samgita task (project_id + task_id),
    # persist the full dispatch decision (including stable claim_command_id) durably
    # inside EventInbox BEFORE returning durable acceptance so any crash before claim
    # recovers cleanly on restart or redelivery without ever claiming twice.
    {inbox_event, dispatch_task} = split_managed_task_event(event, state.config)

    inbox_opts =
      [command_id: request["command_id"]]
      |> then(fn opts ->
        if is_map(dispatch_task) do
          Keyword.put(opts, :disposition_fn, fn _ev ->
            {"record_only", "dispatched_via_management_connector",
             %{
               "dispatch_kind" => "management_task",
               "project_id" => dispatch_task["project_id"],
               "task_id" => dispatch_task["task_id"],
               "dispatch_task" => dispatch_task
             }}
          end)
        else
          opts
        end
      end)

    {reply_result, pending_dispatch} =
      case EventInbox.receive_event(state.event_inbox, inbox_event, inbox_opts) do
        {:ok, result, _meta} ->
          case fetch_pending_dispatch(state.event_inbox, event["event_id"]) do
            {:ok, stored_task} -> {{:ok, result}, stored_task}
            :none -> {{:ok, result}, nil}
          end

        {:error, error} ->
          {{:error, error}, nil}
      end

    state = send_native_reply(state, request, reply_result)

    if is_map(pending_dispatch) do
      run_after_event_persisted_hook(state, pending_dispatch)

      if is_nil(find_existing_attempt_for_event_or_task(state.attempts, pending_dispatch)) do
        send(self(), {:dispatch_event_task, pending_dispatch})
      end
    end

    state
  end

  defp handle_inbound_native_request(
         state,
         %{"method" => "project/event.status", "params" => %{"event_id" => event_id}} = request
       ) do
    reply_result = EventInbox.event_status(state.event_inbox, event_id)
    send_native_reply(state, request, reply_result)
  end

  defp handle_inbound_native_request(
         state,
         %{"method" => "project/event.report", "params" => report} = request
       ) do
    reply_result =
      case EventInbox.record_report(state.event_inbox, report) do
        {:ok, result, _meta} -> {:ok, result}
        {:error, error} -> {:error, error}
      end

    send_native_reply(state, request, reply_result)
  end

  defp handle_inbound_native_request(state, request) do
    send_native_reply(state, request, {:error, SamgitaProtocol.Error.new("unsupported_method")})
  end

  defp split_managed_task_event(event, config) do
    payload = event["payload"] || %{}

    if is_binary(payload["project_id"]) and is_binary(payload["task_id"]) and
         is_integer(payload["expected_version"] || payload["task_version"]) and
         payload["disposition"] not in ["record_only", "reject"] do
      repo = payload["repository"] || config["default_repository"]

      task_spec = %{
        "project_id" => payload["project_id"],
        "task_id" => payload["task_id"],
        "expected_version" => payload["expected_version"] || payload["task_version"],
        "repository" => repo,
        "prompt" =>
          payload["prompt"] ||
            "Execute Samgita task #{payload["task_id"]} for event #{event["event_id"]}",
        "event_id" => event["event_id"],
        "decision_id" => "dec_" <> short_hash(event["event_id"]),
        "claim_command_id" => uuid_v4(),
        "auto_report" => Map.get(payload, "auto_report", true)
      }

      {event, task_spec}
    else
      {event, nil}
    end
  end

  defp send_native_reply(state, request, result) do
    case Client.reply(state.core, request, result) do
      {:ok, message, next_core} ->
        _ = send_ws_native(state.conn, message)
        %{state | core: next_core}

      {:error, _error, next_core} ->
        %{state | core: next_core}
    end
  end

  # --- Management Attempt Lifecycle (Claim -> Proof -> Start -> Local Turn -> Renew -> Rebind -> Report) ---

  defp do_execute_task(state, task_spec) do
    project_id = task_spec["project_id"]
    task_id = task_spec["task_id"]
    expected_version = task_spec["expected_version"]
    repo_path = task_spec["repository"]
    prompt = task_spec["prompt"] || "Execute task #{task_id}"
    event_id = task_spec["event_id"]
    auto_report = Map.get(task_spec, "auto_report", true)

    cond do
      state.status != :connected or not is_binary(state.connection_id) ->
        {{:error, :not_connected}, state}

      not is_binary(project_id) or not is_binary(task_id) or not is_integer(expected_version) ->
        {{:error, :invalid_task_spec}, state}

      not is_binary(repo_path) or repo_path == "" ->
        {{:error, :missing_repository}, state}

      true ->
        case find_existing_attempt_for_event_or_task(state.attempts, task_spec) do
          %{} = existing ->
            # Never claim or start a second local task for an already-tracked attempt/event.
            {{:ok, existing}, state}

          nil ->
            claim_and_run_task(
              state,
              project_id,
              task_id,
              expected_version,
              repo_path,
              prompt,
              event_id,
              auto_report,
              task_spec
            )
        end
    end
  end

  defp claim_and_run_task(
         state,
         project_id,
         task_id,
         expected_version,
         repo_path,
         prompt,
         event_id,
         auto_report,
         task_spec
       ) do
    base_url = state.config["base_url"]
    token = active_token(state.config)
    conn_id = state.connection_id
    claim_cmd_id = Map.get(task_spec, "claim_command_id") || uuid_v4()

    with {:ok, exec_session_id, state} <- ensure_execution_session(state, project_id),
         {:ok, claim_data} <-
           ManagementClient.claim_task(
             base_url,
             token,
             conn_id,
             project_id,
             task_id,
             claim_cmd_id,
             expected_version,
             exec_session_id,
             state.http_opts
           ),
         attempt_id when is_binary(attempt_id) <-
           claim_data["id"] || claim_data["attempt_id"] || {:error, :missing_attempt_id},
         {:ok, proof} <-
           resolve_proof(
             base_url,
             token,
             conn_id,
             project_id,
             attempt_id,
             claim_data,
             state.http_opts
           ) do
      # If this attempt_id is already persisted on disk, do NOT start a second local task!
      case Map.get(state.attempts, attempt_id) do
        %{"state" => existing_state} = existing
        when existing_state in ["running", "completed_unreported", "reported"] ->
          case put_and_save_lease(state, attempt_id, proof) do
            {:ok, state} -> {{:ok, existing}, state}
            {:error, reason, err_state} -> {{:error, reason}, err_state}
          end

        _ ->
          attempt_version = claim_data["version"] || 1
          start_cmd_id = uuid_v4()
          report_cmd_id = uuid_v4()
          session_id = "att_" <> short_hash(attempt_id)
          sessions_dir = ConfigManager.ensure_sessions_dir(repo_path)
          correlation_key = "samgita_attempt:" <> attempt_id

          claimed_attempt = %{
            "attempt_id" => attempt_id,
            "project_id" => project_id,
            "task_id" => task_id,
            "execution_session_id" => exec_session_id,
            "repository" => Path.expand(repo_path),
            "sessions_dir" => sessions_dir,
            "session_id" => session_id,
            "thread_id" => ThreadId.encode(repo_path, session_id),
            "correlation_key" => correlation_key,
            "turn_id" => nil,
            "connection_id" => conn_id,
            "version" => attempt_version,
            "lease_expires_at" => claim_data["lease_expires_at"],
            "claim_command_id" => claim_cmd_id,
            "start_command_id" => start_cmd_id,
            "report_command_id" => report_cmd_id,
            "rebind_command_id" => nil,
            "state" => "claimed",
            "outcome" => nil,
            "last_error" => nil,
            "event_id" => event_id,
            "auto_report" => auto_report,
            "created_at" => now_iso8601()
          }

          with {:ok, state} <- put_and_save_lease(state, attempt_id, proof),
               {:ok, state} <- put_and_save_attempt(state, attempt_id, claimed_attempt) do
            case ManagementClient.start_attempt(
                   base_url,
                   token,
                   conn_id,
                   project_id,
                   attempt_id,
                   start_cmd_id,
                   attempt_version,
                   proof,
                   state.http_opts
                 ) do
              {:ok, start_data} ->
                running_attempt =
                  claimed_attempt
                  |> Map.put("version", start_data["version"] || attempt_version + 1)
                  |> Map.put(
                    "lease_expires_at",
                    start_data["lease_expires_at"] || claimed_attempt["lease_expires_at"]
                  )
                  |> Map.put("state", "running")
                  |> Map.put("started_at", now_iso8601())

                case put_and_save_attempt(state, attempt_id, running_attempt) do
                  {:ok, state} ->
                    launch_or_attach_local_turn(state, running_attempt, prompt)

                  {:error, reason, err_state} ->
                    {{:error, reason}, err_state}
                end

              {:error, reason} ->
                failed =
                  claimed_attempt
                  |> Map.put("state", "failed")
                  |> Map.put("last_error", format_error(reason))

                case put_and_save_attempt(state, attempt_id, failed) do
                  {:ok, state} -> {{:error, reason}, state}
                  {:error, save_reason, err_state} -> {{:error, save_reason}, err_state}
                end
            end
          else
            {:error, reason, err_state} -> {{:error, reason}, err_state}
          end
      end
    else
      {:error, reason, err_state} ->
        {{:error, reason}, %{err_state | last_error: format_error(reason)}}

      {:error, reason} ->
        {{:error, reason}, %{state | last_error: format_error(reason)}}
    end
  end

  defp ensure_execution_session(state, project_id) do
    conn_id = state.connection_id
    key = {conn_id, project_id}

    case Map.get(state.execution_sessions, key) do
      session_id when is_binary(session_id) and session_id != "" ->
        {:ok, session_id, state}

      _ ->
        base_url = state.config["base_url"]
        token = active_token(state.config)
        external_id = "sigma:#{conn_id}:#{project_id}"

        case ManagementClient.open_session(
               base_url,
               token,
               conn_id,
               project_id,
               uuid_v4(),
               external_id,
               state.http_opts
             ) do
          {:ok, %{"id" => session_id}} when is_binary(session_id) and session_id != "" ->
            {:ok, session_id,
             %{state | execution_sessions: Map.put(state.execution_sessions, key, session_id)}}

          {:ok, _other} ->
            {:error, :missing_execution_session_id, state}

          {:error, reason} ->
            {:error, reason, state}
        end
    end
  end

  defp launch_or_attach_local_turn(state, attempt, prompt) do
    attempt_id = attempt["attempt_id"]
    sessions_dir = attempt["sessions_dir"]
    session_id = attempt["session_id"]
    correlation_key = attempt["correlation_key"]

    # Check durable session journal FIRST so a restart/retry NEVER launches a second turn.
    case find_correlated_turn_in_journal(sessions_dir, session_id, correlation_key) do
      {:ok, %{turn_id: existing_turn_id}} ->
        updated = Map.put(attempt, "turn_id", existing_turn_id)

        case put_and_save_attempt(state, attempt_id, updated) do
          {:ok, state} ->
            state = schedule_lease_timer(state, attempt_id)
            state = start_completion_watcher(state, updated)
            {{:ok, updated}, state}

          {:error, reason, err_state} ->
            {{:error, reason}, err_state}
        end

      :not_found ->
        scope = %{
          repo_path: attempt["repository"],
          sessions_dir: sessions_dir,
          session_id: session_id
        }

        with :ok <- ensure_attempt_session(scope, attempt),
             {:ok, %{"turnId" => turn_id}} <-
               execute_runtime(scope, "prompt.submit", %{
                 "content" => prompt,
                 "admission" => "reject_if_busy",
                 "correlationKey" => correlation_key
               }) do
          updated = Map.put(attempt, "turn_id", turn_id)

          case put_and_save_attempt(state, attempt_id, updated) do
            {:ok, state} ->
              state = schedule_lease_timer(state, attempt_id)
              state = start_completion_watcher(state, updated)
              {{:ok, updated}, state}

            {:error, reason, err_state} ->
              {{:error, reason}, err_state}
          end
        else
          {:error, reason} ->
            failed =
              attempt
              |> Map.put("state", "completed_unreported")
              |> Map.put("outcome", %{
                "effects_resolved" => true,
                "status" => "failed",
                "summary" => "Local runtime admission failed: #{format_error(reason)}"
              })
              |> Map.put("last_error", format_error(reason))

            case put_and_save_attempt(state, attempt_id, failed) do
              {:ok, state} -> {{:error, reason}, state}
              {:error, save_reason, err_state} -> {{:error, save_reason}, err_state}
            end
        end
    end
  end

  defp do_renew_lease(state, attempt_id) do
    case Map.get(state.attempts, attempt_id) do
      nil ->
        {{:error, :attempt_not_found}, state}

      %{"state" => st} when st != "running" ->
        {{:error, {:invalid_attempt_state, st}}, state}

      attempt ->
        if state.status != :connected or not is_binary(state.connection_id) do
          {{:error, :not_connected}, state}
        else
          proof = Map.get(state.leases, attempt_id)

          if is_nil(proof) do
            {{:error, :missing_lease_proof}, state}
          else
            base_url = state.config["base_url"]
            token = active_token(state.config)

            case ManagementClient.renew_lease(
                   base_url,
                   token,
                   state.connection_id,
                   attempt["project_id"],
                   attempt_id,
                   lease_command_id("renew", state.connection_id, attempt),
                   attempt["version"],
                   proof,
                   state.http_opts
                 ) do
              {:ok, data} ->
                updated =
                  attempt
                  |> Map.put("version", data["version"] || attempt["version"] + 1)
                  |> Map.put(
                    "lease_expires_at",
                    data["lease_expires_at"] || attempt["lease_expires_at"]
                  )
                  |> Map.put("last_error", nil)

                case save_rotated_lease(state, updated, data) do
                  {:ok, state} ->
                    {{:ok, updated}, schedule_lease_timer(state, attempt_id)}

                  {:error, reason, err_state} ->
                    {{:error, reason}, err_state}
                end

              {:error, {:domain_error, 409, "lease_expired", detail}} ->
                expired =
                  attempt
                  |> Map.put("state", "lease_expired")
                  |> Map.put("last_error", detail || "lease_expired")

                state =
                  state
                  |> cancel_lease_timer(attempt_id)
                  |> stop_completion_watcher(attempt_id)

                case put_and_save_attempt(state, attempt_id, expired) do
                  {:ok, state} -> {{:error, {:lease_expired, detail}}, state}
                  {:error, reason, err_state} -> {{:error, reason}, err_state}
                end

              {:error, {:domain_error, 409, code, detail}}
              when code in ["stale_connection", "connection_replaced", "expired_connection"] ->
                marked = Map.put(attempt, "last_error", code)
                state = cancel_lease_timer(state, attempt_id)

                case put_and_save_attempt(state, attempt_id, marked) do
                  {:ok, state} -> {{:error, {:stale_connection, detail}}, state}
                  {:error, reason, err_state} -> {{:error, reason}, err_state}
                end

              {:error, reason} ->
                marked = Map.put(attempt, "last_error", format_error(reason))

                case put_and_save_attempt(state, attempt_id, marked) do
                  {:ok, state} -> {{:error, reason}, state}
                  {:error, save_reason, err_state} -> {{:error, save_reason}, err_state}
                end
            end
          end
        end
    end
  end

  defp do_rebind_attempt(state, attempt_id) do
    case Map.get(state.attempts, attempt_id) do
      nil ->
        {{:error, :attempt_not_found}, state}

      %{"state" => st} when st not in ["running", "completed_unreported"] ->
        {{:error, {:invalid_attempt_state, st}}, state}

      attempt ->
        if state.status != :connected or not is_binary(state.connection_id) do
          {{:error, :not_connected}, state}
        else
          base_url = state.config["base_url"]
          token = active_token(state.config)

          with {:ok, proof, state} <- ensure_attempt_proof(state, attempt) do
            rebind_cmd_id = lease_command_id("rebind", state.connection_id, attempt)

            case ManagementClient.rebind_attempt(
                   base_url,
                   token,
                   state.connection_id,
                   attempt["project_id"],
                   attempt_id,
                   rebind_cmd_id,
                   attempt["version"],
                   proof,
                   state.http_opts
                 ) do
              {:ok, data} ->
                updated =
                  attempt
                  |> Map.put("connection_id", state.connection_id)
                  |> Map.put("version", data["version"] || attempt["version"] + 1)
                  |> Map.put(
                    "lease_expires_at",
                    data["lease_expires_at"] || attempt["lease_expires_at"]
                  )
                  |> Map.put("rebind_command_id", rebind_cmd_id)
                  |> Map.delete("report_expected_version")
                  |> Map.put("last_error", nil)

                case save_rotated_lease(state, updated, data) do
                  {:ok, state} ->
                    state =
                      if is_binary(updated["execution_session_id"]) and
                           updated["execution_session_id"] != "" do
                        %{
                          state
                          | execution_sessions:
                              Map.put(
                                state.execution_sessions,
                                {state.connection_id, updated["project_id"]},
                                updated["execution_session_id"]
                              )
                        }
                      else
                        state
                      end

                    {{:ok, updated}, state}

                  {:error, reason, err_state} ->
                    {{:error, reason}, err_state}
                end

              {:error, {:domain_error, 409, "lease_expired", detail}} ->
                expired =
                  attempt
                  |> Map.put("state", "lease_expired")
                  |> Map.put("last_error", detail || "lease_expired")

                state =
                  state
                  |> cancel_lease_timer(attempt_id)
                  |> stop_completion_watcher(attempt_id)

                case put_and_save_attempt(state, attempt_id, expired) do
                  {:ok, state} -> {{:error, {:lease_expired, detail}}, state}
                  {:error, reason, err_state} -> {{:error, reason}, err_state}
                end

              {:error, reason} ->
                marked = Map.put(attempt, "last_error", format_error(reason))

                case put_and_save_attempt(state, attempt_id, marked) do
                  {:ok, state} -> {{:error, reason}, state}
                  {:error, save_reason, err_state} -> {{:error, save_reason}, err_state}
                end
            end
          else
            {:error, reason, err_state} -> {{:error, reason}, err_state}
            {:error, reason} -> {{:error, reason}, state}
          end
        end
    end
  end

  defp do_report_attempt(state, attempt_id, opts) do
    case Map.get(state.attempts, attempt_id) do
      nil ->
        {{:error, :attempt_not_found}, state}

      %{"state" => "lease_expired"} ->
        {{:error, :lease_expired}, state}

      attempt ->
        conn_id = Keyword.get(opts, :connection_id) || state.connection_id
        force_send? = Keyword.get(opts, :force_send, false)

        cond do
          attempt["state"] == "reported" and not force_send? ->
            {{:ok, attempt}, state}

          not is_binary(conn_id) ->
            {{:error, :not_connected}, state}

          true ->
            case resolve_authoritative_outcome(attempt) do
              {:error, :outcome_not_terminal} ->
                {{:error, :outcome_not_terminal}, state}

              {:ok, outcome} ->
                base_url = state.config["base_url"]
                token = active_token(state.config)
                report_cmd_id = attempt["report_command_id"] || uuid_v4()

                expected_version =
                  if attempt["state"] == "reported" and
                       is_integer(attempt["report_expected_version"]) do
                    attempt["report_expected_version"]
                  else
                    attempt["version"]
                  end

                attempt =
                  attempt
                  |> Map.put("report_command_id", report_cmd_id)
                  |> Map.put("report_expected_version", expected_version)
                  |> Map.put("outcome", outcome)

                outcome_status = outcome["status"]
                summary = Map.get(outcome, "summary", "")

                payload = %{
                  "effects_resolved" => outcome["effects_resolved"],
                  "outcome" => outcome_status,
                  "result" => %{
                    "summary" => String.slice(summary, 0, 2_000),
                    "status" => outcome_status,
                    "reference" => attempt["thread_id"] || attempt_id
                  }
                }

                with {:ok, state} <- put_and_save_attempt(state, attempt_id, attempt),
                     {:ok, proof, state} <- ensure_attempt_proof(state, attempt) do
                  case ManagementClient.report_attempt(
                         base_url,
                         token,
                         conn_id,
                         attempt["project_id"],
                         attempt_id,
                         report_cmd_id,
                         expected_version,
                         proof,
                         payload,
                         state.http_opts
                       ) do
                    {:ok, data} ->
                      reported =
                        attempt
                        |> Map.put("state", "reported")
                        |> Map.put("version", data["version"] || expected_version + 1)
                        |> Map.put("reported_at", now_iso8601())
                        |> Map.put("last_error", nil)

                      state =
                        state
                        |> cancel_lease_timer(attempt_id)
                        |> stop_completion_watcher(attempt_id)

                      case put_and_save_attempt(state, attempt_id, reported) do
                        {:ok, state} ->
                          maybe_record_inbox_report(state.event_inbox, reported, "accepted")
                          {{:ok, reported}, state}

                        {:error, reason, err_state} ->
                          {{:error, reason}, err_state}
                      end

                    {:error, {:domain_error, 409, code, detail}}
                    when code in ["stale_connection", "connection_replaced", "expired_connection"] ->
                      marked =
                        attempt
                        |> Map.put("state", "completed_unreported")
                        |> Map.delete("report_expected_version")
                        |> Map.put("last_error", code)

                      case put_and_save_attempt(state, attempt_id, marked) do
                        {:ok, state} -> {{:error, {:stale_connection, detail}}, state}
                        {:error, reason, err_state} -> {{:error, reason}, err_state}
                      end

                    {:error, {:domain_error, 409, "lease_expired", detail}} ->
                      expired =
                        attempt
                        |> Map.put("state", "lease_expired")
                        |> Map.put("last_error", detail || "lease_expired")

                      state =
                        state
                        |> cancel_lease_timer(attempt_id)
                        |> stop_completion_watcher(attempt_id)

                      case put_and_save_attempt(state, attempt_id, expired) do
                        {:ok, state} ->
                          maybe_record_inbox_report(state.event_inbox, expired, "rejected")
                          {{:error, {:lease_expired, detail}}, state}

                        {:error, reason, err_state} ->
                          {{:error, reason}, err_state}
                      end

                    {:error, reason} ->
                      marked = Map.put(attempt, "last_error", format_error(reason))

                      case put_and_save_attempt(state, attempt_id, marked) do
                        {:ok, state} -> {{:error, reason}, state}
                        {:error, save_reason, err_state} -> {{:error, save_reason}, err_state}
                      end
                  end
                else
                  {:error, reason, err_state} -> {{:error, reason}, err_state}
                  {:error, reason} -> {{:error, reason}, state}
                end
            end
        end
    end
  end

  defp reconcile_persisted_attempts(state) do
    state =
      Enum.reduce(Map.keys(state.attempts), state, fn attempt_id, acc ->
        attempt = acc.attempts[attempt_id]

        if attempt["state"] in ["running", "completed_unreported"] do
          # First inspect local durable session journal (read-only) to update completion
          # without ever starting a second local turn!
          case refresh_attempt_from_journal(acc, attempt) do
            {:ok, _attempt, acc} ->
              # If connection generation changed (reconnect / process restart), explicitly rebind first!
              {rebound?, acc} =
                if acc.attempts[attempt_id]["connection_id"] != acc.connection_id do
                  case do_rebind_attempt(acc, attempt_id) do
                    {{:ok, _updated}, next_acc} -> {true, next_acc}
                    {{:error, _reason}, next_acc} -> {false, next_acc}
                  end
                else
                  {true, acc}
                end

              latest = acc.attempts[attempt_id]

              cond do
                not rebound? or latest["state"] == "lease_expired" ->
                  acc

                latest["state"] == "completed_unreported" and latest["auto_report"] != false ->
                  {_reply, next_acc} = do_report_attempt(acc, attempt_id, [])
                  next_acc

                latest["state"] == "running" ->
                  acc
                  |> schedule_lease_timer(attempt_id)
                  |> start_completion_watcher(latest)

                true ->
                  acc
              end

            {:error, _reason, err_acc} ->
              err_acc
          end
        else
          acc
        end
      end)

    reconcile_pending_event_dispatches(state)
  end

  defp reconcile_pending_event_dispatches(state) do
    if state.status == :connected and is_binary(state.connection_id) do
      state.event_inbox
      |> list_pending_dispatches()
      |> Enum.reduce(state, fn task_spec, acc ->
        if is_nil(find_existing_attempt_for_event_or_task(acc.attempts, task_spec)) do
          {_reply, next_acc} = do_execute_task(acc, task_spec)
          next_acc
        else
          acc
        end
      end)
    else
      state
    end
  end

  defp refresh_attempt_from_journal(state, attempt) do
    attempt_id = attempt["attempt_id"]
    sessions_dir = attempt["sessions_dir"]
    session_id = attempt["session_id"]
    correlation_key = attempt["correlation_key"]

    turn_id =
      attempt["turn_id"] ||
        case find_correlated_turn_in_journal(sessions_dir, session_id, correlation_key) do
          {:ok, %{turn_id: found}} -> found
          :not_found -> nil
        end

    attempt_with_turn = if turn_id, do: Map.put(attempt, "turn_id", turn_id), else: attempt

    case TurnOutcome.read(sessions_dir, session_id, turn_id) do
      {:completed, summary} ->
        updated =
          attempt_with_turn
          |> Map.put("state", "completed_unreported")
          |> Map.put("outcome", %{
            "effects_resolved" => true,
            "status" => "succeeded",
            "summary" => summary
          })

        case put_and_save_attempt(state, attempt_id, updated) do
          {:ok, next_state} -> {:ok, updated, next_state}
          {:error, reason, err_state} -> {:error, reason, err_state}
        end

      {:failed, summary} ->
        updated =
          attempt_with_turn
          |> Map.put("state", "completed_unreported")
          |> Map.put("outcome", %{
            "effects_resolved" => true,
            "status" => "failed",
            "summary" => summary
          })

        case put_and_save_attempt(state, attempt_id, updated) do
          {:ok, next_state} -> {:ok, updated, next_state}
          {:error, reason, err_state} -> {:error, reason, err_state}
        end

      :running ->
        if attempt_with_turn != attempt do
          case put_and_save_attempt(state, attempt_id, attempt_with_turn) do
            {:ok, next_state} -> {:ok, attempt_with_turn, next_state}
            {:error, reason, err_state} -> {:error, reason, err_state}
          end
        else
          {:ok, attempt, state}
        end
    end
  end

  # --- Local Turn Runtime & Watcher ---

  defp ensure_attempt_session(scope, attempt) do
    {:ok, journal_path} = SessionFiles.jsonl_path(scope.sessions_dir, scope.session_id)

    if File.regular?(journal_path) do
      case execute_runtime(scope, "session.resume", %{}) do
        {:ok, _} -> :ok
        error -> error
      end
    else
      metadata = %{
        "title" => "Task #{attempt["task_id"]}",
        "samgita_attempt_id" => attempt["attempt_id"],
        "samgita_correlation_key" => attempt["correlation_key"]
      }

      case execute_runtime(scope, "session.create", %{
             "cwd" => scope.repo_path,
             "metadata" => metadata
           }) do
        {:ok, _} -> :ok
        error -> error
      end
    end
  end

  defp execute_runtime(scope, type, payload) do
    with {:ok, command} <- Envelope.command(type, scope.session_id, payload),
         {:ok, prepared} <- ProtocolContext.prepare(command, scope.repo_path),
         {:ok, %Envelope{payload: result}} <-
           PublicRuntime.execute(prepared, build_runtime_context(scope, prepared)) do
      {:ok, result}
    end
  end

  defp build_runtime_context(scope, command) do
    initial_meta =
      case command do
        %Envelope{type: "session.create", payload: payload} -> payload["metadata"]
        _ -> nil
      end

    ProtocolContext.build(
      %{
        workdir: scope.repo_path,
        sessions_dir: scope.sessions_dir,
        session_id: scope.session_id,
        subscriber: self()
      },
      interactive_approvals: false,
      initial_metadata: initial_meta
    )
  end

  defp start_completion_watcher(state, attempt) do
    attempt_id = attempt["attempt_id"]

    if Map.has_key?(state.watchers, attempt_id) do
      state
    else
      connector_pid = self()
      sessions_dir = attempt["sessions_dir"]
      session_id = attempt["session_id"]
      turn_id = attempt["turn_id"]

      {:ok, pid} =
        Task.start(fn ->
          ref = Process.monitor(connector_pid)

          watch_turn_completion(
            connector_pid,
            ref,
            attempt_id,
            sessions_dir,
            session_id,
            turn_id,
            0
          )
        end)

      Process.monitor(pid)
      %{state | watchers: Map.put(state.watchers, attempt_id, pid)}
    end
  end

  defp stop_completion_watcher(state, attempt_id) do
    case Map.pop(state.watchers, attempt_id) do
      {nil, _watchers} ->
        state

      {pid, watchers} ->
        if is_pid(pid) and Process.alive?(pid), do: Process.exit(pid, :shutdown)
        %{state | watchers: watchers}
    end
  end

  defp watch_turn_completion(
         connector_pid,
         connector_ref,
         attempt_id,
         sessions_dir,
         session_id,
         turn_id,
         ticks
       ) do
    case TurnOutcome.read(sessions_dir, session_id, turn_id) do
      {:completed, summary} ->
        send(
          connector_pid,
          {:attempt_local_completed, attempt_id,
           %{"effects_resolved" => true, "status" => "succeeded", "summary" => summary}}
        )

      {:failed, summary} ->
        send(
          connector_pid,
          {:attempt_local_completed, attempt_id,
           %{"effects_resolved" => true, "status" => "failed", "summary" => summary}}
        )

      :running ->
        delay = if ticks < 100, do: 50, else: 250

        receive do
          {:DOWN, ^connector_ref, :process, ^connector_pid, _reason} ->
            :ok
        after
          delay ->
            watch_turn_completion(
              connector_pid,
              connector_ref,
              attempt_id,
              sessions_dir,
              session_id,
              turn_id,
              ticks + 1
            )
        end
    end
  end

  defp find_correlated_turn_in_journal(sessions_dir, session_id, correlation_key)
       when is_binary(sessions_dir) and is_binary(session_id) and is_binary(correlation_key) do
    with {:ok, jsonl_path} <- SessionFiles.jsonl_path(sessions_dir, session_id),
         true <- File.regular?(jsonl_path),
         {:ok, entries} <- JsonlFile.read(jsonl_path) do
      Enum.find_value(entries, :not_found, fn
        %{
          "type" => "message",
          "message" => %{
            "role" => "user",
            "metadata" => %{
              "correlation_key" => ^correlation_key,
              "turn_id" => turn_id
            }
          }
        }
        when is_binary(turn_id) and turn_id != "" ->
          {:ok, %{turn_id: turn_id}}

        _ ->
          nil
      end)
    else
      _ -> :not_found
    end
  end

  defp find_correlated_turn_in_journal(_, _, _), do: :not_found

  defp resolve_authoritative_outcome(%{
         "outcome" => %{"status" => status, "effects_resolved" => resolved} = outcome
       })
       when status in ["succeeded", "failed"] and is_boolean(resolved) do
    {:ok, outcome}
  end

  defp resolve_authoritative_outcome(attempt) do
    case TurnOutcome.read(attempt["sessions_dir"], attempt["session_id"], attempt["turn_id"]) do
      {:completed, summary} ->
        {:ok, %{"effects_resolved" => true, "status" => "succeeded", "summary" => summary}}

      {:failed, summary} ->
        {:ok, %{"effects_resolved" => true, "status" => "failed", "summary" => summary}}

      :running ->
        {:error, :outcome_not_terminal}
    end
  end

  # --- WebSocket low-level transport helpers ---

  defp open_websocket(uri) do
    uri = %{uri | path: uri.path || "/app-server"}

    case Socket.new(uri, [],
           owner: self(),
           headers: [],
           http_version: :http1,
           mode: :proxy,
           connect_timeout: @default_connect_timeout_ms,
           opening_timeout: @default_connect_timeout_ms,
           write_timeout: @default_send_timeout_ms,
           close_timeout: 100,
           max_message_size: @max_frame_bytes,
           max_frame_bytes: @max_frame_bytes,
           max_read_bytes: @max_frame_bytes + 14 + @control_payload_bytes + 14,
           max_send_queue: @max_frame_bytes,
           delivery: :ack,
           max_queue_bytes: @max_frame_bytes + 7 + @control_payload_bytes + 7,
           max_queue_events: 128,
           telemetry_url: nil
         ) do
      %Socket{} = socket ->
        receive do
          {Socket, ^socket, %Open{}} ->
            {:ok, socket}

          {Socket, ^socket, %SocketError{reason: reason}} ->
            safe_close_socket(socket)
            {:error, {:ws_handshake_failed, reason}}

          {Socket, ^socket, %Close{code: code}} ->
            safe_close_socket(socket)
            {:error, {:ws_closed, code}}
        after
          @default_connect_timeout_ms ->
            safe_close_socket(socket)
            {:error, :ws_connect_timeout}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_ws_json(socket, map) do
    with {:ok, text} <- Sigma.Ai.JSON.encode(map),
         {:ok, ref} <- Socket.send_ack(socket, text) do
      receive do
        {Socket, ^socket, {:send_result, ^ref, :ok}} -> :ok
        {Socket, ^socket, {:send_result, ^ref, {:error, reason}}} -> {:error, reason}
      after
        @default_send_timeout_ms -> {:error, :send_timeout}
      end
    end
  end

  defp send_ws_native(nil, _message), do: {:error, :disconnected}

  defp send_ws_native(socket, message) do
    with {:ok, text} <- Codec.encode(message),
         {:ok, ref} <- Socket.send_ack(socket, text) do
      receive do
        {Socket, ^socket, {:send_result, ^ref, :ok}} -> :ok
        {Socket, ^socket, {:send_result, ^ref, {:error, reason}}} -> {:error, reason}
      after
        @default_send_timeout_ms -> {:error, :send_timeout}
      end
    end
  end

  defp send_ws_ping(socket) do
    case Socket.send_frame_ack(socket, {:ping, ""}) do
      {:ok, ref} ->
        receive do
          {Socket, ^socket, {:send_result, ^ref, :ok}} -> :ok
          {Socket, ^socket, {:send_result, ^ref, {:error, _}}} -> :error
        after
          @default_send_timeout_ms -> :error
        end

      _ ->
        :error
    end
  end

  defp safe_close_socket(nil), do: :ok

  defp safe_close_socket(socket) do
    try do
      _ = Socket.close(socket)
      :ok
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  defp handle_ws_close_code(state, 4001, _reason) do
    close_transport(state, :superseded, "superseded_by_newer_connection",
      schedule_reconnect?: false
    )
  end

  defp handle_ws_close_code(state, 1008, reason) do
    close_transport(state, :rejected, reason || "policy_rejected", schedule_reconnect?: false)
  end

  defp handle_ws_close_code(state, code, reason) do
    handle_ws_disconnect(state, {:ws_closed, code, reason}, true)
  end

  defp handle_ws_disconnect(state, reason, schedule_reconnect?) do
    state =
      close_transport(state, :disconnected, format_error(reason),
        schedule_reconnect?: schedule_reconnect?
      )

    reply_connect_waiters(state, {:error, reason})
  end

  defp close_transport(state, next_status, last_error, opts) do
    state = cancel_keepalive(state)
    state = cancel_reconnect_timer(state)
    safe_close_socket(state.conn)

    state = %{
      state
      | conn: nil,
        core: nil,
        ws_phase: :closed,
        init_request_id: nil,
        execution_sessions: %{},
        status: next_status,
        last_error: last_error
    }

    if Keyword.get(opts, :schedule_reconnect?, false) and state.config["mode"] == "websocket" do
      schedule_reconnect_timer(state)
    else
      state
    end
  end

  defp schedule_keepalive(state) do
    case state.config["keepalive_ms"] do
      ms when is_integer(ms) and ms > 0 ->
        token = make_ref()
        timer = Process.send_after(self(), {:keepalive, token}, ms)
        %{state | keepalive: %{timer: timer, token: token}}

      _ ->
        state
    end
  end

  defp cancel_keepalive(%{keepalive: nil} = state), do: state

  defp cancel_keepalive(%{keepalive: %{timer: timer}} = state) do
    Process.cancel_timer(timer)
    %{state | keepalive: nil}
  end

  defp schedule_reconnect_timer(state) do
    delay = state.backoff_ms
    timer = Process.send_after(self(), :reconnect_backoff, delay)
    next_backoff = min(delay * 2, @max_reconnect_delay_ms)
    %{state | reconnect_timer: timer, backoff_ms: next_backoff}
  end

  defp cancel_reconnect_timer(%{reconnect_timer: nil} = state), do: state

  defp cancel_reconnect_timer(%{reconnect_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | reconnect_timer: nil}
  end

  defp schedule_lease_timer(state, attempt_id) do
    state = cancel_lease_timer(state, attempt_id)

    case state.config["lease_renew_interval_ms"] do
      ms when is_integer(ms) and ms > 0 ->
        timer = Process.send_after(self(), {:renew_lease_timer, attempt_id}, ms)
        %{state | lease_timers: Map.put(state.lease_timers, attempt_id, timer)}

      _ ->
        state
    end
  end

  defp cancel_lease_timer(state, attempt_id) do
    case Map.pop(state.lease_timers, attempt_id) do
      {nil, _timers} ->
        state

      {timer, timers} ->
        Process.cancel_timer(timer)
        %{state | lease_timers: timers}
    end
  end

  # --- Helpers & persistence ---

  defp ensure_store_synced(state) do
    desired = AttemptStore.store_dir(store_dir: state.store_dir_opt)

    if state.store_dir == desired do
      state
    else
      %{
        state
        | store_dir: desired,
          config: AttemptStore.load_config(desired),
          attempts: AttemptStore.load_attempts(desired),
          leases: AttemptStore.load_leases(desired)
      }
    end
  end

  defp maybe_apply_opts(state, []), do: {:ok, state}

  defp maybe_apply_opts(state, opts) do
    state =
      if Keyword.has_key?(opts, :http_opts),
        do: %{state | http_opts: Keyword.get(opts, :http_opts, [])},
        else: state

    case Keyword.get(opts, :config) do
      attrs when is_map(attrs) ->
        merged = merge_config(state.config, attrs)

        case AttemptStore.save_config(state.store_dir, merged) do
          :ok ->
            {:ok, %{state | config: merged}}

          {:error, reason} ->
            {:error, {:persistence_failed, reason},
             %{state | last_error: "persistence_failed:#{format_error(reason)}"}}
        end

      _ ->
        {:ok, state}
    end
  end

  defp merge_config(existing, attrs) do
    normalized = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    Map.merge(AttemptStore.default_config(), existing) |> Map.merge(normalized)
  end

  defp validate_config(config) do
    mode = config["mode"]

    cond do
      mode not in ["websocket", "rest_only"] ->
        {:error, :invalid_mode}

      mode == "websocket" and (not is_binary(config["ws_url"]) or config["ws_url"] == "") ->
        {:error, :missing_ws_url}

      not is_binary(config["base_url"]) or config["base_url"] == "" ->
        {:error, :missing_base_url}

      mode == "rest_only" and
          (not is_binary(active_token(config)) or byte_size(active_token(config)) < 32) ->
        {:error, :missing_rest_token}

      true ->
        :ok
    end
  end

  defp validate_ws_url(url, allow_insecure?) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme not in ["ws", "wss"] or is_nil(uri.host) ->
        {:error, :invalid_ws_url}

      not is_nil(uri.userinfo) or not is_nil(uri.query) or not is_nil(uri.fragment) ->
        {:error, :invalid_ws_url}

      uri.scheme == "ws" and uri.host not in ["127.0.0.1", "localhost", "::1"] and
          not allow_insecure? ->
        {:error, :insecure_ws_url}

      true ->
        {:ok, uri}
    end
  end

  defp validate_ws_url(_, _), do: {:error, :invalid_ws_url}

  defp active_token(config) do
    case config["mode"] do
      "websocket" -> config["device_token"] || config["token"]
      "rest_only" -> config["token"] || config["device_token"]
      _ -> config["token"] || config["device_token"]
    end
  end

  defp resolve_proof(
         _base_url,
         _token,
         _conn_id,
         _project_id,
         _attempt_id,
         %{"proof" => proof},
         _opts
       )
       when is_binary(proof) and proof != "" do
    {:ok, proof}
  end

  defp resolve_proof(base_url, token, conn_id, project_id, attempt_id, _claim_data, http_opts) do
    case ManagementClient.fetch_proof(base_url, token, conn_id, project_id, attempt_id, http_opts) do
      {:ok, %{"proof" => proof}} when is_binary(proof) and proof != "" -> {:ok, proof}
      {:ok, _} -> {:error, :missing_lease_proof}
      {:error, _} = error -> error
    end
  end

  # Renew and rebind both change fields covered by the platform proof. Save the
  # replacement before advancing the local version. If either write fails, the
  # same command and expected_version can retrieve the platform receipt on retry.
  defp save_rotated_lease(state, attempt, response) do
    id = attempt["attempt_id"]

    with {:ok, proof} <-
           resolve_proof(
             state.config["base_url"],
             active_token(state.config),
             state.connection_id,
             attempt["project_id"],
             id,
             response,
             state.http_opts
           ),
         {:ok, state} <- put_and_save_lease(state, id, proof) do
      put_and_save_attempt(state, id, attempt)
    else
      {:error, reason} -> {:error, reason, %{state | last_error: format_error(reason)}}
      {:error, _, _} = error -> error
    end
  end

  defp lease_command_id(action, connection_id, attempt) do
    key = [action, connection_id, attempt["attempt_id"], Integer.to_string(attempt["version"])]
    <<bytes::binary-size(16), _::binary>> = :crypto.hash(:sha256, Enum.join(key, "/"))
    format_uuid(bytes)
  end

  defp ensure_attempt_proof(state, attempt) do
    attempt_id = attempt["attempt_id"]

    case Map.get(state.leases, attempt_id) do
      proof when is_binary(proof) and proof != "" ->
        {:ok, proof, state}

      _ ->
        base_url = state.config["base_url"]
        token = active_token(state.config)

        case ManagementClient.fetch_proof(
               base_url,
               token,
               state.connection_id,
               attempt["project_id"],
               attempt_id,
               state.http_opts
             ) do
          {:ok, %{"proof" => proof}} when is_binary(proof) and proof != "" ->
            case put_and_save_lease(state, attempt_id, proof) do
              {:ok, next_state} -> {:ok, proof, next_state}
              {:error, reason, err_state} -> {:error, reason, err_state}
            end

          {:ok, _} ->
            {:error, :missing_lease_proof}

          {:error, _} = error ->
            error
        end
    end
  end

  defp find_existing_attempt_for_event_or_task(attempts, task_spec) do
    event_id = task_spec["event_id"]

    existing_by_event =
      if is_binary(event_id) and event_id != "" do
        Enum.find_value(attempts, fn {_id, attempt} ->
          if attempt["event_id"] == event_id, do: attempt
        end)
      else
        nil
      end

    existing_by_event ||
      find_existing_attempt_for_task(attempts, task_spec["project_id"], task_spec["task_id"])
  end

  defp find_existing_attempt_for_task(attempts, project_id, task_id) do
    Enum.find_value(attempts, fn {_id, attempt} ->
      if attempt["project_id"] == project_id and attempt["task_id"] == task_id and
           attempt["state"] in ["claimed", "running", "completed_unreported", "reported"] do
        attempt
      end
    end)
  end

  defp list_pending_dispatches(inbox) do
    EventInbox.list_pending_dispatches(inbox)
  catch
    :exit, _ -> []
  end

  defp fetch_pending_dispatch(inbox, event_id) do
    EventInbox.pending_dispatch(inbox, event_id)
  catch
    :exit, _ -> :none
  end

  defp run_after_event_persisted_hook(%{after_event_persisted_hook: hook}, task_spec)
       when is_function(hook, 1) do
    hook.(task_spec)
  end

  defp run_after_event_persisted_hook(_state, _task_spec), do: :ok

  defp maybe_record_inbox_report(inbox, %{"event_id" => event_id} = attempt, mgmt_acceptance)
       when is_binary(event_id) and event_id != "" do
    status =
      case get_in(attempt, ["outcome", "status"]) do
        "succeeded" -> "completed"
        "failed" -> "failed"
        _ -> if(attempt["state"] == "lease_expired", do: "failed", else: "completed")
      end

    report = %{
      "event_id" => event_id,
      "decision_id" => "dec_" <> short_hash(event_id),
      "status" => status,
      "decision" => %{
        "action" => "management_task",
        "attempt_id" => attempt["attempt_id"],
        "task_id" => attempt["task_id"]
      },
      "result" => attempt["outcome"]
    }

    try do
      _ = EventInbox.record_report(inbox, report, management_acceptance: mgmt_acceptance)
    catch
      :exit, _ -> :ok
    end
  end

  defp maybe_record_inbox_report(_inbox, _attempt, _mgmt), do: :ok

  defp put_and_save_attempt(state, attempt_id, attempt) do
    attempts = Map.put(state.attempts, attempt_id, Map.delete(attempt, "proof"))

    case AttemptStore.save_attempts(state.store_dir, attempts) do
      :ok ->
        {:ok, %{state | attempts: attempts}}

      {:error, reason} ->
        {:error, {:persistence_failed, reason},
         %{state | last_error: "persistence_failed:#{format_error(reason)}"}}
    end
  end

  defp put_and_save_lease(state, attempt_id, proof) do
    leases = Map.put(state.leases, attempt_id, proof)

    case AttemptStore.save_leases(state.store_dir, leases) do
      :ok ->
        {:ok, %{state | leases: leases}}

      {:error, reason} ->
        {:error, {:persistence_failed, reason},
         %{state | last_error: "persistence_failed:#{format_error(reason)}"}}
    end
  end

  defp reply_connect_waiters(%{connect_waiters: []} = state, _reply), do: state

  defp reply_connect_waiters(%{connect_waiters: waiters} = state, reply) do
    Enum.each(waiters, &GenServer.reply(&1, reply))
    %{state | connect_waiters: []}
  end

  defp sanitized_status(state) do
    %{
      status: state.status,
      mode: state.config["mode"],
      ws_url: state.config["ws_url"],
      base_url: state.config["base_url"],
      name: state.config["name"],
      has_token?: is_binary(active_token(state.config)) and active_token(state.config) != "",
      connection_id: state.connection_id,
      agent_id: state.agent_id,
      generation: state.generation,
      connection_expires_at: state.connection_expires_at,
      pending_request_id: state.pending_request_id,
      ws_connect_calls: state.ws_connect_calls,
      rest_connect_calls: state.rest_connect_calls,
      reconnect_count: state.reconnect_count,
      last_error: state.last_error,
      last_connected_at: state.last_connected_at,
      attempts: Map.new(state.attempts, fn {id, att} -> {id, Map.delete(att, "proof")} end)
    }
  end

  defp short_hash(value) do
    :crypto.hash(:sha256, value) |> Base.encode16(case: :lower) |> binary_part(0, 24)
  end

  defp uuid_v4, do: format_uuid(:crypto.strong_rand_bytes(16))

  defp format_uuid(<<a::32, b::16, _::4, c::12, _::2, d::62>>) do
    :io_lib.format("~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b", [
      a,
      b,
      c,
      Bitwise.bor(0x8000, Bitwise.band(Bitwise.bsr(d, 48), 0x3FFF)),
      Bitwise.band(d, 0xFFFFFFFFFFFF)
    ])
    |> IO.iodata_to_binary()
  end

  defp format_error(%{code: code, message: msg}), do: "#{code}: #{msg}"
  defp format_error({:domain_error, status, code, nil}), do: "http_#{status}:#{code}"
  defp format_error({:domain_error, status, code, detail}), do: "http_#{status}:#{code}:#{detail}"
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp now_iso8601 do
    DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end
end
