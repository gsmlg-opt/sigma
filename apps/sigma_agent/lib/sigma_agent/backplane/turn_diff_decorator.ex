defmodule Sigma.Agent.Backplane.TurnDiffDecorator do
  @moduledoc """
  Tool profile decorator for `apply_patch` that records confirmed per-turn net file
  diffs into a turn-scoped `Sigma.Coding.TurnDiff` tracker and persists them durably
  via `Sigma.Agent.Backplane.TurnDiffStore`.

  Installed before `ToolPostHooks.decorate/2` so it observes the raw native
  `ApplyPatch.apply/2` settlement without modifying schemas, safety properties, or
  tool return values. Failed or unconfirmed calls never attribute file changes.
  """

  alias Backplane.AgentRuntime.{Error, ToolRegistry}
  alias Sigma.Agent.Backplane.TurnDiffStore
  alias Sigma.Coding.{GitWorkspace, TurnDiff}

  @max_capture_bytes 2_000_000

  @doc """
  Starts a turn-scoped tracker Agent process for `{turn_id, cwd, transcript_path}`.
  """
  @spec start_tracker(String.t(), String.t(), String.t() | nil, (map() -> any()) | nil) ::
          {:ok, pid()} | {:error, term()}
  def start_tracker(turn_id, cwd, transcript_path, on_update \\ nil) do
    Elixir.Agent.start_link(fn ->
      %{
        diff: TurnDiff.new(turn_id, cwd),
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
    Elixir.Agent.get(pid, fn state -> TurnDiff.snapshot(state.diff) end)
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

    workspace = config.workspace
    call_id = operation.tool_call_id
    raw_patch = extract_raw_patch(operation.arguments)
    pre_images = capture_pre_images(workspace, raw_patch)

    result = config.backend.execute(original)

    record_outcome(config.tracker, workspace, call_id, pre_images, result)
    result
  end

  defp record_outcome(
         tracker,
         workspace,
         call_id,
         pre_images,
         {:ok, %{status: :applied, files: files}}
       )
       when is_list(files) do
    transitions =
      Enum.map(files, fn file ->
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

        target = if is_binary(dest) and dest != "", do: dest, else: src
        before_bytes = Map.get(pre_images, src, :absent)
        after_bytes = if kind == :delete, do: :absent, else: read_file_bounded(workspace, target)

        %{
          kind: kind,
          path: src,
          destination: if(is_binary(dest) and dest != "" and dest != src, do: dest, else: nil),
          before_bytes: before_bytes,
          after_bytes: after_bytes
        }
      end)

    safe_update(tracker, fn state ->
      diff = TurnDiff.record_confirmed(state.diff, call_id, transitions)
      snap = TurnDiff.snapshot(diff)
      _ = TurnDiffStore.put_turn(state.transcript_path, snap)
      if is_function(state.on_update, 1), do: state.on_update.(snap)
      %{state | diff: diff}
    end)
  end

  defp record_outcome(tracker, _workspace, call_id, _pre_images, _other) do
    safe_update(tracker, fn state ->
      diff = TurnDiff.record_failed(state.diff, call_id)
      snap = TurnDiff.snapshot(diff)
      _ = TurnDiffStore.put_turn(state.transcript_path, snap)
      if is_function(state.on_update, 1), do: state.on_update.(snap)
      %{state | diff: diff}
    end)
  end

  defp safe_update(tracker, fun) do
    if Process.alive?(tracker) do
      Elixir.Agent.update(tracker, fun)
    end
  catch
    _, _ -> :ok
  end

  defp capture_pre_images(workspace, raw_patch)
       when is_binary(workspace) and is_binary(raw_patch) do
    raw_patch
    |> GitWorkspace.parse_apply_patch()
    |> Enum.flat_map(fn op ->
      [op.path | if(is_binary(op.moveTo), do: [op.moveTo], else: [])]
    end)
    |> Enum.uniq()
    |> Map.new(fn rel -> {rel, read_file_bounded(workspace, rel)} end)
  end

  defp capture_pre_images(_, _), do: %{}

  defp read_file_bounded(workspace, rel)
       when is_binary(workspace) and is_binary(rel) and rel != "" do
    full = Path.expand(rel, workspace)
    root = Path.expand(workspace)

    if full == root or String.starts_with?(full, root <> "/") do
      case File.stat(full) do
        {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_capture_bytes ->
          case File.read(full) do
            {:ok, bin} -> bin
            _ -> :absent
          end

        _ ->
          :absent
      end
    else
      :absent
    end
  end

  defp read_file_bounded(_, _), do: :absent

  defp extract_raw_patch(patch) when is_binary(patch), do: patch
  defp extract_raw_patch(%{"patch" => patch}) when is_binary(patch), do: patch
  defp extract_raw_patch(%{"input" => patch}) when is_binary(patch), do: patch
  defp extract_raw_patch(%{patch: patch}) when is_binary(patch), do: patch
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
