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
  alias Sigma.Web.SamgitaHost.{EventInbox, ThreadId}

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

    dir = AttemptStore.store_dir(store_dir: store_dir_opt)
    config = AttemptStore.load_config(dir)
    attempts = AttemptStore.load_attempts(dir)
    leases = AttemptStore.load_leases(dir)

    state = %{
      store_dir_opt: store_dir_opt,
      store_dir: dir,
      http_opts: http_opts,
      event_inbox: event_inbox,
      config: config,
      attempts: attempts,
      leases: leases,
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
    state = maybe_apply_opts(state, opts)

    case validate_config(state.config) do
      :ok ->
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

  def handle_info({Socket, socket, %Frame{opcode: :text, data: text}, ref}, %{conn: socket} = state) do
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

        state = put_and_save_attempt(state, attempt_id, updated)

        state =
          if updated["auto_report"] != false and state.status == :connected and
               updated["connection_id"] == state.connection_id do
            {_reply, next_state} = do_report_attempt(state, attempt_id, [])
            next_state
          else
            state
          end

        {:noreply, state}
    end
  end

  def handle_info({:dispatch_event_task, task_spec}, state) do
    {_reply, state} = do_execute_task(state, task_spec)
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = close_transport(state, :stopped, nil, schedule_reconnect?: false)
    :ok
  end

  # --- Connection Modes ---

  defp connect_rest_only(state) do
    base_url = state.config["base_url"]
    token = state.config["token"] || state.config["device_token"]

    case ManagementClient.rest_connect(base_url, token, state.http_opts) do
      {:ok, conn_data} ->
        conn_id = conn_data["id"] || conn_data["connection_id"]

        state = %{
          state
          | status: :connected,
            connection_id: conn_id,
            agent_id: conn_data["agent_id"],
            generation: conn_data["generation"],
            connection_expires_at: conn_data["expires_at"],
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
          waiters = if caller_from, do: [caller_from | state.connect_waiters], else: state.connect_waiters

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
        state = close_transport(state, :error, "invalid_bootstrap_frame", schedule_reconnect?: false)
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
    # record durably in EventInbox first without launching an unmanaged turn,
    # then drive the single management attempt lifecycle correlated by event_id.
    {inbox_event, dispatch_task} = split_managed_task_event(event, state.config)

    inbox_opts =
      [command_id: request["command_id"]]
      |> then(fn opts ->
        if is_map(dispatch_task) do
          Keyword.put(opts, :disposition_fn, fn _ev ->
            {"record_only", "dispatched_via_management_connector",
             %{
               "project_id" => dispatch_task["project_id"],
               "task_id" => dispatch_task["task_id"]
             }}
          end)
        else
          opts
        end
      end)

    reply_result =
      case EventInbox.receive_event(state.event_inbox, inbox_event, inbox_opts) do
        {:ok, result, %{changed?: changed?}} ->
          if changed? and is_map(dispatch_task) do
            send(self(), {:dispatch_event_task, dispatch_task})
          end

          {:ok, result}

        {:error, error} ->
          {:error, error}
      end

    send_native_reply(state, request, reply_result)
  end

  defp handle_inbound_native_request(
         state,
         %{"method" => "project/event.status", "params" => %{"event_id" => event_id}} = request
       ) do
    reply_result = EventInbox.event_status(state.event_inbox, event_id)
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
        "auto_report" => Map.get(payload, "auto_report", true)
      }

      # Store the exact original event in EventInbox with disposition handled by connector:
      # note Event.same?/2 checks canonical event fields so we pass the original event untouched
      # and pass a disposition override when calling EventInbox? Wait: if payload has no
      # "disposition" and has "repository"+"prompt", EventInbox default_disposition would ALSO
      # trigger a turn unless we tell EventInbox it's record_only! Passing disposition_fn solves
      # this without mutating a single byte of the original event!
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
    repo_path = task_spec["repository"] || state.config["default_repository"]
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
        case find_existing_attempt_for_task(state.attempts, project_id, task_id) do
          %{} = existing ->
            # Never claim or start a second local task for an already-tracked attempt.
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

    with {:ok, claim_data} <-
           ManagementClient.claim_task(
             base_url,
             token,
             conn_id,
             project_id,
             task_id,
             claim_cmd_id,
             expected_version,
             state.http_opts
           ),
         attempt_id when is_binary(attempt_id) <-
           claim_data["id"] || claim_data["attempt_id"] || {:error, :missing_attempt_id},
         {:ok, proof} <-
           resolve_proof(base_url, token, conn_id, project_id, attempt_id, claim_data, state.http_opts) do
      # If this attempt_id is already persisted on disk, do NOT start a second local task!
      case Map.get(state.attempts, attempt_id) do
        %{"state" => existing_state} = existing
        when existing_state in ["running", "completed_unreported", "reported"] ->
          state = put_and_save_lease(state, attempt_id, proof)
          {{:ok, existing}, state}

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

          state =
            state
            |> put_and_save_lease(attempt_id, proof)
            |> put_and_save_attempt(attempt_id, claimed_attempt)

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

              state = put_and_save_attempt(state, attempt_id, running_attempt)
              launch_or_attach_local_turn(state, running_attempt, prompt)

            {:error, reason} ->
              failed =
                claimed_attempt
                |> Map.put("state", "failed")
                |> Map.put("last_error", format_error(reason))

              state = put_and_save_attempt(state, attempt_id, failed)
              {{:error, reason}, state}
          end
      end
    else
      {:error, reason} ->
        {{:error, reason}, %{state | last_error: format_error(reason)}}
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
        state = put_and_save_attempt(state, attempt_id, updated)
        state = schedule_lease_timer(state, attempt_id)
        state = start_completion_watcher(state, updated)
        {{:ok, updated}, state}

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
          state = put_and_save_attempt(state, attempt_id, updated)
          state = schedule_lease_timer(state, attempt_id)
          state = start_completion_watcher(state, updated)
          {{:ok, updated}, state}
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

            state = put_and_save_attempt(state, attempt_id, failed)
            {{:error, reason}, state}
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
                   uuid_v4(),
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

                state =
                  state
                  |> put_and_save_attempt(attempt_id, updated)
                  |> schedule_lease_timer(attempt_id)

                {{:ok, updated}, state}

              {:error, {:domain_error, 409, "lease_expired", detail}} ->
                expired =
                  attempt
                  |> Map.put("state", "lease_expired")
                  |> Map.put("last_error", detail || "lease_expired")

                state =
                  state
                  |> cancel_lease_timer(attempt_id)
                  |> put_and_save_attempt(attempt_id, expired)

                {{:error, {:lease_expired, detail}}, state}

              {:error, {:domain_error, 409, code, detail}}
              when code in ["stale_connection", "connection_replaced", "expired_connection"] ->
                marked = Map.put(attempt, "last_error", code)

                state =
                  state
                  |> cancel_lease_timer(attempt_id)
                  |> put_and_save_attempt(attempt_id, marked)

                {{:error, {:stale_connection, detail}}, state}

              {:error, reason} ->
                marked = Map.put(attempt, "last_error", format_error(reason))
                state = put_and_save_attempt(state, attempt_id, marked)
                {{:error, reason}, state}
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
            rebind_cmd_id = uuid_v4()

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
                  |> Map.put("last_error", nil)

                state = put_and_save_attempt(state, attempt_id, updated)
                {{:ok, updated}, state}

              {:error, {:domain_error, 409, "lease_expired", detail}} ->
                expired =
                  attempt
                  |> Map.put("state", "lease_expired")
                  |> Map.put("last_error", detail || "lease_expired")

                state =
                  state
                  |> cancel_lease_timer(attempt_id)
                  |> put_and_save_attempt(attempt_id, expired)

                {{:error, {:lease_expired, detail}}, state}

              {:error, reason} ->
                marked = Map.put(attempt, "last_error", format_error(reason))
                state = put_and_save_attempt(state, attempt_id, marked)
                {{:error, reason}, state}
            end
          else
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
            base_url = state.config["base_url"]
            token = active_token(state.config)
            report_cmd_id = attempt["report_command_id"] || uuid_v4()
            attempt = Map.put(attempt, "report_command_id", report_cmd_id)
            state = put_and_save_attempt(state, attempt_id, attempt)

            outcome = attempt["outcome"] || default_outcome_from_journal(attempt)

            payload = %{
              "effects_resolved" => Map.get(outcome, "effects_resolved", true),
              "outcome" => %{
                "status" => Map.get(outcome, "status", "succeeded"),
                "result" => %{
                  "summary" => String.slice(Map.get(outcome, "summary", "Completed"), 0, 2_000),
                  "status" => Map.get(outcome, "status", "succeeded"),
                  "reference" => attempt["thread_id"] || attempt_id
                }
              }
            }

            with {:ok, proof, state} <- ensure_attempt_proof(state, attempt) do
              case ManagementClient.report_attempt(
                     base_url,
                     token,
                     conn_id,
                     attempt["project_id"],
                     attempt_id,
                     report_cmd_id,
                     attempt["version"],
                     proof,
                     payload,
                     state.http_opts
                   ) do
                {:ok, data} ->
                  reported =
                    attempt
                    |> Map.put("state", "reported")
                    |> Map.put("version", data["version"] || attempt["version"] + 1)
                    |> Map.put("reported_at", now_iso8601())
                    |> Map.put("last_error", nil)

                  state =
                    state
                    |> cancel_lease_timer(attempt_id)
                    |> put_and_save_attempt(attempt_id, reported)

                  # Keep proof only if force_send duplicate test may repeat, OR drop after report?
                  # Wait: retaining proof until explicit prune or dropping? Per management-api.md,
                  # if duplicate report is sent with same command_id, management verifies ownership.
                  # Keep lease proof in 0600 file if retry/duplicate report may occur, NEVER in logs/attempts.json.
                  maybe_record_inbox_report(state.event_inbox, reported, "accepted")
                  {{:ok, reported}, state}

                {:error, {:domain_error, 409, code, detail}}
                when code in ["stale_connection", "connection_replaced", "expired_connection"] ->
                  marked =
                    attempt
                    |> Map.put("state", "completed_unreported")
                    |> Map.put("last_error", code)

                  state = put_and_save_attempt(state, attempt_id, marked)
                  {{:error, {:stale_connection, detail}}, state}

                {:error, {:domain_error, 409, "lease_expired", detail}} ->
                  expired =
                    attempt
                    |> Map.put("state", "lease_expired")
                    |> Map.put("last_error", detail || "lease_expired")

                  state =
                    state
                    |> cancel_lease_timer(attempt_id)
                    |> put_and_save_attempt(attempt_id, expired)

                  maybe_record_inbox_report(state.event_inbox, expired, "rejected")
                  {{:error, {:lease_expired, detail}}, state}

                {:error, reason} ->
                  marked = Map.put(attempt, "last_error", format_error(reason))
                  state = put_and_save_attempt(state, attempt_id, marked)
                  {{:error, reason}, state}
              end
            else
              {:error, reason} -> {{:error, reason}, state}
            end
        end
    end
  end

  defp reconcile_persisted_attempts(state) do
    Enum.reduce(Map.keys(state.attempts), state, fn attempt_id, acc ->
      attempt = acc.attempts[attempt_id]

      if attempt["state"] in ["running", "completed_unreported"] do
        # First inspect local durable session journal (read-only) to update completion
        # without ever starting a second local turn!
        {attempt, acc} = refresh_attempt_from_journal(acc, attempt)

        # If connection generation changed (reconnect / process restart), explicitly rebind first!
        {rebound?, acc} =
          if attempt["connection_id"] != acc.connection_id do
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
      else
        acc
      end
    end)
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

    attempt = if turn_id, do: Map.put(attempt, "turn_id", turn_id), else: attempt

    case inspect_turn_outcome(sessions_dir, session_id, turn_id) do
      {:completed, summary} ->
        updated =
          attempt
          |> Map.put("state", "completed_unreported")
          |> Map.put("outcome", %{
            "effects_resolved" => true,
            "status" => "succeeded",
            "summary" => summary
          })

        {updated, put_and_save_attempt(state, attempt_id, updated)}

      {:failed, summary} ->
        updated =
          attempt
          |> Map.put("state", "completed_unreported")
          |> Map.put("outcome", %{
            "effects_resolved" => true,
            "status" => "failed",
            "summary" => summary
          })

        {updated, put_and_save_attempt(state, attempt_id, updated)}

      :running ->
        {attempt, put_and_save_attempt(state, attempt_id, attempt)}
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
          watch_turn_completion(connector_pid, attempt_id, sessions_dir, session_id, turn_id, 600)
        end)

      Process.monitor(pid)
      %{state | watchers: Map.put(state.watchers, attempt_id, pid)}
    end
  end

  defp watch_turn_completion(connector_pid, attempt_id, sessions_dir, session_id, turn_id, remaining) do
    case inspect_turn_outcome(sessions_dir, session_id, turn_id) do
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

      :running when remaining > 0 ->
        Process.sleep(50)
        watch_turn_completion(connector_pid, attempt_id, sessions_dir, session_id, turn_id, remaining - 1)

      :running ->
        :ok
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

  defp inspect_turn_outcome(sessions_dir, session_id, turn_id)
       when is_binary(sessions_dir) and is_binary(session_id) and is_binary(turn_id) do
    with {:ok, jsonl_path} <- SessionFiles.jsonl_path(sessions_dir, session_id),
         true <- File.regular?(jsonl_path),
         {:ok, entries} <- JsonlFile.read(jsonl_path) do
      Enum.reduce(entries, :running, fn
        %{
          "type" => "message",
          "message" => %{
            "role" => "assistant",
            "stop_reason" => stop_reason,
            "content" => content,
            "metadata" => %{"turn_id" => ^turn_id}
          }
        },
        acc ->
          text = extract_text(content)

          cond do
            stop_reason in ["stop", "end_turn"] -> {:completed, text}
            stop_reason in ["error", "aborted", "cancelled"] -> {:failed, text}
            true -> acc
          end

        %{
          "type" => "metrics",
          "event" => "turn_completed",
          "data" => %{"turn_id" => ^turn_id, "status" => status}
        },
        acc ->
          case {status, acc} do
            {"completed", {:completed, _}} -> acc
            {"completed", _} -> {:completed, "Turn completed"}
            {s, _} when s in ["failed", "cancelled"] -> {:failed, "Turn #{s}"}
            _ -> acc
          end

        _, acc ->
          acc
      end)
    else
      _ -> :running
    end
  end

  defp inspect_turn_outcome(_, _, _), do: :running

  defp extract_text(content) when is_binary(content), do: content

  defp extract_text(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
    |> case do
      "" -> "Completed"
      text -> text
    end
  end

  defp extract_text(_), do: "Completed"

  defp default_outcome_from_journal(attempt) do
    case inspect_turn_outcome(attempt["sessions_dir"], attempt["session_id"], attempt["turn_id"]) do
      {:completed, summary} ->
        %{"effects_resolved" => true, "status" => "succeeded", "summary" => summary}

      {:failed, summary} ->
        %{"effects_resolved" => true, "status" => "failed", "summary" => summary}

      :running ->
        %{"effects_resolved" => true, "status" => "succeeded", "summary" => "Completed"}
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
    state = close_transport(state, :disconnected, format_error(reason), schedule_reconnect?: schedule_reconnect?)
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

  defp maybe_apply_opts(state, []), do: state

  defp maybe_apply_opts(state, opts) do
    state =
      if Keyword.has_key?(opts, :http_opts),
        do: %{state | http_opts: Keyword.get(opts, :http_opts, [])},
        else: state

    case Keyword.get(opts, :config) do
      attrs when is_map(attrs) ->
        merged = merge_config(state.config, attrs)
        _ = AttemptStore.save_config(state.store_dir, merged)
        %{state | config: merged}

      _ ->
        state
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

  defp resolve_proof(_base_url, _token, _conn_id, _project_id, _attempt_id, %{"proof" => proof}, _opts)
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
            {:ok, proof, put_and_save_lease(state, attempt_id, proof)}

          {:ok, _} ->
            {:error, :missing_lease_proof}

          {:error, _} = error ->
            error
        end
    end
  end

  defp find_existing_attempt_for_task(attempts, project_id, task_id) do
    Enum.find_value(attempts, fn {_id, attempt} ->
      if attempt["project_id"] == project_id and attempt["task_id"] == task_id and
           attempt["state"] in ["claimed", "running", "completed_unreported", "reported"] do
        attempt
      end
    end)
  end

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
    _ = AttemptStore.save_attempts(state.store_dir, attempts)
    %{state | attempts: attempts}
  end

  defp put_and_save_lease(state, attempt_id, proof) do
    leases = Map.put(state.leases, attempt_id, proof)
    _ = AttemptStore.save_leases(state.store_dir, leases)
    %{state | leases: leases}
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

  defp uuid_v4 do
    <<a::32, b::16, _::4, c::12, _::2, d::62>> = :crypto.strong_rand_bytes(16)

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
