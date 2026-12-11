defmodule Sigma.Web.SamgitaHost.TurnOutcome do
  @moduledoc false

  alias Sigma.Session.SessionFiles
  alias Sigma.Session.Storage.JsonlFile

  def read(sessions_dir, session_id, turn_id)
      when is_binary(sessions_dir) and is_binary(session_id) and is_binary(turn_id) do
    with {:ok, path} <- SessionFiles.jsonl_path(sessions_dir, session_id),
         {:ok, entries} <- JsonlFile.read(path) do
      Enum.reduce(entries, {nil, nil}, fn
        %{"type" => "metrics", "data" => %{"turn_id" => ^turn_id, "status" => status}} = entry,
        {_, summary} = acc ->
          if entry["fact"] == "turn_finished" or entry["event"] == "turn_completed",
            do: {status, summary},
            else: acc

        %{
          "type" => "message",
          "message" => %{
            "role" => "assistant",
            "metadata" => %{"turn_id" => ^turn_id},
            "content" => content
          }
        },
        {status, _} ->
          {status, text(content)}

        _, acc ->
          acc
      end)
      |> case do
        {"completed", summary} ->
          {:completed, summary || "Turn completed"}

        {status, _} when status in ["failed", "cancelled", "interrupted"] ->
          {:failed, "Turn #{status}"}

        _ ->
          :running
      end
    else
      _ -> :running
    end
  end

  def read(_, _, _), do: :running

  defp text(content) when is_binary(content), do: content

  defp text(content) when is_list(content) do
    parts = for %{"type" => "text", "text" => text} <- content, is_binary(text), do: text
    if parts != [], do: Enum.join(parts, "\n")
  end

  defp text(_), do: nil
end
