defmodule Sigma.Web.SamgitaConnector.ManagementClient do
  @moduledoc """
  HTTP client for Samgita Management API callbacks over `Sigma.Ai.HTTP` (`http_fetch`).

  All authenticated Agent callbacks carry `Authorization: Bearer <token>` and
  (except REST-only `POST /api/agent/connect`) `x-agent-connection: <connection_id>`.
  Write requests carry a stable UUID `command_id`, applicable integer
  `expected_version`, and owner lease `proof` where required.
  """

  alias Sigma.Ai.HTTP

  @default_timeout_ms 15_000

  @type api_error ::
          {:domain_error, pos_integer(), String.t(), String.t() | nil}
          | {:auth_error, pos_integer(), String.t(), String.t() | nil}
          | {:http_error, pos_integer(), term()}
          | {:transport_error, term()}

  @doc """
  Pre-configured REST-only connection endpoint (`POST /api/agent/connect`).

  Requires a UUID `command_id` per upstream `Samgita.Agents.connect/2`.
  Must NEVER be called on an active WebSocket connection (which already obtains
  its connection generation from `agent/connect` -> `agent/connected`).
  """
  @spec rest_connect(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, api_error()}
  def rest_connect(base_url, token, command_id, opts \\ [])
      when is_binary(base_url) and is_binary(token) and is_binary(command_id) do
    post_json(
      url(base_url, "/api/agent/connect"),
      base_headers(token, nil),
      %{"command_id" => command_id},
      opts
    )
  end

  @doc """
  Opens/registers an ExecutionSession bound to the current `connection_id`
  (`POST /api/agent/projects/:project_id/sessions`).
  """
  @spec open_session(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          keyword()
        ) :: {:ok, map()} | {:error, api_error()}
  def open_session(
        base_url,
        token,
        connection_id,
        project_id,
        command_id,
        external_id,
        opts \\ []
      ) do
    post_json(
      url(base_url, "/api/agent/projects/#{project_id}/sessions"),
      base_headers(token, connection_id),
      %{"command_id" => command_id, "external_id" => external_id},
      opts
    )
  end

  @doc """
  Claims a Task (`POST /api/agent/projects/:project_id/tasks/:task_id/claim`).

  Requires an open ExecutionSession `session_id` registered on `connection_id`.
  """
  @spec claim_task(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          integer(),
          String.t(),
          keyword()
        ) :: {:ok, map()} | {:error, api_error()}
  def claim_task(
        base_url,
        token,
        connection_id,
        project_id,
        task_id,
        command_id,
        expected_version,
        session_id,
        opts \\ []
      ) do
    post_json(
      url(base_url, "/api/agent/projects/#{project_id}/tasks/#{task_id}/claim"),
      base_headers(token, connection_id),
      %{
        "command_id" => command_id,
        "expected_version" => expected_version,
        "session_id" => session_id
      },
      opts
    )
  end

  @doc """
  Reads the current owner lease proof (`GET /api/agent/projects/:project_id/attempts/:attempt_id/proof`).
  """
  @spec fetch_proof(String.t(), String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, api_error()}
  def fetch_proof(base_url, token, connection_id, project_id, attempt_id, opts \\ []) do
    get_json(
      url(base_url, "/api/agent/projects/#{project_id}/attempts/#{attempt_id}/proof"),
      base_headers(token, connection_id),
      opts
    )
  end

  @doc """
  Transitions a claimed Attempt to running (`POST /api/agent/projects/:project_id/attempts/:attempt_id/start`).
  """
  @spec start_attempt(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          integer(),
          String.t(),
          keyword()
        ) :: {:ok, map()} | {:error, api_error()}
  def start_attempt(
        base_url,
        token,
        connection_id,
        project_id,
        attempt_id,
        command_id,
        expected_version,
        proof,
        opts \\ []
      ) do
    post_json(
      url(base_url, "/api/agent/projects/#{project_id}/attempts/#{attempt_id}/start"),
      base_headers(token, connection_id),
      %{
        "command_id" => command_id,
        "expected_version" => expected_version,
        "proof" => proof
      },
      opts
    )
  end

  @doc """
  Renews an active Attempt lease (`POST /api/agent/projects/:project_id/attempts/:attempt_id/renew`).
  """
  @spec renew_lease(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          integer(),
          String.t(),
          keyword()
        ) :: {:ok, map()} | {:error, api_error()}
  def renew_lease(
        base_url,
        token,
        connection_id,
        project_id,
        attempt_id,
        command_id,
        expected_version,
        proof,
        opts \\ []
      ) do
    post_json(
      url(base_url, "/api/agent/projects/#{project_id}/attempts/#{attempt_id}/renew"),
      base_headers(token, connection_id),
      %{
        "command_id" => command_id,
        "expected_version" => expected_version,
        "proof" => proof
      },
      opts
    )
  end

  @doc """
  Explicitly rebinds an existing unexpired Attempt to a new connection generation
  (`POST /api/agent/projects/:project_id/attempts/:attempt_id/rebind`).
  """
  @spec rebind_attempt(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          integer(),
          String.t(),
          keyword()
        ) :: {:ok, map()} | {:error, api_error()}
  def rebind_attempt(
        base_url,
        token,
        connection_id,
        project_id,
        attempt_id,
        command_id,
        expected_version,
        proof,
        opts \\ []
      ) do
    post_json(
      url(base_url, "/api/agent/projects/#{project_id}/attempts/#{attempt_id}/rebind"),
      base_headers(token, connection_id),
      %{
        "command_id" => command_id,
        "expected_version" => expected_version,
        "proof" => proof
      },
      opts
    )
  end

  @doc """
  Reports terminal Attempt execution outcome (`POST /api/agent/projects/:project_id/attempts/:attempt_id/report`).
  """
  @spec report_attempt(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          integer(),
          String.t(),
          map(),
          keyword()
        ) :: {:ok, map()} | {:error, api_error()}
  def report_attempt(
        base_url,
        token,
        connection_id,
        project_id,
        attempt_id,
        command_id,
        expected_version,
        proof,
        report_payload,
        opts \\ []
      ) do
    body =
      Map.merge(report_payload, %{
        "command_id" => command_id,
        "expected_version" => expected_version,
        "proof" => proof
      })

    post_json(
      url(base_url, "/api/agent/projects/#{project_id}/attempts/#{attempt_id}/report"),
      base_headers(token, connection_id),
      body,
      opts
    )
  end

  # --- Private HTTP helpers ---

  defp get_json(full_url, headers, opts) do
    req_opts =
      [
        method: :get,
        url: full_url,
        headers: headers,
        receive_timeout: Keyword.get(opts, :receive_timeout, @default_timeout_ms)
      ]
      |> maybe_put_transport(opts)

    HTTP.request(req_opts) |> parse_response()
  end

  defp post_json(full_url, headers, body, opts) do
    req_opts =
      [
        method: :post,
        url: full_url,
        headers: [{"content-type", "application/json"} | headers],
        json: body,
        receive_timeout: Keyword.get(opts, :receive_timeout, @default_timeout_ms)
      ]
      |> maybe_put_transport(opts)

    HTTP.request(req_opts) |> parse_response()
  end

  defp maybe_put_transport(req_opts, opts) do
    case Keyword.get(opts, :transport) do
      fun when is_function(fun, 1) -> Keyword.put(req_opts, :transport, fun)
      _ -> req_opts
    end
  end

  defp base_headers(token, nil) do
    [{"authorization", "Bearer " <> token}, {"accept", "application/json"}]
  end

  defp base_headers(token, connection_id) do
    [
      {"authorization", "Bearer " <> token},
      {"x-agent-connection", connection_id},
      {"accept", "application/json"}
    ]
  end

  defp url(base_url, path) do
    String.trim_trailing(base_url, "/") <> path
  end

  defp parse_response({:ok, %HTTP.Response{status: status, body: body}})
       when status in 200..299 do
    decoded = decode_body(body)

    case decoded do
      %{"data" => data} when is_map(data) -> {:ok, data}
      map when is_map(map) -> {:ok, map}
      _ -> {:ok, %{}}
    end
  end

  defp parse_response({:ok, %HTTP.Response{status: status, body: body}})
       when status in [401, 403] do
    {code, detail} = extract_error(body, if(status == 401, do: "unauthorized", else: "forbidden"))
    {:error, {:auth_error, status, code, detail}}
  end

  defp parse_response({:ok, %HTTP.Response{status: status, body: body}})
       when status in [400, 404, 409, 422] do
    {code, detail} = extract_error(body, "http_#{status}")
    {:error, {:domain_error, status, code, detail}}
  end

  defp parse_response({:ok, %HTTP.Response{status: status, body: body}}) do
    {:error, {:http_error, status, decode_body(body)}}
  end

  defp parse_response({:error, %HTTP.TransportError{reason: reason}}) do
    {:error, {:transport_error, reason}}
  end

  defp decode_body(body) when is_map(body), do: body

  defp decode_body(body) when is_binary(body) do
    case Formata.JSON.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp decode_body(other), do: other

  defp extract_error(body, fallback_code) do
    case decode_body(body) do
      %{"errors" => %{"code" => code} = err} when is_binary(code) ->
        {code, err["detail"] || err["message"]}

      %{"error" => %{"code" => code} = err} when is_binary(code) ->
        {code, err["detail"] || err["message"]}

      %{"code" => code} = err when is_binary(code) ->
        {code, err["detail"] || err["message"]}

      _ ->
        {fallback_code, nil}
    end
  end
end
