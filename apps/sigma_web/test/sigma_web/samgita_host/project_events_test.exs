defmodule Sigma.Web.SamgitaHost.ProjectEventsTest do
  use ExUnit.Case, async: false

  alias SamgitaProtocol.{Error, Event}
  alias SamgitaProtocolWebSocket.Client
  alias Sigma.Session.{ConfigManager, RepoManager}
  alias Sigma.Web.SamgitaHost.{Commands, EventInbox}

  @capabilities ["sessions.v1", "streaming.v1", "cancellation.v1", "project_events.v1"]
  @test_name :samgita_project_events_test

  defmodule CountingProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      if pid = Process.whereis(:samgita_project_events_counter) do
        Agent.update(pid, fn count -> count + 1 end)
      end

      if pid = Process.whereis(:samgita_project_events_test) do
        send(pid, {:provider_called, params})
      end

      message = %{
        role: :assistant,
        content: [%{type: :text, text: "event handled"}],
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
        {:start, %{message | content: []}},
        {:text_delta, 0, "event handled", message},
        {:done, :stop, message}
      ]
    end
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :sigma_web

    plug(Sigma.Web.SamgitaHost.EndpointPlug)
    plug(:respond)

    defp respond(conn, _options), do: Plug.Conn.send_resp(conn, 404, "not found")
  end

  setup context do
    {base_tmp, 0} = System.cmd("/bin/pwd", ["-P"], cd: System.tmp_dir!())
    root = Path.join(String.trim(base_tmp), "sigma-ev-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    agent_dir = Path.join(root, "agent")
    File.mkdir_p!(repo)
    File.mkdir_p!(agent_dir)

    prev_agent_dir = Application.get_env(:sigma_session, :agent_dir)
    prev_token = Application.get_env(:sigma_web, :protocol_token)
    prev_session_opts = Application.get_env(:sigma_web, :protocol_session_opts)
    prev_max = Application.get_env(:sigma_web, :project_event_inbox_max_events)
    prev_ret = Application.get_env(:sigma_web, :project_event_inbox_retention_seconds)
    prev_hook = Application.get_env(:sigma_web, :project_event_after_turn_admitted_hook)

    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_web, :protocol_token, token)

    Application.put_env(:sigma_web, :protocol_session_opts,
      model: %{id: "mock-model", api: "mock", provider: "mock"},
      provider: CountingProvider
    )

    Application.delete_env(:sigma_web, :project_event_inbox_max_events)
    Application.delete_env(:sigma_web, :project_event_inbox_retention_seconds)
    Application.delete_env(:sigma_web, :project_event_after_turn_admitted_hook)

    write_provider_config!(agent_dir)
    {:ok, _} = RepoManager.add_repo(repo, name: "Events Repo")

    {:ok, counter} = Agent.start_link(fn -> 0 end, name: :samgita_project_events_counter)
    Process.register(self(), @test_name)

    EventInbox.reload()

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
    url = "ws://127.0.0.1:#{port}/app-server"

    on_exit(fn ->
      stop_repository(repo)
      if Process.alive?(counter), do: Agent.stop(counter)
      restore_env(:sigma_session, :agent_dir, prev_agent_dir)
      restore_env(:sigma_web, :protocol_token, prev_token)
      restore_env(:sigma_web, :protocol_session_opts, prev_session_opts)
      restore_env(:sigma_web, :project_event_inbox_max_events, prev_max)
      restore_env(:sigma_web, :project_event_inbox_retention_seconds, prev_ret)
      restore_env(:sigma_web, :project_event_after_turn_admitted_hook, prev_hook)
      if Process.whereis(EventInbox), do: EventInbox.reload()
      File.rm_rf!(root)
    end)

    {:ok, %{url: url, token: token, repo: repo, agent_dir: agent_dir, test: context.test}}
  end

  test "negotiates project_events.v1, supports record_only/reject/trigger_turn, deduplicates across restart, and detects payload conflicts",
       %{url: url, token: token, repo: repo, agent_dir: agent_dir} do
    {:ok, client} = connect_and_init!(url, token)

    # 1. record_only disposition
    record_event =
      build_event("evt-record-1", "att-1", %{
        "disposition" => "record_only",
        "summary" => "Store only"
      })

    assert {:ok,
            %{
              "event_id" => "evt-record-1",
              "delivery_attempt_id" => "att-1",
              "acceptance" => "durable",
              "processing_status" => "pending"
            }} =
             Client.request(client, "project/event.receive", %{"event" => record_event},
               command_id: "cmd-rec-1"
             )

    assert_receive {:samgita_protocol, ^client,
                    {:notification,
                     %{
                       "method" => "project/event.updated",
                       "params" => %{
                         "event_id" => "evt-record-1",
                         "acceptance" => "durable",
                         "processing_status" => "pending"
                       }
                     }}},
                   1_000

    assert provider_calls() == 0

    # 2. reject disposition
    reject_event =
      build_event("evt-reject-1", "att-1", %{
        "disposition" => "reject",
        "reason" => "out_of_scope"
      })

    assert {:ok,
            %{
              "event_id" => "evt-reject-1",
              "delivery_attempt_id" => "att-1",
              "acceptance" => "durable",
              "processing_status" => "rejected"
            }} =
             Client.request(client, "project/event.receive", %{"event" => reject_event},
               command_id: "cmd-rej-1"
             )

    assert provider_calls() == 0

    # 3. trigger_turn disposition executes once and commits separate artifacts
    trigger_event =
      build_event("evt-turn-1", "att-1", %{
        "disposition" => "trigger_turn",
        "repository" => repo,
        "prompt" => "Handle project event once"
      })

    assert {:ok,
            %{
              "event_id" => "evt-turn-1",
              "delivery_attempt_id" => "att-1",
              "acceptance" => "durable",
              "processing_status" => initial_status
            }} =
             Client.request(client, "project/event.receive", %{"event" => trigger_event},
               command_id: "cmd-turn-1"
             )

    assert initial_status in ["processing", "completed"]
    assert_receive {:provider_called, _params}, 5_000
    wait_until!(fn -> event_status_value!(client, "evt-turn-1") == "completed" end)
    assert provider_calls() == 1

    # Verify separate durable files exist on disk for receipt, decision, admission
    store_dir = Path.join([agent_dir, "samgita", "project_events"])
    hash = :crypto.hash(:sha256, "evt-turn-1") |> Base.encode16(case: :lower)
    assert File.regular?(Path.join([store_dir, "receipts", "#{hash}.json"]))
    assert File.regular?(Path.join([store_dir, "decisions", "#{hash}.json"]))
    assert File.regular?(Path.join([store_dir, "admissions", "#{hash}.json"]))
    refute File.regular?(Path.join([store_dir, "reports", "#{hash}.json"]))

    # 4. Simulate lost ACK + full in-memory Commands & EventInbox restart
    :ok = Client.close(client)
    restart_inbox_and_commands!()

    {:ok, client2} = connect_and_init!(url, token)

    {:ok, retry_event} = Event.retry(trigger_event, "att-2")

    assert {:ok,
            %{
              "event_id" => "evt-turn-1",
              "delivery_attempt_id" => "att-2",
              "acceptance" => "durable",
              "processing_status" => "completed"
            }} =
             Client.request(client2, "project/event.receive", %{"event" => retry_event},
               command_id: "cmd-turn-retry-2"
             )

    # Confirm single execution effect and separately recorded delivery attempts
    assert provider_calls() == 1
    assert {:ok, records} = EventInbox.inspect_records(EventInbox, "evt-turn-1")

    assert Enum.map(records.receipt["delivery_attempts"], & &1["delivery_attempt_id"]) == [
             "att-1",
             "att-2"
           ]

    # 5. Same event_id with different content returns conflict
    conflicting =
      trigger_event
      |> Map.put("delivery_attempt_id", "att-3")
      |> Map.put("payload", %{"disposition" => "trigger_turn", "repository" => repo, "prompt" => "TAMPERED"})

    assert {:error, %Error{code: "conflict", details: %{"reason" => "event_payload_conflict"}}} =
             Client.request(client2, "project/event.receive", %{"event" => conflicting},
               command_id: "cmd-turn-conflict"
             )

    assert provider_calls() == 1

    # 6. project/event.report is idempotent across restarts and rejects conflicting reports
    report = %{
      "event_id" => "evt-turn-1",
      "decision_id" => records.decision["decision_id"],
      "status" => "completed",
      "decision" => %{"action" => "trigger_turn", "outcome" => "done"},
      "result" => %{"summary" => "All checks green"}
    }

    assert {:ok,
            %{
              "event_id" => "evt-turn-1",
              "decision_id" => decision_id,
              "report_status" => "recorded",
              "management_acceptance" => "not_requested"
            }} = Client.request(client2, "project/event.report", report, command_id: "cmd-rep-1")

    assert decision_id == records.decision["decision_id"]
    assert File.regular?(Path.join([store_dir, "reports", "#{hash}.json"]))

    # Restart Commands + EventInbox and repeat exact report -> idempotent
    :ok = Client.close(client2)
    restart_inbox_and_commands!()
    {:ok, client3} = connect_and_init!(url, token)

    assert {:ok,
            %{
              "event_id" => "evt-turn-1",
              "decision_id" => ^decision_id,
              "report_status" => "recorded",
              "management_acceptance" => "not_requested"
            }} = Client.request(client3, "project/event.report", report, command_id: "cmd-rep-2")

    # Conflicting report for the same event_id -> conflict
    bad_report = Map.put(report, "status", "failed")

    assert {:error, %Error{code: "conflict", details: %{"reason" => "event_report_conflict"}}} =
             Client.request(client3, "project/event.report", bad_report, command_id: "cmd-rep-3")

    assert {:ok,
            %{
              "event_id" => "evt-turn-1",
              "acceptance" => "durable",
              "processing_status" => "completed",
              "decision_id" => ^decision_id,
              "result" => %{"summary" => "All checks green"}
            }} = Client.request(client3, "project/event.status", %{"event_id" => "evt-turn-1"})

    :ok = Client.close(client3)
  end

  test "reconciles crash window after turn admission without launching a second turn, and keeps pending_reconciliation when evidence is missing",
       %{url: url, token: token, repo: repo, agent_dir: agent_dir} do
    {:ok, client} = connect_and_init!(url, token)

    # Inject crash RIGHT AFTER PublicRuntime admitted the turn and BEFORE inbox writeback
    Application.put_env(:sigma_web, :project_event_after_turn_admitted_hook, fn _event_id, turn_id ->
      send(@test_name, {:crashed_after_admit, turn_id})
      exit(:simulated_crash_before_writeback)
    end)

    crash_event =
      build_event("evt-crash-1", "att-crash-1", %{
        "disposition" => "trigger_turn",
        "repository" => repo,
        "prompt" => "Run once across crash window"
      })

    assert {:error, %Error{code: "handler_error"}} =
             Client.request(client, "project/event.receive", %{"event" => crash_event},
               command_id: "cmd-crash-1"
             )

    assert_receive {:crashed_after_admit, original_turn_id}, 5_000
    assert_receive {:provider_called, _params}, 5_000

    # Clear crash hook and wait for EventInbox to be back up under supervisor; also wipe Commands
    Application.delete_env(:sigma_web, :project_event_after_turn_admitted_hook)
    wait_until!(fn -> is_pid(Process.whereis(EventInbox)) end)
    restart_inbox_and_commands!()

    # Verify admission file on disk still shows un-written-back "admitting" with turn_id: nil
    store_dir = Path.join([agent_dir, "samgita", "project_events"])
    hash = :crypto.hash(:sha256, "evt-crash-1") |> Base.encode16(case: :lower)
    raw_adm = Path.join([store_dir, "admissions", "#{hash}.json"]) |> File.read!() |> Formata.JSON.decode!()
    assert raw_adm["state"] == "admitting"
    assert raw_adm["turn_id"] == nil

    # Retry delivery with a fresh delivery_attempt_id and fresh command_id
    {:ok, retry_after_crash} = Event.retry(crash_event, "att-crash-2")

    assert {:ok,
            %{
              "event_id" => "evt-crash-1",
              "delivery_attempt_id" => "att-crash-2",
              "acceptance" => "durable"
            }} =
             Client.request(client, "project/event.receive", %{"event" => retry_after_crash},
               command_id: "cmd-crash-2"
             )

    # Reconciled the exact original turn_id from durable session JSONL, ZERO second turn!
    assert {:ok, status} =
             Client.request(client, "project/event.status", %{"event_id" => "evt-crash-1"})

    assert status["decision"]["admission_state"] == "admitted"
    assert status["decision"]["turn_id"] == original_turn_id
    assert provider_calls() == 1

    # --- Insufficient evidence case: admitting record on disk with NO session journal ---
    missing_id = "evt-missing-evidence"
    missing_hash = :crypto.hash(:sha256, missing_id) |> Base.encode16(case: :lower)
    missing_event = build_event(missing_id, "att-m1", %{"disposition" => "trigger_turn", "repository" => repo})

    File.write!(
      Path.join([store_dir, "receipts", "#{missing_hash}.json"]),
      Formata.JSON.encode!(%{
        "event_id" => missing_id,
        "event" => missing_event,
        "delivery_attempts" => [%{"delivery_attempt_id" => "att-m1", "received_at" => "2026-12-07T00:00:00Z"}],
        "acceptance" => "durable",
        "received_at" => "2026-12-07T00:00:00Z",
        "updated_at" => "2026-12-07T00:00:00Z"
      })
    )

    File.write!(
      Path.join([store_dir, "decisions", "#{missing_hash}.json"]),
      Formata.JSON.encode!(%{
        "event_id" => missing_id,
        "decision_id" => "dec_missing",
        "action" => "trigger_turn",
        "reason" => "admit_runtime_turn",
        "repository" => repo,
        "decided_at" => "2026-12-07T00:00:00Z"
      })
    )

    File.write!(
      Path.join([store_dir, "admissions", "#{missing_hash}.json"]),
      Formata.JSON.encode!(%{
        "event_id" => missing_id,
        "decision_id" => "dec_missing",
        "correlation_key" => "samgita_event:#{missing_id}",
        "repository" => repo,
        "sessions_dir" => ConfigManager.ensure_sessions_dir(repo),
        "session_id" => "evt_nonexistent_session",
        "thread_id" => "nonexistent",
        "turn_id" => nil,
        "state" => "admitting",
        "intent_at" => "2026-12-07T00:00:00Z"
      })
    )

    EventInbox.reload()

    assert {:ok, pending_status} =
             Client.request(client, "project/event.status", %{"event_id" => missing_id})

    assert pending_status["processing_status"] == "processing"
    assert pending_status["decision"]["admission_state"] == "pending_reconciliation"
    assert pending_status["decision"]["turn_id"] == nil
    assert provider_calls() == 1

    :ok = Client.close(client)
  end

  test "enforces bounded capacity with buffer_full and prunes only expired settled events", %{
    url: url,
    token: token,
    agent_dir: agent_dir
  } do
    Application.put_env(:sigma_web, :project_event_inbox_max_events, 2)
    Application.put_env(:sigma_web, :project_event_inbox_retention_seconds, 3_600)
    EventInbox.reload()

    {:ok, client} = connect_and_init!(url, token)

    e1 = build_event("evt-cap-1", "att-1", %{"disposition" => "record_only"})
    e2 = build_event("evt-cap-2", "att-1", %{"disposition" => "record_only"})
    e3 = build_event("evt-cap-3", "att-1", %{"disposition" => "record_only"})

    assert {:ok, %{"acceptance" => "durable"}} =
             Client.request(client, "project/event.receive", %{"event" => e1}, command_id: "cap-1")

    assert {:ok, %{"acceptance" => "durable"}} =
             Client.request(client, "project/event.receive", %{"event" => e2}, command_id: "cap-2")

    # Inbox full: new event rejected with retryable buffer_full
    assert {:error,
            %Error{
              code: "buffer_full",
              retryable: true,
              details: %{"reason" => "inbox_full", "capacity" => 2, "retention_seconds" => 3600}
            }} =
             Client.request(client, "project/event.receive", %{"event" => e3}, command_id: "cap-3")

    # Duplicate retry of retained event #1 STILL succeeds while full
    {:ok, e1_retry} = Event.retry(e1, "att-2")

    assert {:ok, %{"event_id" => "evt-cap-1", "delivery_attempt_id" => "att-2", "acceptance" => "durable"}} =
             Client.request(client, "project/event.receive", %{"event" => e1_retry},
               command_id: "cap-1-retry"
             )

    # Settle event #1 with a report older than retention window (2 hours ago)
    store_dir = Path.join([agent_dir, "samgita", "project_events"])
    hash1 = :crypto.hash(:sha256, "evt-cap-1") |> Base.encode16(case: :lower)
    old_ts = DateTime.utc_now() |> DateTime.add(-7_200, :second) |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    File.mkdir_p!(Path.join(store_dir, "reports"))

    File.write!(
      Path.join([store_dir, "reports", "#{hash1}.json"]),
      Formata.JSON.encode!(%{
        "event_id" => "evt-cap-1",
        "decision_id" => "dec_cap_1",
        "status" => "completed",
        "decision" => %{"action" => "record_only"},
        "report_status" => "recorded",
        "management_acceptance" => "not_requested",
        "reported_at" => old_ts
      })
    )

    EventInbox.reload()

    # Now event #3 prunes expired settled event #1 and succeeds, keeping active #2
    assert {:ok, %{"event_id" => "evt-cap-3", "acceptance" => "durable"}} =
             Client.request(client, "project/event.receive", %{"event" => e3}, command_id: "cap-3b")

    assert {:error, %Error{code: "not_found"}} =
             Client.request(client, "project/event.status", %{"event_id" => "evt-cap-1"})

    assert {:ok, %{"event_id" => "evt-cap-2", "processing_status" => "pending"}} =
             Client.request(client, "project/event.status", %{"event_id" => "evt-cap-2"})

    :ok = Client.close(client)
  end

  # --- Helpers ---

  defp connect_and_init!(url, token) do
    {:ok, client} = Client.connect(url, token: token, capabilities: @capabilities)

    assert {:ok, %{"version" => "1.0", "capabilities" => negotiated}} =
             Client.request(client, "connection/initialize", %{
               "versions" => ["1.0"],
               "capabilities" => @capabilities,
               "required_capabilities" => ["project_events.v1"]
             })

    assert "project_events.v1" in negotiated
    {:ok, client}
  end

  defp build_event(event_id, attempt_id, payload) do
    %{
      "schema_version" => "1.0",
      "event_id" => event_id,
      "delivery_attempt_id" => attempt_id,
      "created_at" => "2026-12-07T08:00:00Z",
      "correlation_id" => "corr-" <> event_id,
      "type" => "project.task_requested",
      "payload" => payload
    }
  end

  defp event_status_value!(client, event_id) do
    case Client.request(client, "project/event.status", %{"event_id" => event_id}) do
      {:ok, %{"processing_status" => status}} -> status
      _ -> nil
    end
  end

  defp provider_calls do
    Agent.get(:samgita_project_events_counter, & &1)
  end

  defp restart_inbox_and_commands! do
    for child_id <- [Commands, EventInbox] do
      :ok = Supervisor.terminate_child(Sigma.Web.Supervisor, child_id)
      {:ok, _pid} = Supervisor.restart_child(Sigma.Web.Supervisor, child_id)
    end

    :ok
  end

  defp wait_until!(fun, attempts \\ 60) do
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
