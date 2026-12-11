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
         sessions: %{},
         session_external_keys: MapSet.new(),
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
      state = %{
        state
        | requests:
            state.requests ++ [%{method: method, path: path, headers: headers, body: body}]
      }

      {status, resp_body, state} = handle_http(method, path, headers, body, state)
      {:reply, {status, resp_body}, state}
    end

    defp issue_connection(state, token, mode) do
      gen = state.generation + 1
      conn_id = fake_uuid()

      conn = %{
        "id" => conn_id,
        "agent_id" => "11111111-1111-4111-8111-111111111111",
        "generation" => gen,
        "state" => "connected",
        "expires_at" => "2027-01-01T00:00:00Z",
        "version" => 1
      }

      state = %{
        state
        | generation: gen,
          current_connection_id: conn_id,
          connections:
            Map.put(state.connections, conn_id, %{token: token, generation: gen, mode: mode})
      }

      {conn, state}
    end

    # Upstream Samgita.Agents.connect/2 runs through Commands.run/5 and requires a UUID command_id.
    defp handle_http("POST", "/api/agent/connect", headers, body, state) do
      token = bearer_token(headers)
      cmd_id = body["command_id"]

      cond do
        not (token == state.rest_token or MapSet.member?(state.trusted_tokens, token)) ->
          {401, %{"errors" => %{"code" => "unauthorized", "detail" => "bad token"}}, state}

        not uuid?(cmd_id) ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "command_id must be a UUID"}},
           state}

        true ->
          case Map.get(state.receipts, {:connect, cmd_id}) do
            nil ->
              {conn, state} = issue_connection(state, token, :rest)

              state =
                state
                |> Map.put(:rest_connects, state.rest_connects ++ [conn])
                |> put_in([:receipts, {:connect, cmd_id}], conn)

              {201, %{"data" => conn}, state}

            cached ->
              {200, %{"data" => cached}, state}
          end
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
           %{
             "errors" => %{
               "code" => "stale_connection",
               "detail" => "connection #{conn_id} is stale"
             }
           }, state}

        true ->
          route_authenticated(method, String.split(path, "/", trim: true), conn_id, body, state)
      end
    end

    # Upstream Samgita.Agents.open_session/3
    defp route_authenticated(
           "POST",
           ["api", "agent", "projects", project_id, "sessions"],
           conn_id,
           body,
           state
         ) do
      cmd_id = body["command_id"]
      external_id = body["external_id"]

      cond do
        not uuid?(cmd_id) ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "command_id must be a UUID"}},
           state}

        not is_binary(external_id) or external_id == "" or byte_size(external_id) > 256 ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "external_id required"}}, state}

        true ->
          case Map.get(state.receipts, {:open_session, cmd_id}) do
            nil ->
              ext_key = {project_id, external_id}

              if MapSet.member?(state.session_external_keys, ext_key) do
                {409, %{"errors" => %{"code" => "conflict", "detail" => "duplicate external_id"}},
                 state}
              else
                session_id = fake_uuid()

                session = %{
                  id: session_id,
                  project_id: project_id,
                  connection_id: conn_id,
                  external_id: external_id,
                  state: "open",
                  version: 1
                }

                data = %{
                  "id" => session_id,
                  "project_id" => project_id,
                  "agent_id" => "11111111-1111-4111-8111-111111111111",
                  "connection_id" => conn_id,
                  "external_id" => external_id,
                  "state" => "open",
                  "version" => 1
                }

                state =
                  state
                  |> put_in([:sessions, session_id], session)
                  |> Map.put(
                    :session_external_keys,
                    MapSet.put(state.session_external_keys, ext_key)
                  )
                  |> put_in([:receipts, {:open_session, cmd_id}], data)

                {201, %{"data" => data}, state}
              end

            cached ->
              {200, %{"data" => cached}, state}
          end
      end
    end

    # Upstream Samgita.Attempts.claim/4: UUID command_id, integer expected_version,
    # UUID session_id of an open ExecutionSession bound to the current connection.
    defp route_authenticated(
           "POST",
           ["api", "agent", "projects", project_id, "tasks", task_id, "claim"],
           conn_id,
           body,
           state
         ) do
      cmd_id = body["command_id"]
      session_id = body["session_id"]

      cond do
        not uuid?(cmd_id) ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "command_id must be a UUID"}},
           state}

        not is_integer(body["expected_version"]) ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "expected_version required"}},
           state}

        not uuid?(session_id) ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "session_id must be a UUID"}},
           state}

        true ->
          case Map.get(state.receipts, {:claim, cmd_id}) do
            nil ->
              case Map.get(state.sessions, session_id) do
                %{project_id: ^project_id, connection_id: ^conn_id, state: "open"} ->
                  attempt_id = fake_uuid()
                  proof = "lease-proof-#{attempt_id}"

                  attempt = %{
                    id: attempt_id,
                    project_id: project_id,
                    task_id: task_id,
                    session_id: session_id,
                    connection_id: conn_id,
                    version: 1,
                    proof: proof,
                    state: "leased",
                    lease_expired: false,
                    report_count: 0,
                    last_report: nil
                  }

                  data = %{
                    "id" => attempt_id,
                    "task_id" => task_id,
                    "session_id" => session_id,
                    "version" => 1,
                    "state" => "leased",
                    "lease_expires_at" => "2027-01-01T00:00:00Z"
                  }

                  state =
                    state
                    |> put_in([:attempts, attempt_id], attempt)
                    |> put_in([:claims, task_id], (state.claims[task_id] || 0) + 1)
                    |> put_in([:receipts, {:claim, cmd_id}], data)

                  {201, %{"data" => data}, state}

                _ ->
                  {422,
                   %{
                     "errors" => %{
                       "code" => "invalid",
                       "detail" => "session_id not open on current connection"
                     }
                   }, state}
              end

            cached ->
              {200, %{"data" => cached}, state}
          end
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
      semantic = Map.drop(body, ["command_id", "proof"])

      cond do
        not uuid?(cmd_id) ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "command_id must be a UUID"}},
           state}

        not is_integer(expected_version) ->
          {422, %{"errors" => %{"code" => "invalid", "detail" => "expected_version required"}},
           state}

        true ->
          case Map.get(state.attempts, attempt_id) do
            nil ->
              {404, %{"errors" => %{"code" => "not_found"}}, state}

            att ->
              case Map.get(state.receipts, {action, attempt_id, cmd_id}) do
                %{data: cached, semantic: ^semantic} ->
                  {200, %{"data" => cached}, state}

                %{data: _} ->
                  {409, %{"errors" => %{"code" => "conflict", "detail" => "command_id_reused"}},
                   state}

                nil ->
                  cond do
                    att.proof != proof ->
                      {403,
                       %{"errors" => %{"code" => "invalid_proof", "detail" => "proof mismatch"}},
                       state}

                    att.lease_expired ->
                      {409,
                       %{
                         "errors" => %{
                           "code" => "lease_expired",
                           "detail" => "attempt lease expired"
                         }
                       }, state}

                    action != "rebind" and att.connection_id != conn_id ->
                      {409,
                       %{
                         "errors" => %{
                           "code" => "stale_connection",
                           "detail" => "attempt bound to #{att.connection_id}"
                         }
                       }, state}

                    action == "rebind" and att.connection_id == conn_id ->
                      {409,
                       %{
                         "errors" => %{"code" => "conflict", "detail" => "already on connection"}
                       }, state}

                    att.version != expected_version ->
                      {409,
                       %{
                         "errors" => %{
                           "code" => "stale_version",
                           "detail" => "expected #{att.version}, got #{expected_version}"
                         }
                       }, state}

                    action == "start" and att.state != "leased" ->
                      {409,
                       %{"errors" => %{"code" => "invalid_transition", "detail" => "not leased"}},
                       state}

                    action == "report" and att.state != "running" ->
                      {409,
                       %{
                         "errors" => %{"code" => "invalid_transition", "detail" => "not running"}
                       }, state}

                    action == "report" and
                        (body["outcome"] not in ["succeeded", "failed"] or
                           not is_map(Map.get(body, "result", %{})) or
                           not is_boolean(body["effects_resolved"])) ->
                      {422,
                       %{
                         "errors" => %{
                           "code" => "invalid",
                           "detail" =>
                             "outcome string, result map, effects_resolved boolean required"
                         }
                       }, state}

                    true ->
                      apply_attempt_action(action, att, conn_id, cmd_id, body, semantic, state)
                  end
              end
          end
      end
    end

    defp route_authenticated(_method, _segments, _conn_id, _body, state) do
      {404, %{"errors" => %{"code" => "not_found"}}, state}
    end

    defp apply_attempt_action(action, att, conn_id, cmd_id, body, semantic, state) do
      next_version = att.version + 1

      {next_att, state} =
        case action do
          "start" ->
            {%{att | version: next_version, state: "running"}, state}

          "renew" ->
            {%{att | version: next_version, proof: "lease-proof-#{fake_uuid()}"}, state}

          "rebind" ->
            # Upstream Attempts.rebind also moves the ExecutionSession to the new connection.
            state =
              update_in(state.sessions[att.session_id], fn
                nil -> nil
                s -> %{s | connection_id: conn_id, version: s.version + 1}
              end)

            {%{
               att
               | version: next_version,
                 connection_id: conn_id,
                 proof: "lease-proof-#{fake_uuid()}"
             }, state}

          "report" ->
            {%{
               att
               | version: next_version,
                 state: body["outcome"],
                 report_count: att.report_count + 1,
                 last_report: body
             }, state}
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
        |> put_in([:receipts, {action, att.id, cmd_id}], %{data: data, semantic: semantic})

      if action == "report" do
        send(state.owner, {:platform_attempt_reported, att.id, body})
      end

      {200, %{"data" => data}, state}
    end

    defp uuid?(value) when is_binary(value),
      do:
        Regex.match?(~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i, value)

    defp uuid?(_), do: false

    defp fake_uuid do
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

        {:ok,
         %{
           "type" => "request",
           "method" => "connection/initialize",
           "id" => id,
           "correlation_id" => corr
         }} ->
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

      {status, resp} =
        GenServer.call(platform, {:http, conn.method, conn.request_path, conn.req_headers, body})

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
       %{
         platform: platform,
         ws_url: ws_url,
         base_url: base_url,
         rest_token: rest_token,
         repo: repo,
         store_dir: store_dir
       } do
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
    assert report_body["outcome"] == "succeeded"
    assert is_map(report_body["result"])
    assert report_body["result"]["status"] == "succeeded"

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

    wait_until!(fn ->
      SamgitaConnector.status(connector).attempts[attempt_id]["state"] == "completed_unreported"
    end)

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

    wait_until!(fn ->
      SamgitaConnector.status(connector).attempts[att1_id]["state"] == "completed_unreported"
    end)

    assert provider_calls() == 1

    # Attempt report with a stale connection ID -> rejected with 409 stale_connection
    assert {:error, {:stale_connection, _}} =
             SamgitaConnector.report_attempt(connector, att1_id, connection_id: "conn-stale-999")

    assert SamgitaConnector.status(connector).attempts[att1_id]["state"] == "completed_unreported"

    assert SamgitaConnector.status(connector).attempts[att1_id]["last_error"] ==
             "stale_connection"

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

    wait_until!(fn ->
      SamgitaConnector.status(connector).attempts[att3_id]["state"] == "completed_unreported"
    end)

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

  test "upstream contract: execution session is registered before claim and report carries string outcome with sibling result",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    {:ok, connector} = start_supervised({SamgitaConnector, name: nil, store_dir: store_dir})
    connect_ws!(connector, ws_url, base_url, repo)

    assert {:ok, attempt} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-contract",
               "task_id" => "task-contract",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "contract"
             })

    attempt_id = attempt["attempt_id"]
    assert_receive {:platform_attempt_reported, ^attempt_id, body}, 5_000
    assert body["outcome"] == "succeeded"
    assert is_boolean(body["effects_resolved"])
    assert %{"summary" => _, "status" => "succeeded", "reference" => _} = body["result"]

    snap = FakePlatformState.snapshot(platform)
    paths = Enum.map(snap.requests, & &1.path)
    session_idx = Enum.find_index(paths, &String.ends_with?(&1, "/sessions"))
    claim_idx = Enum.find_index(paths, &String.ends_with?(&1, "/claim"))
    assert session_idx < claim_idx
    assert Map.has_key?(snap.sessions, Enum.at(snap.requests, claim_idx).body["session_id"])
  end

  # A disposable Samgita project with one open task assigned to this worker.
  # The fixture file holds base_url, token, project_id, task_id and expected_version.
  # A successful run consumes that task. No remote account is used by default.
  unless System.get_env("SIGMA_SAMGITA_TEST_FIXTURE") do
    @tag skip: "requires a disposable Samgita management controller and assigned task"
  end

  test "real management controller accepts connect, session, claim, start, renew, rebind and report",
       %{repo: repo, store_dir: store_dir} do
    fixture =
      System.fetch_env!("SIGMA_SAMGITA_TEST_FIXTURE") |> File.read!() |> Formata.JSON.decode!()

    test_pid = self()
    Agent.update(:c4_provider_gate, fn _ -> {:block, test_pid} end)
    connector = start_supervised!({SamgitaConnector, name: nil, store_dir: store_dir})

    assert {:ok, _} =
             SamgitaConnector.configure(connector, %{
               "enabled" => true,
               "mode" => "rest_only",
               "base_url" => fixture["base_url"],
               "token" => fixture["token"],
               "default_repository" => repo,
               "lease_renew_interval_ms" => 0
             })

    assert {:ok, first} = SamgitaConnector.start_connector(connector)
    spec = Map.take(fixture, ~w(project_id task_id expected_version))

    assert {:ok, %{"state" => "running", "attempt_id" => id}} =
             SamgitaConnector.execute_task(connector, spec)

    assert_receive {:c4_provider_blocked, provider}, 5_000
    assert {:error, :outcome_not_terminal} = SamgitaConnector.report_attempt(connector, id)
    assert {:ok, _} = SamgitaConnector.renew_lease(connector, id)
    assert {:ok, _} = SamgitaConnector.stop_connector(connector)
    send(provider, :release)

    wait_until!(fn ->
      SamgitaConnector.status(connector).attempts[id]["state"] == "completed_unreported"
    end)

    assert {:ok, second} = SamgitaConnector.reconnect(connector)
    assert second.connection_id != first.connection_id

    assert %{"state" => "reported", "outcome" => %{"status" => "succeeded"}} =
             second.attempts[id]

    assert provider_calls() == 1
  end

  test "rest_only connect sends a UUID command_id",
       %{
         platform: platform,
         base_url: base_url,
         rest_token: rest_token,
         repo: repo,
         store_dir: store_dir
       } do
    {:ok, connector} = start_supervised({SamgitaConnector, name: nil, store_dir: store_dir})

    assert {:ok, _} =
             SamgitaConnector.configure(connector, %{
               "enabled" => true,
               "mode" => "rest_only",
               "base_url" => base_url,
               "token" => rest_token,
               "default_repository" => repo,
               "lease_renew_interval_ms" => 0
             })

    assert {:ok, %{status: :connected}} = SamgitaConnector.start_connector(connector)
    snap = FakePlatformState.snapshot(platform)
    connect_req = Enum.find(snap.requests, &(&1.path == "/api/agent/connect"))
    assert connect_req.body["command_id"] =~ ~r/\A[0-9a-f-]{36}\z/
  end

  test "outbound WebSocket supports project/event.report",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    {:ok, connector} = start_supervised({SamgitaConnector, name: nil, store_dir: store_dir})
    connect_ws!(connector, ws_url, base_url, repo)

    event = %{
      "schema_version" => "1.0",
      "event_id" => "evt-outbound-report-1",
      "delivery_attempt_id" => "deliv-out-1",
      "created_at" => "2026-12-07T09:00:00Z",
      "correlation_id" => "corr-out-1",
      "type" => "note.recorded",
      "payload" => %{"disposition" => "record_only", "summary" => "await report"}
    }

    push_request!(
      platform,
      "out-req-1",
      "project/event.receive",
      %{"event" => event},
      "out-cmd-1"
    )

    assert_receive {:platform_ws_reply,
                    %{"id" => "out-req-1", "result" => %{"acceptance" => "durable"}}},
                   5_000

    push_request!(platform, "out-req-2", "project/event.status", %{
      "event_id" => "evt-outbound-report-1"
    })

    assert_receive {:platform_ws_reply,
                    %{"id" => "out-req-2", "result" => %{"decision_id" => decision_id}}},
                   5_000

    push_request!(
      platform,
      "out-req-3",
      "project/event.report",
      %{
        "event_id" => "evt-outbound-report-1",
        "decision_id" => decision_id,
        "status" => "completed",
        "decision" => %{"action" => "external_handled"},
        "result" => %{"summary" => "handled"}
      },
      "out-cmd-3"
    )

    assert_receive {:platform_ws_reply,
                    %{"id" => "out-req-3", "result" => %{"report_status" => "recorded"}}},
                   5_000

    push_request!(platform, "out-req-4", "project/event.status", %{
      "event_id" => "evt-outbound-report-1"
    })

    assert_receive {:platform_ws_reply,
                    %{"id" => "out-req-4", "result" => %{"processing_status" => "completed"}}},
                   5_000
  end

  test "crash after durable inbox receipt and before claim recovers and claims exactly once",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    test_pid = self()

    {:ok, crashed} =
      GenServer.start(SamgitaConnector,
        store_dir: store_dir,
        after_event_persisted_hook: fn task_spec ->
          send(test_pid, {:crash_window, task_spec["claim_command_id"]})
          Process.exit(self(), :kill)
        end
      )

    ref = Process.monitor(crashed)
    connect_ws!(crashed, ws_url, base_url, repo)

    event = %{
      "schema_version" => "1.0",
      "event_id" => "evt-crash-window-1",
      "delivery_attempt_id" => "deliv-crash-1",
      "created_at" => "2026-12-07T09:00:00Z",
      "correlation_id" => "corr-crash-1",
      "type" => "task.assigned",
      "payload" => %{
        "project_id" => "proj-crash",
        "task_id" => "task-crash-1",
        "expected_version" => 1,
        "prompt" => "crash window"
      }
    }

    push_request!(
      platform,
      "crash-req-1",
      "project/event.receive",
      %{"event" => event},
      "crash-cmd-1"
    )

    assert_receive {:platform_ws_reply,
                    %{"id" => "crash-req-1", "result" => %{"acceptance" => "durable"}}},
                   5_000

    assert_receive {:crash_window, original_claim_cmd}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^crashed, :killed}, 5_000

    assert FakePlatformState.snapshot(platform).claims["task-crash-1"] == nil
    assert provider_calls() == 0
    EventInbox.reload()

    assert {:ok,
            %{
              "claim_command_id" => ^original_claim_cmd,
              "repository" => ^repo,
              "prompt" => "crash window"
            }} =
             EventInbox.pending_dispatch(EventInbox, "evt-crash-window-1")

    {:ok, recovered} =
      start_supervised({SamgitaConnector, name: nil, store_dir: store_dir}, id: :recovered_conn)

    assert {:ok, _} =
             SamgitaConnector.configure(recovered, %{
               "default_repository" => Path.join(repo, "different")
             })

    assert {:ok, %{status: :connected}} = SamgitaConnector.start_connector(recovered)
    assert_receive {:platform_attempt_reported, attempt_id, %{"outcome" => "succeeded"}}, 5_000

    {:ok, retry_event} = Event.retry(event, "deliv-crash-2")

    push_request!(
      platform,
      "crash-req-2",
      "project/event.receive",
      %{"event" => retry_event},
      "crash-cmd-2"
    )

    assert_receive {:platform_ws_reply, %{"id" => "crash-req-2"}}, 5_000
    Process.sleep(150)

    snap = FakePlatformState.snapshot(platform)
    attempt = SamgitaConnector.status(recovered).attempts[attempt_id]
    assert attempt["repository"] == repo

    {:ok, path} =
      Sigma.Session.SessionFiles.jsonl_path(attempt["sessions_dir"], attempt["session_id"])

    assert {:ok, entries} = Sigma.Session.Storage.JsonlFile.read(path)

    assert Enum.any?(entries, fn entry ->
             message = entry["message"] || %{}

             message["role"] == "user" and
               (message["content"] == "crash window" or
                  message["content"] == [%{"type" => "text", "text" => "crash window"}])
           end)

    assert snap.claims["task-crash-1"] == 1
    assert snap.attempts[attempt_id].report_count == 1
    assert provider_calls() == 1

    claim_req = Enum.find(snap.requests, &String.ends_with?(&1.path, "/task-crash-1/claim"))
    assert claim_req.body["command_id"] == original_claim_cmd
  end

  test "v0.8.0 managed decisions reconcile a known attempt and leave unknown claims pending on redelivery",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    test_pid = self()
    Agent.update(:c4_provider_gate, fn _ -> {:block, test_pid} end)
    connector = start_supervised!({SamgitaConnector, name: nil, store_dir: store_dir})
    connect_ws!(connector, ws_url, base_url, repo)

    for id <- ["unknown", "known"] do
      event = legacy_event(id)

      assert {:ok, _, _} =
               EventInbox.receive_event(EventInbox, event,
                 disposition_fn: fn e ->
                   {"record_only", "dispatched_via_management_connector",
                    Map.take(e["payload"], ~w(project_id task_id))}
                 end
               )
    end

    spec = Map.put(legacy_event("known")["payload"], "event_id", "known")
    assert {:ok, %{"attempt_id" => attempt_id}} = SamgitaConnector.execute_task(connector, spec)
    assert_receive {:c4_provider_blocked, provider_pid}
    assert {:ok, _} = SamgitaConnector.stop_connector(connector)
    send(provider_pid, :release)

    wait_until!(fn ->
      SamgitaConnector.status(connector).attempts[attempt_id]["state"] == "completed_unreported"
    end)

    EventInbox.reload()
    assert {:ok, _} = SamgitaConnector.reconnect(connector)
    assert_receive {:platform_attempt_reported, ^attempt_id, %{"outcome" => "succeeded"}}, 5_000

    assert {:ok, %{"processing_status" => "completed"}} =
             EventInbox.event_status(EventInbox, "known")

    {:ok, retry} = Event.retry(legacy_event("unknown"), "another-delivery")

    push_request!(
      platform,
      "redeliver",
      "project/event.receive",
      %{"event" => retry},
      "another-command"
    )

    assert_receive {:platform_ws_reply, %{"id" => "redeliver"}}, 5_000
    push_request!(platform, "old-status", "project/event.status", %{"event_id" => "unknown"})

    assert_receive {:platform_ws_reply,
                    %{
                      "id" => "old-status",
                      "result" => %{
                        "processing_status" => "pending",
                        "decision" => %{
                          "dispatch_state" => "pending_reconciliation",
                          "reconciliation_reason" => "missing_claim_command_id"
                        }
                      }
                    }},
                   5_000

    assert FakePlatformState.snapshot(platform).claims == %{"known" => 1}
    assert provider_calls() == 1
  end

  test "a managed task received without a repository does not borrow a later default",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    connector = start_supervised!({SamgitaConnector, name: nil, store_dir: store_dir})
    connect_ws!(connector, ws_url, base_url, nil)
    event = legacy_event("no-repository")
    push_request!(platform, "receive", "project/event.receive", %{"event" => event}, "command")
    assert_receive {:platform_ws_reply, %{"id" => "receive"}}, 5_000
    assert {:ok, _} = SamgitaConnector.configure(connector, %{"default_repository" => repo})
    EventInbox.reload()
    assert {:ok, _} = SamgitaConnector.reconnect(connector)

    push_request!(platform, "no-target", "project/event.status", %{
      "event_id" => event["event_id"]
    })

    assert_receive {:platform_ws_reply,
                    %{
                      "id" => "no-target",
                      "result" => %{
                        "decision" => %{
                          "reconciliation_reason" => "missing_repository_at_receipt"
                        }
                      }
                    }},
                   5_000

    assert FakePlatformState.snapshot(platform).claims == %{}
    assert provider_calls() == 0
  end

  defp legacy_event(id) do
    %{
      "schema_version" => "1.0",
      "event_id" => id,
      "delivery_attempt_id" => "delivery-" <> id,
      "created_at" => "2026-12-07T09:00:00Z",
      "correlation_id" => "corr-" <> id,
      "type" => "task.assigned",
      "payload" => %{"project_id" => "old", "task_id" => id, "expected_version" => 1}
    }
  end

  test "report_attempt while the turn is still running does not fabricate success",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    test_pid = self()
    Agent.update(:c4_provider_gate, fn _ -> {:block, test_pid} end)
    {:ok, connector} = start_supervised({SamgitaConnector, name: nil, store_dir: store_dir})
    connect_ws!(connector, ws_url, base_url, repo)

    assert {:ok, attempt} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-long",
               "task_id" => "task-long",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "long"
             })

    attempt_id = attempt["attempt_id"]
    assert_receive {:c4_provider_blocked, provider_pid}, 5_000

    assert {:error, :outcome_not_terminal} =
             SamgitaConnector.report_attempt(connector, attempt_id)

    assert SamgitaConnector.status(connector).attempts[attempt_id]["state"] == "running"

    refute Enum.any?(
             FakePlatformState.snapshot(platform).requests,
             &String.ends_with?(&1.path, "/report")
           )

    send(provider_pid, :release)
    assert_receive {:platform_attempt_reported, ^attempt_id, %{"outcome" => "succeeded"}}, 5_000
  end

  test "an assistant stop is only a summary until the journal records this turn's terminal fact",
       %{repo: repo} do
    alias Sigma.Web.SamgitaHost.TurnOutcome
    session = "session-outcome"
    {:ok, path} = Sigma.Session.SessionFiles.jsonl_path(repo, session)
    append = fn entry -> File.write!(path, Formata.JSON.encode!(entry) <> "\n", [:append]) end

    append.(%{
      "type" => "message",
      "message" => %{
        "metadata" => %{"turn_id" => "own-turn"},
        "role" => "assistant",
        "stop_reason" => "stop",
        "content" => [%{"type" => "text", "text" => "provider summary"}]
      }
    })

    append.(%{
      "type" => "metrics",
      "fact" => "turn_finished",
      "data" => %{"turn_id" => "other-turn", "status" => "completed"}
    })

    assert TurnOutcome.read(repo, session, "own-turn") == :running

    append.(%{
      "type" => "metrics",
      "fact" => "turn_finished",
      "data" => %{"turn_id" => "own-turn", "status" => "failed"}
    })

    assert {:failed, _} = TurnOutcome.read(repo, session, "own-turn")
  end

  test "persistence write failures are returned and do not advance state",
       %{platform: platform, ws_url: ws_url, base_url: base_url, repo: repo, store_dir: store_dir} do
    {:ok, connector} = start_supervised({SamgitaConnector, name: nil, store_dir: store_dir})
    connect_ws!(connector, ws_url, base_url, repo)

    leases_path = Path.join(store_dir, "leases.json")
    File.rm_rf!(leases_path)
    File.mkdir_p!(leases_path)

    assert {:error, {:persistence_failed, _}} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-persist",
               "task_id" => "task-lease-fail",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "x"
             })

    assert SamgitaConnector.status(connector).attempts == %{}
    assert provider_calls() == 0

    refute Enum.any?(
             FakePlatformState.snapshot(platform).requests,
             &String.ends_with?(&1.path, "/start")
           )

    File.rm_rf!(leases_path)

    assert {:ok, att} =
             SamgitaConnector.execute_task(connector, %{
               "project_id" => "proj-persist",
               "task_id" => "task-report-fail",
               "expected_version" => 1,
               "repository" => repo,
               "prompt" => "y",
               "auto_report" => false
             })

    att_id = att["attempt_id"]

    wait_until!(fn ->
      SamgitaConnector.status(connector).attempts[att_id]["state"] == "completed_unreported"
    end)

    attempts_path = Path.join(store_dir, "attempts.json")
    File.rm_rf!(attempts_path)
    File.mkdir_p!(attempts_path)

    assert {:error, {:persistence_failed, _}} = SamgitaConnector.report_attempt(connector, att_id)
    assert SamgitaConnector.status(connector).attempts[att_id]["state"] == "completed_unreported"

    refute Enum.any?(
             FakePlatformState.snapshot(platform).requests,
             &String.ends_with?(&1.path, "/report")
           )

    File.rm_rf!(attempts_path)
  end

  defp connect_ws!(connector, ws_url, base_url, repo) do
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

    assert {:ok, %{status: :connected}} = SamgitaConnector.start_connector(connector)
  end

  defp push_request!(platform, id, method, params, command_id \\ nil) do
    frame =
      %{
        "schema_version" => "1.0",
        "type" => "request",
        "id" => id,
        "correlation_id" => "corr-" <> id,
        "method" => method,
        "params" => params
      }
      |> then(&if(command_id, do: Map.put(&1, "command_id", command_id), else: &1))

    :ok = FakePlatformState.push_ws_frame(platform, frame)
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
