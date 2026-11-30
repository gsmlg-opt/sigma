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
        Enum.each(waiters, &GenServer.reply(&1, reply))
        entries = List.keydelete(state.entries, key, 0)
        %{state | loading: Map.delete(state.loading, key), entries: remember(entries, key, reply)}

      nil ->
        state
    end
  end

  defp remember(entries, {_agent_dir, :remote, _source}, {:ok, %{diagnostics: [_ | _]}}),
    do: entries

  defp remember(entries, key, {:ok, result}), do: Enum.take([{key, result} | entries], @capacity)
  defp remember(entries, _key, {:error, _reason}), do: entries
end
