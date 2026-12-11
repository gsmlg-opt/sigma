defmodule Sigma.Web.SamgitaHost.Commands do
  @moduledoc """
  Bounded in-memory `command_id` idempotency table (FIFO eviction).

  `reserve/2` claims an id for a fingerprint (`{method, params}`); a repeat with
  the same fingerprint returns the stored result once `complete/2` ran.
  """
  use GenServer

  @max 1024

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.get(opts, :max, @max), name: name)
  end

  def fingerprint("turn/start", %{"input" => input} = params),
    do:
      {"turn/start",
       params |> Map.delete("input") |> Map.put("input_digest", input_digest(input))}

  def fingerprint(method, params), do: {method, params}

  # Each UTF-8 text block is length-prefixed to preserve block boundaries.
  def input_digest(input) do
    bytes = Enum.map(input, fn %{"text" => text} -> [<<byte_size(text)::32>>, text] end)
    :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  end

  @spec reserve(GenServer.server(), String.t(), term()) :: :new | {:done, term()} | :conflict
  def reserve(server \\ __MODULE__, command_id, fingerprint),
    do: GenServer.call(server, {:reserve, command_id, fingerprint})

  @spec complete(GenServer.server(), String.t(), term()) :: :ok
  def complete(server \\ __MODULE__, command_id, result),
    do: GenServer.call(server, {:complete, command_id, result})

  @spec release(GenServer.server(), String.t()) :: :ok
  def release(server \\ __MODULE__, command_id),
    do: GenServer.call(server, {:release, command_id})

  def release_pending(server \\ __MODULE__, command_id),
    do: GenServer.call(server, {:release_pending, command_id})

  @doc """
  Returns command receipts with the turn ID and input digest for completed `turn/start`
  commands currently retained for `thread_id`.
  """
  @spec turn_commands(GenServer.server(), String.t(), pos_integer()) :: %{String.t() => map()}
  def turn_commands(server \\ __MODULE__, thread_id, limit)
      when is_binary(thread_id) and limit > 0 do
    case GenServer.whereis(server) do
      nil -> %{}
      pid -> GenServer.call(pid, {:turn_commands, thread_id, limit})
    end
  catch
    :exit, _reason -> %{}
  end

  @impl true
  def init(max), do: {:ok, %{max: max, entries: %{}, order: :queue.new()}}

  @impl true
  def handle_call({:reserve, id, fingerprint}, {owner, _tag}, state) do
    case state.entries do
      %{^id => {^fingerprint, {:done, result}}} -> {:reply, {:done, result}, state}
      %{^id => _} -> {:reply, :conflict, state}
      _ -> {:reply, :new, insert(state, id, fingerprint, owner)}
    end
  end

  def handle_call({:complete, id, result}, {owner, _tag}, state) do
    entries =
      case state.entries do
        %{^id => {fingerprint, {:pending, ^owner}}} = entries ->
          %{entries | id => {fingerprint, {:done, result}}}

        entries ->
          entries
      end

    {:reply, :ok, %{state | entries: entries}}
  end

  def handle_call({:release_pending, id}, {owner, _tag}, state) do
    case state.entries do
      %{^id => {_fingerprint, {:pending, ^owner}}} -> release_entry(state, id)
      _ -> {:reply, :ok, state}
    end
  end

  def handle_call({:release, id}, _from, state), do: release_entry(state, id)

  def handle_call({:turn_commands, thread_id, limit}, _from, state) do
    receipts =
      for id <- :queue.to_list(state.order),
          {{"turn/start", %{"thread_id" => ^thread_id, "input_digest" => digest}},
           {:done, %{"thread_id" => ^thread_id, "turn_id" => turn_id}}} <- [state.entries[id]] do
        {id, %{"turn_id" => turn_id, "input_digest" => digest}}
      end

    {:reply, receipts |> Enum.take(-limit) |> Map.new(), state}
  end

  defp release_entry(state, id) do
    {:reply, :ok,
     %{
       state
       | entries: Map.delete(state.entries, id),
         order: :queue.filter(&(&1 != id), state.order)
     }}
  end

  defp insert(state, id, fingerprint, owner) do
    state = %{
      state
      | entries: Map.put(state.entries, id, {fingerprint, {:pending, owner}}),
        order: :queue.in(id, state.order)
    }

    if map_size(state.entries) > state.max do
      {{:value, oldest}, order} = :queue.out(state.order)
      %{state | entries: Map.delete(state.entries, oldest), order: order}
    else
      state
    end
  end
end
