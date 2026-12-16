defmodule Sigma.Agent.Backplane.SharedMemory do
  @moduledoc """
  Optional shared memory exposed by the Backplane Host Agent.

  Discover a fresh catalog in the root turn task. The Host Agent also advertises
  unrelated services, so only its five memory schemas enter the turn. Calls use
  the direct HTTP API through the ordinary MCP tool dispatcher. The Host Agent
  owns offline storage and retries.
  """

  alias Backplane.AgentRuntime.InputSchema
  alias Sigma.Ai.HTTP
  alias Sigma.Coding.{MCP.Tool, ToolError}

  @methods ~w(search get recent remember forget)
  @names for method <- @methods, do: "memory::" <> method
  @discovery_timeout 2_000
  # Allow the Host Agent's 30s gateway request to fall back to local storage.
  @call_timeout 35_000
  @protocol_version "2025-11-25"

  # TODO(upstream): gsmlg-opt/backplane#214 — lifecycle capture requires a
  # released Sigma hook adapter. Tool discovery and use are independent of it.
  def prepare(%{native_tools: true, allowed_native_tools: nil} = state) do
    with %{enabled: true, base_url: url} <- configuration(),
         {:ok, memory} <- discover(url) do
      %{
        state
        | tools: state.tools ++ memory.tools,
          shared_memory_instructions: memory.instructions
      }
    else
      %{enabled: false} ->
        state

      {:error, reason} ->
        :telemetry.execute([:sigma, :memory, :discovery, :error], %{count: 1}, %{reason: reason})
        state
    end
  end

  def prepare(state), do: state

  def catalog_complete?(names), do: Enum.all?(@names, &(&1 in names))

  defp configuration, do: apply(Sigma.Session.ConfigManager, :backplane_memory, [])

  @doc "Check the Host Agent catalog without reading or writing any records."
  def discover(url) do
    endpoint = url <> "/memory/sigma/mcp"
    deadline = System.monotonic_time(:millisecond) + @discovery_timeout

    params = %{
      "protocolVersion" => @protocol_version,
      "clientInfo" => %{
        "name" => "sigma",
        "version" => to_string(Application.spec(:sigma_agent, :vsn))
      },
      "capabilities" => %{}
    }

    with {:ok, init} <- rpc(endpoint, 1, "initialize", params, deadline),
         %{"instructions" => instructions}
         when is_binary(instructions) and byte_size(instructions) in 1..16_384 <- init,
         true <- String.trim(instructions) != "",
         {:ok, %{status: 202}} <-
           post(
             endpoint,
             %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
             remaining(deadline)
           ),
         {:ok, %{"tools" => tools}} when is_list(tools) <-
           rpc(endpoint, 2, "tools/list", %{}, deadline),
         {:ok, tools} <- memory_tools(tools, url) do
      {:ok, %{tools: tools, instructions: canonical_names(instructions)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_catalog}
    end
  end

  defp remaining(deadline), do: deadline - System.monotonic_time(:millisecond)

  defp rpc(endpoint, id, method, params, deadline) do
    body = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    case post(endpoint, body, remaining(deadline)) do
      {:ok, %{status: 200, body: %{"jsonrpc" => "2.0", "id" => ^id, "result" => %{} = result}}} ->
        {:ok, result}

      {:ok, _} ->
        {:error, :invalid_catalog}

      {:error, _} = error ->
        error
    end
  end

  # Host Agent's MCP compatibility mode advertises memory__search, etc.
  defp canonical_names(text) do
    Enum.reduce(@methods, text, fn method, acc ->
      String.replace(acc, "memory__" <> method, "memory::" <> method)
    end)
  end

  defp memory_tools(tools, url) do
    selected =
      for %{"name" => name} = tool <- tools,
          is_binary(name),
          canonical = canonical_names(name),
          canonical in @names,
          do: {canonical, tool}

    if length(selected) == length(@names) and catalog_complete?(Enum.map(selected, &elem(&1, 0))) and
         Enum.all?(selected, &valid_tool?/1) do
      {:ok, Enum.map(selected, &tool(&1, url))}
    else
      {:error, :invalid_catalog}
    end
  end

  defp valid_tool?(
         {_, %{"inputSchema" => %{"type" => "object"} = schema, "description" => text}}
       ),
       do:
         is_binary(text) and String.trim(text) != "" and
           InputSchema.validate_schema(schema) == :ok

  defp valid_tool?(_), do: false

  defp tool({"memory::" <> method = name, descriptor}, url) do
    %Tool{
      name: name,
      server_id: "backplane-memory",
      server_tool_name: descriptor["name"],
      description: canonical_names(descriptor["description"]),
      schema: descriptor["inputSchema"],
      call_tool: fn _id, args, opts ->
        case configuration() do
          %{enabled: true, base_url: ^url} ->
            call(url, method, arguments(method, args, opts))

          _ ->
            {:error,
             ToolError.new(:unavailable, "Backplane Memory settings changed. Start a new turn.")}
        end
      end
    }
  end

  defp arguments("remember", args, opts) do
    args
    |> Map.delete("host")
    |> Map.put("agent", "sigma")
    |> Map.put("integration", "sigma")
    |> Map.put("session_id", opts[:memory_session_id] || opts[:session_id])
  end

  defp arguments(_method, args, _opts), do: args

  defp call(url, method, args) do
    case post(url <> "/memory/sigma/call/" <> method, args, @call_timeout) do
      {:ok, %{status: 200, body: %{"ok" => true, "result" => result}}} ->
        if valid_result?(method, result),
          do: {:ok, %{"structuredContent" => result, "isError" => false}},
          else: unconfirmed(method)

      {:ok, %{status: 504}} when method in ["remember", "forget"] ->
        unconfirmed(method)

      {:ok, %{body: %{"ok" => false, "error" => reason}}} when is_binary(reason) ->
        {:error, ToolError.new(:execution, "Backplane Memory: " <> reason)}

      _ ->
        unconfirmed(method)
    end
  end

  defp valid_result?(method, %{"results" => rows}) when method in ["search", "recent"],
    do: is_list(rows)

  defp valid_result?("get", %{"record" => record}), do: is_map(record)

  defp valid_result?(method, %{"id" => id}) when method in ["remember", "forget"],
    do: is_binary(id) and id != ""

  defp valid_result?(_, _), do: false

  defp unconfirmed(method) when method in ["remember", "forget"] do
    {:error,
     ToolError.new(
       :unknown_outcome,
       "Backplane Memory write is unconfirmed. Do not repeat it automatically."
     )}
  end

  defp unconfirmed(_),
    do: {:error, ToolError.new(:unavailable, "Backplane Memory is unavailable.")}

  defp post(_url, _body, timeout) when timeout <= 0, do: {:error, :timeout}

  defp post(url, body, timeout) do
    case HTTP.request(
           method: :post,
           url: url,
           json: body,
           receive_timeout: timeout,
           http2_unprocessed_retry: false
         ) do
      {:ok, response} -> {:ok, response}
      {:error, _} -> {:error, :unavailable}
    end
  end
end
