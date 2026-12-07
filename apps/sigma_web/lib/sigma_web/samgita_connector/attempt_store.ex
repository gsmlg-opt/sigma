defmodule Sigma.Web.SamgitaConnector.AttemptStore do
  @moduledoc """
  Durable atomic persistence for `Sigma.Web.SamgitaConnector`.

  Persists three cleanly separated files under `<agent_dir>/samgita/connector/`:

    * `config.json` (mode `0600`) — connector configuration and locally generated
      32-byte base64url `device_token` (or pre-configured REST token).
    * `attempts.json` — durable attempt ledger keyed by `attempt_id` (contains
      no lease proofs or tokens).
    * `leases.json` (mode `0600`) — local runtime lease proofs keyed by
      `attempt_id`, separated from attempt projections, events, and logs.
  """

  alias Sigma.Session.ConfigManager

  @spec store_dir(keyword()) :: String.t()
  def store_dir(opts \\ []) do
    Keyword.get(opts, :store_dir) ||
      Path.join([ConfigManager.agent_dir(), "samgita", "connector"])
  end

  @spec load_config(String.t()) :: map()
  def load_config(dir) when is_binary(dir) do
    case read_json(Path.join(dir, "config.json")) do
      {:ok, map} when is_map(map) -> map
      _ -> default_config()
    end
  end

  @spec save_config(String.t(), map()) :: :ok | {:error, term()}
  def save_config(dir, config) when is_binary(dir) and is_map(config) do
    write_atomic_fsync(Path.join(dir, "config.json"), config, secret?: true)
  end

  @spec default_config() :: map()
  def default_config do
    %{
      "enabled" => false,
      "mode" => "websocket",
      "ws_url" => nil,
      "base_url" => nil,
      "name" => "Sigma",
      "device_token" => nil,
      "token" => nil,
      "default_repository" => nil,
      "lease_renew_interval_ms" => 15_000,
      "keepalive_ms" => 20_000,
      "allow_insecure" => false
    }
  end

  @spec ensure_device_token(String.t(), map()) :: {:ok, String.t(), map()} | {:error, term()}
  def ensure_device_token(dir, config) when is_binary(dir) and is_map(config) do
    case config["device_token"] do
      token when is_binary(token) and byte_size(token) >= 32 ->
        {:ok, token, config}

      _ ->
        token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
        updated = Map.put(config, "device_token", token)

        case save_config(dir, updated) do
          :ok -> {:ok, token, updated}
          {:error, _} = error -> error
        end
    end
  end

  @spec load_attempts(String.t()) :: %{optional(String.t()) => map()}
  def load_attempts(dir) when is_binary(dir) do
    case read_json(Path.join(dir, "attempts.json")) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  @spec save_attempts(String.t(), map()) :: :ok | {:error, term()}
  def save_attempts(dir, attempts) when is_binary(dir) and is_map(attempts) do
    # Never write lease proofs into attempts.json.
    sanitized =
      Map.new(attempts, fn {id, record} ->
        {id, Map.delete(record, "proof")}
      end)

    write_atomic_fsync(Path.join(dir, "attempts.json"), sanitized, secret?: false)
  end

  @spec load_leases(String.t()) :: %{optional(String.t()) => String.t()}
  def load_leases(dir) when is_binary(dir) do
    case read_json(Path.join(dir, "leases.json")) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  @spec save_leases(String.t(), map()) :: :ok | {:error, term()}
  def save_leases(dir, leases) when is_binary(dir) and is_map(leases) do
    write_atomic_fsync(Path.join(dir, "leases.json"), leases, secret?: true)
  end

  # --- Private helpers ---

  defp read_json(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, decoded} <- Formata.JSON.decode(raw) do
      {:ok, decoded}
    else
      _ -> :error
    end
  end

  defp write_atomic_fsync(target, payload, opts) do
    dir = Path.dirname(target)
    tmp = target <> ".#{:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)}.tmp"
    secret? = Keyword.get(opts, :secret?, false)

    with :ok <- File.mkdir_p(dir),
         {:ok, encoded} <- Sigma.Ai.JSON.encode(payload, pretty: true),
         :ok <- write_and_fsync(tmp, encoded <> "\n"),
         :ok <- maybe_chmod(tmp, secret?),
         :ok <- File.rename(tmp, target) do
      :ok
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  defp maybe_chmod(path, true), do: File.chmod(path, 0o600)
  defp maybe_chmod(_path, false), do: :ok

  defp write_and_fsync(path, bytes) do
    case :file.open(path, [:write, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with :ok <- :file.write(fd, bytes),
               :ok <- :file.sync(fd) do
            :ok
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
