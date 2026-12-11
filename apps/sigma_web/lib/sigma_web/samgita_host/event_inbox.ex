defmodule Sigma.Web.SamgitaHost.EventInbox do
  @moduledoc """
  Durable, bounded project-event inbox for `samgita_protocol` `project_events.v1`.

  ## Bounds and retention

  - **Capacity (`:max_events`)**: default `1_000` logical events (override via
    `Application.get_env(:sigma_web, :project_event_inbox_max_events, 1_000)` or
    `start_link(max_events: ...)`).
  - **Deduplication retention (`:retention_seconds`)**: default `604_800` seconds
    (7 days; override via `:project_event_inbox_retention_seconds`).
  - **Full behavior**: when a new `event_id` arrives at capacity, the inbox first
    prunes only settled (`completed`, `failed`, `rejected`) events older than the
    retention window. Active (`pending`, `processing`, `pending_reconciliation`)
    events and settled events still inside the retention window are never silently
    evicted. If still at capacity, new events are rejected with
    `SamgitaProtocol.Error.new("buffer_full", %{"reason" => "inbox_full", ...})`.
    Retries of already-retained `event_id`s continue to deduplicate even at full
    capacity.

  ## Durable correlated artifacts

  For each logical `event_id`, four distinct records are persisted atomically
  (write temp -> `:file.sync/1` -> `File.rename/2`) under
  `<agent_dir>/samgita/project_events/`:

    1. `receipts/<sha256(event_id)>.json` — canonical original event, every
       recorded `delivery_attempt_id`, and `acceptance: "durable"`.
    2. `decisions/<sha256(event_id)>.json` — `decision_id`, disposition action
       (`record_only` | `reject` | `trigger_turn`), reason, and target scope.
    3. `admissions/<sha256(event_id)>.json` — `correlation_key`, `thread_id`,
       `session_id`, `turn_id`, and state (`admitting` | `admitted` |
       `pending_reconciliation` | `failed`).
    4. `reports/<sha256(event_id)>.json` — explicit `project/event.report`
       outcome (`decision_id`, `status`, `decision`, `result`, `report_status`,
       `management_acceptance`).

  `"acceptance" => "durable"` is returned only after the receipt file is committed
  to disk.
  """

  use GenServer

  alias SamgitaProtocol.{Error, Event}
  alias Sigma.Agent.PublicRuntime
  alias Sigma.Protocol.Envelope
  alias Sigma.Session.{ConfigManager, SessionFiles}
  alias Sigma.Session.Storage.JsonlFile
  alias Sigma.Web.ProtocolContext
  alias Sigma.Web.SamgitaHost.{ThreadId, TurnOutcome}

  @default_max_events 1_000
  @default_retention_seconds 7 * 86_400

  @subdirs ~w(receipts decisions admissions reports)

  # --- Public API ---

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Default bounded capacity and retention policy metadata."
  def policy(opts \\ []) do
    %{
      max_events: resolve_max_events(opts),
      retention_seconds: resolve_retention_seconds(opts)
    }
  end

  @doc """
  Durably receives a `samgita_protocol` event, deduplicating by `event_id` and
  recording every `delivery_attempt_id` separately.
  """
  @spec receive_event(GenServer.server(), map(), keyword()) ::
          {:ok, map(), %{changed?: boolean(), processing_status: String.t()}}
          | {:error, Error.t()}
  def receive_event(server \\ __MODULE__, event, opts \\ []) when is_map(event) do
    GenServer.call(server, {:receive_event, event, opts}, :infinity)
  end

  @doc """
  Queries durable status for `event_id`, reconciling any crash-window admission
  against the target session journal without starting a duplicate turn.
  """
  @spec event_status(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def event_status(server \\ __MODULE__, event_id, opts \\ []) when is_binary(event_id) do
    GenServer.call(server, {:event_status, event_id, opts}, :infinity)
  end

  @doc """
  Idempotently records an explicit decision/result report for `event_id`.
  """
  @spec record_report(GenServer.server(), map(), keyword()) ::
          {:ok, map(), %{changed?: boolean(), processing_status: String.t()}}
          | {:error, Error.t()}
  def record_report(server \\ __MODULE__, report, opts \\ []) when is_map(report) do
    GenServer.call(server, {:record_report, report, opts}, :infinity)
  end

  @doc """
  Read-only inspection of the four separately persisted records for `event_id`.
  """
  @spec inspect_records(GenServer.server(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def inspect_records(server \\ __MODULE__, event_id) when is_binary(event_id) do
    GenServer.call(server, {:inspect_records, event_id})
  end

  @doc """
  Lists durably persisted management-task dispatch decisions that have not yet
  recorded a terminal report. Used by `SamgitaConnector` to recover events across
  crashes between inbox persistence and task claim.
  """
  @spec list_pending_dispatches(GenServer.server()) :: [map()]
  def list_pending_dispatches(server \\ __MODULE__) do
    GenServer.call(server, :list_pending_dispatches)
  end

  @doc """
  Returns the durably persisted management-task dispatch spec for `event_id` if
  it has not yet recorded a terminal report.
  """
  @spec pending_dispatch(GenServer.server(), String.t()) :: {:ok, map()} | :none
  def pending_dispatch(server \\ __MODULE__, event_id) when is_binary(event_id) do
    GenServer.call(server, {:pending_dispatch, event_id})
  end

  @doc """
  Forces a reload from disk (useful in tests simulating restarts or external storage inspection).
  """
  @spec reload(GenServer.server()) :: :ok
  def reload(server \\ __MODULE__) do
    GenServer.call(server, :reload)
  end

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    store_dir_opt = Keyword.get(opts, :store_dir)
    max_events_opt = Keyword.get(opts, :max_events)
    retention_opt = Keyword.get(opts, :retention_seconds)

    state = %{
      store_dir_opt: store_dir_opt,
      max_events_opt: max_events_opt,
      retention_opt: retention_opt,
      store_dir: nil,
      records: %{}
    }

    {:ok, ensure_loaded(state)}
  end

  @impl true
  def handle_call(:reload, _from, state) do
    state = load_from_disk(%{state | store_dir: nil})
    {:reply, :ok, state}
  end

  def handle_call({:inspect_records, event_id}, _from, state) do
    state = ensure_loaded(state)

    case Map.get(state.records, event_id) do
      nil -> {:reply, {:error, :not_found}, state}
      entry -> {:reply, {:ok, entry}, state}
    end
  end

  def handle_call(:list_pending_dispatches, _from, state) do
    state = ensure_loaded(state)

    dispatches =
      for {_id, entry} <- state.records, {:ready, task} <- [managed_dispatch(entry)], do: task

    {:reply, Enum.sort_by(dispatches, & &1["event_id"]), state}
  end

  def handle_call({:pending_dispatch, event_id}, _from, state) do
    state = ensure_loaded(state)

    reply =
      case managed_dispatch(state.records[event_id]) do
        {:ready, task} -> {:ok, task}
        _ -> :none
      end

    {:reply, reply, state}
  end

  def handle_call({:receive_event, event, opts}, _from, state) do
    state = ensure_loaded(state)

    case Event.validate(event) do
      :ok ->
        {reply, state} = do_receive_event(state, event, opts)
        {:reply, reply, state}

      {:error, %Error{} = error} ->
        {:reply, {:error, error}, state}
    end
  end

  def handle_call({:event_status, event_id, opts}, _from, state) do
    state = ensure_loaded(state)

    case Map.get(state.records, event_id) do
      nil ->
        {:reply, {:error, Error.new("not_found")}, state}

      entry ->
        {entry, state} = maybe_reconcile_entry(state, event_id, entry, opts)
        {:reply, {:ok, build_status_response(entry)}, state}
    end
  end

  def handle_call({:record_report, report, opts}, _from, state) do
    state = ensure_loaded(state)
    event_id = report["event_id"]

    case Map.get(state.records, event_id) do
      nil ->
        {:reply, {:error, Error.new("not_found")}, state}

      entry ->
        {reply, state} = do_record_report(state, event_id, entry, report, opts)
        {:reply, reply, state}
    end
  end

  # --- Core inbox operations ---

  defp do_receive_event(state, event, opts) do
    event_id = event["event_id"]
    attempt_id = event["delivery_attempt_id"]
    command_id = Keyword.get(opts, :command_id)
    now = now_iso8601(opts)

    case Map.get(state.records, event_id) do
      %{receipt: existing_receipt} = existing ->
        if Event.same?(existing_receipt["event"], event) do
          updated_receipt = record_delivery_attempt(existing_receipt, attempt_id, command_id, now)

          case write_artifact(state.store_dir, "receipts", event_id, updated_receipt) do
            :ok ->
              entry = %{existing | receipt: updated_receipt}
              state = put_in(state.records[event_id], entry)
              {entry, state} = maybe_reconcile_entry(state, event_id, entry, opts)
              status = effective_processing_status(entry)

              result = %{
                "event_id" => event_id,
                "delivery_attempt_id" => attempt_id,
                "acceptance" => "durable",
                "processing_status" => status
              }

              {{:ok, result, %{changed?: false, processing_status: status}}, state}

            {:error, _reason} ->
              {{:error, Error.new("handler_error")}, state}
          end
        else
          {{:error, Error.new("conflict", %{"reason" => "event_payload_conflict"})}, state}
        end

      nil ->
        with {:ok, state} <- ensure_capacity(state, opts) do
          receive_new_event(state, event, attempt_id, command_id, now, opts)
        else
          {:error, %Error{} = error} -> {{:error, error}, state}
        end
    end
  end

  defp receive_new_event(state, event, attempt_id, command_id, now, opts) do
    event_id = event["event_id"]

    receipt = %{
      "event_id" => event_id,
      "event" => event,
      "payload_sha256" => payload_sha256(event),
      "delivery_attempts" => [
        %{
          "delivery_attempt_id" => attempt_id,
          "command_id" => command_id,
          "received_at" => now
        }
      ],
      "acceptance" => "durable",
      "received_at" => now,
      "updated_at" => now
    }

    # A receipt is the index used by load_from_disk/1. Publish it last so a
    # restart cannot acknowledge a receipt whose dispatch decision was lost.
    decision = build_decision(event, now, opts)

    with :ok <- write_artifact(state.store_dir, "decisions", event_id, decision),
         :ok <- write_artifact(state.store_dir, "receipts", event_id, receipt) do
      entry = %{receipt: receipt, decision: decision, admission: nil, report: nil}
      state = put_in(state.records[event_id], entry)

      {entry, state} =
        if decision["action"] == "trigger_turn" do
          admit_event_turn(state, event, decision, entry, opts)
        else
          {entry, state}
        end

      status = effective_processing_status(entry)

      result = %{
        "event_id" => event_id,
        "delivery_attempt_id" => attempt_id,
        "acceptance" => "durable",
        "processing_status" => status
      }

      {{:ok, result, %{changed?: true, processing_status: status}}, state}
    else
      {:error, _reason} -> {{:error, Error.new("handler_error")}, state}
    end
  end

  defp admit_event_turn(state, event, decision, entry, opts) do
    event_id = event["event_id"]
    now = now_iso8601(opts)
    correlation_key = "samgita_event:" <> event_id
    payload = event["payload"] || %{}

    with {:ok, target} <- resolve_turn_target(decision, payload, event_id) do
      # Persist `"admitting"` intent durably BEFORE calling PublicRuntime.execute/2
      # so a crash after admission and before writeback can be reconciled cleanly.
      intent = %{
        "event_id" => event_id,
        "decision_id" => decision["decision_id"],
        "correlation_key" => correlation_key,
        "repository" => target.repo_path,
        "sessions_dir" => target.sessions_dir,
        "session_id" => target.session_id,
        "thread_id" => target.thread_id,
        "turn_id" => nil,
        "state" => "admitting",
        "intent_at" => now,
        "admitted_at" => nil,
        "reconciled_at" => nil,
        "error" => nil
      }

      case write_artifact(state.store_dir, "admissions", event_id, intent) do
        :ok ->
          entry = %{entry | admission: intent}
          state = put_in(state.records[event_id], entry)

          case execute_event_turn(target, event, correlation_key, opts) do
            {:ok, %{turn_id: turn_id}} ->
              run_after_turn_admitted_hook(event_id, turn_id, opts)

              confirmed =
                intent
                |> Map.put("turn_id", turn_id)
                |> Map.put("state", "admitted")
                |> Map.put("admitted_at", now_iso8601(opts))

              case write_artifact(state.store_dir, "admissions", event_id, confirmed) do
                :ok ->
                  entry = %{entry | admission: confirmed}
                  {entry, put_in(state.records[event_id], entry)}

                {:error, _} ->
                  {entry, state}
              end

            {:error, reason} ->
              # Before marking failed, verify durable session journal did not
              # already admit the turn.
              case find_correlated_turn_in_journal(
                     target.sessions_dir,
                     target.session_id,
                     correlation_key
                   ) do
                {:ok, %{turn_id: found_turn_id}} ->
                  confirmed =
                    intent
                    |> Map.put("turn_id", found_turn_id)
                    |> Map.put("state", "admitted")
                    |> Map.put("reconciled_at", now_iso8601(opts))

                  _ = write_artifact(state.store_dir, "admissions", event_id, confirmed)
                  entry = %{entry | admission: confirmed}
                  {entry, put_in(state.records[event_id], entry)}

                :not_found ->
                  failed =
                    intent
                    |> Map.put("state", "failed")
                    |> Map.put("error", format_admission_error(reason))

                  _ = write_artifact(state.store_dir, "admissions", event_id, failed)
                  entry = %{entry | admission: failed}
                  {entry, put_in(state.records[event_id], entry)}
              end
          end

        {:error, _reason} ->
          {entry, state}
      end
    else
      {:error, reason} ->
        failed = %{
          "event_id" => event_id,
          "decision_id" => decision["decision_id"],
          "correlation_key" => correlation_key,
          "state" => "failed",
          "intent_at" => now,
          "error" => format_admission_error(reason)
        }

        _ = write_artifact(state.store_dir, "admissions", event_id, failed)
        entry = %{entry | admission: failed}
        {entry, put_in(state.records[event_id], entry)}
    end
  end

  defp maybe_reconcile_entry(
         state,
         event_id,
         %{admission: %{"state" => ad_state} = admission} = entry,
         opts
       )
       when ad_state in ["admitting", "pending_reconciliation"] do
    sessions_dir = admission["sessions_dir"]
    session_id = admission["session_id"]
    correlation_key = admission["correlation_key"]
    now = now_iso8601(opts)

    updated =
      case find_correlated_turn_in_journal(sessions_dir, session_id, correlation_key) do
        {:ok, %{turn_id: found_turn_id}} ->
          admission
          |> Map.put("turn_id", found_turn_id)
          |> Map.put("state", "admitted")
          |> Map.put("reconciled_at", now)

        :not_found ->
          admission
          |> Map.put("state", "pending_reconciliation")
          |> Map.put("reconciled_at", now)
      end

    if updated != admission do
      _ = write_artifact(state.store_dir, "admissions", event_id, updated)
      entry = %{entry | admission: updated}
      {entry, put_in(state.records[event_id], entry)}
    else
      {entry, state}
    end
  end

  defp maybe_reconcile_entry(state, _event_id, entry, _opts), do: {entry, state}

  defp do_record_report(state, event_id, entry, report, opts) do
    decision_id = report["decision_id"]
    status = report["status"]
    decision = report["decision"]
    result_val = Map.get(report, "result")
    has_result? = Map.has_key?(report, "result")

    normalized_incoming =
      %{
        "event_id" => event_id,
        "decision_id" => decision_id,
        "status" => status,
        "decision" => decision
      }
      |> then(fn map -> if has_result?, do: Map.put(map, "result", result_val), else: map end)

    case entry.report do
      nil ->
        now = now_iso8601(opts)
        mgmt = Keyword.get(opts, :management_acceptance, "not_requested")

        stored =
          normalized_incoming
          |> Map.put("report_status", "recorded")
          |> Map.put("management_acceptance", mgmt)
          |> Map.put("reported_at", now)

        case write_artifact(state.store_dir, "reports", event_id, stored) do
          :ok ->
            entry = %{entry | report: stored}
            state = put_in(state.records[event_id], entry)

            reply = %{
              "event_id" => event_id,
              "decision_id" => decision_id,
              "report_status" => "recorded",
              "management_acceptance" => mgmt
            }

            {{:ok, reply, %{changed?: true, processing_status: status}}, state}

          {:error, _reason} ->
            {{:error, Error.new("handler_error")}, state}
        end

      existing ->
        existing_core =
          Map.take(existing, ["event_id", "decision_id", "status", "decision", "result"])

        if existing_core == normalized_incoming do
          reply = %{
            "event_id" => event_id,
            "decision_id" => existing["decision_id"],
            "report_status" => "recorded",
            "management_acceptance" => existing["management_acceptance"] || "not_requested"
          }

          {{:ok, reply, %{changed?: false, processing_status: existing["status"]}}, state}
        else
          {{:error, Error.new("conflict", %{"reason" => "event_report_conflict"})}, state}
        end
    end
  end

  # --- Disposition & turn execution ---

  defp build_decision(event, now, opts) do
    event_id = event["event_id"]
    payload = event["payload"] || %{}
    decision_id = "dec_" <> short_hash(event_id)

    {action, reason, extra} =
      case custom_disposition(event, opts) do
        {a, r, e} ->
          {a, r, e}

        :default ->
          default_disposition(event, payload)
      end

    %{
      "event_id" => event_id,
      "decision_id" => decision_id,
      "action" => action,
      "reason" => reason,
      "decided_at" => now
    }
    |> Map.merge(extra)
  end

  defp custom_disposition(event, opts) do
    case Keyword.get(opts, :disposition_fn) ||
           Application.get_env(:sigma_web, :project_event_disposition_fn) do
      fun when is_function(fun, 1) -> fun.(event)
      _ -> :default
    end
  end

  defp default_disposition(_event, payload) when is_map(payload) do
    explicit = payload["disposition"] || payload["action"]

    cond do
      explicit == "reject" ->
        {"reject", payload["reason"] || "rejected_by_policy", %{}}

      explicit == "record_only" ->
        {"record_only", "recorded_for_external_processing", %{}}

      explicit == "trigger_turn" or
          (is_nil(explicit) and is_binary(payload["prompt"]) and
             (is_binary(payload["repository"]) or is_binary(payload["thread_id"]))) ->
        case validate_target(payload) do
          {:ok, target_meta} ->
            {"trigger_turn", "admit_runtime_turn", target_meta}

          {:error, reason} ->
            {"reject", reason, %{}}
        end

      true ->
        {"record_only", "recorded_without_execution", %{}}
    end
  end

  defp validate_target(%{"thread_id" => thread_id})
       when is_binary(thread_id) and thread_id != "" do
    case ThreadId.decode(thread_id) do
      {:ok, scope} ->
        case SessionFiles.jsonl_path(scope.sessions_dir, scope.session_id) do
          {:ok, journal} ->
            if File.regular?(journal) do
              {:ok,
               %{
                 "thread_id" => thread_id,
                 "repository" => scope.repo_path,
                 "session_id" => scope.session_id
               }}
            else
              {:error, "thread_not_found"}
            end

          _ ->
            {:error, "thread_not_found"}
        end

      _ ->
        {:error, "invalid_thread_id"}
    end
  end

  defp validate_target(%{"repository" => repo}) when is_binary(repo) and repo != "" do
    case ThreadId.repository(repo) do
      {:ok, repo_path} -> {:ok, %{"repository" => repo_path}}
      {:error, _} -> {:error, "unregistered_repository"}
    end
  end

  defp validate_target(_payload), do: {:error, "missing_target_repository_or_thread"}

  defp resolve_turn_target(%{"thread_id" => thread_id}, _payload, _event_id)
       when is_binary(thread_id) do
    with {:ok, scope} <- ThreadId.decode(thread_id) do
      {:ok,
       %{
         mode: :resume,
         repo_path: scope.repo_path,
         sessions_dir: scope.sessions_dir,
         session_id: scope.session_id,
         thread_id: thread_id
       }}
    end
  end

  defp resolve_turn_target(%{"repository" => repo_path}, _payload, event_id)
       when is_binary(repo_path) do
    sessions_dir = ConfigManager.ensure_sessions_dir(repo_path)
    session_id = "evt_" <> short_hash(event_id)
    thread_id = ThreadId.encode(repo_path, session_id)

    {:ok,
     %{
       mode: :create,
       repo_path: repo_path,
       sessions_dir: sessions_dir,
       session_id: session_id,
       thread_id: thread_id
     }}
  end

  defp resolve_turn_target(_decision, _payload, _event_id),
    do: {:error, :missing_target_repository_or_thread}

  defp execute_event_turn(target, event, correlation_key, opts) do
    payload = event["payload"] || %{}
    prompt_text = build_event_prompt(event, payload)

    scope = %{
      repo_path: target.repo_path,
      sessions_dir: target.sessions_dir,
      session_id: target.session_id
    }

    with :ok <- ensure_event_session(target, scope, event, payload, correlation_key),
         {:ok, %{"turnId" => turn_id}} <-
           execute_runtime(scope, "prompt.submit", %{
             "content" => prompt_text,
             "admission" => "reject_if_busy",
             "correlationKey" => correlation_key
           }) do
      _ = Keyword.get(opts, :on_turn_admitted)
      {:ok, %{turn_id: turn_id}}
    end
  end

  defp ensure_event_session(%{mode: :resume}, scope, _event, _payload, _correlation_key) do
    case execute_runtime(scope, "session.resume", %{}) do
      {:ok, _snapshot} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp ensure_event_session(%{mode: :create}, scope, event, payload, correlation_key) do
    {:ok, journal_path} = SessionFiles.jsonl_path(scope.sessions_dir, scope.session_id)

    if File.regular?(journal_path) do
      case execute_runtime(scope, "session.resume", %{}) do
        {:ok, _} -> :ok
        error -> error
      end
    else
      metadata = %{
        "title" => payload["title"] || "Event #{event["event_id"]}",
        "samgita_event_id" => event["event_id"],
        "samgita_correlation_key" => correlation_key
      }

      create_payload =
        %{"cwd" => scope.repo_path, "metadata" => metadata}
        |> maybe_put("providerId", payload["provider_id"])
        |> maybe_put("modelId", payload["model_id"])

      case execute_runtime(scope, "session.create", create_payload) do
        {:ok, _snapshot} -> :ok
        {:error, _reason} = error -> error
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

  defp build_event_prompt(event, payload) do
    case payload["prompt"] do
      prompt when is_binary(prompt) and prompt != "" ->
        prompt

      _ ->
        summary = payload["summary"] || event["type"]
        "Process project event #{event["event_id"]} (#{event["type"]}): #{summary}"
    end
  end

  # --- Durable read-only journal reconciliation ---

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

  defp inspect_turn_completion(admission) do
    case TurnOutcome.read(
           admission["sessions_dir"],
           admission["session_id"],
           admission["turn_id"]
         ) do
      {:completed, _} -> :completed
      {:failed, _} -> :failed
      :running -> :running
    end
  end

  # --- Status projection ---

  defp managed_dispatch(%{
         report: nil,
         decision:
           %{"action" => "record_only", "reason" => "dispatched_via_management_connector"} =
             decision
       }) do
    task = decision["dispatch_task"]

    cond do
      not is_binary(task["claim_command_id"]) or task["claim_command_id"] == "" ->
        {:reconcile, "missing_claim_command_id"}

      not is_binary(task["repository"]) or task["repository"] == "" ->
        {:reconcile, "missing_repository_at_receipt"}

      true ->
        {:ready, task}
    end
  end

  defp managed_dispatch(_), do: :none

  defp build_status_response(entry) do
    status = effective_processing_status(entry)

    base = %{
      "event_id" => entry.receipt["event_id"],
      "acceptance" => entry.receipt["acceptance"] || "durable",
      "processing_status" => status
    }

    cond do
      is_map(entry.report) ->
        base
        |> Map.put("decision_id", entry.report["decision_id"])
        |> Map.put("decision", entry.report["decision"])
        |> maybe_put_result(entry.report)

      is_map(entry.decision) ->
        decision_obj =
          %{
            "action" => entry.decision["action"],
            "reason" => entry.decision["reason"]
          }
          |> merge_admission_into_decision(entry.admission)

        decision_obj =
          case managed_dispatch(entry) do
            {:reconcile, reason} ->
              Map.merge(decision_obj, %{
                "dispatch_state" => "pending_reconciliation",
                "reconciliation_reason" => reason
              })

            _ ->
              decision_obj
          end

        base
        |> Map.put("decision_id", entry.decision["decision_id"])
        |> Map.put("decision", decision_obj)

      true ->
        base
    end
  end

  defp merge_admission_into_decision(decision_obj, nil), do: decision_obj

  defp merge_admission_into_decision(decision_obj, admission) do
    decision_obj
    |> Map.put("admission_state", admission["state"])
    |> Map.put("correlation_key", admission["correlation_key"])
    |> maybe_put("thread_id", admission["thread_id"])
    |> maybe_put("turn_id", admission["turn_id"])
    |> maybe_put("error", admission["error"])
  end

  defp maybe_put_result(map, report) do
    if Map.has_key?(report, "result"), do: Map.put(map, "result", report["result"]), else: map
  end

  defp effective_processing_status(%{report: %{"status" => status}})
       when status in ["completed", "failed", "rejected"],
       do: status

  defp effective_processing_status(%{decision: %{"action" => "reject"}}), do: "rejected"
  defp effective_processing_status(%{decision: %{"action" => "record_only"}}), do: "pending"

  defp effective_processing_status(%{
         decision: %{"action" => "trigger_turn"},
         admission: %{"state" => "failed"}
       }),
       do: "failed"

  defp effective_processing_status(%{
         decision: %{"action" => "trigger_turn"},
         admission: %{"state" => "admitted"} = admission
       }) do
    case inspect_turn_completion(admission) do
      :completed -> "completed"
      :failed -> "failed"
      :running -> "processing"
    end
  end

  defp effective_processing_status(%{decision: %{"action" => "trigger_turn"}}), do: "processing"
  defp effective_processing_status(_entry), do: "pending"

  # --- Bounded capacity & pruning ---

  defp ensure_capacity(state, opts) do
    max_events = state.max_events_opt || resolve_max_events(opts)
    retention_seconds = state.retention_opt || resolve_retention_seconds(opts)

    if map_size(state.records) < max_events do
      {:ok, state}
    else
      now_unix = now_unix(opts)
      pruned_state = prune_expired_settled(state, now_unix - retention_seconds)

      if map_size(pruned_state.records) < max_events do
        {:ok, pruned_state}
      else
        {:error,
         Error.new("buffer_full", %{
           "reason" => "inbox_full",
           "capacity" => max_events,
           "retention_seconds" => retention_seconds
         })}
      end
    end
  end

  defp prune_expired_settled(state, cutoff_unix) do
    {evict_ids, kept} =
      Enum.reduce(state.records, {[], %{}}, fn {event_id, entry}, {evict, acc} ->
        if settled?(entry) and settled_unix(entry) < cutoff_unix do
          {[event_id | evict], acc}
        else
          {evict, Map.put(acc, event_id, entry)}
        end
      end)

    Enum.each(evict_ids, fn id -> delete_event_artifacts(state.store_dir, id) end)
    %{state | records: kept}
  end

  defp settled?(entry) do
    effective_processing_status(entry) in ["completed", "failed", "rejected"]
  end

  defp settled_unix(entry) do
    ts =
      get_in(entry, [:report, "reported_at"]) ||
        get_in(entry, [:admission, "admitted_at"]) ||
        get_in(entry, [:decision, "decided_at"]) ||
        get_in(entry, [:receipt, "updated_at"]) ||
        get_in(entry, [:receipt, "received_at"])

    case ts do
      str when is_binary(str) ->
        case DateTime.from_iso8601(str) do
          {:ok, dt, _} -> DateTime.to_unix(dt)
          _ -> 0
        end

      _ ->
        0
    end
  end

  # --- Disk storage (atomic write + fsync) ---

  defp ensure_loaded(state) do
    desired = state.store_dir_opt || default_store_dir()

    if state.store_dir == desired do
      state
    else
      load_from_disk(%{state | store_dir: desired})
    end
  end

  defp load_from_disk(state) do
    dir = state.store_dir || state.store_dir_opt || default_store_dir()

    receipts = read_subdir(dir, "receipts")
    decisions = read_subdir(dir, "decisions")
    admissions = read_subdir(dir, "admissions")
    reports = read_subdir(dir, "reports")

    records =
      Map.new(receipts, fn {event_id, receipt} ->
        {event_id,
         %{
           receipt: receipt,
           decision: Map.get(decisions, event_id),
           admission: Map.get(admissions, event_id),
           report: Map.get(reports, event_id)
         }}
      end)

    %{state | store_dir: dir, records: records}
  end

  defp read_subdir(store_dir, subdir) do
    path = Path.join(store_dir, subdir)

    if File.dir?(path) do
      path
      |> File.ls!()
      |> Enum.filter(&String.ends_with?(&1, ".json"))
      |> Enum.reduce(%{}, fn filename, acc ->
        full = Path.join(path, filename)

        with {:ok, raw} <- File.read(full),
             {:ok, %{"event_id" => event_id} = decoded} when is_binary(event_id) <-
               Formata.JSON.decode(raw) do
          Map.put(acc, event_id, decoded)
        else
          _ -> acc
        end
      end)
    else
      %{}
    end
  end

  defp write_artifact(store_dir, subdir, event_id, payload) do
    dir = Path.join(store_dir, subdir)
    target = Path.join(dir, artifact_filename(event_id))
    tmp = target <> ".#{:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)}.tmp"

    with :ok <- File.mkdir_p(dir),
         {:ok, encoded} <- Sigma.Ai.JSON.encode(payload, pretty: true),
         :ok <- write_and_fsync(tmp, encoded <> "\n"),
         :ok <- File.rename(tmp, target) do
      :ok
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  defp write_and_fsync(path, bytes) do
    case :file.open(path, [:write, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with :ok <- :file.write(fd, bytes),
               :ok <- :file.sync(fd) do
            :ok
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp delete_event_artifacts(store_dir, event_id) do
    filename = artifact_filename(event_id)

    Enum.each(@subdirs, fn subdir ->
      File.rm(Path.join([store_dir, subdir, filename]))
    end)
  end

  defp artifact_filename(event_id) do
    hash = :crypto.hash(:sha256, event_id) |> Base.encode16(case: :lower)
    hash <> ".json"
  end

  defp default_store_dir do
    Path.join([ConfigManager.agent_dir(), "samgita", "project_events"])
  end

  # --- Helpers ---

  defp record_delivery_attempt(receipt, attempt_id, command_id, now) do
    attempts = Map.get(receipt, "delivery_attempts", [])

    attempts =
      if Enum.any?(attempts, &(&1["delivery_attempt_id"] == attempt_id)) do
        attempts
      else
        attempts ++
          [
            %{
              "delivery_attempt_id" => attempt_id,
              "command_id" => command_id,
              "received_at" => now
            }
          ]
      end

    receipt
    |> Map.put("delivery_attempts", attempts)
    |> Map.put("updated_at", now)
  end

  defp run_after_turn_admitted_hook(event_id, turn_id, opts) do
    hook =
      Keyword.get(opts, :after_turn_admitted_hook) ||
        Application.get_env(:sigma_web, :project_event_after_turn_admitted_hook)

    if is_function(hook, 2), do: hook.(event_id, turn_id)
  end

  defp payload_sha256(event) do
    canonical = Map.delete(event, "delivery_attempt_id")

    :crypto.hash(:sha256, :erlang.term_to_binary(canonical, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  defp short_hash(value) do
    :crypto.hash(:sha256, value) |> Base.encode16(case: :lower) |> binary_part(0, 24)
  end

  defp resolve_max_events(opts) do
    Keyword.get(opts, :max_events) ||
      Application.get_env(:sigma_web, :project_event_inbox_max_events, @default_max_events)
  end

  defp resolve_retention_seconds(opts) do
    Keyword.get(opts, :retention_seconds) ||
      Application.get_env(
        :sigma_web,
        :project_event_inbox_retention_seconds,
        @default_retention_seconds
      )
  end

  defp format_admission_error(%Envelope{error: %{code: code, message: msg}}),
    do: "#{code}: #{msg}"

  defp format_admission_error(reason), do: inspect(reason)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp now_iso8601(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt -> DateTime.to_iso8601(dt)
      str when is_binary(str) -> str
      _ -> DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    end
  end

  defp now_unix(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt ->
        DateTime.to_unix(dt)

      str when is_binary(str) ->
        case DateTime.from_iso8601(str) do
          {:ok, dt, _} -> DateTime.to_unix(dt)
          _ -> System.system_time(:second)
        end

      _ ->
        System.system_time(:second)
    end
  end
end
