defmodule Sigma.Agent.CodeReview do
  @moduledoc """
  Standalone, one-shot code review runner built on Sigma's existing `Sigma.Agent` runtime.

  Each review runs in an isolated, ephemeral, writerless agent whose context is
  assembled strictly from the target workspace, applicable project `AGENTS.md`
  instructions, and the Codex-aligned review rubric — never from the parent
  session's conversation history, queued prompts, or prior tasks.

  Results are persisted durably alongside the parent session via
  `Sigma.Agent.CodeReview.Store` and projected back through an optional callback.
  """

  require Logger

  alias Sigma.Agent
  alias Sigma.Agent.CodeReview.{ReadOnlyTools, Store}
  alias Sigma.Agent.SessionContext
  alias Sigma.Coding.GitWorkspace

  @registry Sigma.Agent.CodeReview.Registry
  @supervisor Sigma.Agent.CodeReview.Supervisor

  # Strictly non-mutating native tool subset: structurally excludes shell execution
  # (`exec_command`, `write_stdin`), `apply_patch`, and all mutators. Read-only
  # repository and Git inspection is supplied by `ReadOnlyTools`.
  @readonly_native_tools ~w(
    clock::curr_time
    get_context_remaining
  )

  @review_rubric """
  You are an independent code reviewer running in a read-only one-shot review session.

  Rules:
  - You have strictly read-only inspection tools (`review_read_file`, `review_list_files`, `review_search_files`, `review_git_inspect`) and cannot modify files, stage changes, or run shell commands.
  - Review ONLY the requested target changes and surrounding context you inspect to verify correctness.
  - Focus on concrete, actionable defects: correctness bugs, race conditions, recovery/state invariants,
    data loss, regressions, missing error handling, and broken edge cases. Ignore style nitpicks.
  - Assign each finding a priority integer:
    - 0 (P0): Critical defect, crash, data corruption, or broken invariant
    - 1 (P1): High-severity bug or regression likely to impact users
    - 2 (P2): Medium-severity defect or edge-case bug
    - 3 (P3): Low-severity concrete issue
  - Return ONLY a single valid JSON object matching this exact schema (no prose outside JSON):
    {
      "overall_correctness": "patch is correct" | "patch is incorrect",
      "overall_explanation": "Concise overall verdict explaining the review conclusion.",
      "overall_confidence_score": 0.0,
      "findings": [
        {
          "title": "Short imperative finding title",
          "body": "Clear technical explanation of the defect and why it happens.",
          "priority": 1,
          "confidence_score": 0.9,
          "code_location": {
            "file_path": "relative/path/to/file.ex",
            "line_range": { "start": 10, "end": 15 }
          }
        }
      ]
    }
  - If no concrete defects are found, return `"findings": []` and `"overall_correctness": "patch is correct"`.
  """

  @doc """
  Lists persisted reviews for a parent session transcript path.
  """
  @spec list(String.t()) :: [map()]
  def list(transcript_path), do: Store.list(transcript_path)

  @doc """
  Returns true if `review_id` currently has a live runner process.
  """
  @spec running?(String.t()) :: boolean()
  def running?(review_id) when is_binary(review_id) do
    Registry.lookup(@registry, {:review, review_id}) != []
  end

  @doc """
  Cancels a running review by `review_id`.
  """
  @spec cancel(String.t()) :: :ok | {:error, :not_running}
  def cancel(review_id) when is_binary(review_id) do
    case Registry.lookup(@registry, {:review, review_id}) do
      [{pid, _}] ->
        send(pid, :cancel_review)
        :ok

      [] ->
        {:error, :not_running}
    end
  end

  @doc """
  Parses `/review ...` composer input into an action:
  - `:open_drawer` for bare `/review`
  - `{:start, target}` for explicit target arguments
  - `{:error, message}` for malformed arguments
  """
  @spec parse_command(String.t()) :: :open_drawer | {:start, map()} | {:error, String.t()}
  def parse_command(input) when is_binary(input) do
    trimmed = String.trim(input)

    case trimmed do
      "/review" ->
        :open_drawer

      "/review " <> rest ->
        parse_review_args(String.trim(rest))

      _ ->
        {:error, "Not a /review command."}
    end
  end

  defp parse_review_args(""), do: :open_drawer
  defp parse_review_args("uncommitted"), do: {:start, %{"type" => "uncommitted"}}

  defp parse_review_args("base " <> branch) do
    branch = String.trim(branch)

    if branch == "",
      do: {:error, "Usage: /review base <branch>"},
      else: {:start, %{"type" => "base_branch", "branch" => branch}}
  end

  defp parse_review_args("branch " <> branch), do: parse_review_args("base " <> branch)

  defp parse_review_args("commit " <> sha) do
    sha = String.trim(sha)

    if sha == "",
      do: {:error, "Usage: /review commit <sha>"},
      else: {:start, %{"type" => "commit", "sha" => sha}}
  end

  defp parse_review_args(instructions) do
    {:start,
     %{
       "type" => "custom",
       "instructions" => instructions,
       "scope" => %{"type" => "uncommitted"}
     }}
  end

  @doc """
  Starts a standalone one-shot review against `cwd` using the existing `Sigma.Agent` runtime.

  Required options:
  - `:parent_session_id` - parent session identifier
  - `:transcript_path` - parent session `.jsonl` path (sidecar store location)
  - `:cwd` - target workspace directory
  - `:target` - target map (`uncommitted`, `base_branch`, `commit`, or `custom`)
  - `:provider` - provider module (`Sigma.Ai.Provider`)
  - `:model` - model spec/id
  - `:provider_options` - provider options keyword list

  Optional:
  - `:agents_context` - project instruction context (`AGENTS.md` content / list)
  - `:on_update` - `fn record -> ... end` callback invoked on state changes
  - `:review_input_opts` - options forwarded to `GitWorkspace.review_input/3`
  - `:timeout_ms` - maximum review wait timeout (default 15 minutes)
  """
  @spec start(keyword()) :: {:ok, map()} | {:error, String.t()}
  def start(opts) when is_list(opts) do
    parent_session_id = Keyword.fetch!(opts, :parent_session_id)
    transcript_path = Keyword.fetch!(opts, :transcript_path)
    cwd = Keyword.fetch!(opts, :cwd)
    target = Keyword.fetch!(opts, :target)
    review_input_opts = Keyword.get(opts, :review_input_opts, [])

    with {:ok, prepared} <- GitWorkspace.review_input(cwd, target, review_input_opts) do
      review_id = "rev_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
      execution_id = "run_" <> (:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower))
      started_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

      initial_record = %{
        "review_id" => review_id,
        "parent_session_id" => parent_session_id,
        "execution_id" => execution_id,
        "cwd" => Path.expand(cwd),
        "target" => prepared.target,
        "snapshot" => prepared.snapshot,
        "status" => "running",
        "verdict" => nil,
        "overall_explanation" => nil,
        "overall_correctness" => nil,
        "overall_confidence_score" => nil,
        "findings" => [],
        "raw_response" => nil,
        "error" => nil,
        "workspace_mutated" => false,
        "workspace_changed_during_review" => false,
        "started_at" => started_at,
        "finished_at" => nil
      }

      case Store.upsert(transcript_path, initial_record) do
        :ok ->
          notify(opts[:on_update], initial_record)

          case Task.Supervisor.start_child(@supervisor, fn ->
                 run_review(initial_record, prepared, opts)
               end) do
            {:ok, _pid} ->
              {:ok, initial_record}

            {:error, reason} ->
              failed =
                finalize_record(initial_record, %{
                  "status" => "failed",
                  "error" => "Could not start review task: #{inspect(reason)}"
                })

              if Store.upsert(transcript_path, failed) == :ok do
                notify(opts[:on_update], failed)
              end

              {:error, failed["error"]}
          end

        {:error, reason} ->
          {:error, "Could not persist review record: #{inspect(reason)}"}
      end
    end
  end

  defp run_review(record, prepared, opts) do
    review_id = record["review_id"]
    transcript_path = Keyword.fetch!(opts, :transcript_path)
    cwd = record["cwd"]
    on_update = Keyword.get(opts, :on_update)
    timeout_ms = Keyword.get(opts, :timeout_ms, 900_000)

    Process.flag(:trap_exit, true)

    {:ok, _} =
      Registry.register(@registry, {:review, review_id}, %{
        parent_session_id: record["parent_session_id"]
      })

    before_mutation = GitWorkspace.mutation_snapshot(cwd)

    agents_context =
      opts
      |> Keyword.get(:agents_context, [])
      |> List.wrap()

    session_context =
      SessionContext.new(
        skills: [],
        agents_context: agents_context ++ [{"Code Review Rubric", @review_rubric}],
        current_date: Date.utc_today()
      )

    review_runtime_path =
      Path.join(transcript_path <> ".subagents", "review_runtime_#{review_id}")

    subagents_opts = [
      repo_path: cwd,
      session_id: "review_#{review_id}",
      writer: nil,
      transcript_path: nil,
      max_concurrent_threads_per_session: 1
    ]

    result =
      try do
        with {:ok, subagents_pid} <- Sigma.Agent.Subagents.start_link(subagents_opts) do
          try do
            agent_opts = [
              session_id: "review_#{review_id}",
              model: Keyword.fetch!(opts, :model),
              provider: Keyword.fetch!(opts, :provider),
              options: Keyword.get(opts, :provider_options, []),
              system_prompt: nil,
              session_context: session_context,
              messages: [],
              tools: ReadOnlyTools.all(),
              native_tools: true,
              allowed_native_tools: @readonly_native_tools,
              native_plugins: nil,
              mcp_servers: %{},
              hook_specs: [],
              cwd: cwd,
              writer: nil,
              transcript_path: nil,
              subagents: subagents_pid,
              backplane_runtime_path: review_runtime_path
            ]

            case Agent.start_link(agent_opts) do
              {:ok, agent_pid} ->
                try do
                  :ok = Agent.subscribe(agent_pid)
                  prompt = build_review_prompt(record, prepared)

                  case Agent.prompt(agent_pid, prompt) do
                    {:accepted, %{turn_id: turn_id}} ->
                      await_review_completion(agent_pid, %{
                        assistant_texts: [],
                        mutating_tool_called: false,
                        turn_id: turn_id,
                        timeout_ms: timeout_ms
                      })

                    :ok ->
                      await_review_completion(agent_pid, %{
                        assistant_texts: [],
                        mutating_tool_called: false,
                        turn_id: nil,
                        timeout_ms: timeout_ms
                      })

                    {:rejected, reason} ->
                      {:failed, "Review agent rejected prompt: #{inspect(reason)}", false}

                    {:error, reason} ->
                      {:failed, "Review agent rejected prompt: #{inspect(reason)}", false}
                  end
                after
                  stop_agent(agent_pid)
                end

              {:error, reason} ->
                {:failed, "Could not start review agent: #{inspect(reason)}", false}
            end
          after
            stop_agent(subagents_pid)
            File.rm_rf(review_runtime_path)
          end
        else
          {:error, reason} ->
            File.rm_rf(review_runtime_path)
            {:failed, "Could not start review subagent host: #{inspect(reason)}", false}
        end
      catch
        kind, reason ->
          File.rm_rf(review_runtime_path)
          {:unknown, "Review runner terminated unexpectedly (#{kind}): #{inspect(reason)}", false}
      end

    after_mutation = GitWorkspace.mutation_snapshot(cwd)
    workspace_changed_during_review? = mutation_detected?(before_mutation, after_mutation)

    final_record =
      case result do
        {:completed, text, mutating_tool?} ->
          build_completed_record(record, text, mutating_tool?, workspace_changed_during_review?)

        {:cancelled, mutating_tool?} ->
          finalize_record(record, %{
            "status" => "cancelled",
            "error" => "Review was cancelled before completion.",
            "workspace_mutated" => mutating_tool?,
            "workspace_changed_during_review" => workspace_changed_during_review?
          })

        {:failed, reason, mutating_tool?} ->
          finalize_record(record, %{
            "status" => "failed",
            "error" => reason,
            "workspace_mutated" => mutating_tool?,
            "workspace_changed_during_review" => workspace_changed_during_review?
          })

        {:unknown, reason, mutating_tool?} ->
          finalize_record(record, %{
            "status" => "unknown",
            "error" => reason,
            "workspace_mutated" => mutating_tool?,
            "workspace_changed_during_review" => workspace_changed_during_review?
          })
      end

    case Store.upsert(transcript_path, final_record) do
      :ok ->
        notify(on_update, final_record)

      {:error, reason} ->
        Logger.warning("Failed to persist terminal review #{review_id}: #{inspect(reason)}")
        :ok
    end
  end

  defp await_review_completion(agent_pid, acc) do
    ref = Process.monitor(agent_pid)

    try do
      do_await(agent_pid, ref, acc)
    after
      Process.demonitor(ref, [:flush])
    end
  end

  defp do_await(agent_pid, ref, acc) do
    receive do
      :cancel_review ->
        safe_abort(agent_pid)
        await_cancel_settled(agent_pid, ref)
        {:cancelled, acc.mutating_tool_called}

      {:tool_execution_start, _id, name, _args} ->
        allowed_tools = @readonly_native_tools ++ ReadOnlyTools.names()
        mutating? = acc.mutating_tool_called or name not in allowed_tools
        do_await(agent_pid, ref, %{acc | mutating_tool_called: mutating?})

      {:message_end, %{role: :assistant, content: content}} ->
        text = extract_text(content)
        texts = if text != "", do: [text | acc.assistant_texts], else: acc.assistant_texts
        do_await(agent_pid, ref, %{acc | assistant_texts: texts})

      {:turn_completed, _turn_id} ->
        await_agent_end(agent_pid, ref)
        final_text = acc.assistant_texts |> Enum.reverse() |> List.last() || ""
        {:completed, final_text, acc.mutating_tool_called}

      {:turn_cancelled} ->
        await_agent_end(agent_pid, ref)
        {:cancelled, acc.mutating_tool_called}

      {:turn_failed, _turn_id} ->
        await_agent_end(agent_pid, ref)
        {:failed, "Review turn failed.", acc.mutating_tool_called}

      {:turn_error, reason} ->
        await_agent_end(agent_pid, ref)
        {:failed, format_turn_error(reason), acc.mutating_tool_called}

      {:agent_end, _messages} ->
        # Fallback if a provider finishes without sending turn_completed first
        receive do
          {:turn_completed, _} ->
            final_text = acc.assistant_texts |> Enum.reverse() |> List.last() || ""
            {:completed, final_text, acc.mutating_tool_called}

          {:turn_failed, _} ->
            {:failed, "Review turn failed.", acc.mutating_tool_called}

          {:turn_cancelled} ->
            {:cancelled, acc.mutating_tool_called}

          {:turn_error, reason} ->
            {:failed, format_turn_error(reason), acc.mutating_tool_called}
        after
          50 ->
            case acc.assistant_texts do
              [latest | _] ->
                {:completed, latest, acc.mutating_tool_called}

              [] ->
                {:unknown, "Review ended without a confirmed terminal outcome.",
                 acc.mutating_tool_called}
            end
        end

      {:DOWN, ^ref, :process, ^agent_pid, reason} ->
        {:unknown, "Review agent process exited unexpectedly: #{inspect(reason)}",
         acc.mutating_tool_called}
    after
      acc.timeout_ms ->
        safe_abort(agent_pid)
        {:unknown, "Review timed out before reaching a terminal state.", acc.mutating_tool_called}
    end
  end

  defp build_review_prompt(record, prepared) do
    target = record["target"]
    snapshot = record["snapshot"]

    custom_block =
      case target do
        %{"type" => "custom", "instructions" => instructions} when is_binary(instructions) ->
          "\nCustom review instructions from the user:\n#{instructions}\n"

        _ ->
          ""
      end

    completeness_note =
      if snapshot["input_complete"] == false do
        reasons = Enum.join(snapshot["omitted_reasons"] || [], "; ")

        "\nNote: Some review input was omitted or truncated (#{reasons}). Mention any resulting blind spots in overall_explanation.\n"
      else
        ""
      end

    """
    Perform a standalone, read-only code review of the following target.

    Target: #{target["label"]}
    Workspace: #{record["cwd"]}
    Snapshot ID: #{snapshot["snapshot_id"]}
    Files in scope: #{snapshot["file_count"]}
    #{custom_block}#{completeness_note}
    === TARGET DIFF / CONTENT ===
    #{prepared.content}
    === END TARGET DIFF / CONTENT ===

    Respond with ONLY the JSON review object specified in the rubric.
    """
  end

  defp build_completed_record(record, raw_text, true, workspace_changed_during_review?) do
    finalize_record(record, %{
      "status" => "failed",
      "verdict" => nil,
      "error" =>
        "Review violated read-only invariant by invoking a non-read-only tool and cannot be marked completed.",
      "raw_response" => raw_text,
      "workspace_mutated" => true,
      "workspace_changed_during_review" => workspace_changed_during_review?
    })
  end

  defp build_completed_record(record, raw_text, false, workspace_changed_during_review?) do
    case parse_review_output(raw_text, record["cwd"]) do
      {:ok, parsed} ->
        input_complete? = get_in(record, ["snapshot", "input_complete"]) != false

        status =
          if input_complete?, do: "completed", else: "partial_input"

        verdict =
          if parsed.findings == [], do: "clean", else: "findings"

        finalize_record(record, %{
          "status" => status,
          "verdict" => verdict,
          "overall_explanation" => parsed.overall_explanation,
          "overall_correctness" => parsed.overall_correctness,
          "overall_confidence_score" => parsed.overall_confidence_score,
          "findings" => parsed.findings,
          "raw_response" => raw_text,
          "workspace_mutated" => false,
          "workspace_changed_during_review" => workspace_changed_during_review?
        })

      {:error, reason} ->
        finalize_record(record, %{
          "status" => "failed",
          "error" => "Review output could not be parsed as structured findings: #{reason}",
          "raw_response" => raw_text,
          "workspace_mutated" => false,
          "workspace_changed_during_review" => workspace_changed_during_review?
        })
    end
  end

  @doc false
  def parse_review_output(text, cwd) when is_binary(text) do
    json_str = extract_json_object(String.trim(text))

    case Formata.JSON.decode(json_str) do
      {:ok, %{"findings" => findings} = map} when is_list(findings) ->
        normalized_findings =
          findings
          |> Enum.map(&normalize_finding(&1, cwd))
          |> Enum.reject(&is_nil/1)
          |> Enum.sort_by(fn f -> {f["priority"], f["file"] || "", f["line_start"] || 0} end)

        {:ok,
         %{
           overall_explanation:
             to_string(
               map["overall_explanation"] ||
                 if(normalized_findings == [],
                   do: "No concrete defects found.",
                   else: "Found #{length(normalized_findings)} issue(s)."
                 )
             ),
           overall_correctness: map["overall_correctness"],
           overall_confidence_score: normalize_float(map["overall_confidence_score"]),
           findings: normalized_findings
         }}

      {:ok, _other} ->
        {:error, "missing `findings` array"}

      {:error, _} ->
        {:error, "invalid JSON"}
    end
  end

  def parse_review_output(_, _cwd), do: {:error, "empty response"}

  defp extract_json_object(text) do
    case Regex.run(~r/```(?:json)?\s*(\{.*\})\s*```/s, text) do
      [_, inner] ->
        inner

      _ ->
        case {:binary.match(text, "{"), find_last_brace(text)} do
          {{start_idx, _}, end_idx} when is_integer(end_idx) and end_idx > start_idx ->
            binary_part(text, start_idx, end_idx - start_idx + 1)

          _ ->
            text
        end
    end
  end

  defp find_last_brace(text) do
    case :binary.matches(text, "}") do
      [] -> nil
      matches -> matches |> List.last() |> elem(0)
    end
  end

  defp normalize_finding(item, cwd) when is_map(item) do
    loc = item["code_location"] || %{}
    range = loc["line_range"] || %{}

    raw_file =
      loc["file_path"] ||
        loc["relative_file_path"] ||
        loc["absolute_file_path"] ||
        item["file"] ||
        item["path"]

    file = normalize_relative_path(raw_file, cwd)
    line_start = normalize_pos_int(range["start"] || item["line_start"] || item["line"])
    line_end = normalize_pos_int(range["end"] || item["line_end"]) || line_start

    priority =
      case item["priority"] do
        p when is_integer(p) and p >= 0 and p <= 3 -> p
        "P0" -> 0
        "P1" -> 1
        "P2" -> 2
        "P3" -> 3
        _ -> 2
      end

    title = String.trim(to_string(item["title"] || "Finding"))
    body = String.trim(to_string(item["body"] || item["description"] || ""))

    if title == "" and body == "" do
      nil
    else
      %{
        "title" => title,
        "body" => body,
        "priority" => priority,
        "confidence_score" => normalize_float(item["confidence_score"]),
        "file" => file,
        "line_start" => line_start,
        "line_end" => line_end
      }
    end
  end

  defp normalize_finding(_, _cwd), do: nil

  defp normalize_relative_path(nil, _cwd), do: nil

  defp normalize_relative_path(path, cwd) when is_binary(path) do
    trimmed = String.trim(path)

    cond do
      trimmed == "" ->
        nil

      is_binary(cwd) and String.starts_with?(trimmed, cwd <> "/") ->
        Path.relative_to(trimmed, cwd)

      true ->
        trimmed
    end
  end

  defp normalize_pos_int(n) when is_integer(n) and n > 0, do: n

  defp normalize_pos_int(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp normalize_pos_int(_), do: nil

  defp normalize_float(n) when is_float(n), do: n
  defp normalize_float(n) when is_integer(n), do: n * 1.0
  defp normalize_float(_), do: nil

  defp extract_text(content) when is_binary(content), do: content

  defp extract_text(content) when is_list(content) do
    content
    |> Enum.filter(&(is_map(&1) and Map.get(&1, :type) == :text))
    |> Enum.map_join("", &Map.get(&1, :text, ""))
  end

  defp extract_text(_), do: ""

  defp mutation_detected?({:ok, before_snap}, {:ok, after_snap}), do: before_snap != after_snap
  defp mutation_detected?(_, _), do: false

  defp finalize_record(record, updates) do
    finished_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    record |> Map.merge(updates) |> Map.put("finished_at", finished_at)
  end

  defp notify(fun, record) when is_function(fun, 1) do
    fun.(record)
  rescue
    _ -> :ok
  end

  defp notify(_, _), do: :ok

  defp safe_abort(pid) do
    if Process.alive?(pid), do: Agent.cancel(pid)
  catch
    _, _ -> :ok
  end

  defp await_cancel_settled(agent_pid, ref) do
    receive do
      {:agent_end, _} -> :ok
      {:DOWN, ^ref, :process, ^agent_pid, _} -> :ok
    after
      2_000 -> :ok
    end
  end

  defp await_agent_end(agent_pid, ref) do
    receive do
      {:agent_end, _} -> :ok
      {:DOWN, ^ref, :process, ^agent_pid, _} -> :ok
    after
      2_000 -> :ok
    end
  end

  defp stop_agent(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
  catch
    _, _ -> :ok
  end

  defp format_turn_error(%{message: msg}) when is_binary(msg), do: msg
  defp format_turn_error(reason) when is_binary(reason), do: reason
  defp format_turn_error(reason), do: inspect(reason)
end
