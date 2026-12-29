defmodule Sigma.Agent.PromptQueue do
  @moduledoc """
  Steering belongs to the active turn. Only follow-ups are managed as pending
  turns, with an opaque revision assigned by the owning Agent on each change.
  """

  defstruct steering: [], follow_up: [], paused: false, revision: nil

  # Even maximally escaped previews fit in a single Protocol V1 page.
  @preview_bytes 1_024
  @page_size 8

  def new, do: %__MODULE__{}

  def enqueue(%__MODULE__{} = queue, :steering, item),
    do: %{queue | steering: queue.steering ++ [item]}

  def enqueue(%__MODULE__{} = queue, :follow_up, item),
    do: %{queue | follow_up: queue.follow_up ++ [item]}

  def peek(%__MODULE__{steering: [item | _]}, :steering), do: item
  def peek(%__MODULE__{follow_up: [item | _]}, :follow_up), do: item
  def peek(%__MODULE__{}, queue) when queue in [:steering, :follow_up], do: nil

  def ack(%__MODULE__{} = queue, :steering, message_id),
    do: ack_queue(queue, :steering, message_id)

  def ack(%__MODULE__{} = queue, :follow_up, message_id),
    do: ack_queue(queue, :follow_up, message_id)

  def pop(%__MODULE__{} = queue, :steering), do: pop_queue(queue, :steering)
  def pop(%__MODULE__{} = queue, :follow_up), do: pop_queue(queue, :follow_up)

  # Only explicit turn targets expire. Untargeted input keeps its FIFO retry semantics.
  def expire_steering(%__MODULE__{} = queue, turn_id) when is_binary(turn_id) do
    {expired, remaining} =
      Enum.split_with(queue.steering, &(Map.get(&1, :expected_turn_id) == turn_id))

    {expired, %{queue | steering: remaining}}
  end

  def remove(%__MODULE__{} = queue, :follow_up, turn_id) do
    {matching, rest} = Enum.split_with(queue.follow_up, &(&1.turn_id == turn_id))

    case matching do
      [item] -> {:ok, item, %{queue | follow_up: rest}}
      [] -> {:error, :prompt_not_found}
    end
  end

  def counts(%__MODULE__{} = queue) do
    %{steering: length(queue.steering), follow_up: length(queue.follow_up)}
  end

  def page(%__MODULE__{} = queue, offset) when is_integer(offset) and offset >= 0 do
    total = length(queue.follow_up)
    items = queue.follow_up |> Enum.slice(offset, @page_size) |> Enum.map(&preview/1)

    %{
      revision: queue.revision,
      paused: queue.paused,
      total: total,
      offset: offset,
      previous_offset: if(offset > 0, do: max(0, offset - @page_size)),
      items: items,
      next_offset: if(offset + length(items) < total, do: offset + length(items))
    }
  end

  def change(%__MODULE__{} = queue, {action, id, value}) do
    case Enum.find_index(queue.follow_up, &(&1.message_id == id)) do
      nil -> {:error, :prompt_not_found}
      index -> change_item(queue, index, Enum.at(queue.follow_up, index), action, value)
    end
  end

  def change(%__MODULE__{}, _action), do: {:error, :invalid_queue_request}

  defp change_item(_queue, _index, %{skill_invocation?: true}, _action, _value),
    do: {:error, :managed_prompt}

  defp change_item(queue, index, item, :remove, nil) do
    {:ok, %{queue | follow_up: List.delete_at(queue.follow_up, index)}, item.prepared_resources}
  end

  defp change_item(queue, index, item, :move, direction) when direction in [:up, :down] do
    target = if direction == :up, do: index - 1, else: index + 1

    if target >= 0 and target < length(queue.follow_up) do
      items = queue.follow_up |> List.delete_at(index) |> List.insert_at(target, item)
      {:ok, %{queue | follow_up: items}, []}
    else
      {:error, :invalid_queue_move}
    end
  end

  defp change_item(queue, index, item, :edit, text) when is_binary(text) do
    cond do
      not editable?(item) ->
        {:error, :prompt_not_editable}

      not String.valid?(text) or byte_size(text) > @preview_bytes or String.trim(text) == "" ->
        {:error, :invalid_queue_text}

      true ->
        items = List.replace_at(queue.follow_up, index, %{item | content: text})
        {:ok, %{queue | follow_up: items}, []}
    end
  end

  defp change_item(_, _, _, _, _), do: {:error, :invalid_queue_request}

  defp editable?(item) do
    is_binary(item.content) and byte_size(item.content) <= @preview_bytes and
      item.prepared_resources == [] and item.attachments in [nil, []] and
      item.metadata == %{} and not item.skill_invocation?
  end

  # Never send expanded skills, image data, dispatcher callbacks or prepared
  # resources to subscribers. Prefer the original command shown to the user.
  defp preview(item) do
    text = item.metadata[:original_user_text] || preview_text(item.content)
    preview = String.byte_slice(text, 0, @preview_bytes)

    %{
      message_id: item.message_id,
      turn_id: item.turn_id,
      text: preview,
      truncated: preview != text,
      image_count: Enum.count(List.wrap(item.content), &image?/1),
      editable: editable?(item),
      managed: item.skill_invocation?
    }
  end

  defp preview_text(content) when is_binary(content), do: content

  defp preview_text(content) do
    content
    |> Enum.flat_map(fn
      %{type: :text, text: text} when is_binary(text) -> [text]
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp image?(%{type: :image}), do: true
  defp image?(%{"type" => "image"}), do: true
  defp image?(_), do: false

  defp ack_queue(queue, type, message_id) do
    case Map.fetch!(queue, type) do
      [%{message_id: ^message_id} | rest] -> {:ok, Map.put(queue, type, rest)}
      _queue -> {:error, :prompt_not_reserved}
    end
  end

  defp pop_queue(queue, type) do
    case Map.fetch!(queue, type) do
      [item | rest] -> {item, Map.put(queue, type, rest)}
      [] -> {nil, queue}
    end
  end
end
