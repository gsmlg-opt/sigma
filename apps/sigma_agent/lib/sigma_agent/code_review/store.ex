defmodule Sigma.Agent.CodeReview.Store do
  @moduledoc """
  Durable sidecar persistence for standalone code reviews associated with a parent session.

  Reviews are stored atomically at `<parent_transcript_path>.subagents/reviews.json`
  so session rename and delete operations move or clean them up together with other
  session sidecars. Cold reads never restart running reviews; orphaned `"running"`
  records without a live process in `Sigma.Agent.CodeReview.Registry` are projected
  as `"unknown"`.
  """

  @registry Sigma.Agent.CodeReview.Registry
  @max_reviews 50

  @spec path(String.t()) :: String.t()
  def path(transcript_path) when is_binary(transcript_path) do
    Path.join(transcript_path <> ".subagents", "reviews.json")
  end

  @doc """
  Lists saved reviews for `transcript_path` (newest first), reconciling any
  orphaned `"running"` records to `"unknown"` without mutating settled facts.
  """
  @spec list(String.t()) :: [map()]
  def list(transcript_path) when is_binary(transcript_path) do
    transcript_path
    |> read_raw()
    |> Enum.map(&reconcile_live_state/1)
  end

  @doc """
  Fetches a single review record by `review_id`.
  """
  @spec get(String.t(), String.t()) :: map() | nil
  def get(transcript_path, review_id) when is_binary(transcript_path) and is_binary(review_id) do
    transcript_path
    |> list()
    |> Enum.find(&(&1["review_id"] == review_id))
  end

  @doc """
  Inserts or updates `record` in the parent session's review sidecar atomically.
  """
  @spec upsert(String.t(), map()) :: :ok | {:error, term()}
  def upsert(transcript_path, %{"review_id" => review_id} = record)
      when is_binary(transcript_path) and is_binary(review_id) do
    file = path(transcript_path)
    dir = Path.dirname(file)

    with :ok <- File.mkdir_p(dir) do
      existing = read_raw(transcript_path)

      updated =
        case Enum.find_index(existing, &(&1["review_id"] == review_id)) do
          nil -> [record | existing]
          idx -> List.replace_at(existing, idx, record)
        end
        |> Enum.take(@max_reviews)

      atomic_write(file, Formata.JSON.encode!(%{"version" => 1, "reviews" => updated}))
    end
  end

  defp read_raw(transcript_path) do
    file = path(transcript_path)

    case File.read(file) do
      {:ok, content} ->
        case Formata.JSON.decode(content) do
          {:ok, %{"reviews" => reviews}} when is_list(reviews) -> reviews
          _ -> []
        end

      _ ->
        []
    end
  end

  defp reconcile_live_state(%{"status" => "running", "review_id" => review_id} = record)
       when is_binary(review_id) do
    case Registry.lookup(@registry, {:review, review_id}) do
      [{_pid, _}] ->
        record

      [] ->
        record
        |> Map.put("status", "unknown")
        |> Map.put(
          "error",
          record["error"] || "Review execution stopped before a terminal result was confirmed."
        )
    end
  end

  defp reconcile_live_state(record), do: record

  defp atomic_write(target, content) do
    tmp = "#{target}.tmp.#{System.unique_integer([:positive, :monotonic])}"

    with :ok <- File.write(tmp, content),
         :ok <- File.rename(tmp, target) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, reason}
    end
  end
end
