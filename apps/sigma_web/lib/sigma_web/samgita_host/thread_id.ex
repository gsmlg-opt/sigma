defmodule Sigma.Web.SamgitaHost.ThreadId do
  @moduledoc """
  Codec for samgita_protocol thread ids.

  Thread ids use `<base64url(repo_path)>.<session_id>`. If this exceeds the
  protocol's id limit, the repository part is `~<base64url(sha256(repo_path))>`
  and resolves against the same registered repositories. Both encodings
  leave the first dot as the separator, so session ids may contain dots.
  """

  alias Sigma.Session.{ConfigManager, RepoManager}

  # SamgitaProtocol.Schema's :id limit includes the separator and session id.
  @max_id_bytes 256

  @type decoded :: %{repo_path: String.t(), sessions_dir: String.t(), session_id: String.t()}

  @spec encode(String.t(), String.t()) :: String.t()
  def encode(repo_path, session_id) do
    id = Base.url_encode64(repo_path, padding: false) <> "." <> session_id
    if byte_size(id) <= @max_id_bytes, do: id, else: compact_key(repo_path) <> "." <> session_id
  end

  @spec decode(term()) :: {:ok, decoded()} | {:error, :not_found}
  def decode(thread_id) when is_binary(thread_id) do
    with [encoded, session_id] when encoded != "" and session_id != "" <-
           String.split(thread_id, ".", parts: 2),
         {:ok, repo_path} <- resolve(encoded),
         :ok <- ConfigManager.validate_repository_key(repo_path) do
      {:ok,
       %{
         repo_path: repo_path,
         sessions_dir: ConfigManager.ensure_sessions_dir(repo_path),
         session_id: session_id
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  def decode(_), do: {:error, :not_found}

  @spec repository(term()) :: {:ok, String.t()} | {:error, :invalid_params}
  def repository(path) when is_binary(path) do
    with :absolute <- Path.type(path),
         {:ok, repo_path} <- registered(path),
         :ok <- ConfigManager.validate_repository_key(repo_path) do
      {:ok, repo_path}
    else
      _ -> {:error, :invalid_params}
    end
  end

  def repository(_), do: {:error, :invalid_params}

  defp compact_key(path),
    do: "~" <> Base.url_encode64(:crypto.hash(:sha256, path), padding: false)

  defp resolve("~" <> _ = key) do
    Enum.find_value(RepoManager.list_repos(), :error, fn %{"path" => path} ->
      if compact_key(path) == key, do: {:ok, path}
    end)
  end

  defp resolve(encoded) do
    with {:ok, path} <- Base.url_decode64(encoded, padding: false), do: registered(path)
  end

  defp registered(path) do
    case RepoManager.get_repo(path) do
      %{"path" => repo_path} -> {:ok, Path.expand(repo_path)}
      nil -> :error
    end
  end
end
