defmodule Sigma.Agent.Backplane.TurnDiffDecorator do
  @moduledoc """
  Tool profile decorator for `apply_patch` that records confirmed per-turn net file
  diffs into a turn-scoped `Sigma.Coding.TurnDiff` tracker and persists them durably
  via `Sigma.Agent.Backplane.TurnDiffStore`.

  Installed before `ToolPostHooks.decorate/2` so it observes raw `apply_patch`
  settlement without modifying schemas, safety properties, or tool return values.
  Per-file change evidence is produced directly by the execution backend
  (`Sigma.Agent.Backplane.PatchExecutor`) during the exact read/write transition
  rather than via racy pre/post disk reads, and oversized/unreadable files retain
  their path, action, and `"unavailable"` content status.
  """

  alias Backplane.AgentRuntime.Codex.{Backend, Session}
  alias Backplane.AgentRuntime.{Error, ToolRegistry}
  alias Sigma.Agent.Backplane.{PatchExecutor, Provider, TurnDiffStore}
  alias Sigma.Coding.TurnDiff

  require Logger

  @doc """
  Starts a turn-scoped tracker Agent process for `{turn_id, cwd, transcript_path}`.
  """
  @spec start_tracker(String.t(), String.t(), String.t() | nil, (map() -> any()) | nil) ::
          {:ok, pid()} | {:error, term()}
  def start_tracker(turn_id, cwd, transcript_path, on_update \\ nil) do
    Elixir.Agent.start_link(fn ->
      %{
        diff: TurnDiff.new(turn_id, cwd),
        nested_patch_parents: %{},
        transcript_path: transcript_path,
        on_update: on_update
      }
    end)
  end

  @doc """
  Stops a turn-scoped tracker cleanly.
  """
  @spec stop_tracker(pid() | nil) :: :ok
  def stop_tracker(nil), do: :ok

  def stop_tracker(pid) when is_pid(pid) do
    if Process.alive?(pid), do: Elixir.Agent.stop(pid, :normal, 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Returns the current snapshot of a turn tracker.
  """
  @spec snapshot(pid()) :: map()
  def snapshot(pid) when is_pid(pid) do
    Elixir.Agent.get(pid, &tracker_snapshot/1)
  end

  @doc """
  Decorates the `apply_patch` tool descriptor in `profile` when `:turn_diff_tracker`
  is present in `context`.
  """
  @spec decorate(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def decorate(
        %{registry: %ToolRegistry{tools: tools}} = profile,
        %{turn_diff_tracker: tracker} = context
      )
      when is_pid(tracker) do
    case Map.get(tools, "apply_patch") do
      nil ->
        {:ok, profile}

      descriptor ->
        workspace = Map.get(context, :workspace)

        config = %{
          backend: descriptor.backend,
          tracker: tracker,
          workspace: workspace
        }

        backend_context = Map.put(descriptor.backend_context, :sigma_turn_diff, config)
        updated = %{descriptor | backend: __MODULE__, backend_context: backend_context}

        {:ok,
         %{
           profile
           | registry: %{profile.registry | tools: Map.put(tools, "apply_patch", updated)}
         }}
    end
  end

  def decorate(profile, _context), do: {:ok, profile}

  @spec execute(map()) :: Backplane.AgentRuntime.ToolEffects.result()
  def execute(%{backend_context: %{sigma_turn_diff: config}} = operation) do
    original = %{
      operation
      | backend_context: Map.delete(operation.backend_context, :sigma_turn_diff)
    }

    {result, transitions} = execute_with_evidence(original, config)

    safe_update(config.tracker, fn state ->
      diff =
        case result do
          {:ok, %{status: :applied}} ->
            TurnDiff.record_confirmed(state.diff, operation.tool_call_id, transitions)

          {:error, %Error{class: :unknown_outcome}} ->
            TurnDiff.record_failure(state.diff, operation.tool_call_id, transitions, :unknown)

          _ ->
            TurnDiff.record_failure(state.diff, operation.tool_call_id, transitions, :failed)
        end

      state = record_parent(%{state | diff: diff}, operation)
      snap = tracker_snapshot(state)

      case TurnDiffStore.put_turn(state.transcript_path, snap) do
        :ok ->
          if is_function(state.on_update, 1), do: state.on_update.(snap)

        {:error, reason} ->
          Logger.warning("Could not save turn diff for #{snap["turn_id"]}: #{inspect(reason)}")
      end

      state
    end)

    result
  end

  # Code Mode assigns a separate call id to each nested patch. The public
  # Runtime attempt id identifies the enclosing assistant message in Sigma.
  defp record_parent(state, %{enclosing_invocation_id: outer, invocation_id: inner} = op)
       when is_binary(outer) and outer != inner do
    put_in(state, [:nested_patch_parents, op.tool_call_id], Provider.assistant_id(op))
  end

  defp record_parent(state, _operation), do: state

  defp tracker_snapshot(state) do
    TurnDiff.snapshot(state.diff)
    |> Map.put("nested_patch_parents", state.nested_patch_parents)
  end

  defp execute_with_evidence(
         %{backend_context: %{family: :local, context: %{workspace: workspace}}} = operation,
         %{backend: Backend}
       )
       when is_binary(workspace) do
    with :ok <- validate_session_binding(operation),
         {:ok, result, transitions} <-
           PatchExecutor.apply_with_evidence(workspace, extract_raw_patch(operation.arguments)) do
      {{:ok, result}, transitions}
    else
      {:error, error, transitions} -> {{:error, error}, transitions}
      {:error, _} = failed -> {failed, []}
    end
  end

  defp execute_with_evidence(original, config) do
    result = config.backend.execute(original)

    files =
      case result do
        {:ok, %{status: :applied, files: files}} when is_list(files) -> files
        {:error, %Error{details: %{files: files}}} when is_list(files) -> files
        _ -> []
      end

    {result, Enum.map(files, &evidence_from_backend_file(config.workspace, &1))}
  end

  defp validate_session_binding(%{backend_context: %{session_binding: binding}} = operation) do
    case Session.validate(binding, operation) do
      {:ok, _owner} -> :ok
      {:error, _} = err -> err
    end
  end

  defp validate_session_binding(_operation), do: :ok

  defp evidence_from_backend_file(workspace, file) do
    kind = normalize_kind(file[:action] || file["action"] || file[:kind] || file["kind"])
    raw_from = file[:from] || file["from"]
    raw_path = to_string(file[:path] || file["path"] || "")
    raw_dest = file[:destination] || file["destination"]

    {src, dest} =
      cond do
        is_binary(raw_from) and raw_from != "" ->
          {relativize(workspace, raw_from), relativize(workspace, raw_path)}

        is_binary(raw_dest) and raw_dest != "" ->
          {relativize(workspace, raw_path), relativize(workspace, raw_dest)}

        true ->
          {relativize(workspace, raw_path), nil}
      end

    default_after = if kind == :delete, do: :absent, else: :unavailable

    before_bytes =
      fetch_evidence_bytes(file, :before_bytes, "before_bytes", :unavailable)

    after_bytes =
      fetch_evidence_bytes(file, :after_bytes, "after_bytes", default_after)

    reason =
      file[:content_unavailable_reason] ||
        file["content_unavailable_reason"] ||
        if(before_bytes == :unavailable or after_bytes == :unavailable,
          do: "backend_content_unavailable",
          else: nil
        )

    %{
      kind: kind,
      path: src,
      destination: if(is_binary(dest) and dest != "" and dest != src, do: dest, else: nil),
      before_bytes: before_bytes,
      after_bytes: after_bytes,
      content_unavailable_reason: reason
    }
  end

  defp fetch_evidence_bytes(file, atom_key, string_key, default) do
    cond do
      Map.has_key?(file, atom_key) -> Map.get(file, atom_key)
      Map.has_key?(file, string_key) -> Map.get(file, string_key)
      true -> default
    end
  end

  defp safe_update(tracker, fun) do
    if Process.alive?(tracker) do
      Elixir.Agent.update(tracker, fun)
    end
  catch
    _, _ -> :ok
  end

  defp extract_raw_patch(patch) when is_binary(patch), do: patch

  defp extract_raw_patch(args) when is_map(args),
    do: Map.get(args, "patch") || Map.get(args, :patch, "")

  defp extract_raw_patch(_), do: nil

  defp normalize_kind(k) when k in [:add, :added, "add", "added"], do: :add
  defp normalize_kind(k) when k in [:delete, :deleted, "delete", "deleted"], do: :delete
  defp normalize_kind(k) when k in [:move, :moved, "move", "moved"], do: :move
  defp normalize_kind(_), do: :update

  defp relativize(workspace, path) when is_binary(workspace) and is_binary(path) do
    expanded_ws = Path.expand(workspace)

    if Path.type(path) == :absolute and String.starts_with?(path, expanded_ws <> "/") do
      Path.relative_to(path, expanded_ws)
    else
      path
    end
  end

  defp relativize(_workspace, path), do: to_string(path || "")
end
