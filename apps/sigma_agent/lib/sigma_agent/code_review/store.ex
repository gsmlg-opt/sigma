defmodule Sigma.Agent.CodeReview.Store do
  @moduledoc """
  Durable sidecar persistence for standalone code reviews associated with a parent session.

  Each review is persisted independently and atomically (write temp -> `:file.sync/1`
  -> `File.rename/2`) at `<parent_transcript_path>.subagents/reviews/<review_id>.json`
  so concurrent reviews on the same parent session never clobber one another, and
  session rename/delete operations move or clean them up together with other sidecars.

  Legacy monolithic `<parent_transcript_path>.subagents/reviews.json` files remain
  readable for backward compatibility. Cold reads never restart running reviews;
  orphaned `"running"` records without a live process in `Sigma.Agent.CodeReview.Registry`
  are projected as `"unknown"`.
  """

  @registry Sigma.Agent.CodeReview.Registry
  @max_reviews 50
  @safe_review_id ~r/\A[A-Za-z0-9._-]{1,128}\z/

  @spec path(String.t()) :: String.t()
  def path(transcript_path) when is_binary(transcript_path) do
    Path.join(transcript_path <> ".subagents", "reviews.json")
  end

  @spec reviews_dir(String.t()) :: String.t()
  def reviews_dir(transcript_path) when is_binary(transcript_path) do
    Path.join(transcript_path <> ".subagents", "reviews")
  end

  @spec review_path(String.t(), String.t()) :: String.t()
  def review_path(transcript_path, review_id)
      when is_binary(transcript_path) and is_binary(review_id) do
    Path.join(reviews_dir(transcript_path), "#{review_id}.json")
  end

  @doc """
  Lists saved reviews for `transcript_path` (newest first), reconciling any
  orphaned `"running"` records to `"unknown"` without mutating settled facts.
  """
  @spec list(String.t()) :: [map()]
  def list(transcript_path) when is_binary(transcript_path) do
    transcript_path
    |> read_all_raw()
    |> Enum.map(&reconcile_live_state/1)
    |> Enum.take(@max_reviews)
  end

  @doc """
  Fetches a single review record by `review_id`.
  """
  @spec get(String.t(), String.t()) :: map() | nil
  def get(transcript_path, review_id) when is_binary(transcript_path) and is_binary(review_id) do
    with true <- valid_review_id?(review_id),
         {:ok, record} <- read_review_file(review_path(transcript_path, review_id)) do
      reconcile_live_state(record)
    else
      _ ->
        transcript_path
        |> list()
        |> Enum.find(&(&1["review_id"] == review_id))
    end
  end

  @doc """
  Atomically persists `record` into its dedicated per-review sidecar file.
  """
  @spec upsert(String.t(), map()) :: :ok | {:error, term()}
  def upsert(transcript_path, %{"review_id" => review_id} = record)
      when is_binary(transcript_path) and is_binary(review_id) do
    if not valid_review_id?(review_id) do
      {:error, :invalid_review_id}
    else
      dir = reviews_dir(transcript_path)
      file = review_path(transcript_path, review_id)

      with :ok <- File.mkdir_p(dir),
           :ok <- atomic_write(file, Formata.JSON.encode!(%{"version" => 2, "review" => record})) do
        maybe_prune_settled(transcript_path)
        :ok
      end
    end
  end

  defp valid_review_id?(review_id), do: Regex.match?(@safe_review_id, review_id)

  defp read_all_raw(transcript_path) do
    legacy_map =
      transcript_path
      |> read_legacy_raw()
      |> Map.new(fn rec -> {rec["review_id"], rec} end)

    per_review_map =
      transcript_path
      |> read_per_review_files()
      |> Map.new(fn rec -> {rec["review_id"], rec} end)

    legacy_map
    |> Map.merge(per_review_map)
    |> Map.values()
    |> sort_newest_first()
  end

  defp read_per_review_files(transcript_path) do
    dir = reviews_dir(transcript_path)

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.reduce([], fn name, acc ->
          case read_review_file(Path.join(dir, name)) do
            {:ok, record} -> [record | acc]
            _ -> acc
          end
        end)

      _ ->
        []
    end
  end

  defp read_review_file(file) do
    with {:ok, content} <- File.read(file),
         {:ok, decoded} <- Formata.JSON.decode(content) do
      case decoded do
        %{"review" => %{"review_id" => id} = record} when is_binary(id) -> {:ok, record}
        %{"review_id" => id} = record when is_binary(id) -> {:ok, record}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp read_legacy_raw(transcript_path) do
    file = path(transcript_path)

    case File.read(file) do
      {:ok, content} ->
        case Formata.JSON.decode(content) do
          {:ok, %{"reviews" => reviews}} when is_list(reviews) ->
            Enum.filter(reviews, &(is_map(&1) and is_binary(&1["review_id"])))

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp sort_newest_first(records) do
    Enum.sort_by(
      records,
      fn rec ->
        {rec["started_at"] || "", rec["finished_at"] || "", rec["review_id"] || ""}
      end,
      :desc
    )
  end

  defp maybe_prune_settled(transcript_path) do
    records = transcript_path |> read_per_review_files() |> sort_newest_first()

    if length(records) > @max_reviews do
      records
      |> Enum.drop(@max_reviews)
      |> Enum.each(fn rec ->
        if rec["status"] != "running" and valid_review_id?(rec["review_id"]) do
          File.rm(review_path(transcript_path, rec["review_id"]))
        end
      end)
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

    result =
      with {:ok, fd} <- :file.open(tmp, [:write, :binary, :raw]) do
        try do
          with :ok <- :file.write(fd, content),
               :ok <- :file.sync(fd) do
            :ok
          end
        after
          :file.close(fd)
        end
      end

    case result do
      :ok ->
        case File.rename(tmp, target) do
          :ok ->
            :ok

          {:error, reason} ->
            File.rm(tmp)
            {:error, reason}
        end

      {:error, reason} ->
        File.rm(tmp)
        {:error, reason}
    end
  end
end
