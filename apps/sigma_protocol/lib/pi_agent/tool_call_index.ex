defmodule Sigma.Agent.ToolCallIndex do
  @moduledoc """
  Joins tool results to calls on a selected transcript. A call id can recur in
  a later turn. Older results without a turn id belong to the preceding call.
  """

  def turn_id(%{metadata: metadata}) when is_map(metadata) do
    case metadata[:turn_id] || metadata["turn_id"] do
      turn when is_binary(turn) and turn != "" -> turn
      _ -> nil
    end
  end

  def turn_id(_), do: nil

  def key(message, id) do
    case turn_id(message) do
      nil when is_map(message) and message.role == :assistant -> {:message, message.id, id}
      nil -> id
      turn -> {turn, id}
    end
  end

  def put_calls(index, message) do
    Enum.reduce(List.wrap(message.content), index, fn
      %{type: :tool_call, id: id}, acc ->
        acc |> Map.put(id, message) |> Map.put(key(message, id), message)

      _, acc ->
        acc
    end)
  end

  def result_key(index, %{tool_call_id: id} = message) do
    case key(message, id) do
      ^id -> key(index[id], id)
      scoped -> scoped
    end
  end

  @doc """
  Annotates each result in transcript order. Only the first match settles a
  call. A legacy result message id can recur, even across different turns.
  """
  def history(messages) do
    {entries, index} =
      Enum.map_reduce(messages, %{owners: %{}, calls: MapSet.new()}, fn
        %{role: :assistant, id: _, content: content} = msg, acc when is_list(content) ->
          {{msg, nil}, %{acc | owners: put_calls(acc.owners, msg)}}

        %{role: :tool_result, tool_call_id: id} = result, acc when is_binary(id) ->
          key = result_key(acc.owners, result)

          cond do
            not Map.has_key?(acc.owners, key) -> {{result, :unmatched}, acc}
            MapSet.member?(acc.calls, key) -> {{result, :duplicate}, acc}
            true -> {{result, {:matched, key}}, %{acc | calls: MapSet.put(acc.calls, key)}}
          end

        %{role: :tool_result} = result, acc ->
          {{result, :unmatched}, acc}

        msg, acc ->
          {{msg, nil}, acc}
      end)

    Map.put(index, :entries, entries)
  end
end
