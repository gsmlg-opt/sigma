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

  alias Sigma.Agent.ToolCallIndex

  @outcomes ~w(confirmed_patch_calls failed_patch_calls unconfirmed_patch_calls)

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
    case read_turns(transcript_path) do
      {:ok, turns} -> Map.filter(turns, &valid_turn?/1)
      {:error, _} -> %{}
    end
  end

  defp valid_turn?({id, %{"turn_id" => id, "files" => files} = turn}) do
    is_list(files) and Enum.all?(files, &valid_file?/1) and
      (is_nil(turn["cwd"]) or is_binary(turn["cwd"])) and
      Enum.all?(@outcomes, fn key ->
        is_list(turn[key]) and Enum.all?(turn[key], &is_binary/1)
      end)
  end

  defp valid_turn?(_), do: false

  # Skip damaged records on display, but never overwrite or silently migrate them.
  defp read_for_write(path) do
    with {:ok, turns} <- read_turns(path) do
      if Enum.all?(turns, &valid_turn?/1), do: {:ok, turns}, else: {:error, :invalid_turn_diffs}
    end
  end

  defp read_turns(transcript_path) do
    case File.read(path(transcript_path)) do
      {:ok, content} ->
        case Formata.JSON.decode(content) do
          {:ok, %{"version" => 1, "turns" => turns}} when is_map(turns) -> {:ok, turns}
          _ -> {:error, :invalid_turn_diffs}
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, _} = error ->
        error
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
    with {:ok, existing} <- read_for_write(transcript_path) do
      write_turns(transcript_path, Map.put(existing, turn_id, snapshot))
    end
  end

  @doc "Copies only complete net diffs represented in the fork's selected journal."
  def fork(source, target) do
    with {:ok, turns} when map_size(turns) > 0 <- read_for_write(source),
         {:ok, snapshot} <- apply(Sigma.Session.Log, :snapshot, [target]) do
      selected =
        for {id, _, %{} = turn} <- selected_turns(snapshot.display_messages, turns),
            into: %{},
            do: {id, turn}

      write_turns(target, selected)
    else
      {:ok, _empty} -> :ok
      {:error, _} = error -> error
    end
  end

  defp write_turns(_path, turns) when map_size(turns) == 0, do: :ok

  defp write_turns(transcript_path, turns) do
    file = path(transcript_path)

    with :ok <- File.mkdir_p(Path.dirname(file)) do
      atomic_write(file, Formata.JSON.encode!(%{"version" => 1, "turns" => turns}))
    end
  end

  @doc """
  Projects ordered per-turn diff summaries for a session from durable `turn_diffs.json`
  and historical journal messages + tool results.

  Evidence rules:
  - Persisted net diffs must cover the selected calls exactly. Never re-read
    current disk files or include a later patch from an unselected branch.
  - Any `apply_patch` call in a turn with no tool result (and not confirmed/failed)
    is reported in `unconfirmed_patch_calls`.
  - Legacy turns without a persisted `turn_diffs.json` entry report ONLY confirmed
    file paths from structured `apply_patch` tool results (`evidence: "legacy_tool_result_only"`),
    or failed/unconfirmed call counts without fabricating disk diffs.
  """
  @spec project_turns(String.t() | nil, [map()], map()) :: [map()]
  def project_turns(transcript_path, messages, tool_results \\ %{}) when is_list(messages) do
    turns = selected_turns(messages, load(transcript_path))

    results =
      if Enum.any?(turns, &match?({_, _, nil}, &1)) do
        calls = Enum.flat_map(turns, fn {_, calls, _} -> calls end)
        build_tool_results_map(messages, tool_results, calls)
      else
        %{}
      end

    Enum.map(turns, fn
      {id, calls, nil} -> project_legacy_turn(id, calls, results)
      {_, _, stored} -> stored
    end)
  end

  # The same turn can span several Provider requests. A cut inside it must
  # never expose the net diff of a later, unselected request.
  defp selected_turns(messages, persisted) do
    assistants = Enum.filter(messages, &(&1.role == :assistant))
    grouped = Enum.group_by(assistants, &turn_id/1)

    assistants
    |> Enum.map(&turn_id/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn id ->
      selected = Map.fetch!(grouped, id)
      calls = patch_calls(selected)

      case selected_diff(persisted[id], id, selected, calls) do
        nil when calls == [] -> []
        stored -> [{id, calls, stored}]
      end
    end)
  end

  defp patch_calls(messages) do
    for msg <- messages,
        %{type: :tool_call, name: "apply_patch", id: id} <- List.wrap(msg.content) do
      %{id: id, key: ToolCallIndex.key(msg, id)}
    end
  end

  defp selected_diff(%{"turn_id" => id, "files" => files} = stored, id, messages, calls)
       when is_list(files) do
    direct = MapSet.new(calls, & &1.id)
    parents = stored["nested_patch_parents"]

    code_mode =
      for msg <- messages,
          %{type: :tool_call, name: name} <- List.wrap(msg.content),
          name in ["exec", "wait"],
          into: MapSet.new(),
          do: msg.id

    # Older nested calls have no persisted parent. Only a completed response
    # proves that the selected branch includes the entire Code Mode turn.
    complete_legacy =
      is_nil(parents) and MapSet.size(code_mode) > 0 and
        Map.get(List.last(messages), :stop_reason) in [:stop, "stop"]

    covered? = fn call_id ->
      MapSet.member?(direct, call_id) or complete_legacy or
        (is_map(parents) and MapSet.member?(code_mode, parents[call_id]))
    end

    recorded = MapSet.new(Enum.flat_map(@outcomes, &stored[&1]))

    if MapSet.size(recorded) > 0 and MapSet.subset?(direct, recorded) and
         Enum.all?(recorded, covered?),
       do: stored
  end

  defp selected_diff(_, _, _, _), do: nil

  defp project_legacy_turn(turn_id, calls, tool_results_map) do
    {confirmed_files, confirmed_ids, failed_ids, unconfirmed_ids} =
      Enum.reduce(calls, {[], [], [], []}, fn call, {files_acc, c_ids, f_ids, u_ids} ->
        case tool_results_map[call.key] do
          nil ->
            {files_acc, c_ids, f_ids, [call.id | u_ids]}

          {text, error?} ->
            case decode_patch_result(text, error?) do
              {:ok, applied} ->
                {Enum.map(applied, &legacy_file/1) ++ files_acc, [call.id | c_ids], f_ids, u_ids}

              {:error, _} ->
                {files_acc, c_ids, [call.id | f_ids], u_ids}

              {:unconfirmed, _} ->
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

  @doc "Validates structured patch results before either chat or history projects them."
  def decode_patch_result(text, error?) do
    case is_binary(text) && Formata.JSON.decode(text) do
      {:ok, %{"error" => %{"class" => "unknown_outcome"} = error}} ->
        {:unconfirmed, message_or(error["message"], "Patch outcome is unconfirmed.")}

      {:ok, %{"error" => %{"message" => message}}} when is_binary(message) ->
        {:error, message_or(message, "Patch failed.")}

      _ when error? == true ->
        {:error, message_or(text, "Patch failed.")}

      {:ok, %{"status" => "applied", "files" => [_ | _] = files}} ->
        if Enum.all?(files, &valid_file?/1),
          do: {:ok, files},
          else: {:unconfirmed, "Patch result contains invalid file details."}

      _ ->
        {:unconfirmed, "Tool returned a response without structured patch confirmation."}
    end
  end

  defp message_or(text, fallback) do
    case is_binary(text) && String.trim(text) do
      message when is_binary(message) and message != "" -> message
      _ -> fallback
    end
  end

  defp valid_file?(%{"path" => path} = file) when is_binary(path) and path != "" do
    Enum.all?(~w(from destination action kind old_path), fn key ->
      is_nil(file[key]) or (is_binary(file[key]) and file[key] != "")
    end) and
      Enum.all?(~w(patch content_unavailable_reason), &(is_nil(file[&1]) or is_binary(file[&1])))
  end

  defp valid_file?(_), do: false

  defp legacy_file(f) do
    from = f["from"]
    dest = f["destination"]

    {path, old_path} =
      cond do
        is_binary(from) and from != "" -> {f["path"], from}
        is_binary(dest) and dest != "" and dest != f["path"] -> {dest, f["path"]}
        true -> {f["path"], nil}
      end

    raw_action = f["action"] || f["kind"] || "update"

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
  end

  defp build_tool_results_map(messages, extra_results, calls) do
    pairs = ToolCallIndex.history(messages)

    history =
      for {msg, {:matched, key}} <- pairs.entries, into: %{} do
        text =
          case msg.content do
            text when is_binary(text) ->
              text

            blocks ->
              for %{type: :text, text: part} <- List.wrap(blocks),
                  is_binary(part),
                  into: "",
                  do: part
          end

        {key, {text, msg.is_error == true}}
      end

    counts = Enum.frequencies_by(calls, & &1.id)

    Enum.reduce(calls, history, fn call, results ->
      # Older live projections have only a call id and cannot disambiguate reuse.
      case extra_results[call.key] || if(counts[call.id] == 1, do: extra_results[call.id]) do
        {text, error, _images} -> Map.put_new(results, call.key, {text, error == true})
        {text, error} -> Map.put_new(results, call.key, {text, error == true})
        _ -> results
      end
    end)
  end

  defp turn_id(message), do: ToolCallIndex.turn_id(message) || message.id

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
