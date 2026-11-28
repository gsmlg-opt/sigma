defmodule Sigma.Agent.Backplane.Diagnostics do
  @moduledoc false

  @client Backplane.DiagnosticsClient
  @reporter Backplane.DiagnosticsClient.Reporter

  def children do
    if Code.ensure_loaded?(@client) do
      runtime_version = Application.spec(:backplane_agent_runtime, :vsn)

      version =
        compact(%{
          "repository" => "gsmlg-opt/sigma",
          "runtime" => to_string(runtime_version),
          "git_sha" => System.get_env("BACKPLANE_DIAGNOSTICS_GIT_SHA")
        })

      case apply(@client, :from_env, ["sigma", [version: version, hooks: [:logger, :phoenix]]]) do
        nil -> []
        opts -> [{@client, opts}]
      end
    else
      []
    end
  end

  def observe(fact) do
    case project(fact) do
      nil -> :ok
      event -> report(event)
    end
  catch
    _, _ -> :ok
  end

  def incident(%{kind: kind, subject: subject, event_id: id} = record) do
    record = %{
      "event_type" => incident_type(kind),
      "subject" =>
        compact(%{
          "session_id" => subject[:session_id],
          "run_id" => record[:run_id] || record[:source_run_id],
          "attempt_id" => record[:provider_attempt_id],
          "tool_invocation_id" => record[:invocation_id] || record[:tool_call_id],
          "parent_run_id" => record[:source_run_id],
          "operation_id" => record[:continuation_id]
        }),
      "correlation" =>
        compact(%{"request_id" => record[:provider_request_id], "occurrence_hint" => id}),
      "result" => %{
        "phase" => record[:stage] || "sigma_incident",
        "outcome" => incident_outcome(kind),
        "error_class" => incident_category(kind, record[:error]),
        "certainty" => "observed"
      },
      "evidence" => %{
        "exception" => %{"code" => get_in(record, [:error, :code]) || Atom.to_string(kind)}
      }
    }

    report(record)
  catch
    _, _ -> :ok
  end

  def project({:metrics, action, facts}) when action in [:turn_started, :turn_finished] do
    %{
      "event_type" => if(action == :turn_started, do: "run_started", else: "run_finished"),
      "subject" =>
        compact(%{
          "turn_id" => facts[:turn_id],
          "run_id" => facts[:turn_id],
          "session_id" => facts[:session_id],
          "revision" => facts[:revision]
        }),
      "correlation" => compact(%{"causation_id" => facts[:retry_of_turn_id]}),
      "result" => %{
        "outcome" => outcome(facts[:status]),
        "workload" => "conversation",
        "phase" => "turn",
        "certainty" => "observed"
      }
    }
    |> put_time(facts[:finished_at] || facts[:started_at])
    |> put_duration(facts[:wall_ms])
  end

  def project({:metrics, action, facts}) when action in [:request_started, :request_finished] do
    measurements =
      for {field, name} <- [
            input_tokens_total: "input_tokens",
            output_tokens_total: "output_tokens",
            ttft_ms: "ttft_ms"
          ],
          is_integer(facts[field]),
          facts[field] >= 0,
          do: %{"name" => name, "value" => facts[field]}

    %{
      "event_type" => "provider_attempt",
      "subject" =>
        compact(%{
          "session_id" => facts[:session_id],
          "run_id" => facts[:turn_id],
          "turn_id" => facts[:turn_id],
          "attempt_id" => facts[:request_id],
          "revision" => facts[:revision]
        }),
      "correlation" =>
        compact(%{"request_id" => facts[:request_id], "causation_id" => facts[:retry_of]}),
      "result" => %{
        "phase" => Atom.to_string(action),
        "outcome" => outcome(facts[:status]),
        "certainty" => "observed"
      },
      "quality" => %{"usage_status" => to_string(facts[:usage_status] || :unknown)},
      "evidence" => %{"measurements" => measurements}
    }
    |> put_time(facts[:finished_at] || facts[:started_at])
    |> put_duration(facts[:elapsed_ms])
  end

  def project({:metrics, :tool_finished, %{tool_id: tool_id} = fact}) do
    %{
      "event_type" => "tool_attempt",
      "subject" => compact(%{"run_id" => fact[:turn_id], "tool_invocation_id" => tool_id}),
      "correlation" => compact(%{"request_id" => fact[:request_id]}),
      "result" => %{
        "outcome" => outcome(fact[:status]),
        "phase" => "tool",
        "certainty" => "observed"
      },
      "evidence" => exception_code(fact[:error_kind])
    }
    |> put_duration(fact[:elapsed_ms])
  end

  def project({:provider_failure, %{request_id: id, turn_id: turn, session_id: session}, error}) do
    kind = if is_map(error), do: Map.get(error, :kind)
    cancelled = kind == :cancelled

    %{
      "event_type" => "provider_attempt",
      "subject" => compact(%{"session_id" => session, "run_id" => turn, "attempt_id" => id}),
      "correlation" => compact(%{"request_id" => id}),
      "result" => %{
        "phase" => "provider_response",
        "outcome" => if(cancelled, do: "cancelled", else: "failure"),
        "error_class" => if(cancelled, do: "expected_control_flow", else: "upstream_failure"),
        "certainty" => "observed"
      },
      "evidence" => exception_code(kind || :provider_failure)
    }
  end

  def project({:subagent, %{fact: action, data: %{run_id: run} = row, revision: revision} = fact})
      when action in [:run_started, :run_finished] and is_binary(run) do
    %{
      "event_type" => if(action == :run_started, do: "run_started", else: "run_finished"),
      "subject" =>
        compact(%{
          "run_id" => run,
          "parent_run_id" => row[:origin_turn_id],
          "session_id" => row[:child_session_id],
          "revision" => revision,
          "generation" => row[:incarnation]
        }),
      "correlation" => compact(%{"correlation_id" => fact[:event_id]}),
      "result" => %{
        "outcome" => outcome(row[:status]),
        "workload" => "child_agent",
        "phase" => "subagent",
        "certainty" => "observed"
      }
    }
    |> put_time(row[:finished_at] || row[:started_at])
  end

  def project(_), do: nil

  def failure(%{run_id: run_id, attempt_id: attempt}, kind, reason, frames) do
    capture = Backplane.DiagnosticsClient.Integrations.Capture

    if Code.ensure_loaded?(capture) do
      apply(capture, :report, [
        "handled_error",
        kind,
        reason,
        frames,
        [
          phase: "provider",
          error_class: "upstream_failure",
          subject: compact(%{"run_id" => run_id, "attempt_id" => attempt})
        ]
      ])
    end

    :ok
  catch
    _, _ -> :ok
  end

  def failure(_request, _kind, _reason, _frames), do: :ok

  defp report(event) do
    if Code.ensure_loaded?(@reporter), do: apply(@reporter, :report, [event])
    :ok
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) or value == "" end)

  defp exception_code(code) when is_atom(code) and not is_nil(code),
    do: %{"exception" => %{"code" => Atom.to_string(code)}}

  defp exception_code(_), do: %{}
  defp put_time(event, %DateTime{} = dt), do: put_time(event, DateTime.to_iso8601(dt))
  defp put_time(event, time) when is_binary(time), do: Map.put(event, "occurred_at", time)
  defp put_time(event, _), do: event

  defp put_duration(event, millis) when is_integer(millis) and millis >= 0,
    do: Map.put(event, "duration_us", millis * 1_000)

  defp put_duration(event, _), do: event

  defp outcome(status) when status in [:completed, "completed"], do: "success"
  defp outcome(status) when status in [:failed, :errored, "failed"], do: "failure"
  defp outcome(status) when status in [:cancelled, :interrupted, "cancelled"], do: "cancelled"
  defp outcome(status) when status in [:running, :started, "running", "started"], do: "waiting"
  defp outcome(_), do: "unknown_outcome"

  defp incident_type(:provider_failure), do: "provider_attempt"
  defp incident_type(:tool_failure), do: "tool_attempt"
  defp incident_type(:recovery_admitted), do: "handoff"
  defp incident_type(_), do: "handled_error"

  defp incident_outcome(:recovery_admitted), do: "success"
  defp incident_outcome(:recovery_started), do: "waiting"
  defp incident_outcome(:recovery_cancelled), do: "cancelled"
  defp incident_outcome(:retirement_failed), do: "unknown_outcome"
  defp incident_outcome(_), do: "failure"

  defp incident_category(_, %{class: class})
       when class in ~w(validation approval_required cancelled), do: "expected_control_flow"

  defp incident_category(:provider_failure, _), do: "upstream_failure"
  defp incident_category(_, _), do: "unknown"
end
