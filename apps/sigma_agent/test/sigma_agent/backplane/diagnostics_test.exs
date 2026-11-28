defmodule Sigma.Agent.Backplane.DiagnosticsTest do
  use ExUnit.Case, async: false

  alias Sigma.Agent.Backplane.Diagnostics

  if System.get_env("BACKPLANE_DIAGNOSTICS_CLIENT_PATH") do
    test "the real provider boundary preserves a handled error while reporting its stack" do
      alias Backplane.DiagnosticsClient.{Receipt, Reporter}
      alias Sigma.Agent.Backplane.Provider

      parent = self()

      transport = fn %{"batch_id" => batch, "events" => entries} ->
        send(parent, {:diagnostics_delivery, entries})
        {:ok, Receipt.response(:local, batch, Enum.map(entries, &Receipt.result(&1, "stored")))}
      end

      start_supervised!(
        {Reporter,
         application: "sigma", source_id: "sigma-fixture", send_batch: transport, interval_ms: 10}
      )

      fault = Sigma.Ai.ProviderError.from_http(429, %{"message" => "private fixture response"})
      request = %{run_id: "parent", attempt_id: "attempt", messages: [], tools: []}
      host = %{build_context: fn _ -> raise fault end}

      assert [%{type: :response_failed, error: ^fault}] =
               Provider.stream(request, %{host: host, owner: self()})

      assert_receive {:diagnostics_delivery, [%{"event" => event}]}, 1_000

      assert %{
               "event_type" => "handled_error",
               "subject" => %{"run_id" => "parent", "attempt_id" => "attempt"},
               "quality" => %{"stack" => "available"},
               "evidence" => %{"exception" => %{"type" => "Sigma.Ai.ProviderError"}}
             } = event

      refute Formata.JSON.encode!(event) =~ "private fixture response"
    end
  end

  test "projects a failed request, later retry and successful original run as separate facts" do
    failed =
      Diagnostics.project(
        {:metrics, :request_finished,
         %{
           session_id: "session",
           turn_id: "turn",
           request_id: "first",
           revision: 1,
           status: :failed,
           failure_reason: "private provider body",
           usage_status: :unknown,
           output_tokens_total: nil
         }}
      )

    retry =
      Diagnostics.project(
        {:metrics, :request_finished,
         %{
           session_id: "session",
           turn_id: "turn",
           request_id: "second",
           retry_of: "first",
           revision: 1,
           status: :completed,
           usage_status: :reported,
           output_tokens_total: 24
         }}
      )

    run =
      Diagnostics.project(
        {:metrics, :turn_finished,
         %{turn_id: "turn", session_id: "session", revision: 1, status: :completed}}
      )

    assert %{
             "event_type" => "provider_attempt",
             "subject" => %{"attempt_id" => "first", "run_id" => "turn", "revision" => 1},
             "result" => %{"outcome" => "failure"},
             "quality" => %{"usage_status" => "unknown"},
             "evidence" => %{"measurements" => []}
           } = failed

    assert %{
             "correlation" => %{"request_id" => "second", "causation_id" => "first"},
             "result" => %{"outcome" => "success"},
             "evidence" => %{"measurements" => [%{"name" => "output_tokens", "value" => 24}]}
           } = retry

    assert %{"event_type" => "run_finished", "result" => %{"outcome" => "success"}} = run
    refute Formata.JSON.encode!(failed) =~ "private provider body"
  end

  test "keeps cancellation and absent events independent from failure" do
    assert %{"result" => %{"outcome" => "cancelled"}} =
             Diagnostics.project(
               {:metrics, :turn_finished, %{turn_id: "turn", status: :cancelled}}
             )

    assert nil == Diagnostics.project({:message_update, "private"})

    assert :ok =
             Diagnostics.observe({:metrics, :turn_started, %{turn_id: "turn", status: :running}})
  end

  test "preserves native provider retries, tool identities and committed child lineage" do
    error = Sigma.Ai.ProviderError.from_http(429, %{"message" => "private provider reply"})

    attempt =
      Diagnostics.project(
        {:provider_failure, %{request_id: "attempt-1", turn_id: "parent", session_id: "session"},
         error}
      )

    assert %{
             "subject" => %{"attempt_id" => "attempt-1", "run_id" => "parent"},
             "result" => %{"outcome" => "failure", "error_class" => "upstream_failure"},
             "evidence" => %{"exception" => %{"code" => "rate_limit"}}
           } = attempt

    refute Formata.JSON.encode!(attempt) =~ "private provider reply"

    assert %{
             "event_type" => "tool_attempt",
             "subject" => %{"run_id" => "parent", "tool_invocation_id" => "tool-1"},
             "correlation" => %{"request_id" => "attempt-1"},
             "duration_us" => 7_000
           } =
             Diagnostics.project(
               {:metrics, :tool_finished,
                %{
                  tool_id: "tool-1",
                  turn_id: "parent",
                  request_id: "attempt-1",
                  status: :completed,
                  elapsed_ms: 7
                }}
             )

    child =
      Diagnostics.project(
        {:subagent,
         %{
           fact: :run_finished,
           revision: 12,
           event_id: "committed-child",
           data: %{
             run_id: "child",
             origin_turn_id: "parent",
             incarnation: 2,
             status: :errored,
             reason: "private child payload"
           }
         }}
      )

    assert %{
             "event_type" => "run_finished",
             "subject" => %{
               "run_id" => "child",
               "parent_run_id" => "parent",
               "generation" => 2,
               "revision" => 12
             },
             "correlation" => %{"correlation_id" => "committed-child"},
             "result" => %{"outcome" => "failure", "workload" => "child_agent"}
           } = child

    refute Formata.JSON.encode!(child) =~ "private child payload"
  end
end
