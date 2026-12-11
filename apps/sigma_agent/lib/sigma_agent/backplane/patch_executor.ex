defmodule Sigma.Agent.Backplane.PatchExecutor do
  @moduledoc """
  Executes native patch operations and returns a separate, bounded record of the
  bytes used by each successful file operation. Only the ordinary tool result is
  exposed to the model. Patch parsing and hunk matching follow
  `Backplane.AgentRuntime.Codex.ApplyPatch` (1.10.121), whose public execution
  result contains only paths and operations.

  Sigma sessions on this node serialize file operations with overlapping paths.
  Other programs can still edit the filesystem. Updates retain the bytes on
  which the hunk was applied and those written by this operation.
  """

  alias Backplane.AgentRuntime.Codex.PathGuard
  alias Backplane.AgentRuntime.Error

  @max_capture_bytes 2_000_000

  @type content :: binary() | :absent | :unavailable

  @type evidence :: %{
          kind: :add | :update | :delete | :move,
          path: String.t(),
          destination: String.t() | nil,
          before_bytes: content(),
          after_bytes: content(),
          content_unavailable_reason: String.t() | nil
        }

  @spec apply_with_evidence(String.t(), String.t()) ::
          {:ok, map(), [evidence()]} | {:error, Error.t()} | {:error, Error.t(), [evidence()]}
  def apply_with_evidence(root, patch) when is_binary(root) and is_binary(patch) do
    with {:ok, operations} <- parse(patch),
         {:ok, canonical_root} <- PathGuard.authorize(root, ".") do
      execute(root, canonical_root, operations)
    end
  end

  def apply_with_evidence(_root, _patch),
    do: {:error, Error.new(:validation, "patch must be a string")}

  # --- Parser (exact Codex ApplyPatch grammar) ---

  defp parse(patch) do
    lines = patch |> String.split("\n", trim: false) |> drop_final_empty()

    case lines do
      ["*** Begin Patch" | rest] ->
        case Enum.reverse(rest) do
          ["*** End Patch" | reversed] when reversed != [] ->
            parse_ops(Enum.reverse(reversed), [])

          _ ->
            invalid("patch must end with *** End Patch")
        end

      _ ->
        invalid("patch must start with *** Begin Patch")
    end
  end

  defp drop_final_empty(lines) do
    if List.last(lines) == "", do: List.delete_at(lines, -1), else: lines
  end

  defp parse_ops([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_ops(["*** Add File: " <> path | rest], acc) do
    {body, tail} = take_body(rest, [])

    if path != "" and body != [] and Enum.all?(body, &String.starts_with?(&1, "+")) do
      parse_ops(tail, [%{kind: :add, path: path, lines: Enum.map(body, &strip_prefix/1)} | acc])
    else
      invalid("add file requires one or more + lines")
    end
  end

  defp parse_ops(["*** Delete File: " <> path | rest], acc) do
    {body, tail} = take_body(rest, [])

    if path != "" and body == [],
      do: parse_ops(tail, [%{kind: :delete, path: path} | acc]),
      else: invalid("delete file cannot have a body")
  end

  defp parse_ops(["*** Update File: " <> path | rest], acc) do
    {destination, rest} =
      case rest do
        ["*** Move to: " <> target | tail] -> {target, tail}
        _ -> {nil, rest}
      end

    {body, tail} = take_body(rest, [])

    with true <- (path != "" and destination != "") or invalid("update path is required"),
         true <- body != [] or destination != nil or invalid("update hunk is empty"),
         {:ok, hunks} <- parse_hunks(body) do
      parse_ops(tail, [
        %{kind: :update, path: path, destination: destination, hunks: hunks} | acc
      ])
    end
  end

  defp parse_ops(["*** Move to: " <> destination | rest], acc) do
    {body, tail} = take_body(rest, [])

    case body do
      [source] when source != "" and destination != "" ->
        parse_ops(tail, [%{kind: :move, path: source, destination: destination} | acc])

      _ ->
        invalid("move requires exactly one source path")
    end
  end

  defp parse_ops([line | _], _acc), do: invalid("invalid patch operation header", line: line)

  defp take_body([], acc), do: {Enum.reverse(acc), []}

  defp take_body(["*** End of File" | rest], acc),
    do: take_body_after_eof(rest, ["*** End of File" | acc])

  defp take_body(["*** " <> _ | _] = tail, acc), do: {Enum.reverse(acc), tail}
  defp take_body([line | rest], acc), do: take_body(rest, [line | acc])

  defp take_body_after_eof(["*** " <> _ | _] = tail, acc), do: {Enum.reverse(acc), tail}
  defp take_body_after_eof([], acc), do: {Enum.reverse(acc), []}
  defp take_body_after_eof([line | rest], acc), do: take_body_after_eof(rest, [line | acc])

  defp parse_hunks([]), do: {:ok, []}

  defp parse_hunks(lines) do
    Enum.reduce_while(
      lines,
      {:ok, [], %{anchor: nil, lines: [], eof: false, marked: false}},
      fn line, {:ok, done, current} ->
        cond do
          line == "@@" or String.starts_with?(line, "@@ ") ->
            if current.lines == [] and current.marked do
              {:halt, invalid("empty update hunk")}
            else
              anchor = if line == "@@", do: nil, else: String.replace_prefix(line, "@@ ", "")
              done = if current.lines == [], do: done, else: [current | done]
              {:cont, {:ok, done, %{anchor: anchor, lines: [], eof: false, marked: true}}}
            end

          line == "*** End of File" ->
            if current.eof or current.lines == [] do
              {:halt, invalid("EOF marker requires a preceding hunk")}
            else
              {:cont, {:ok, done, %{current | eof: true}}}
            end

          line == "" and current.eof ->
            {:cont, {:ok, done, current}}

          line == "" ->
            {:cont, {:ok, done, %{current | lines: current.lines ++ [{" ", ""}]}}}

          String.starts_with?(line, [" ", "+", "-"]) and not current.eof ->
            {:cont,
             {:ok, done,
              %{current | lines: current.lines ++ [{String.first(line), strip_prefix(line)}]}}}

          true ->
            {:halt, invalid("invalid update line", line: line)}
        end
      end
    )
    |> case do
      {:ok, done, current} ->
        if current.lines == [] and not Enum.empty?(lines) do
          invalid("update hunk does not contain lines")
        else
          hunks = Enum.reverse(if current.lines == [], do: done, else: [current | done])

          if hunks == [] and not Enum.empty?(lines),
            do: invalid("update has no hunk lines"),
            else: {:ok, hunks}
        end

      error ->
        error
    end
  end

  defp strip_prefix(<<_::binary-size(1), rest::binary>>), do: rest

  # --- Execution with direct per-file evidence capture ---

  defp execute(root, canonical_root, operations) do
    Enum.reduce_while(operations, {:ok, [], []}, fn op, {:ok, files, transitions} ->
      case execute_locked(root, canonical_root, op) do
        {:ok, file, transition} ->
          {:cont, {:ok, [file | files], [transition | transitions]}}

        failure ->
          {error, partial} =
            case failure do
              {:error, error, transition} -> {error, [transition]}
              {:error, error} -> {error, []}
            end

          confirmed = Enum.reverse(files) ++ Map.get(error.details, :files, [])
          error = %{error | details: Map.put(error.details, :files, confirmed)}
          {:halt, {:error, error, Enum.reverse(transitions) ++ partial}}
      end
    end)
    |> case do
      {:ok, files, transitions} ->
        {:ok, %{status: :applied, files: Enum.reverse(files)}, Enum.reverse(transitions)}

      failure ->
        failure
    end
  end

  defp execute_locked(root, canonical_root, op) do
    with {:ok, source} <- PathGuard.authorize(root, op.path),
         {:ok, target} <- resolve_destination(root, Map.get(op, :destination)) do
      paths =
        [source, target]
        |> Enum.reject(&is_nil/1)
        |> Enum.map(&Sigma.Coding.GitWorktree.canonical_path/1)
        |> Enum.uniq()
        |> Enum.sort()

      resolved = Map.merge(op, %{path: source, destination: target})
      with_file_locks(paths, fn -> execute_one(canonical_root, resolved) end)
    end
  end

  defp resolve_destination(_root, nil), do: {:ok, nil}
  defp resolve_destination(root, path), do: PathGuard.authorize(root, path)

  defp with_file_locks([], fun), do: fun.()

  defp with_file_locks([path | paths], fun) do
    :global.trans({{__MODULE__, path}, self()}, fn -> with_file_locks(paths, fun) end, [node()])
  end

  defp execute_one(root, %{kind: :add, path: path, lines: lines}) do
    with {:ok, full} <- PathGuard.authorize_write(root, path),
         :ok <- File.mkdir_p(Path.dirname(full)) do
      content = Enum.join(lines, "\n") <> "\n"

      with {:ok, file, before} <- write_destination(full, content) do
        {:ok, file, transition(:add, root, full, full, before, bound_bytes(content))}
      end
    else
      error -> normalize_io(error, "file creation failed")
    end
  end

  defp execute_one(root, %{kind: :delete, path: path}) do
    with {:ok, full} <- PathGuard.authorize(root, path),
         :ok <- File.rm(full) do
      {:ok, %{path: full, action: :deleted},
       transition(
         :delete,
         root,
         full,
         full,
         {:unavailable, "removed_content_unavailable"},
         {:absent, nil}
       )}
    else
      error -> normalize_io(error, "file deletion failed")
    end
  end

  defp execute_one(root, %{kind: :move, path: path, destination: destination}) do
    with {:ok, source} <- PathGuard.authorize(root, path),
         {:ok, target} <- PathGuard.authorize_write(root, destination),
         :ok <- File.mkdir_p(Path.dirname(target)),
         :ok <- File.rename(source, target) do
      contents = {:unavailable, "rename_content_unavailable"}

      {:ok, %{from: source, path: target, action: :moved},
       transition(:move, root, source, target, contents, contents)}
    else
      error -> normalize_io(error, "file move failed")
    end
  end

  defp execute_one(root, %{kind: :update, path: path, destination: dest, hunks: hunks}) do
    with {:ok, source} <- PathGuard.authorize(root, path),
         {:ok, target} <- maybe_target(root, dest, source),
         {:ok, old} <- File.read(source),
         {:ok, new} <- apply_hunks(old, hunks) do
      before = bound_bytes(old)
      after_write = bound_bytes(new)

      if target == source do
        with {:ok, file} <- write_content(source, new, :updated) do
          {:ok, file, transition(:update, root, source, target, before, after_write)}
        end
      else
        with :ok <- File.mkdir_p(Path.dirname(target)),
             {:ok, file, target_before} <- write_destination(target, new) do
          case File.rm(source) do
            :ok ->
              # Keep a rename hunk only when this write created the destination.
              move_before = if target_before == {:absent, nil}, do: before, else: target_before

              {:ok, %{from: source, path: target, action: :moved},
               transition(:move, root, source, target, move_before, after_write)}

            {:error, reason} ->
              error =
                Error.new(:unknown_outcome, "file move failed after destination write",
                  cause: reason,
                  details: %{files: [file], uncertain_files: [source]}
                )

              {:error, error, transition(:add, root, target, target, target_before, after_write)}
          end
        else
          error -> normalize_io(error, "destination creation failed")
        end
      end
    else
      error -> normalize_io(error, "file update failed")
    end
  end

  defp transition(
         kind,
         root,
         source,
         target,
         {before, before_reason},
         {after_write, after_reason}
       ) do
    %{
      kind: kind,
      path: Path.relative_to(source, root),
      destination: if(target != source, do: Path.relative_to(target, root)),
      before_bytes: before,
      after_bytes: after_write,
      content_unavailable_reason: before_reason || after_reason
    }
  end

  # Only a successful exclusive create proves the previous absence. An overwrite,
  # unlink or rename does not yield the displaced bytes from the filesystem.
  defp write_destination(path, content) do
    case File.write(path, content, [:exclusive]) do
      :ok ->
        {:ok, %{path: path, action: :added}, {:absent, nil}}

      {:error, :eexist} ->
        with {:ok, file} <- write_content(path, content, :added) do
          {:ok, file, {:unavailable, "destination_preimage_unavailable"}}
        end

      {:error, reason} ->
        write_error(path, reason)
    end
  end

  defp bound_bytes(bin) when is_binary(bin) do
    cond do
      byte_size(bin) > @max_capture_bytes ->
        {:unavailable, "exceeds_capture_limit"}

      not String.valid?(bin) or :binary.match(bin, <<0>>) != :nomatch ->
        {:unavailable, "binary_file"}

      true ->
        {bin, nil}
    end
  end

  defp maybe_target(root, nil, source), do: PathGuard.authorize_write(root, source)
  defp maybe_target(root, destination, _source), do: PathGuard.authorize_write(root, destination)

  defp write_content(path, content, action) do
    case File.write(path, content) do
      :ok ->
        {:ok, %{path: path, action: action}}

      {:error, reason} ->
        write_error(path, reason)
    end
  end

  defp write_error(path, reason) do
    {:error,
     Error.new(:unknown_outcome, "file write failed; contents may have changed",
       cause: reason,
       details: %{uncertain_files: [path]}
     )}
  end

  defp apply_hunks(old, hunks) do
    {lines, _trailing_newline?} = split_file_lines(old)

    Enum.reduce_while(hunks, {:ok, [], 0}, fn hunk, {:ok, replacements, cursor} ->
      case locate_hunk(lines, hunk, cursor) do
        {:ok, replacement, next_cursor} ->
          {:cont, {:ok, [replacement | replacements], next_cursor}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, replacements, _} ->
        updated =
          Enum.reduce(replacements, lines, fn {index, expected, replacement}, acc ->
            Enum.take(acc, index) ++ replacement ++ Enum.drop(acc, index + expected)
          end)

        {:ok, if(updated == [], do: "", else: Enum.join(updated, "\n") <> "\n")}

      error ->
        error
    end
  end

  defp split_file_lines(""), do: {[], false}

  defp split_file_lines(text) do
    parts = String.split(text, "\n", trim: false)
    if List.last(parts) == "", do: {List.delete_at(parts, -1), true}, else: {parts, false}
  end

  defp locate_hunk(lines, hunk, cursor) do
    expected = for {prefix, text} <- hunk.lines, prefix != "+", do: text
    replacement = for {prefix, text} <- hunk.lines, prefix != "-", do: text

    with {:ok, start} <- seek_anchor(lines, hunk.anchor, cursor) do
      index =
        if expected == [] do
          length(lines)
        else
          seek_sequence(lines, expected, start, hunk.eof)
        end

      if is_integer(index) do
        {:ok, {index, length(expected), replacement}, index + length(expected)}
      else
        {:error, Error.new(:resource_conflict, "patch context did not match")}
      end
    end
  end

  defp seek_anchor(_lines, nil, cursor), do: {:ok, cursor}

  defp seek_anchor(lines, anchor, cursor) do
    case seek_sequence(lines, [anchor], cursor, false) do
      nil -> {:error, Error.new(:resource_conflict, "patch anchor did not match")}
      index -> {:ok, index + 1}
    end
  end

  defp seek_sequence(lines, pattern, start, eof) do
    if length(pattern) > length(lines) do
      nil
    else
      last = length(lines) - length(pattern)
      first = if eof, do: last, else: start

      Enum.find_value(
        [
          &(&1 == &2),
          &(String.trim_trailing(&1) == String.trim_trailing(&2)),
          &(String.trim(&1) == String.trim(&2)),
          &normalized_equal?/2
        ],
        fn compare ->
          find_match(lines, pattern, first, last, compare)
        end
      )
    end
  end

  defp find_match(_lines, _pattern, first, last, _compare) when first > last, do: nil

  defp find_match(lines, pattern, first, last, compare) do
    Enum.find(first..last, fn index ->
      Enum.zip(Enum.slice(lines, index, length(pattern)), pattern)
      |> Enum.all?(fn {actual, expected} -> compare.(actual, expected) end)
    end)
  end

  defp normalized_equal?(left, right),
    do: normalize_punctuation(left) == normalize_punctuation(right)

  defp normalize_punctuation(text) do
    text
    |> String.trim()
    |> String.replace(~r/[‐‑‒–—―−]/u, "-")
    |> String.replace(~r/[‘’‚‛]/u, "'")
    |> String.replace(~r/[“”„‟]/u, "\"")
    |> then(fn value ->
      Enum.reduce(
        [0xA0 | Enum.to_list(0x2002..0x200A)] ++ [0x202F, 0x205F, 0x3000],
        value,
        fn codepoint, acc ->
          String.replace(acc, <<codepoint::utf8>>, " ")
        end
      )
    end)
  end

  defp normalize_io({:error, %Error{} = error}, _message), do: {:error, error}

  defp normalize_io({:error, reason}, message),
    do: {:error, Error.new(:resource_conflict, message, cause: reason)}

  defp invalid(message, details \\ []),
    do: {:error, Error.new(:validation, message, details: details)}
end
