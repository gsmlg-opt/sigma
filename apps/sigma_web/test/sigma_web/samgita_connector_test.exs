defmodule Sigma.Web.SamgitaConnectorTest do
  use ExUnit.Case, async: false

  alias SamgitaProtocol.Event
  alias Sigma.Session.RepoManager
  alias Sigma.Web.SamgitaConnector
  alias Sigma.Web.SamgitaHost.EventInbox

  # --- Local Test Providers ---

  defmodule CountingProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(_params) do
      if pid = Process.whereis(:c4_provider_counter) do
        Agent.update(pid, &(&1 + 1))
      end

      if pid = Process.whereis(:c4_provider_gate) do
        case Agent.get(pid, & &1) do
          {:block, notify_pid} ->
            send(notify_pid, {:c4_provider_blocked, self()})

            receive do
              :release -> :ok
            after
              10_000 -> :ok
            end

          _ ->
            :ok
        end
      end

      message = %{
        role: :assistant,
        content: [%{type: :text, text: "managed task done"}],
        model: "mock-model",
        provider: "mock",
        api: "mock",
        usage: %{
          input: 1,
          output: 1,
          cache_read: 0,
          cache_write: 0,
          total_tokens: 2,
          cost: %{total: 0.0}
        },
        stop_reason: :stop,
        timestamp: System.system_time(:millisecond)
      }

      [
        {:start, %{message | content: []}},
        {:text_delta, 0, "managed task done", message},
        {:done, :stop, message}
      ]
    end
  end

  # --- Fake Samgita Management + Inbound WebSocket Platform ---

  defmodule FakePlatformState do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def snapshot(pid), do: GenServer.call(pid, :snapshot)
    def set_pending_first(pid, val), do: GenServer.call(pid, {:set_pending_first, val})
    def confirm_pending(pid), do: GenServer.call(pid, :confirm_pending)
    def drop_active_ws(pid, code \\ 1012), do: GenServer.call(pid, {:drop_active_ws, code})
    def expire_lease(pid, attempt_id), do: GenServer.call(pid, {:expire_lease, attempt_id})
    def push_ws_frame(pid, map), do: GenServer.call(pid, {:push_ws_frame, map})

    @impl true
    def init(opts) do
      {:ok,
       %{
         owner: Keyword.fetch!(opts, :owner),
         rest_token: Keyword.get(opts, :rest_token),
         pending_first: Keyword.get(opts, :pending_first, false),
         pending_ws: nil,
         active_ws: nil,
         trusted_tokens: MapSet.new(),
         generation: 0,
         current_connection_id: nil,
         connections: %{},
         ws_connects: [],
         rest_connects: [],
         claims: %{},
         attempts: %{},
         receipts: %{},
         requests: [],
         ws_replies: []
       }}
    end

    @impl true
    def handle_call(:snapshot, _from, state), do: {:reply, state, state}

    def handle_call({:set_pending_first, val}, _from, state),
      do: {:reply, :ok, %{state | pending_first: val}}

    def handle_call(:confirm_pending, _from, %{pending_ws: {ws_pid, token}} = state) do
      {conn, state} = issue_connection(state, token, :ws)
      send(ws_pid, {:send_json, %{"type" => "agent/connected", "connection" => conn}})

      {:reply, {:ok, conn},
       %{
         state
         | pending_ws: nil,
           active_ws: ws_pid,
           trusted_tokens: MapSet.put(state.trusted_tokens, token)
       }}
    end

    def handle_call(:confirm_pending, _from, state),
      do: {:reply, {:error, :no_pending}, state}

    def handle_call({:drop_active_ws, code}, _from, %{active_ws: ws_pid} = state)
        when is_pid(ws_pid) do
      send(ws_pid, {:close_ws, code})
      {:reply, :ok, %{state | active_ws: nil}}
    end

    def handle_call({:drop_active_ws, _code}, _from, state), do: {:reply, :ok, state}

    def handle_call({:expire_lease, attempt_id}, _from, state) do
      state =
        update_in(state.attempts[attempt_id], fn
          nil -> nil
          att -> Map.put(att, :lease_expired, true)
        end)

      {:reply, :ok, state}
    end

    def handle_call({:push_ws_frame, map}, _from, %{active_ws: ws_pid} = state)
        when is_pid(ws_pid) do
      send(ws_pid, {:send_json, map})
      {:reply, :ok, state}
    end

    def handle_call({:push_ws_frame, _map}, _from, state),
      do: {:reply, {:error, :no_active_ws}, state}

    def handle_call({:ws_bootstrap, ws_pid, frame}, _from, state) do
      token = frame["device_token"]
      state = %{state | ws_connects: state.ws_connects ++ [frame]}

      if state.pending_first and not MapSet.member?(state.trusted_tokens, token) do
        req_id = "req-pending-#{System.unique_integer([:positive])}"
        send(state.owner, {:platform_ws_pending, req_id})

        {:reply, {:pending, %{"type" => "agent/pending", "request_id" => req_id}},
         %{state | pending_ws: {ws_pid, token}}}
      else
        {conn, state} = issue_connection(state, token, :ws)
        send(state.owner, {:platform_ws_connected, conn})

        {:reply, {:connected, %{"type" => "agent/connected", "connection" => conn}},
         %{
           state
           | active_ws: ws_pid,
             trusted_tokens: MapSet.put(state.trusted_tokens, token)
         }}
      end
    end

    def handle_call({:ws_reply, decoded}, _from, state) do
      send(state.owner, {:platform_ws_reply, decoded})
      {:reply, :ok, %{state | ws_replies: state.ws_replies ++ [decoded]}}
    end

    def handle_call({:http, method, path, headers, body}, _from, state) do
      state = %{state | requests: state.requests ++ [%{method: method, path: path, headers: headers, body: body}]}
      {status, resp_body, state} = handle_http(method, path, headers, body, state)
      {:reply, {status, resp_body}, state}
    end

    defp issue_connection(state, token, mode) do
      gen = state.generation + 1
      conn_id = "conn-#{mode}-#{gen}"

      conn = %{
        "id" => conn_id,
        "agent_id" => "agent-sigma-1",
        "generation" => gen,
        "expires_at" => "2027-01-01T00:00:00Z"
      }

      state = %{
        state
        | generation: gen,
          current_connection_id: conn_id,
          connections: Map.put(state.connections, conn_id, %{token: token, generation: gen, mode: mode})
      }

      {conn, state}
    end

    defp handle_http("POST", "/api/agent/connect", headers, _body, state) do
      token = bearer_token(headers)

      if token == state.rest_token or MapSet.member?(state.trusted_tokens, token) do
        {conn, state} = issue_connection(state, token, :rest)
        state = %{state | rest_connects: state.rest_connects ++ [conn]}
        {201, %{"data" => conn}, state}
      else
        {401, %{"errors" => %{"code" => "unauthorized", "detail" => "bad token"}}, state}
      end
    end

    defp handle_http(method, path, headers, body, state) do
      token = bearer_token(headers)
      conn_id = header(headers, "x-agent-connection")

      cond do
        not valid_token?(state, token) ->
          {401, %{"errors" => %{"code" => "unauthorized", "detail" => "bad token"}}, state}

        conn_id != state.current_connection_id ->
          {409,
           %{"errors" => %{"code" => "stale_connection", "detail" => "connection #{conn_id} is stale"}},
           state}

        true ->
          route_authenticated(method, String.split(path, "/", trim: true), conn_id, body, state)
      end
    end

    defp route_authenticated(
           "POST",
           ["api", "agent", "projects", project_id, "tasks", task_id, "claim"],
           conn_id,
           body,
           state
         ) do
      cmd_id = body["command_id"]

      case Map.get(state.receipts, {:claim, cmd_id}) do
        nil ->
          attempt_id = "att-#{task_id}-#{map_size(state.attempts) + 1}"
          proof = "lease-proof-#{attempt_id}"

          attempt = %{
            id: attempt_id,
            project_id: project_id,
            task_id: task_id,
            connection_id: conn_id,
            version: 1,
            proof: proof,
            state: "claimed",
            lease_expired: false,
            report_count: 0,
            last_report: nil
          }

          data = %{
            "id" => attempt_id,
            "task_id" => task_id,
            "version" => 1,
            "state" => "claimed",
            "lease_expires_at" => "2027-01-01T00:00:00Z"
          }

          state =
            state
            |> put_in([:attempts, attempt_id], attempt)
            |> put_in([:claims, task_id], (state.claims[task_id] || 0) + 1)
            |> put_in([:receipts, {:claim, cmd_id}], data)

          {201, %{"data" => data}, state}

        cached ->
          {200, %{"data" => cached}, state}
      end
    end

    defp route_authenticated(
           "GET",
           ["api", "agent", "projects", _project_id, "attempts", attempt_id, "proof"],
           _conn_id,
           _body,
           state
         ) do
      case Map.get(state.attempts, attempt_id) do
        nil -> {404, %{"errors" => %{"code" => "not_found"}}, state}
        att -> {200, %{"data" => %{"attempt_id" => attempt_id, "proof" => att.proof}}, state}
      end
    end

    defp route_authenticated(
           "POST",
           ["api", "agent", "projects", _project_id, "attempts", attempt_id, action],
           conn_id,
           body,
           state
         )
         when action in ["start", "renew", "rebind", "report"] do
      cmd_id = body["command_id"]
      expected_version = body["expected_version"]
      proof = body["proof"]

      case Map.get(state.attempts, attempt_id) do
        nil ->
          {404, %{"errors" => %{"code" => "not_found"}}, state}

        att ->
          case Map.get(state.receipts, {action, attempt_id, cmd_id}) do
            cached when not is_nil(cached) ->
              # Idempotent replay of exact command_id!
              {200, %{"data" => cached}, state}

            nil ->
              cond do
                att.proof != proof ->
                  {403, %{"errors" => %{"code" => "invalid_proof", "detail" => "proof mismatch"}}, state}

                att.lease_expired ->
                  {409,
                   %{"errors" => %{"code" => "lease_expired", "detail" => "attempt lease expired"}},
                   state}

                action != "rebind" and att.connection_id != conn_id ->
                  {409,
                   %{"errors" => %{"code" => "stale_connection", "detail" => "attempt bound to #{att.connection_id}"}},
                   state}

                att.version != expected_version ->
                  {409,
                   %{
                     "errors" => %{
                       "code" => "stale_version",
                       "detail" => "expected #{att.version}, got #{expected_version}"
                     }
                   }, state}

                true ->
                  apply_attempt_action(action, att, conn_id, cmd_id, body, state)
              end
          end
      end
    end

    defp route_authenticated(_method, _segments, _conn_id, _body, state) do
      {404, %{"errors" => %{"code" => "not_found"}}, state}
    end

    defp apply_attempt_action(action, att, conn_id, cmd_id, body, state) do
      next_version = att.version + 1

      next_att =
        case action do
          "start" ->
            %{att | version: next_version, state: "running"}

          "renew" ->
            %{att | version: next_version}

          "rebind" ->
            %{att | version: next_version, connection_id: conn_id}

          "report" ->
            %{
              att
              | version: next_version,
                state: "reported",
                report_count: att.report_count + 1,
                last_report: body
            }
        end

      data = %{
        "id" => att.id,
        "version" => next_version,
        "state" => next_att.state,
        "connection_id" => next_att.connection_id,
        "lease_expires_at" => "2027-01-01T00:00:00Z"
      }

      state =
        state
        |> put_in([:attempts, att.id], next_att)
        |> put_in([:receipts, {action, att.id, cmd_id}], data)

      if action == "report" do
        send(state.owner, {:platform_attempt_reported, att.id, body})
      end

      {200, %{"data" => data}, state}
    end

    defp valid_token?(state, token) when is_binary(token) do
      token == state.rest_token or MapSet.member?(state.trusted_tokens, token)
    end

    defp valid_token?(_state, _), do: false

    defp bearer_token(headers) do
      case header(headers, "authorization") do
        "Bearer " <> token -> token
        _ -> nil
      end
    end

    defp header(headers, name) do
      Enum.find_value(headers, fn {k, v} ->
        if String.downcase(k) == name, do: v
      end)
    end
  end

  defmodule FakePlatformWS do
    @behaviour WebSock

    @impl true
    def init(platform_pid) do
      {:ok, %{platform: platform_pid}}
    end

    @impl true
    def handle_in({text, [opcode: :text]}, state) do
      case Formata.JSON.decode(text) do
        {:ok, %{"type" => "agent/connect"} = frame} ->
          case GenServer.call(state.platform, {:ws_bootstrap, self(), frame}) do
            {:pending, reply} -> {:push, {:text, Formata.JSON.encode!(reply)}, state}
            {:connected, reply} -> {:push, {:text, Formata.JSON.encode!(reply)}, state}
          end

        {:ok, %{"type" => "request", "method" => "connection/initialize", "id" => id, "correlation_id" => corr}} ->
          resp = %{
            "schema_version" => "1.0",
            "type" => "response",
            "id" => id,
            "correlation_id" => corr,
            "result" => %{
              "version" => "1.0",
              "capabilities" => ["project_events.v1"],
              "connection_id" => "native-conn-#{id}"
            }
          }

          {:push, {:text, Formata.JSON.encode!(resp)}, state}

        {:ok, decoded} ->
          GenServer.call(state.platform, {:ws_reply, decoded})
          {:ok, state}

        _ ->
          {:ok, state}
      end
    end

    def handle_in(_frame, state), do: {:ok, state}

    @impl true
    def handle_info({:send_json, map}, state) do
      {:push, {:text, Formata.JSON.encode!(map)}, state}
    end

    def handle_info({:close_ws, code}, state) do
      {:stop, :normal, {code, "simulated_disconnect"}, state}
    end

    def handle_info(_msg, state), do: {:ok, state}

    @impl true
    def terminate(_reason, _state), do: :ok
  end

  defmodule FakePlatformPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/app-server"} = conn, _opts) do
      platform = Application.fetch_env!(:sigma_web, :c4_test_platform)
      WebSockAdapter.upgrade(conn, FakePlatformWS, platform, compress: false) |> halt()
    end

    def call(conn, _opts) do
      platform = Application.fetch_env!(:sigma_web, :c4_test_platform)
      {:ok, raw, conn} = read_body(conn)

      body =
        case raw do
          "" -> %{}
          text -> Formata.JSON.decode!(text)
        end

      {status, resp} = GenServer.call(platform, {:http, conn.method, conn.request_path, conn.req_headers, body})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Formata.JSON.encode!(resp))
    end
  end

  defmodule FakePlatformEndpoint do
    use Phoenix.Endpoint, otp_app: :sigma_web
    plug(FakePlatformPlug)
  end

  # --- Setup ---

  setup do
    {base_tmp, 0} = System.cmd("/bin/pwd", ["-P"], cd: System.tmp_dir!())
    root = Path.join(String.trim(base_tmp), "sigma-c4-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    agent_dir = Path.join(root, "agent")
    File.mkdir_p!(repo)
    File.mkdir_p!(agent_dir)

    prev_agent_dir = Application.get_env(:sigma_session, :agent_dir)
    prev_session_opts = Application.get_env(:sigma_web, :protocol_session_opts)
    prev_platform = Application.get_env(:sigma_web, :c4_test_platform)

    Application.put_env(:sigma_session, :agent_dir, agent_dir)

    Application.put_env(:sigma_web, :protocol_session_opts,
      model: %{id: "mock-model", api: "mock", provider: "mock"},
      provider: CountingProvider
    )

    write_provider_config!(agent_dir)
    {:ok, _} = RepoManager.add_repo(repo, name: "C4 Repo")
    EventInbox.reload()

    {:ok, counter} = Agent.start_link(fn -> 0 end, name: :c4_provider_counter)
    {:ok, gate} = Agent.start_link(fn -> :open end, name: :c4_provider_gate)

    rest_token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {:ok, platform} = start_supervised({FakePlatformState, owner: self(), rest_token: rest_token})
    Application.put_env(:sigma_web, :c4_test_platform, platform)

    config = Application.fetch_env!(:sigma_web, Sigma.Web.Endpoint)
    http = config |> Keyword.fetch!(:http) |> Keyword.merge(ip: {127, 0, 0, 1}, port: 0)
    start_supervised!({Phoenix.PubSub, name: __MODULE__.PubSub})

    start_supervised!(
      {FakePlatformEndpoint,
       Keyword.merge(config,
         http: http,
         server: true,
         pubsub_server: __MODULE__.PubSub,
         check_origin: false,
         code_reloader: false,
         watchers: []
       )}
    )

    {:ok, {_ip, port}} = FakePlatformEndpoint.server_info(:http)
    ws_url = "ws://127.0.0.1:#{port}/app-server"
    base_url = "http://127.0.0.1:#{port}"
    store_dir = Path.join([agent_dir, "samgita", "connector"])

    on_exit(fn ->
      stop_repository(repo)
      if Process.alive?(counter), do: Agent.stop(counter)
      if Process.alive?(gate), do: Agent.stop(gate)
      restore_env(:sigma_session, :agent_dir, prev_agent_dir)
      restore_env(:sigma_web, :protocol_session_opts, prev_session_opts)
      restore_env(:sigma_web, :c4_test_platform, prev_platform)
      if Process.whereis(EventInbox), do: EventInbox.reload()
      File.rm_rf!(root)
    end)

    {:ok,
     %{
       platform: platform,
       ws_url: ws_url,
       base_url: base_url,
       rest_token: rest_token,
       repo: repo,
       agent_dir: agent_dir,
       store_dir: store_dir
     }}
  end

  # --- Tests ---

  test "websocket primary mode bootstraps via agent/connect, reuses connection_id for REST without calling REST connect, and rest_only mode is separate",
       %{platform: platform, ws_url: ws_url, base_url: base_url, rest_token: rest_token, repo: repo, store_dir: store_dir} do
    # Enable pending_first to exercise agent/pending -> operator confirm -> agent/connected
    :ok = FakePlatformState.set_pending_first(platform, true)

    {:ok, connector} =
      start_supervised(
        {SamgitaConnector, name: nil, store_dir: store_dir},
        id: :ws_connector
      )

    assert {:ok, _} =
             SamgitaConnector.configure(connector, %{
               "enabled" => true,
               "mode" => "websocket",
               "ws_url" => ws_url,
               "base_url" => base_url,
               "name" => "Sigma Workstation",
               "default_repository" => repo,
               "lease_renew_interval_ms" => 0,
               "keepalive_ms" => 0
             })

    assert {:ok, pending_status} = SamgitaConnector.start_connector(connector)
    assert pending_status.status == :pending_confirmation
    assert is_binary(pending_status.pending_request_id)

    # Confirm device on fake Samgita platform -> sends agent/connected -> native initialize
    assert {:ok, %{"id" => ws_conn_id}} = FakePlatformState.confirm_pending(platform)
    wait_until!(fn -> SamgitaConnector.status(connector).status == :connected end)

    st = SamgitaConnector.status(connector)
    assert st.connection_id == ws_conn_id
    assert st.ws_connect_calls == 1
    assert st.rest_connect_calls == 0

    # Execute a managed task over REST callbacks reusing ws_conn_id and device_token
    assert {:ok, attempt} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-1",
               "task_id" => "task-1",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "Run managed task"
             })

    attempt_id = attempt["attempt_id"]
    assert_receive {:platform_attempt_reported, ^attempt_id, report_body}, 5_000
    assert report_body["effects_resolved"] == true
    assert report_body["outcome"]["status"] == "succeeded"

    # Verify ZERO REST /api/agent/connect calls on the WebSocket connection
    snap = FakePlatformState.snapshot(platform)
    assert snap.rest_connects == []
    assert length(snap.ws_connects) == 1
    assert provider_calls() == 1

    # Verify diagnostics & attempts.json do not expose token or lease proof
    final_status = SamgitaConnector.status(connector)
    refute inspect(final_status) =~ "lease-proof-"
    attempts_disk = File.read!(Path.join(store_dir, "attempts.json"))
    refute attempts_disk =~ "lease-proof-"

    # Separate pre-configured REST-only mode
    rest_store = Path.join(Path.dirname(store_dir), "rest_connector")

    {:ok, rest_conn} =
      start_supervised(
        {SamgitaConnector, name: nil, store_dir: rest_store},
        id: :rest_connector
      )

    assert {:ok, _} =
             SamgitaConnector.configure(rest_conn, %{
               "enabled" => true,
               "mode" => "rest_only",
               "base_url" => base_url,
               "token" => rest_token,
               "default_repository" => repo,
               "lease_renew_interval_ms" => 0
             })

    assert {:ok, rest_st} = SamgitaConnector.start_connector(rest_conn)
    assert rest_st.status == :connected
    assert rest_st.mode == "rest_only"
    assert rest_st.rest_connect_calls == 1
    assert rest_st.ws_connect_calls == 0

    assert {:ok, rest_att} =
             SamgitaConnector.execute_task(rest_conn, %{
               "project_id" => "proj-1",
               "task_id" => "task-rest-2",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "Run via REST-only"
             })

    rest_att_id = rest_att["attempt_id"]
    assert_receive {:platform_attempt_reported, ^rest_att_id, _}, 5_000
    snap2 = FakePlatformState.snapshot(platform)
    assert length(snap2.rest_connects) == 1
    assert length(snap2.ws_connects) == 1
  end

  test "disconnect/reconnect rebinds existing attempt and resumes reporting without starting a second local task",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    test_pid = self()
    Agent.update(:c4_provider_gate, fn _ -> {:block, test_pid} end)

    {:ok, connector} = start_supervised({SamgitaConnector, name: nil, store_dir: store_dir})

    assert {:ok, _} =
             SamgitaConnector.configure(connector, %{
               "enabled" => true,
               "mode" => "websocket",
               "ws_url" => ws_url,
               "base_url" => base_url,
               "default_repository" => repo,
               "lease_renew_interval_ms" => 0,
               "keepalive_ms" => 0
             })

    assert {:ok, st1} = SamgitaConnector.start_connector(connector)
    conn1 = st1.connection_id

    assert {:ok, attempt} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-rebind",
               "task_id" => "task-rebind",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "Complete across disconnect"
             })

    attempt_id = attempt["attempt_id"]
    assert_receive {:c4_provider_blocked, provider_pid}, 5_000

    # Stop connector transport to simulate disconnect before local turn finishes
    assert {:ok, _} = SamgitaConnector.stop_connector(connector)

    # Release local provider so the turn finishes while disconnected
    send(provider_pid, :release)
    wait_until!(fn -> SamgitaConnector.status(connector).attempts[attempt_id]["state"] == "completed_unreported" end)
    assert provider_calls() == 1

    # Reconnect -> gets new connection generation -> automatically rebinds & reports!
    assert {:ok, st2} = SamgitaConnector.reconnect(connector)
    assert st2.connection_id != conn1
    assert_receive {:platform_attempt_reported, ^attempt_id, report_body}, 5_000
    assert report_body["command_id"] == attempt["report_command_id"]

    # Confirm explicit rebind was sent on the new connection and ZERO second local task started!
    snap = FakePlatformState.snapshot(platform)
    assert Enum.any?(snap.requests, &String.ends_with?(&1.path, "/attempts/#{attempt_id}/rebind"))
    assert snap.attempts[attempt_id].connection_id == st2.connection_id
    assert snap.attempts[attempt_id].report_count == 1
    assert provider_calls() == 1
  end

  test "handles lease expiry, stale connection report rejection, duplicate report idempotency, and full process restart",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    {:ok, connector} =
      start_supervised({SamgitaConnector, name: nil, store_dir: store_dir}, id: :c4_restart_1)

    assert {:ok, _} =
             SamgitaConnector.configure(connector, %{
               "enabled" => true,
               "mode" => "websocket",
               "ws_url" => ws_url,
               "base_url" => base_url,
               "default_repository" => repo,
               "lease_renew_interval_ms" => 0,
               "keepalive_ms" => 0
             })

    assert {:ok, st1} = SamgitaConnector.start_connector(connector)

    # --- 1. Stale connection rejection & duplicate report idempotency ---
    assert {:ok, att1} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-edge",
               "task_id" => "task-stale",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "Stale & duplicate test",
               "auto_report" => false
             })

    att1_id = att1["attempt_id"]
    wait_until!(fn -> SamgitaConnector.status(connector).attempts[att1_id]["state"] == "completed_unreported" end)
    assert provider_calls() == 1

    # Attempt report with a stale connection ID -> rejected with 409 stale_connection
    assert {:error, {:stale_connection, _}} =
             SamgitaConnector.report_attempt(connector, att1_id, connection_id: "conn-stale-999")

    assert SamgitaConnector.status(connector).attempts[att1_id]["state"] == "completed_unreported"
    assert SamgitaConnector.status(connector).attempts[att1_id]["last_error"] == "stale_connection"

    # Report on valid connection succeeds
    assert {:ok, reported} = SamgitaConnector.report_attempt(connector, att1_id)
    assert reported["state"] == "reported"

    # Duplicate report with force_send reuses the exact same report_command_id -> idempotent!
    assert {:ok, _dup} = SamgitaConnector.report_attempt(connector, att1_id, force_send: true)
    snap = FakePlatformState.snapshot(platform)
    assert snap.attempts[att1_id].report_count == 1
    assert provider_calls() == 1

    # --- 2. Lease expiry handling ---
    test_pid = self()
    Agent.update(:c4_provider_gate, fn _ -> {:block, test_pid} end)

    assert {:ok, att2} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-edge",
               "task_id" => "task-lease",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "Lease expiry test",
               "auto_report" => false
             })

    att2_id = att2["attempt_id"]
    assert_receive {:c4_provider_blocked, provider_pid2}, 5_000

    # Successful renewal increments version
    assert {:ok, renewed} = SamgitaConnector.renew_lease(connector, att2_id)
    assert renewed["version"] > att2["version"]

    # Expire lease on platform -> renewal fails with lease_expired, report is refused
    :ok = FakePlatformState.expire_lease(platform, att2_id)
    assert {:error, {:lease_expired, _}} = SamgitaConnector.renew_lease(connector, att2_id)
    assert SamgitaConnector.status(connector).attempts[att2_id]["state"] == "lease_expired"
    assert {:error, :lease_expired} = SamgitaConnector.report_attempt(connector, att2_id)
    send(provider_pid2, :release)
    Agent.update(:c4_provider_gate, fn _ -> :open end)

    # --- 3. Full process restart recovery: same attempt_id NEVER starts a second local task ---
    assert {:ok, att3} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-edge",
               "task_id" => "task-restart",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "Survive connector restart",
               "auto_report" => false
             })

    att3_id = att3["attempt_id"]
    wait_until!(fn -> SamgitaConnector.status(connector).attempts[att3_id]["state"] == "completed_unreported" end)
    calls_before_restart = provider_calls()

    # Flip auto_report on disk to true (simulating normal attempt that finished before crash/restart)
    attempts_path = Path.join(store_dir, "attempts.json")
    disk = attempts_path |> File.read!() |> Formata.JSON.decode!()
    disk = put_in(disk, [att3_id, "auto_report"], true)
    File.write!(attempts_path, Formata.JSON.encode!(disk))

    # Stop original connector completely and start a brand-new connector process from disk!
    :ok = stop_supervised(:c4_restart_1)

    {:ok, connector2} =
      start_supervised({SamgitaConnector, name: nil, store_dir: store_dir}, id: :c4_restart_2)

    assert {:ok, st_restarted} = SamgitaConnector.start_connector(connector2)
    assert st_restarted.connection_id != st1.connection_id

    # New connector rebinds att3 and reports the EXISTING local outcome without re-running local turn!
    assert_receive {:platform_attempt_reported, ^att3_id, report3}, 5_000
    assert report3["command_id"] == att3["report_command_id"]
    assert provider_calls() == calls_before_restart
  end

  test "C3 + C4 joint integration: inbound project/event.receive drives durable inbox -> claim -> single local turn -> management report -> event.status",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    {:ok, connector} = start_supervised({SamgitaConnector, name: nil, store_dir: store_dir})

    assert {:ok, _} =
             SamgitaConnector.configure(connector, %{
               "enabled" => true,
               "mode" => "websocket",
               "ws_url" => ws_url,
               "base_url" => base_url,
               "default_repository" => repo,
               "lease_renew_interval_ms" => 0,
               "keepalive_ms" => 0
             })

    assert {:ok, st} = SamgitaConnector.start_connector(connector)
    assert st.status == :connected

    # Platform pushes native project/event.receive over the inbound WebSocket!
    event = %{
      "schema_version" => "1.0",
      "event_id" => "evt-joint-1",
      "delivery_attempt_id" => "deliv-1",
      "created_at" => "2026-12-07T09:00:00Z",
      "correlation_id" => "corr-joint-1",
      "type" => "task.assigned",
      "payload" => %{
        "project_id" => "proj-joint",
        "task_id" => "task-joint-1",
        "expected_version" => 1,
        "repository" => repo,
        "prompt" => "Joint C3+C4 execution"
      }
    }

    receive_req = %{
      "schema_version" => "1.0",
      "type" => "request",
      "id" => "srv-req-1",
      "correlation_id" => "corr-joint-1",
      "command_id" => "srv-cmd-1",
      "method" => "project/event.receive",
      "params" => %{"event" => event}
    }

    :ok = FakePlatformState.push_ws_frame(platform, receive_req)

    # C3 EventInbox commits durably and replies over the same WebSocket
    assert_receive {:platform_ws_reply,
                    %{
                      "id" => "srv-req-1",
                      "result" => %{
                        "event_id" => "evt-joint-1",
                        "delivery_attempt_id" => "deliv-1",
                        "acceptance" => "durable"
                      }
                    }},
                   5_000

    # C4 Connector claims, executes ONE local turn, reports to management API, and records inbox report
    assert_receive {:platform_attempt_reported, attempt_id, _report}, 5_000
    assert is_binary(attempt_id)
    assert provider_calls() == 1

    # Duplicate delivery of the SAME event with a fresh delivery_attempt_id -> ZERO second claim/turn!
    {:ok, retry_event} = Event.retry(event, "deliv-2")

    retry_req = %{
      "schema_version" => "1.0",
      "type" => "request",
      "id" => "srv-req-2",
      "correlation_id" => "corr-joint-2",
      "command_id" => "srv-cmd-2",
      "method" => "project/event.receive",
      "params" => %{"event" => retry_event}
    }

    :ok = FakePlatformState.push_ws_frame(platform, retry_req)

    assert_receive {:platform_ws_reply,
                    %{
                      "id" => "srv-req-2",
                      "result" => %{
                        "event_id" => "evt-joint-1",
                        "delivery_attempt_id" => "deliv-2",
                        "acceptance" => "durable"
                      }
                    }},
                   5_000

    # Query project/event.status over the same WebSocket -> reflects completed managed outcome!
    status_req = %{
      "schema_version" => "1.0",
      "type" => "request",
      "id" => "srv-req-3",
      "correlation_id" => "corr-joint-3",
      "method" => "project/event.status",
      "params" => %{"event_id" => "evt-joint-1"}
    }

    :ok = FakePlatformState.push_ws_frame(platform, status_req)

    assert_receive {:platform_ws_reply,
                    %{
                      "id" => "srv-req-3",
                      "result" => %{
                        "event_id" => "evt-joint-1",
                        "acceptance" => "durable",
                        "processing_status" => "completed"
                      }
                    }},
                   5_000

    # Verify single execution and single claim across C3 + C4
    snap = FakePlatformState.snapshot(platform)
    assert snap.claims["task-joint-1"] == 1
    assert snap.rest_connects == []
    assert provider_calls() == 1
  end

  # --- Helpers ---

  defp provider_calls, do: Agent.get(:c4_provider_counter, & &1)

  defp wait_until!(fun, attempts \\ 80) do
    cond do
      fun.() ->
        :ok

      attempts <= 0 ->
        flunk("condition not met within timeout")

      true ->
        Process.sleep(50)
        wait_until!(fun, attempts - 1)
    end
  end

  defp write_provider_config!(agent_dir) do
    File.write!(
      Path.join(agent_dir, "models.json"),
      Formata.JSON.encode!(%{
        "providers" => %{
          "mock" => %{
            "api" => "openai-responses",
            "baseUrl" => "http://127.0.0.1:9999",
            "models" => [%{"id" => "mock-model", "name" => "Mock Model"}]
          }
        }
      })
    )

    File.write!(
      Path.join(agent_dir, "settings.json"),
      Formata.JSON.encode!(%{
        "defaultProvider" => "mock",
        "defaultModel" => "mock-model"
      })
    )
  end

  defp stop_repository(repo) do
    case Sigma.Agent.Runtime.lookup(repo, :supervisor) do
      pid when is_pid(pid) ->
        DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)

      nil ->
        :ok
    end
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)
end
