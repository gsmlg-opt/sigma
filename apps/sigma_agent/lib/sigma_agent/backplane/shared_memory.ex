defmodule Sigma.Agent.Backplane.SharedMemory do
  @moduledoc """
  Optional shared memory exposed by the Backplane Host Agent.

  Discover a fresh catalog in the root turn task. The Host Agent also advertises
  unrelated services, so only its five memory schemas enter the turn. Calls use
  the direct HTTP API through the ordinary MCP tool dispatcher. The Host Agent
  owns offline storage and retries.
  """

  alias Backplane.AgentRuntime.InputSchema
  alias Sigma.Agent.Backplane.{LocalMemory, MemoryCapture}
  alias Sigma.Agent.Memory
  alias Sigma.Ai.HTTP
  alias Sigma.Coding.{MCP.Tool, ToolError}

  @methods ~w(search get recent remember forget)
  @names for method <- @methods, do: "memory::" <> method
  @discovery_timeout 2_000
  # Allow the Host Agent's 30s gateway request to fall back to local storage.
  @call_timeout 35_000
  @recall_tokens 2_000
  @protocol_version "2025-11-25"

  def prepare(%{native_tools: true} = state) do
    settings = Memory.settings(state.transcript_path)
    state = %{state | memory_settings: settings}

    if settings.use_memories and is_nil(state.allowed_native_tools) do
      local =
        case LocalMemory.prompt_summary(state.native_memory_root) do
          {:ok, text} -> text
          {:error, _} -> nil
        end

      prepare_shared(%{state | memory_summary: local}, settings)
    else
      state
    end
  end

  def prepare(state), do: state

  defp prepare_shared(state, %{enabled: false}), do: state

  defp prepare_shared(state, %{base_url: url} = settings) do
    context = %{path: state.transcript_path, cache: state.tool_state}

    case discover(url, context) do
      {:ok, memory} ->
        tools = Enum.filter(memory.tools, &Memory.shared_tool?(settings, &1.name))
        summary = project_summary(state, url)

        %{
          state
          | tools: state.tools ++ tools,
            memory_summary:
              Enum.join(Enum.reject([state.memory_summary, summary], &is_nil/1), "\n\n"),
            shared_memory_instructions: memory.instructions
        }

      {:error, reason} ->
        :telemetry.execute([:sigma, :memory, :discovery, :error], %{count: 1}, %{reason: reason})
        state
    end
  end

  # Children borrow the root snapshot. An acknowledged change from either
  # invalidates it for the next turn. Never send prompt text for recall.
  defp project_summary(%{cwd: cwd, tool_state: table}, url) when is_binary(cwd) do
    key = {__MODULE__, :project_summary, url, cwd}

    case :ets.lookup(table, key) do
      [{^key, summary}] ->
        summary

      [] ->
        project = cwd |> Path.basename() |> String.downcase()

        case fetch_summary(url, project) do
          {:ok, summary} ->
            :ets.insert(table, {key, summary})
            summary

          {:error, _} ->
            nil
        end
    end
  end

  defp project_summary(_, _), do: nil

  defp invalidate_summary(nil, _url), do: :ok

  defp invalidate_summary(table, url) do
    :ets.match_delete(table, {{__MODULE__, :project_summary, url, :_}, :_})
  rescue
    # Retirement can remove the root table while an in-flight call completes.
    # The host's acknowledgement remains authoritative in that case.
    ArgumentError -> :ok
  end

  defp fetch_summary(url, project) do
    args = %{
      "query" => project,
      "subject" => "repo:" <> project,
      "limit" => 5,
      "token_budget" => @recall_tokens
    }

    with {:ok, %{"structuredContent" => %{"results" => rows} = result}} <-
           call(url, "search", args, 1_000) do
      records =
        for %{"id" => id, "content" => content, "subjects" => subjects, "provenance" => source} =
              row <- Enum.take(rows, 5),
            is_binary(id) and is_binary(content) and is_map(source) and is_list(subjects),
            row["status"] in [nil, "active"],
            %{"type" => "repo", "key" => project} in subjects,
            record =
              Map.take(row, ~w(id kind title content observed_at sync))
              |> Map.put("provenance", Map.take(source, ~w(host agent session))),
            byte_size(Formata.JSON.encode!(record)) <= 4_000,
            do: record

      {:ok, format_summary(records, result["offline"] == true)}
    end
  end

  defp format_summary([], _offline), do: nil

  defp format_summary(records, offline) do
    # Offline stores may not enforce token_budget. Keep complete records so
    # a truncated object never loses its provenance or changes its meaning.
    json = Formata.JSON.encode!(%{"offline" => offline, "records" => records})

    if byte_size(json) <= @recall_tokens * 4,
      do: "Backplane repository memory (verify with memory::get before citing):\n" <> json,
      else: format_summary(Enum.drop(records, -1), offline)
  end

  def catalog_complete?(names), do: Enum.all?(@names, &(&1 in names))

  @doc "Check the Host Agent catalog without reading or writing any records."
  def discover(url), do: discover(url, %{path: nil, cache: nil})

  defp discover(url, context) do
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
         {:ok, tools} <- memory_tools(tools, url, context) do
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

  defp memory_tools(tools, url, context) do
    selected =
      for %{"name" => name} = tool <- tools,
          is_binary(name),
          canonical = canonical_names(name),
          canonical in @names,
          do: {canonical, tool}

    if length(selected) == length(@names) and catalog_complete?(Enum.map(selected, &elem(&1, 0))) and
         Enum.all?(selected, &valid_tool?/1) do
      {:ok, Enum.map(selected, &tool(&1, url, context))}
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

  defp tool({"memory::" <> method = name, descriptor}, url, context) do
    %Tool{
      name: name,
      server_id: "backplane-memory",
      server_tool_name: descriptor["name"],
      description: canonical_names(descriptor["description"]),
      schema: descriptor["inputSchema"],
      call_tool: fn _id, args, opts ->
        settings = Memory.settings(context.path)

        if settings.base_url == url and Memory.shared_tool?(settings, name) do
          result = call(url, method, arguments(method, args, opts))

          if method in ~w(remember forget) and match?({:ok, _}, result),
            do: invalidate_summary(context.cache, url)

          result
        else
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

  defp call(url, method, args, timeout \\ @call_timeout) do
    reply = post(url <> "/memory/sigma/call/" <> method, args, timeout)
    outcome = tool_result(method, reply)

    if method in ~w(remember forget) do
      MemoryCapture.observe(url, "lastWrite", write_status(outcome))
    else
      MemoryCapture.observe(url, "lastRead", read_status(outcome))
    end

    outcome
  end

  defp read_status({:ok, %{"structuredContent" => %{"offline" => true}}}), do: "offline"
  defp read_status({:ok, _}), do: "gateway"
  defp read_status({:error, _}), do: "failed"

  defp write_status({:ok, %{"structuredContent" => %{"sync" => sync}}})
       when sync in ~w(pending failed synced),
       do: sync

  defp write_status({:ok, _}), do: "acknowledged"
  defp write_status({:error, %{kind: :unknown_outcome}}), do: "unconfirmed"
  defp write_status({:error, _}), do: "failed"

  defp tool_result(method, reply) do
    case reply do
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
