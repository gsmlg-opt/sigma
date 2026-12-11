defmodule Sigma.Web.SamgitaHost.CiClientLoopbackTest do
  @moduledoc """
  Real loopback tests for `scripts/sigma-ci-run` against `/app-server`:
  - `thread/start` and `thread/resume`
  - JSONL stdout / stderr separation
  - Distinct exit codes: 0 (completed), 1 (failed), 2 (interrupted), 3 (unknown)
  - Mid-turn disconnect & reconnect via `stream/resume` without starting a second turn
  - `replay_gap` reconciliation via `thread/read` returning `unknown` (exit 3)
  - Correlation filter ignoring unrelated `thread_id` / `turn_id` `turn/completed`
  """
  use ExUnit.Case, async: false

  alias Sigma.Session.{ConfigManager, Log, RepoManager}
  alias Sigma.Web.SamgitaHost.{Commands, ThreadId}
  alias SamgitaProtocolWebSocket.Client

  @test_name :sigma_ci_client_loopback_test
  @script Path.expand("../../../../../scripts/sigma-ci-run", __DIR__)

  defmodule CountingCompletedProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(_params) do
      send(:sigma_ci_client_loopback_test, :provider_invoked)

      msg = %{
        role: :assistant,
        content: [%{type: :text, text: "ci-ok-response"}],
        model: "mock-model",
        provider: "mock-provider",
        api: "mock-api",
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
        {:start, %{msg | content: []}},
        {:text_delta, 0, "ci-ok-response", msg},
        {:done, :stop, msg}
      ]
    end
  end

  defmodule FailingProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(_params) do
      send(:sigma_ci_client_loopback_test, :provider_invoked)
      [{:provider_error, Sigma.Ai.ProviderError.from_reason({:http_error, 500, "provider boom"})}]
    end
  end

  defmodule GatedProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      cancellation_ref = Keyword.fetch!(params.options, :cancellation_ref)
      send(:sigma_ci_client_loopback_test, {:provider_invoked, self()})

      receive do
        :release ->
          msg = %{
            role: :assistant,
            content: [%{type: :text, text: "after-reconnect"}],
            model: "mock-model",
            provider: "mock-provider",
            api: "mock-api",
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
            {:start, %{msg | content: []}},
            {:text_delta, 0, "after-reconnect", msg},
            {:done, :stop, msg}
          ]

        {:cancel, ^cancellation_ref} ->
          [{:provider_error, Sigma.Ai.ProviderError.from_reason(:cancelled)}]
      end
    end
  end

  defmodule FakePeerWS do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(agent) do
      {:ok, %{agent: agent}}
    end

    @impl true
    def handle_in({text, [opcode: :text]}, state) do
      msg = Formata.JSON.decode!(text)
      method = msg["method"]
      id = msg["id"]
      corr = msg["correlation_id"]

      action =
        Agent.get_and_update(state.agent, fn peer ->
          peer = %{peer | requests: peer.requests ++ [msg]}

          case {peer.scenario, method} do
            {_, "connection/initialize"} ->
              {{:reply,
                %{
                  "schema_version" => "1.0",
                  "type" => "response",
                  "id" => id,
                  "correlation_id" => corr,
                  "result" => %{
                    "version" => "1.0",
                    "capabilities" => ["sessions.v1", "streaming.v1"],
                    "connection_id" => "peer-conn-#{length(peer.requests)}"
                  }
                }}, peer}

            {_, "thread/start"} ->
              {{:reply,
                %{
                  "schema_version" => "1.0",
                  "type" => "response",
                  "id" => id,
                  "correlation_id" => corr,
                  "result" => %{
                    "thread_id" => "th-peer-1",
                    "thread" => %{"message_count" => 0, "active_stream" => nil}
                  }
                }}, peer}

            {_, "turn/start"} ->
              count = peer.turn_starts + 1
              peer = %{peer | turn_starts: count}

              if count == 1 do
                # Simulate losing the turn/start reply on the wire before client receives it.
                {:drop, peer}
              else
                {{:reply,
                  %{
                    "schema_version" => "1.0",
                    "type" => "response",
                    "id" => id,
                    "correlation_id" => corr,
                    "result" => %{
                      "thread_id" => "th-peer-1",
                      "turn_id" => "turn-duplicate-#{count}",
                      "status" => "running"
                    }
                  }}, peer}
              end

            {:other_client_active_stream, m} when m in ["thread/resume", "thread/read"] ->
              # Another client's turn is active with NO proof linking it to this client's command_id.
              start = Enum.find(peer.requests, &(&1["method"] == "turn/start"))

              {{:reply,
                %{
                  "schema_version" => "1.0",
                  "type" => "response",
                  "id" => id,
                  "correlation_id" => corr,
                  "result" => %{
                    "thread_id" => "th-peer-1",
                    "thread" => %{
                      "message_count" => 2,
                      "active_stream" => %{"stream_id" => "other-client-turn", "cursor" => 1},
                      "command_turns" => %{
                        start["command_id"] => %{
                          "turn_id" => "other-client-turn",
                          "input_digest" =>
                            Commands.input_digest([%{"text" => "a different job"}])
                        }
                      }
                    }
                  }
                }}, peer}

            {:other_client_active_stream, "stream/resume"} ->
              # If the client erroneously adopts other-client-turn, completing it here would exit 0!
              {{:reply,
                %{
                  "schema_version" => "1.0",
                  "type" => "response",
                  "id" => id,
                  "correlation_id" => corr,
                  "result" => %{
                    "stream_id" => "other-client-turn",
                    "cursor" => 1,
                    "events" => [
                      %{
                        "schema_version" => "1.0",
                        "type" => "notification",
                        "correlation_id" => corr,
                        "method" => "turn/completed",
                        "stream_id" => "other-client-turn",
                        "cursor" => 1,
                        "params" => %{
                          "thread_id" => "th-peer-1",
                          "turn_id" => "other-client-turn",
                          "status" => "completed"
                        }
                      }
                    ]
                  }
                }}, peer}

            {:forgotten_receipt, m} when m in ["thread/resume", "thread/read"] ->
              # Server restarted or evicted the command receipt: no active_stream, message_count unchanged, no command_turns.
              {{:reply,
                %{
                  "schema_version" => "1.0",
                  "type" => "response",
                  "id" => id,
                  "correlation_id" => corr,
                  "result" => %{
                    "thread_id" => "th-peer-1",
                    "thread" => %{
                      "message_count" => 0,
                      "active_stream" => nil
                    }
                  }
                }}, peer}

            _ ->
              {{:reply,
                %{
                  "schema_version" => "1.0",
                  "type" => "response",
                  "id" => id,
                  "correlation_id" => corr,
                  "error" => %{"code" => "unsupported_method", "message" => "unexpected"}
                }}, peer}
          end
        end)

      case action do
        {:reply, reply} -> {:push, {:text, Formata.JSON.encode!(reply)}, state}
        :drop -> {:stop, :normal, {1012, "dropped_turn_start_reply"}, state}
      end
    end

    def handle_in(_frame, state), do: {:ok, state}

    @impl true
    def handle_info(_msg, state), do: {:ok, state}

    @impl true
    def terminate(_reason, _state), do: :ok
  end

  defmodule FakePeerPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(%Plug.Conn{request_path: "/fake-app-server"} = conn, _opts) do
      agent = Application.fetch_env!(:sigma_web, :ci_client_fake_peer)
      WebSockAdapter.upgrade(conn, FakePeerWS, agent, compress: false) |> halt()
    end

    def call(conn, _opts), do: conn
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :sigma_web

    plug(FakePeerPlug)
    plug(Sigma.Web.SamgitaHost.EndpointPlug)
    plug(:respond)

    defp respond(conn, _options), do: Plug.Conn.send_resp(conn, 404, "not found")
  end

  defmodule DropProxy do
    @moduledoc false
    def start(target_port, owner) do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, {_ip, listen_port}} = :inet.sockname(listen)
      pid = spawn_link(fn -> accept_loop(listen, target_port, owner, 1) end)
      {pid, listen, listen_port}
    end

    def stop(pid, listen) do
      Process.exit(pid, :normal)
      :gen_tcp.close(listen)
    end

    defp accept_loop(listen, target_port, owner, conn_num) do
      case :gen_tcp.accept(listen) do
        {:ok, client_sock} ->
          {:ok, server_sock} =
            :gen_tcp.connect({127, 0, 0, 1}, target_port, [:binary, active: false])

          bridge =
            spawn(fn ->
              send(owner, {:proxy_connected, conn_num, self()})
              relay(client_sock, server_sock)
            end)

          :ok = :gen_tcp.controlling_process(client_sock, bridge)
          :ok = :gen_tcp.controlling_process(server_sock, bridge)
          send(bridge, :start)
          accept_loop(listen, target_port, owner, conn_num + 1)

        {:error, _} ->
          :ok
      end
    end

    defp relay(client_sock, server_sock) do
      receive do
        :start -> :ok
      end

      :inet.setopts(client_sock, active: true)
      :inet.setopts(server_sock, active: true)
      relay_loop(client_sock, server_sock)
    end

    defp relay_loop(client_sock, server_sock, drop_pattern \\ nil) do
      receive do
        :drop ->
          :gen_tcp.close(client_sock)
          :gen_tcp.close(server_sock)

        {:drop_on_server_match, pattern} ->
          relay_loop(client_sock, server_sock, pattern)

        {:tcp, ^client_sock, data} ->
          :gen_tcp.send(server_sock, data)
          relay_loop(client_sock, server_sock, drop_pattern)

        {:tcp, ^server_sock, data} ->
          if is_binary(drop_pattern) and String.contains?(data, drop_pattern) do
            :gen_tcp.close(client_sock)
            :gen_tcp.close(server_sock)
          else
            :gen_tcp.send(client_sock, data)
            relay_loop(client_sock, server_sock, drop_pattern)
          end

        {:tcp_closed, _} ->
          :gen_tcp.close(client_sock)
          :gen_tcp.close(server_sock)

        {:tcp_error, _, _} ->
          :gen_tcp.close(client_sock)
          :gen_tcp.close(server_sock)
      end
    end
  end

  setup context do
    {tmp_dir, 0} = System.cmd("/bin/pwd", ["-P"], cd: System.tmp_dir!())

    root =
      Path.join(String.trim(tmp_dir), "sigma-ci-client-#{System.unique_integer([:positive])}")

    repo = Path.join(root, "repo")
    agent_dir = Path.join(root, "agent")
    File.mkdir_p!(repo)
    File.mkdir_p!(agent_dir)

    previous_agent_dir = Application.get_env(:sigma_session, :agent_dir)
    previous_protocol_token = Application.get_env(:sigma_web, :protocol_token)
    previous_session_opts = Application.get_env(:sigma_web, :protocol_session_opts)
    token = String.duplicate("c", 32)

    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_web, :protocol_token, token)

    Application.put_env(:sigma_web, :protocol_session_opts,
      model: %{id: "mock-model", api: "mock", provider: "mock"},
      provider: context[:provider] || CountingCompletedProvider
    )

    File.write!(
      Path.join(agent_dir, "settings.json"),
      Formata.JSON.encode!(%{"defaultProvider" => "mock", "defaultModel" => "mock-model"})
    )

    File.write!(
      Path.join(agent_dir, "models.json"),
      Formata.JSON.encode!(%{
        "providers" => %{
          "mock" => %{"name" => "Mock", "api" => "mock", "models" => [%{"id" => "mock-model"}]}
        }
      })
    )

    {:ok, _repo} = RepoManager.add_repo(repo, name: "CI Client Repo")
    sessions_dir = ConfigManager.ensure_sessions_dir(repo)
    Process.register(self(), @test_name)

    on_exit(fn ->
      stop_repository(repo)
      restore_env(:sigma_session, :agent_dir, previous_agent_dir)
      restore_env(:sigma_web, :protocol_token, previous_protocol_token)
      restore_env(:sigma_web, :protocol_session_opts, previous_session_opts)
      File.rm_rf!(root)
    end)

    config = Application.fetch_env!(:sigma_web, Sigma.Web.Endpoint)
    http = config |> Keyword.fetch!(:http) |> Keyword.merge(ip: {127, 0, 0, 1}, port: 0)
    start_supervised!({Phoenix.PubSub, name: __MODULE__.PubSub})

    start_supervised!(
      {Endpoint,
       Keyword.merge(config,
         http: http,
         server: true,
         pubsub_server: __MODULE__.PubSub,
         check_origin: false,
         code_reloader: false,
         watchers: []
       )}
    )

    {:ok, {_ip, port}} = Endpoint.server_info(:http)

    {:ok,
     repo: Path.expand(repo),
     sessions_dir: sessions_dir,
     port: port,
     url: "ws://127.0.0.1:#{port}/app-server",
     token: token}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)

  defp stop_repository(repo) do
    case Sigma.Agent.Runtime.lookup(repo, :supervisor) do
      supervisor when is_pid(supervisor) ->
        DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, supervisor)

      nil ->
        :ok
    end
  end

  defp latest_session_id!(sessions_dir) do
    {:ok, [%{session_id: sid} | _]} = Log.list_session_summaries(sessions_dir)
    sid
  end

  defp run_ci_script(args, env \\ []) do
    out_file = Path.join(System.tmp_dir!(), "ci_out_#{System.unique_integer([:positive])}.jsonl")
    err_file = Path.join(System.tmp_dir!(), "ci_err_#{System.unique_integer([:positive])}.log")

    cmd =
      Enum.map_join([@script | args], " ", &shell_escape/1) <>
        " >#{shell_escape(out_file)} 2>#{shell_escape(err_file)}"

    {_out, code} = System.cmd("sh", ["-c", cmd], env: env)
    stdout = File.read!(out_file)
    stderr = File.read!(err_file)
    File.rm(out_file)
    File.rm(err_file)

    records =
      stdout
      |> String.split("\n", trim: true)
      |> Enum.map(&Formata.JSON.decode!/1)

    {code, records, stderr}
  end

  defp shell_escape(arg), do: "'" <> String.replace(arg, "'", "'\\''") <> "'"

  test "thread/start and thread/resume complete with exit 0 and clean JSONL stdout", ctx do
    {code, records, _stderr} =
      run_ci_script(
        [
          "--url",
          ctx.url,
          "--repository",
          ctx.repo,
          "--title",
          "CI Build",
          "--prompt",
          "Run checks"
        ],
        [{"SIGMA_PROTOCOL_TOKEN", ctx.token}]
      )

    assert code == 0
    assert_received :provider_invoked
    refute_received :provider_invoked

    assert Enum.any?(records, &(&1["type"] == "connected"))

    assert %{"action" => "started", "thread_id" => thread_id} =
             Enum.find(records, &(&1["type"] == "thread_ready"))

    assert %{"turn_id" => turn_id} = Enum.find(records, &(&1["type"] == "turn_started"))

    assert Enum.any?(
             records,
             &(&1["type"] == "notification" and &1["method"] == "item/delta" and
                 get_in(&1, ["params", "delta"]) == "ci-ok-response")
           )

    result = List.last(records)
    assert result["type"] == "result"
    assert result["outcome"] == "completed"
    assert result["exit_code"] == 0
    assert result["thread_id"] == thread_id
    assert result["turn_id"] == turn_id

    # Second run resumes the exact same thread
    {code2, records2, _stderr2} =
      run_ci_script([
        "--url",
        ctx.url,
        "--token",
        ctx.token,
        "--thread-id",
        thread_id,
        "--prompt",
        "Follow-up check"
      ])

    assert code2 == 0
    assert_received :provider_invoked

    assert %{"action" => "resumed", "thread_id" => ^thread_id} =
             Enum.find(records2, &(&1["type"] == "thread_ready"))

    assert List.last(records2)["outcome"] == "completed"
  end

  @tag provider: FailingProvider
  test "failed turn exits 1 with distinguishable failed JSONL result", ctx do
    {code, records, _stderr} =
      run_ci_script([
        "--url",
        ctx.url,
        "--token",
        ctx.token,
        "--repository",
        ctx.repo,
        "--prompt",
        "Trigger provider failure"
      ])

    assert code == 1
    assert_received :provider_invoked
    result = List.last(records)
    assert result["type"] == "result"
    assert result["outcome"] == "failed"
    assert result["exit_code"] == 1
  end

  @tag provider: GatedProvider
  test "interrupted turn exits 2 with distinguishable interrupted JSONL result", ctx do
    task =
      Task.async(fn ->
        run_ci_script([
          "--url",
          ctx.url,
          "--token",
          ctx.token,
          "--repository",
          ctx.repo,
          "--prompt",
          "Long task to interrupt"
        ])
      end)

    assert_receive {:provider_invoked, _provider_pid}, 5_000

    # Interrupt the running session via a second /app-server client
    session_id = latest_session_id!(ctx.sessions_dir)
    thread_id = ThreadId.encode(ctx.repo, session_id)

    {:ok, ctrl} =
      Client.connect(ctx.url,
        token: ctx.token,
        capabilities: ["sessions.v1", "streaming.v1", "cancellation.v1"]
      )

    {:ok, _} =
      Client.request(ctrl, "connection/initialize", %{
        "versions" => ["1.0"],
        "capabilities" => ["sessions.v1", "streaming.v1", "cancellation.v1"]
      })

    {:ok, %{"thread" => %{"turn" => %{"turnId" => turn_id}}}} =
      Client.request(ctrl, "thread/read", %{"thread_id" => thread_id})

    {:ok, _} =
      Client.request(
        ctrl,
        "turn/interrupt",
        %{"thread_id" => thread_id, "turn_id" => turn_id},
        command_id: "cmd-ci-interrupt"
      )

    {code, records, _stderr} = Task.await(task, 10_000)
    Client.close(ctrl)

    assert code == 2
    result = List.last(records)
    assert result["type"] == "result"
    assert result["outcome"] == "interrupted"
    assert result["exit_code"] == 2
  end

  @tag provider: GatedProvider
  test "mid-turn disconnect reconnects via stream/resume without starting a second turn", ctx do
    {proxy_pid, listen, proxy_port} = DropProxy.start(ctx.port, self())
    on_exit(fn -> DropProxy.stop(proxy_pid, listen) end)

    task =
      Task.async(fn ->
        run_ci_script([
          "--url",
          "ws://127.0.0.1:#{proxy_port}/app-server",
          "--token",
          ctx.token,
          "--repository",
          ctx.repo,
          "--command-id",
          "ci-reconnect-stable",
          "--reconnect-delay",
          "0.05",
          "--prompt",
          "Survive disconnect"
        ])
      end)

    assert_receive {:proxy_connected, 1, bridge1}, 5_000
    assert_receive {:provider_invoked, provider_pid}, 5_000

    # Wait briefly so turn_started + initial notifications flow, then drop TCP connection #1
    Process.sleep(80)
    send(bridge1, :drop)

    # Wait for client to reconnect on connection #2, then release the single provider turn
    assert_receive {:proxy_connected, 2, _bridge2}, 5_000
    Process.sleep(80)
    send(provider_pid, :release)

    {code, records, stderr} = Task.await(task, 10_000)

    assert code == 0
    assert stderr =~ "Reconnecting"
    # Provider must have been invoked ONLY ONCE (no duplicate turn!)
    refute_receive {:provider_invoked, _}, 200

    assert Enum.any?(records, &(&1["type"] == "reconnected"))

    cursors =
      records
      |> Enum.filter(&(&1["type"] == "notification" and is_integer(&1["cursor"])))
      |> Enum.map(& &1["cursor"])

    assert cursors == Enum.uniq(cursors)
    assert cursors == Enum.sort(cursors)

    result = List.last(records)
    assert result["outcome"] == "completed"
    assert result["exit_code"] == 0
    assert result["command_id"] == "ci-reconnect-stable-turn"
  end

  @tag provider: GatedProvider
  test "replay_gap after disconnect inspects session via thread/read and exits 3 (unknown) without second turn",
       ctx do
    {proxy_pid, listen, proxy_port} = DropProxy.start(ctx.port, self())
    on_exit(fn -> DropProxy.stop(proxy_pid, listen) end)

    task =
      Task.async(fn ->
        run_ci_script([
          "--url",
          "ws://127.0.0.1:#{proxy_port}/app-server",
          "--token",
          ctx.token,
          "--repository",
          ctx.repo,
          "--command-id",
          "ci-replay-gap",
          "--reconnect-delay",
          "0.15",
          "--prompt",
          "Lose replay buffer"
        ])
      end)

    assert_receive {:proxy_connected, 1, bridge1}, 5_000
    assert_receive {:provider_invoked, provider_pid}, 5_000

    session_id = latest_session_id!(ctx.sessions_dir)
    thread_id = ThreadId.encode(ctx.repo, session_id)

    Process.sleep(80)

    # Drop client connection #1, complete the turn, and kill ThreadStream to simulate server restart replay loss
    send(bridge1, :drop)
    send(provider_pid, :release)
    Process.sleep(100)

    for {stream_pid, _} <- Registry.lookup(Sigma.Web.SamgitaHost.Registry, thread_id) do
      Process.exit(stream_pid, :kill)
      Process.sleep(50)
    end

    {code, records, stderr} = Task.await(task, 10_000)

    assert code == 3
    assert stderr =~ "replay_gap"
    # Provider must NOT have been invoked a second time
    refute_receive {:provider_invoked, _}, 200

    result = List.last(records)
    assert result["type"] == "result"
    assert result["outcome"] == "unknown"
    assert result["exit_code"] == 3
    assert result["reason"] == "replay_gap"
    assert is_map(result["thread_snapshot"])
  end

  test "ignores turn/completed notifications for other thread_id or turn_id" do
    py = """
    import importlib.util, importlib.machinery
    loader = importlib.machinery.SourceFileLoader("sigma_ci_run", #{inspect(@script)})
    spec = importlib.util.spec_from_loader("sigma_ci_run", loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)

    other_thread = {"method": "turn/completed", "stream_id": "t1", "cursor": 5, "params": {"thread_id": "other", "turn_id": "t1", "status": "completed"}}
    other_turn = {"method": "turn/completed", "stream_id": "t2", "cursor": 5, "params": {"thread_id": "th1", "turn_id": "t2", "status": "completed"}}
    matching = {"method": "turn/completed", "stream_id": "t1", "cursor": 6, "params": {"thread_id": "th1", "turn_id": "t1", "status": "completed"}}

    assert mod.is_matching_turn_completed(other_thread, "th1", "t1") is None
    assert mod.is_matching_turn_completed(other_turn, "th1", "t1") is None
    assert mod.is_matching_turn_completed(matching, "th1", "t1") == "completed"
    print("OK")
    """

    {out, 0} = System.cmd("python3", ["-B", "-c", py])
    assert String.trim(out) == "OK"
  end

  test "lost turn/start reply refuses to adopt another client's unproven active_stream and exits 3",
       ctx do
    {:ok, peer} =
      Agent.start_link(fn ->
        %{scenario: :other_client_active_stream, requests: [], turn_starts: 0}
      end)

    Application.put_env(:sigma_web, :ci_client_fake_peer, peer)
    on_exit(fn -> Application.delete_env(:sigma_web, :ci_client_fake_peer) end)

    {code, records, stderr} =
      run_ci_script([
        "--url",
        "ws://127.0.0.1:#{ctx.port}/fake-app-server",
        "--token",
        ctx.token,
        "--repository",
        ctx.repo,
        "--command-id",
        "ci-other-client-turn",
        "--reconnect-delay",
        "0.05",
        "--prompt",
        "Wait for my own turn"
      ])

    assert code == 3, "expected 3, got #{code}, stderr=#{stderr}, records=#{inspect(records)}"
    assert stderr =~ "active_stream_ownership_unproven"

    result = List.last(records)
    assert result["type"] == "result"
    assert result["outcome"] == "unknown"
    assert result["exit_code"] == 3
    assert result["turn_id"] == nil
    assert result["reason"] == "active_stream_ownership_unproven"

    state = Agent.get(peer, & &1)
    assert state.turn_starts == 1
    refute Enum.any?(state.requests, &(&1["method"] == "stream/resume"))
  end

  test "lost turn/start reply with forgotten server receipt never sends a second turn/start and exits 3",
       ctx do
    {:ok, peer} =
      Agent.start_link(fn ->
        %{scenario: :forgotten_receipt, requests: [], turn_starts: 0}
      end)

    Application.put_env(:sigma_web, :ci_client_fake_peer, peer)
    on_exit(fn -> Application.delete_env(:sigma_web, :ci_client_fake_peer) end)

    {code, records, stderr} =
      run_ci_script([
        "--url",
        "ws://127.0.0.1:#{ctx.port}/fake-app-server",
        "--token",
        ctx.token,
        "--repository",
        ctx.repo,
        "--command-id",
        "ci-forgotten-receipt",
        "--reconnect-delay",
        "0.05",
        "--prompt",
        "Do not run twice"
      ])

    assert code == 3, "expected 3, got #{code}, stderr=#{stderr}, records=#{inspect(records)}"
    assert stderr =~ "turn_reply_lost_unproven"

    result = List.last(records)
    assert result["type"] == "result"
    assert result["outcome"] == "unknown"
    assert result["exit_code"] == 3
    assert result["turn_id"] == nil
    assert result["reason"] == "turn_reply_lost_unproven"

    state = Agent.get(peer, & &1)
    assert state.turn_starts == 1
    assert Enum.count(state.requests, &(&1["method"] == "turn/start")) == 1
  end

  @tag provider: GatedProvider
  test "lost turn/start reply recovers proven turn_id from durable journal even after Commands eviction",
       ctx do
    {proxy_pid, listen, proxy_port} = DropProxy.start(ctx.port, self())
    on_exit(fn -> DropProxy.stop(proxy_pid, listen) end)

    cmd_id = "ci-durable-proof-#{System.unique_integer([:positive])}"
    turn_cmd_id = "#{cmd_id}-turn"

    task =
      Task.async(fn ->
        run_ci_script([
          "--url",
          "ws://127.0.0.1:#{proxy_port}/app-server",
          "--token",
          ctx.token,
          "--repository",
          ctx.repo,
          "--command-id",
          cmd_id,
          "--reconnect-delay",
          "0.15",
          "--prompt",
          "Recover proven turn after reply loss"
        ])
      end)

    assert_receive {:proxy_connected, 1, bridge1}, 5_000

    # Drop connection #1 as soon as the server sends the turn/start response frame containing "turn_id".
    send(bridge1, {:drop_on_server_match, "\"turn_id\""})

    assert_receive {:provider_invoked, provider_pid}, 5_000
    # Evict the in-memory command receipt to prove recovery relies on durable journal correlation.
    :ok = Commands.release(turn_cmd_id)

    assert_receive {:proxy_connected, 2, _bridge2}, 5_000
    Process.sleep(80)
    send(provider_pid, :release)

    {code, records, stderr} = Task.await(task, 10_000)

    assert code == 0
    assert stderr =~ "Recovered proven turn_id="
    refute_receive {:provider_invoked, _}, 200

    assert Enum.any?(records, &(&1["type"] == "turn_started" and &1["recovered"] == true))
    result = List.last(records)
    assert result["outcome"] == "completed"
    assert result["exit_code"] == 0
    assert is_binary(result["turn_id"])
  end

  test "server turn/start durable idempotency survives Commands eviction and rejects payload conflict",
       ctx do
    {:ok, client} =
      Client.connect(ctx.url,
        token: ctx.token,
        capabilities: ["sessions.v1", "streaming.v1"]
      )

    on_exit(fn -> Client.close(client) end)

    {:ok, _} =
      Client.request(client, "connection/initialize", %{
        "versions" => ["1.0"],
        "capabilities" => ["sessions.v1", "streaming.v1"]
      })

    {:ok, %{"thread_id" => thread_id}} =
      Client.request(
        client,
        "thread/start",
        %{"metadata" => %{"repository" => ctx.repo}},
        command_id: "cmd-durable-thread-#{System.unique_integer([:positive])}"
      )

    turn_cmd = "cmd-durable-turn-#{System.unique_integer([:positive])}"

    {:ok, %{"turn_id" => turn_id}} =
      Client.request(
        client,
        "turn/start",
        %{"thread_id" => thread_id, "input" => [%{"type" => "text", "text" => "exact prompt"}]},
        command_id: turn_cmd
      )

    assert_receive :provider_invoked, 5_000
    # Wait briefly for user_msg to persist and turn to finish
    Process.sleep(100)

    # Simulate bounded Commands FIFO eviction
    :ok = Commands.release(turn_cmd)

    # thread/read must still prove turn_cmd -> turn_id from the durable journal
    {:ok, %{"thread" => thread}} =
      Client.request(client, "thread/read", %{"thread_id" => thread_id})

    assert %{"turn_id" => ^turn_id, "input_digest" => digest} = thread["command_turns"][turn_cmd]
    assert byte_size(digest) == 64

    # Re-sending the same command_id + input after eviction must return the same turn_id without re-invoking provider
    {:ok, %{"turn_id" => ^turn_id}} =
      Client.request(
        client,
        "turn/start",
        %{"thread_id" => thread_id, "input" => [%{"type" => "text", "text" => "exact prompt"}]},
        command_id: turn_cmd
      )

    refute_receive :provider_invoked, 200

    # Evict again and retry with a different prompt under the same command_id -> conflict
    :ok = Commands.release(turn_cmd)

    assert {:error, %SamgitaProtocol.Error{code: "conflict"}} =
             Client.request(
               client,
               "turn/start",
               %{
                 "thread_id" => thread_id,
                 "input" => [%{"type" => "text", "text" => "different prompt"}]
               },
               command_id: turn_cmd
             )

    refute_receive :provider_invoked, 200
  end
end
