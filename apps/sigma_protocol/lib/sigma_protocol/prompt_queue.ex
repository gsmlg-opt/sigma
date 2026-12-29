defmodule Sigma.Protocol.PromptQueue do
  @moduledoc "Protocol V1 commands and public projections for live follow-up queues."

  @directions %{"up" => :up, "down" => :down}
  @fields %{
    "prompt_queue.list" => ~w(offset expectedRevision),
    "prompt_queue.edit" => ~w(expectedRevision messageId text),
    "prompt_queue.move" => ~w(expectedRevision messageId direction),
    "prompt_queue.remove" => ~w(expectedRevision messageId),
    "prompt_queue.resume" => ~w(expectedRevision),
    "turn.cancel_and_pause_queue" => ~w(expectedTurnId)
  }

  def commands, do: Map.keys(@fields)

  def validate_request(type, payload) do
    allowed = Map.fetch!(@fields, type) ++ ~w(requiredCapabilities repoPath sessionsDir)

    if Enum.all?(Map.keys(payload), &(&1 in allowed)) and valid?(type, payload),
      do: :ok,
      else: {:error, :invalid_queue_request}
  end

  defp valid?("prompt_queue.list", payload) do
    offset = Map.get(payload, "offset", 0)
    revision = payload["expectedRevision"]
    is_integer(offset) and offset >= 0 and ((offset == 0 and is_nil(revision)) or id?(revision))
  end

  defp valid?("turn.cancel_and_pause_queue", payload), do: id?(payload["expectedTurnId"])
  defp valid?("prompt_queue.resume", payload), do: id?(payload["expectedRevision"])

  defp valid?(type, payload) do
    id?(payload["expectedRevision"]) and id?(payload["messageId"]) and
      case type do
        "prompt_queue.edit" -> is_binary(payload["text"]) and String.trim(payload["text"]) != ""
        "prompt_queue.move" -> Map.has_key?(@directions, payload["direction"])
        "prompt_queue.remove" -> true
      end
  end

  defp id?(value),
    do: is_binary(value) and byte_size(value) in 1..128 and String.trim(value) != ""

  def action("prompt_queue.resume", _payload), do: :resume
  def action("prompt_queue.remove", payload), do: {:remove, payload["messageId"], nil}
  def action("prompt_queue.edit", payload), do: {:edit, payload["messageId"], payload["text"]}

  def action("prompt_queue.move", payload) do
    {:move, payload["messageId"], Map.fetch!(@directions, payload["direction"])}
  end

  def status(status) do
    %{"revision" => status.revision, "paused" => status.paused, "total" => status.follow_up}
  end

  def page(page) do
    %{
      "revision" => page.revision,
      "paused" => page.paused,
      "total" => page.total,
      "offset" => page.offset,
      "previousOffset" => page.previous_offset,
      "nextOffset" => page.next_offset,
      "items" => Enum.map(page.items, &item/1)
    }
  end

  defp item(item) do
    %{
      "messageId" => item.message_id,
      "turnId" => item.turn_id,
      "text" => item.text,
      "imageCount" => item.image_count,
      "truncated" => item.truncated,
      "editable" => item.editable,
      "managed" => item.managed
    }
  end
end
