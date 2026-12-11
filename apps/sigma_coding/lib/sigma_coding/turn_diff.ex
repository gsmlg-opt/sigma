defmodule Sigma.Coding.TurnDiff do
  @moduledoc """
  Pure per-turn net file diff accumulator for confirmed `apply_patch` operations.

  Tracks logical file state transitions (add, update, rename/move, delete, revert)
  within one `{turn_id, cwd}` scope:
  - Contiguous same-turn edits collapse to their net diff (`before -> after`).
  - Add-then-delete, update-then-revert, and round-trip renames cancel out to zero net diff.
  - Interleaved edits from another session/process (`prev.after != next.before`) keep
    distinct segments so foreign edits are never attributed to this turn.
  - `exec_command` mutations are intentionally excluded in v1 and remain in the
    workspace Git diff view.
  """

  @max_diff_lines 4_000
  @max_patch_bytes 128_000

  @type content :: binary() | :absent | :unavailable

  @type transition :: %{
          required(:kind) => :add | :update | :delete | :move,
          required(:path) => String.t(),
          required(:destination) => String.t() | nil,
          required(:before_bytes) => content(),
          required(:after_bytes) => content(),
          optional(:content_unavailable_reason) => String.t() | nil
        }

  @type t :: %{
          turn_id: String.t(),
          cwd: String.t(),
          files: %{optional(String.t()) => map()},
          confirmed_calls: [String.t()],
          failed_calls: [String.t()],
          unconfirmed_calls: [String.t()]
        }

  @spec new(String.t(), String.t()) :: t()
  def new(turn_id, cwd) when is_binary(turn_id) and is_binary(cwd) do
    %{
      turn_id: turn_id,
      cwd: Path.expand(cwd),
      files: %{},
      confirmed_calls: [],
      failed_calls: [],
      unconfirmed_calls: []
    }
  end

  @doc """
  Records a confirmed `apply_patch` invocation and folds its file transitions into net state.
  """
  @spec record_confirmed(t(), String.t(), [transition()]) :: t()
  def record_confirmed(state, call_id, transitions)
      when is_map(state) and is_binary(call_id) and is_list(transitions) do
    files = Enum.reduce(transitions, state.files, &apply_transition/2)
    confirmed = append_unique(state.confirmed_calls, call_id)
    %{state | files: files, confirmed_calls: confirmed}
  end

  @doc "Records a failed or uncertain call and any files the backend confirmed before failure."
  def record_failure(state, call_id, transitions, outcome) when outcome in [:failed, :unknown] do
    files = Enum.reduce(transitions, state.files, &apply_transition/2)
    field = if outcome == :unknown, do: :unconfirmed_calls, else: :failed_calls
    state |> Map.put(:files, files) |> Map.update!(field, &append_unique(&1, call_id))
  end

  def record_failed(state, call_id), do: record_failure(state, call_id, [], :failed)

  @doc """
  Produces a durable, JSON-serializable snapshot of this turn's confirmed net diff.
  """
  @spec snapshot(t()) :: map()
  def snapshot(state) when is_map(state) do
    file_entries =
      state.files
      |> Map.values()
      |> Enum.map(&render_file_entry/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort_by(& &1["path"])

    counts_known? = Enum.all?(file_entries, &is_integer(&1["additions"]))

    %{
      "turn_id" => state.turn_id,
      "cwd" => state.cwd,
      "recorded_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "evidence" => "confirmed_apply_patch",
      "files" => file_entries,
      "total_additions" =>
        if(counts_known?, do: Enum.reduce(file_entries, 0, &(&1["additions"] + &2))),
      "total_deletions" =>
        if(counts_known?, do: Enum.reduce(file_entries, 0, &(&1["deletions"] + &2))),
      "confirmed_patch_calls" => state.confirmed_calls,
      "failed_patch_calls" => state.failed_calls,
      "unconfirmed_patch_calls" => state.unconfirmed_calls
    }
  end

  # --- Net transition folding ---

  defp apply_transition(%{path: path, destination: dest} = tr, files) do
    target_path = if is_binary(dest) and dest != "" and dest != path, do: dest, else: path

    if target_path != path and Map.has_key?(files, target_path) do
      # The destination already has this turn's own history. Keep both paths:
      # the source was removed and the destination's contents were replaced.
      removal = %{tr | kind: :delete, destination: nil, after_bytes: :absent}

      replacement =
        Map.merge(tr, %{
          kind: :update,
          path: target_path,
          destination: nil,
          before_bytes: :unavailable,
          content_unavailable_reason: "destination_preimage_unavailable"
        })

      files = apply_file_transition(removal, path, files)
      files = apply_file_transition(replacement, target_path, files)
      Map.update!(files, target_path, &Map.put(&1, :moved_from, path))
    else
      apply_file_transition(tr, target_path, files)
    end
  end

  defp apply_file_transition(%{path: path} = tr, target_path, files) do
    reason = Map.get(tr, :content_unavailable_reason)
    kind = Map.get(tr, :kind, :update)

    {existing, files} = Map.pop(files, path)

    updated =
      case existing do
        nil ->
          %{
            origin_path: path,
            current_path: target_path,
            origin_kind: kind,
            last_kind: kind,
            segments: [
              %{
                old_path: path,
                new_path: target_path,
                before_bytes: tr.before_bytes,
                after_bytes: tr.after_bytes,
                content_unavailable_reason: reason
              }
            ]
          }

        entry ->
          segments =
            fold_segment(
              entry.segments,
              path,
              target_path,
              tr.before_bytes,
              tr.after_bytes,
              reason
            )

          %{entry | current_path: target_path, last_kind: kind, segments: segments}
      end

    if noop_entry?(updated) do
      files
    else
      Map.put(files, target_path, updated)
    end
  end

  defp fold_segment([last | rest], old_path, new_path, before, after_write, reason) do
    if before != :unavailable and last.after_bytes == before do
      [
        %{
          last
          | new_path: new_path,
            after_bytes: after_write,
            content_unavailable_reason: last.content_unavailable_reason || reason
        }
        | rest
      ]
    else
      [
        %{
          old_path: old_path,
          new_path: new_path,
          before_bytes: before,
          after_bytes: after_write,
          content_unavailable_reason: reason
        },
        last | rest
      ]
    end
  end

  defp noop_entry?(%{origin_kind: :add, last_kind: :delete, segments: segments}) do
    List.last(segments).before_bytes == :absent and hd(segments).after_bytes == :absent
  end

  defp noop_entry?(%{
         origin_path: origin_path,
         current_path: current_path,
         segments: [%{before_bytes: b, after_bytes: a}]
       })
       when b != :unavailable and a != :unavailable do
    cond do
      b == :absent and a == :absent -> true
      origin_path == current_path and b == a -> true
      true -> false
    end
  end

  defp noop_entry?(_), do: false

  # --- Rendering unified diff from confirmed before/after content ---

  defp render_file_entry(entry) do
    segments = Enum.reverse(entry.segments)
    first = hd(segments)
    last = List.last(segments)
    renamed? = entry.origin_path != entry.current_path

    action =
      cond do
        Map.has_key?(entry, :moved_from) and entry.last_kind != :delete ->
          "rename"

        first.before_bytes == :absent and last.after_bytes != :absent ->
          "add"

        last.after_bytes == :absent and first.before_bytes != :absent ->
          "delete"

        first.before_bytes == :unavailable and entry.origin_kind == :add and
          entry.last_kind != :delete and not renamed? ->
          "add"

        entry.last_kind == :delete ->
          "delete"

        renamed? ->
          "rename"

        true ->
          "update"
      end

    content_unavailable? =
      Enum.any?(segments, fn seg ->
        seg.before_bytes == :unavailable or seg.after_bytes == :unavailable
      end)

    interleaved? =
      segments
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.any?(fn [a, b] ->
        a.after_bytes != :unavailable and b.before_bytes != :unavailable and
          a.after_bytes != b.before_bytes
      end)

    if content_unavailable? do
      reason =
        Enum.find_value(segments, "content_unavailable", fn seg ->
          Map.get(seg, :content_unavailable_reason)
        end)

      %{
        "path" => entry.current_path,
        "old_path" => if(renamed?, do: entry.origin_path, else: Map.get(entry, :moved_from)),
        "action" => action,
        "additions" => nil,
        "deletions" => nil,
        "interleaved" => interleaved?,
        "truncated" => false,
        "content_status" => "unavailable",
        "content_unavailable" => true,
        "content_unavailable_reason" => reason,
        "patch" => nil
      }
    else
      {patch_parts, total_adds, total_dels, truncated?} =
        Enum.reduce(segments, {[], 0, 0, false}, fn seg, {parts, adds, dels, trunc} ->
          {patch, a, d, t} =
            build_unified_diff(seg.old_path, seg.new_path, seg.before_bytes, seg.after_bytes)

          {[patch | parts], adds + a, dels + d, trunc or t}
        end)

      full_patch = patch_parts |> Enum.reverse() |> Enum.reject(&(&1 == "")) |> Enum.join("\n")

      {full_patch, truncated?} =
        if byte_size(full_patch) > @max_patch_bytes do
          prefix = binary_part(full_patch, 0, @max_patch_bytes)

          case :unicode.characters_to_binary(prefix) do
            {:incomplete, valid, _} -> {valid, true}
            valid when is_binary(valid) -> {valid, true}
          end
        else
          {full_patch, truncated?}
        end

      %{
        "path" => entry.current_path,
        "old_path" => if(renamed?, do: entry.origin_path, else: Map.get(entry, :moved_from)),
        "action" => action,
        "additions" => total_adds,
        "deletions" => total_dels,
        "interleaved" => interleaved?,
        "truncated" => truncated?,
        "content_status" => "available",
        "content_unavailable" => false,
        "patch" => full_patch
      }
    end
  end

  @doc false
  @spec build_unified_diff(String.t(), String.t(), content(), content()) ::
          {String.t(), non_neg_integer(), non_neg_integer(), boolean()}
  def build_unified_diff(old_path, new_path, before_bytes, after_bytes) do
    old_header = if(before_bytes == :absent, do: "/dev/null", else: "a/#{old_path}")
    new_header = if(after_bytes == :absent, do: "/dev/null", else: "b/#{new_path}")

    old_lines = split_lines(before_bytes)
    new_lines = split_lines(after_bytes)

    cond do
      length(old_lines) + length(new_lines) > @max_diff_lines ->
        adds = max(length(new_lines) - length(old_lines), 0)
        dels = max(length(old_lines) - length(new_lines), 0)

        header =
          "diff --git a/#{old_path} b/#{new_path}\n--- #{old_header}\n+++ #{new_header}\n@@ -1,#{length(old_lines)} +1,#{length(new_lines)} @@\n(diff truncated: exceeds #{@max_diff_lines} lines)\n"

        {header, adds, dels, true}

      before_bytes == after_bytes and old_path != new_path ->
        header =
          "diff --git a/#{old_path} b/#{new_path}\nsimilarity index 100%\nrename from #{old_path}\nrename to #{new_path}\n"

        {header, 0, 0, false}

      true ->
        ops = List.myers_difference(old_lines, new_lines)
        {hunks, adds, dels} = format_myers_hunks(ops)

        rename_meta =
          if old_path != new_path and before_bytes != :absent and after_bytes != :absent,
            do: "rename from #{old_path}\nrename to #{new_path}\n",
            else: ""

        header =
          "diff --git a/#{old_path} b/#{new_path}\n#{rename_meta}--- #{old_header}\n+++ #{new_header}\n"

        {header <> Enum.join(hunks, ""), adds, dels, false}
    end
  end

  defp split_lines(:absent), do: []
  defp split_lines(""), do: []

  defp split_lines(bin) when is_binary(bin) do
    lines = String.split(bin, "\n")
    if List.last(lines) == "", do: Enum.drop(lines, -1), else: lines
  end

  defp format_myers_hunks(ops) do
    # Expand Myers ops into indexed line entries: {:eq | :del | :ins, old_ln, new_ln, text}
    {entries_rev, _o, _n, adds, dels} =
      Enum.reduce(ops, {[], 1, 1, 0, 0}, fn
        {:eq, lines}, {acc, o, n, a, d} ->
          {acc, o, n} =
            Enum.reduce(lines, {acc, o, n}, fn line, {l_acc, lo, ln} ->
              {[{:eq, lo, ln, line} | l_acc], lo + 1, ln + 1}
            end)

          {acc, o, n, a, d}

        {:del, lines}, {acc, o, n, a, d} ->
          {acc, o} =
            Enum.reduce(lines, {acc, o}, fn line, {l_acc, lo} ->
              {[{:del, lo, n, line} | l_acc], lo + 1}
            end)

          {acc, o, n, a, d + length(lines)}

        {:ins, lines}, {acc, o, n, a, d} ->
          {acc, n} =
            Enum.reduce(lines, {acc, n}, fn line, {l_acc, ln} ->
              {[{:ins, o, ln, line} | l_acc], ln + 1}
            end)

          {acc, o, n, a + length(lines), d}
      end)

    entries = Enum.reverse(entries_rev)

    if adds == 0 and dels == 0 do
      {[], 0, 0}
    else
      hunks = build_context_hunks(entries, 3)
      {hunks, adds, dels}
    end
  end

  defp build_context_hunks(entries, ctx) do
    indexed = Enum.with_index(entries)

    change_indices =
      for {{kind, _, _, _}, idx} <- indexed, kind != :eq, do: idx

    ranges =
      change_indices
      |> Enum.map(fn idx -> {max(idx - ctx, 0), min(idx + ctx, length(entries) - 1)} end)
      |> merge_ranges()

    Enum.map(ranges, fn {start_i, end_i} ->
      slice = Enum.slice(entries, start_i..end_i)
      old_count = Enum.count(slice, fn {k, _, _, _} -> k in [:eq, :del] end)
      new_count = Enum.count(slice, fn {k, _, _, _} -> k in [:eq, :ins] end)

      old_start =
        case Enum.find(slice, fn {k, _, _, _} -> k in [:eq, :del] end) do
          {_, o, _, _} -> o
          nil -> 0
        end

      new_start =
        case Enum.find(slice, fn {k, _, _, _} -> k in [:eq, :ins] end) do
          {_, _, n, _} -> n
          nil -> 0
        end

      body =
        Enum.map_join(slice, "\n", fn
          {:eq, _, _, line} -> " " <> line
          {:del, _, _, line} -> "-" <> line
          {:ins, _, _, line} -> "+" <> line
        end)

      "@@ -#{old_start},#{old_count} +#{new_start},#{new_count} @@\n#{body}\n"
    end)
  end

  defp merge_ranges([]), do: []

  defp merge_ranges([first | rest]) do
    Enum.reduce(rest, [first], fn {s, e}, [{ps, pe} | tail] ->
      if s <= pe + 1 do
        [{ps, max(pe, e)} | tail]
      else
        [{s, e}, {ps, pe} | tail]
      end
    end)
    |> Enum.reverse()
  end

  defp append_unique(list, item) do
    if item in list, do: list, else: list ++ [item]
  end
end
