defmodule Sigma.Agent.Backplane.TurnDiffStore do
  @moduledoc """
  Durable sidecar persistence and evidence-bounded history projection for per-turn
  `apply_patch` diffs (`<transcript_path>.subagents/turn_diffs.json`).

  - New sessions persist confirmed per-turn net diffs as `apply_patch` calls settle,
    so cold recovery and historical replay preserve exact original turn diffs even if
    files are modified later on disk.
  - Legacy logs, failed patches, and unknown-outcome calls display ONLY evidence
    actually present in the journal and tool results.
  """

  @spec path(String.t()) :: String.t()
  def path(transcript_path) when is_binary(transcript_path) do
    Path.join(transcript_path <> ".subagents", "turn_diffs.json")
  end

  @doc """
  Loads persisted per-turn diff records keyed by `turn_id` (read-only).
  """
  @spec load(String.t() | nil) :: %{optional(String.t()) => map()}
  def load(nil), do: %{}
  def load(""), do: %{}

  def load(transcript_path) when is_binary(transcript_path) do
    case File.read(path(transcript_path)) do
      {:ok, content} ->
        case Formata.JSON.decode(content) do
          {:ok, %{"turns" => turns}} when is_map(turns) -> turns
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  @doc """
  Atomically persists or updates one turn's confirmed diff snapshot.
  """
  @spec put_turn(String.t() | nil, map()) :: :ok | {:error, term()}
  def put_turn(nil, _snapshot), do: :ok
  def put_turn("", _snapshot), do: :ok

  def put_turn(transcript_path, %{"turn_id" => turn_id} = snapshot)
      when is_binary(transcript_path) and is_binary(turn_id) do
    file = path(transcript_path)
    dir = Path.dirname(file)

    with :ok <- File.mkdir_p(dir) do
      existing = load(transcript_path)
      updated = Map.put(existing, turn_id, snapshot)
      atomic_write(file, Formata.JSON.encode!(%{"version" => 1, "turns" => updated}))
    end
  end

  @doc """
  Projects ordered per-turn diff summaries for a session from durable `turn_diffs.json`
  and historical journal messages + tool results.

  Evidence rules:
  - Persisted `turn_diffs.json` entries are authoritative for that turn and never
    re-read current disk files.
  - Any `apply_patch` call in a turn with no tool result (and not confirmed/failed)
    is reported in `unconfirmed_patch_calls`.
  - Legacy turns without a persisted `turn_diffs.json` entry report ONLY confirmed
    file paths from structured `apply_patch` tool results (`evidence: "legacy_tool_result_only"`),
    or failed/unconfirmed call counts without fabricating disk diffs.
  """
  @spec project_turns(String.t() | nil, [map()], map()) :: [map()]
  def project_turns(transcript_path, messages, tool_results \\ %{}) when is_list(messages) do
    persisted = load(transcript_path)
    tool_results_map = build_tool_results_map(messages, tool_results)
    calls_by_turn = collect_apply_patch_calls_by_turn(messages)

    ordered_turn_ids =
      (Map.keys(calls_by_turn) ++ Map.keys(persisted))
      |> Enum.uniq()
      |> order_turn_ids(messages, persisted)

    Enum.map(ordered_turn_ids, fn turn_id ->
      calls = Map.get(calls_by_turn, turn_id, [])

      case Map.get(persisted, turn_id) do
        %{} = stored ->
          enrich_persisted_turn(stored, calls, tool_results_map)

        nil ->
          project_legacy_turn(turn_id, calls, tool_results_map)
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp enrich_persisted_turn(stored, calls, tool_results_map) do
    confirmed_ids = MapSet.new(stored["confirmed_patch_calls"] || [])
    failed_ids = MapSet.new(stored["failed_patch_calls"] || [])
    unknown_ids = MapSet.new(stored["unconfirmed_patch_calls"] || [])

    {extra_failed, unconfirmed} =
      Enum.reduce(calls, {[], []}, fn call, {f_acc, u_acc} ->
        cond do
          MapSet.member?(confirmed_ids, call.id) or MapSet.member?(failed_ids, call.id) or
              MapSet.member?(unknown_ids, call.id) ->
            {f_acc, u_acc}

          true ->
            case Map.get(tool_results_map, call.id) do
              {_, true} -> {[call.id | f_acc], u_acc}
              nil -> {f_acc, [call.id | u_acc]}
              _ -> {f_acc, u_acc}
            end
        end
      end)

    stored
    |> Map.put(
      "failed_patch_calls",
      Enum.uniq((stored["failed_patch_calls"] || []) ++ Enum.reverse(extra_failed))
    )
    |> Map.put(
      "unconfirmed_patch_calls",
      Enum.uniq((stored["unconfirmed_patch_calls"] || []) ++ Enum.reverse(unconfirmed))
    )
  end

  defp project_legacy_turn(_turn_id, [], _tool_results_map), do: nil

  defp project_legacy_turn(turn_id, calls, tool_results_map) do
    {confirmed_files, confirmed_ids, failed_ids, unconfirmed_ids} =
      Enum.reduce(calls, {[], [], [], []}, fn call, {files_acc, c_ids, f_ids, u_ids} ->
        case Map.get(tool_results_map, call.id) do
          nil ->
            {files_acc, c_ids, f_ids, [call.id | u_ids]}

          {_text, true} ->
            {files_acc, c_ids, [call.id | f_ids], u_ids}

          {text, false} ->
            case decode_applied_files(text) do
              {:ok, applied} ->
                {files_acc ++ applied, [call.id | c_ids], f_ids, u_ids}

              :error ->
                {files_acc, c_ids, f_ids, [call.id | u_ids]}
            end
        end
      end)

    deduped_files =
      confirmed_files
      |> Enum.uniq_by(&{&1["path"], &1["action"]})
      |> Enum.sort_by(& &1["path"])

    %{
      "turn_id" => turn_id,
      "cwd" => nil,
      "recorded_at" => nil,
      "evidence" => "legacy_tool_result_only",
      "files" => deduped_files,
      "total_additions" => nil,
      "total_deletions" => nil,
      "confirmed_patch_calls" => Enum.reverse(confirmed_ids),
      "failed_patch_calls" => Enum.reverse(failed_ids),
      "unconfirmed_patch_calls" => Enum.reverse(unconfirmed_ids)
    }
  end

  defp decode_applied_files(text) when is_binary(text) do
    case Formata.JSON.decode(text) do
      {:ok, %{"status" => "applied", "files" => files}} when is_list(files) ->
        normalized =
          Enum.map(files, fn f ->
            from = f["from"]
            dest = f["destination"]

            {path, old_path} =
              cond do
                is_binary(from) and from != "" -> {to_string(f["path"] || ""), from}
                is_binary(dest) and dest != "" and dest != f["path"] -> {dest, f["path"]}
                true -> {to_string(f["path"] || ""), nil}
              end

            raw_action = to_string(f["action"] || f["kind"] || "update")

            action =
              case raw_action do
                a when a in ["add", "added"] -> "add"
                a when a in ["delete", "deleted"] -> "delete"
                a when a in ["move", "moved", "rename"] -> "rename"
                _ -> "update"
              end

            %{
              "path" => path,
              "old_path" => old_path,
              "action" => action,
              "additions" => nil,
              "deletions" => nil,
              "patch" => nil
            }
          end)

        {:ok, normalized}

      _ ->
        :error
    end
  end

  defp decode_applied_files(_), do: :error

  defp build_tool_results_map(messages, extra_results) do
    from_messages =
      for %{role: :tool_result, tool_call_id: id} = msg <- messages, is_binary(id), into: %{} do
        text =
          msg.content
          |> List.wrap()
          |> Enum.filter(&(is_map(&1) and Map.get(&1, :type) == :text))
          |> Enum.map_join("", &Map.get(&1, :text, ""))

        {id, {text, msg.is_error == true}}
      end

    from_extra =
      for {id, tuple} <- extra_results, is_binary(id), into: %{} do
        case tuple do
          {text, is_error, _images} -> {id, {text, is_error == true}}
          {text, is_error} -> {id, {text, is_error == true}}
          _ -> {id, {"", false}}
        end
      end

    Map.merge(from_messages, from_extra)
  end

  defp collect_apply_patch_calls_by_turn(messages) do
    Enum.reduce(messages, %{}, fn msg, acc ->
      if msg.role == :assistant do
        turn_id = message_turn_id(msg) || msg.id

        calls =
          for %{type: :tool_call, name: "apply_patch", id: id} = block <- List.wrap(msg.content) do
            %{id: id, arguments: Map.get(block, :arguments)}
          end

        if calls != [] do
          Map.update(acc, turn_id, calls, &(&1 ++ calls))
        else
          acc
        end
      else
        acc
      end
    end)
  end

  defp order_turn_ids(turn_ids, messages, persisted) do
    msg_positions =
      messages
      |> Enum.with_index()
      |> Enum.reduce(%{}, fn {msg, idx}, acc ->
        tid = message_turn_id(msg) || msg.id
        Map.put_new(acc, tid, idx)
      end)

    Enum.sort_by(turn_ids, fn tid ->
      {
        Map.get(msg_positions, tid, 999_999),
        get_in(persisted, [tid, "recorded_at"]) || "",
        tid
      }
    end)
  end

  defp message_turn_id(%{metadata: %{turn_id: id}}) when is_binary(id), do: id
  defp message_turn_id(%{metadata: %{"turn_id" => id}}) when is_binary(id), do: id
  defp message_turn_id(_), do: nil

  defp atomic_write(target, content) do
    tmp = "#{target}.tmp.#{System.unique_integer([:positive, :monotonic])}"

    with :ok <- File.write(tmp, content),
         :ok <- File.rename(tmp, target) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, reason}
    end
  end
end
