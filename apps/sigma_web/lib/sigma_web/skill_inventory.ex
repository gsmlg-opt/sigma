defmodule Sigma.Web.SkillInventory do
  @moduledoc false
  use GenServer

  @capacity 8
  @supervisor_id {__MODULE__, :supervisor}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def supervisor_spec do
    children = [{Task.Supervisor, name: Sigma.Web.SkillInventoryTasks}, __MODULE__]

    %{
      id: @supervisor_id,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_all]]},
      type: :supervisor
    }
  end

  def fetch(key, load, refresh?) do
    with :ok <- ensure_started() do
      GenServer.call(__MODULE__, {:fetch, key, load, refresh?}, :infinity)
    end
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :inventory_unavailable}
  end

  def cached(key) do
    GenServer.call(__MODULE__, {:cached, key})
  catch
    :exit, {_reason, {GenServer, :call, _args}} -> :miss
  end

  defp ensure_started do
    if Process.whereis(__MODULE__) do
      :ok
    else
      # Phoenix code reloads can introduce a child after the app supervisor starts.
      case Supervisor.start_child(Sigma.Web.Supervisor, supervisor_spec()) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, _reason} -> {:error, :inventory_unavailable}
      end
    end
  end

  @impl true
  def init(nil), do: {:ok, %{entries: [], loading: %{}}}

  @impl true
  def handle_call({:cached, key}, _from, state), do: {:reply, lookup_entry(state, key), state}

  def handle_call({:fetch, key, load, refresh?}, from, state) do
    case {state.loading[key], lookup_entry(state, key), refresh?} do
      {{ref, waiters}, _, _} ->
        {:noreply, put_in(state.loading[key], {ref, [from | waiters]})}

      {nil, {:ok, result}, false} ->
        {:reply, {:ok, result}, state}

      {nil, _, _} ->
        task = Task.Supervisor.async_nolink(Sigma.Web.SkillInventoryTasks, load)
        {:noreply, put_in(state.loading[key], {task.ref, [from]})}
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, complete(state, ref, {:ok, result})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, complete(state, ref, {:error, :inventory_unavailable})}
  end

  defp lookup_entry(state, key) do
    case List.keyfind(state.entries, key, 0) do
      {^key, result} -> {:ok, result}
      nil -> :miss
    end
  end

  defp complete(state, ref, reply) do
    case Enum.find(state.loading, fn {_key, {pending_ref, _waiters}} -> pending_ref == ref end) do
      {key, {^ref, waiters}} ->
        {reply, entries} = snapshot(state.entries, key, reply)
        Enum.each(waiters, &GenServer.reply(&1, reply))
        %{state | loading: Map.delete(state.loading, key), entries: entries}

      nil ->
        state
    end
  end

  defp snapshot(entries, key, {:ok, %{catalog_complete?: false} = partial}) do
    case List.keyfind(entries, key, 0) do
      {^key, previous} ->
        remote = Enum.reject(previous.skills, &match?(%{source: :plugin}, &1))
        plugins = Enum.filter(partial.skills, &match?(%{source: :plugin}, &1))

        stale =
          Map.merge(previous, %{
            stale?: true,
            skills: remote ++ plugins,
            diagnostics: partial.diagnostics
          })

        {{:ok, stale}, List.keyreplace(entries, key, 0, {key, stale})}

      nil ->
        {{:ok, partial}, entries}
    end
  end

  defp snapshot(entries, key, {:ok, result}) do
    result = Map.put(result, :cached_at, DateTime.utc_now(:second))
    entries = [{key, result} | List.keydelete(entries, key, 0)]
    {{:ok, result}, Enum.take(entries, @capacity)}
  end

  defp snapshot(entries, _key, {:error, _reason} = error), do: {error, entries}
end
