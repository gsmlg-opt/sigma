defmodule Sigma.Web.WorkspaceFilesController do
  use Sigma.Web, :controller

  alias Sigma.Coding.GitWorkspace
  alias Sigma.Session.{ConfigManager, RepoManager, SessionFiles}

  def index(conn, params) do
    repo_param = Map.get(params, "repositoryId", "")
    session_id = Map.get(params, "sessionId")
    query = Map.get(params, "q", "")

    limit =
      case Integer.parse(to_string(Map.get(params, "limit", "30"))) do
        {n, ""} when n > 0 and n <= 100 -> n
        _ -> 30
      end

    with {:ok, workdir} <- decode_registered_repo(repo_param),
         cwd = resolve_effective_cwd(workdir, session_id),
         {:ok, result} <- GitWorkspace.search_files(cwd, query, limit: limit) do
      json(conn, %{
        "items" => result.items,
        "truncated" => result.truncated,
        "source" => Atom.to_string(result.source),
        "cwd" => result.cwd
      })
    else
      {:error, :unknown_repository} ->
        conn |> put_status(:not_found) |> json(%{"error" => "unknown_repository", "items" => []})

      {:error, _reason} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "workspace_unavailable", "items" => []})
    end
  end

  defp decode_registered_repo(encoded) when is_binary(encoded) and encoded != "" do
    with {:ok, workdir} <- Base.url_decode64(encoded, padding: false),
         %{} = _repo <- RepoManager.get_repo(workdir) do
      {:ok, workdir}
    else
      _ -> {:error, :unknown_repository}
    end
  end

  defp decode_registered_repo(_), do: {:error, :unknown_repository}

  defp resolve_effective_cwd(workdir, session_id)
       when is_binary(session_id) and session_id != "" do
    sessions_dir = ConfigManager.sessions_dir(workdir)

    with {:ok, meta_path} <- SessionFiles.meta_path(sessions_dir, session_id),
         {:ok, content} <- File.read(meta_path),
         {:ok, %{"cwd" => cwd}} when is_binary(cwd) and cwd != "" <- Formata.JSON.decode(content),
         true <- File.dir?(cwd) do
      cwd
    else
      _ -> workdir
    end
  end

  defp resolve_effective_cwd(workdir, _session_id), do: workdir
end
