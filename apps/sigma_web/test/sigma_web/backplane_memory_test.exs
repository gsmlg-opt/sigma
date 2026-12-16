defmodule Sigma.Web.BackplaneMemoryTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Sigma.Agent.Runtime
  alias Sigma.Session.ConfigManager

  @moduletag :tmp_dir
  @names ~w(memory::search memory::get memory::recent memory::remember memory::forget)

  defmodule Host do
    import Plug.Conn

    @record %{
      "id" => "m1",
      "content" => "A remembered fact 中文",
      "kind" => "fact",
      "observed_at" => "2026-12-01T00:00:00Z",
      "provenance" => %{"host" => "workstation", "agent" => "codex"}
    }

    def init(opts), do: opts

    def call(conn, {owner, mode}) do
      {:ok, body, conn} = read_body(conn)
      args = Formata.JSON.decode!(body)
      send(owner, {:host, conn.request_path, args})

      {status, response} = reply(conn.path_info, args)

      response =
        case {mode, args} do
          {:malformed, %{"method" => "tools/list"}} ->
            put_in(response, ["result", "tools", Access.at(0), "inputSchema"], %{
              "type" => "invalid"
            })

          {:canonical, %{"method" => "tools/list"}} ->
            update_in(response, ["result", "tools"], fn tools ->
              Enum.map(
                tools,
                &Map.update!(&1, "name", fn name -> String.replace(name, "__", "::") end)
              )
            end)

          _ ->
            response
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Formata.JSON.encode!(response))
    end

    defp reply(["memory", "sigma", "mcp"], %{"id" => id, "method" => "initialize"}) do
      rpc(id, %{
        "protocolVersion" => "2025-11-25",
        "serverInfo" => %{"name" => "backplane-host-agent-memory", "version" => "test"},
        "capabilities" => %{"tools" => %{}},
        "instructions" => "Use memory__search before exploring a repository."
      })
    end

    defp reply(["memory", "sigma", "mcp"], %{"method" => "notifications/initialized"}),
      do: {202, %{}}

    defp reply(["memory", "sigma", "mcp"], %{"id" => id, "method" => "tools/list"}) do
      tools =
        for name <-
              ~w(memory__search memory__get memory__recent memory__remember memory__forget day__now) do
          %{
            "name" => name,
            "description" => "From host #{name}",
            "inputSchema" => %{
              "type" => "object",
              "properties" => %{"query" => %{"type" => "string"}}
            }
          }
        end

      rpc(id, %{"tools" => tools})
    end

    defp reply(["memory", "sigma", "call", "search"], _),
      do: success(%{"results" => [@record], "offline" => true, "source" => "local"})

    defp reply(["memory", "sigma", "call", "get"], %{"id" => "m1"}),
      do: success(%{"record" => @record, "history" => []})

    defp reply(["memory", "sigma", "call", "recent"], _),
      do: success(%{"results" => []})

    defp reply(["memory", "sigma", "call", "remember"], %{"content" => "unconfirmed"}),
      do: {502, %{}}

    defp reply(["memory", "sigma", "call", "remember"], _),
      do: success(%{"id" => "m2", "sync" => "pending"})

    defp reply(["memory", "sigma", "call", "forget"], %{"id" => "m2"}),
      do: success(%{"id" => "m2", "status" => "forgotten"})

    defp reply(["memory", "sigma", "call", "forget"], _),
      do: {404, %{"ok" => false, "error" => "not_found"}}

    defp rpc(id, result), do: {200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}
    defp success(result), do: {200, %{"ok" => true, "result" => result}}
  end

  defmodule Provider do
    @behaviour Sigma.Ai.Provider
    @impl true
    def stream(params) do
      send(params.options[:owner], {:request, params.session_id, self(), params.context})

      receive do
        {:reply, block} ->
          reason = if block.type == :tool_call, do: :tool_use, else: :stop

          message = %{
            role: :assistant,
            model: "memory",
            provider: "memory",
            api: "openai-responses",
            content: [block],
            stop_reason: reason,
            usage: %{input: 1, output: 1, total_tokens: 2},
            timestamp: System.system_time(:millisecond)
          }

          [{:start, %{message | content: []}}, {:done, reason, message}]
      end
    end
  end

  setup %{tmp_dir: dir} = tags do
    previous = Application.fetch_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, dir)

    on_exit(fn ->
      if pid = Runtime.lookup(dir, :supervisor),
        do: DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)

      case Registry.lookup(
             Sigma.Agent.RepositoryRegistry,
             {:memory_resources, Path.join(dir, "memories")}
           ) do
        [{pid, _}] -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
        [] -> :ok
      end

      case previous do
        {:ok, value} -> Application.put_env(:sigma_session, :agent_dir, value)
        :error -> Application.delete_env(:sigma_session, :agent_dir)
      end
    end)

    %{url: start_host(0, tags[:host_mode]), settings: Path.join(dir, "settings.json")}
  end

  defp start_host(port, mode) do
    host =
      start_supervised!(
        {Gaoxy.HTTP, plug: {Host, {self(), mode}}, ip: {127, 0, 0, 1}, port: port},
        id: :memory_host
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(host, :http)
    "http://127.0.0.1:#{port}"
  end

  test "settings enable and disable shared memory without changing other preferences", ctx do
    File.write!(ctx.settings, ~s({"theme":"moonlight"}))
    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)

    assert has_element?(
             view,
             ~s(#settings-navigation a[href="/settings/memory"][aria-current="page"])
           )

    assert has_element?(view, "#memory-status", "Off")
    assert has_element?(view, ~s(#backplane-memory-url[value="http://127.0.0.1:4222"]))
    refute_received {:host, _, _}

    view
    |> form("#backplane-memory-settings", memory: %{enabled: true, base_url: ctx.url <> "/"})
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#memory-status", "5 tools available")
    assert has_element?(view, "#backplane-memory-enabled[checked]")
    assert ConfigManager.backplane_memory() == %{enabled: true, base_url: ctx.url}
    assert_receive {:host, "/memory/sigma/mcp", %{"method" => "tools/list"}}
    view |> element("#refresh-memory") |> render_click()
    render_async(view)
    assert_receive {:host, "/memory/sigma/mcp", %{"method" => "tools/list"}}
    refute_received {:host, "/memory/sigma/call/" <> _, _}

    view
    |> form("#backplane-memory-settings", memory: %{enabled: true, base_url: ctx.url <> "/mcp"})
    |> render_submit()

    assert render(view) =~ "Enter the Host Agent origin"
    assert ConfigManager.backplane_memory() == %{enabled: true, base_url: ctx.url}

    view
    |> form("#backplane-memory-settings", memory: %{enabled: false, base_url: ctx.url})
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#memory-status", "Off")
    refute ConfigManager.backplane_memory().enabled
    assert Formata.JSON.decode!(File.read!(ctx.settings))["theme"] == "moonlight"
  end

  @tag host_mode: :malformed
  test "a malformed catalog does not inject shared instructions or break a turn", ctx do
    configure(ctx, true)
    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)
    assert has_element?(view, "#memory-status", "Tools unavailable")
    agent = start_session(ctx)
    {provider, context} = prompt(agent)
    refute Enum.any?(context.tools, &(&1.name in @names))
    refute context.system_prompt =~ "Use memory::search"
    assert Enum.any?(context.tools, &(&1.name == "memories::search"))
    finish(provider)
  end

  @tag host_mode: :canonical
  test "managed children inherit the five tools and use their own durable session identity",
       ctx do
    configure(ctx, true)
    agent = start_session(ctx)
    {root, _} = prompt(agent)

    send_call(root, "spawn_agent", %{
      "task_name" => "recall",
      "message" => "Remember this",
      "fork_turns" => "none"
    })

    {root, root_context} = request()
    refute List.last(root_context.messages).is_error
    assert_receive {:request, "child_" <> _ = id, child, context}, 8_000
    assert @names -- Enum.map(context.tools, & &1.name) == []
    assert context.system_prompt =~ "Use memory::search"
    send_call(child, "memory::remember", %{"content" => "Child fact"})
    assert_receive {:request, ^id, child, context}, 8_000
    assert result(context)["sync"] == "pending"
    assert_receive {:host, "/memory/sigma/call/remember", %{"session_id" => session}}
    path = Path.join([ctx.tmp_dir, "shared.jsonl.subagents", id, "session.jsonl"])
    assert session == journal_id(path)
    refute session == header_id(ctx)
    send(child, {:reply, %{type: :text, text: "done"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})
    finish(root)
    assert_receive {:host, "/memory/sigma/mcp", %{"method" => "tools/list"}}
    refute_received {:host, "/memory/sigma/mcp", %{"method" => "tools/list"}}
  end

  test "an unconfirmed write is reported without retry or an invented success", ctx do
    configure(ctx, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)
    send_call(provider, "memory::remember", %{"content" => "unconfirmed"})
    assert_receive {:host, "/memory/sigma/call/remember", _}, 5_000
    assert_receive {:turn_error, %{message: message}}, 8_000
    assert message =~ "unknown_outcome"
    assert_receive {:agent_end, _}, 8_000
    refute_received {:host, "/memory/sigma/call/remember", _}
  end

  test "Code Mode can query shared memory through the same catalog", ctx do
    configure(ctx, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)

    {provider, context} =
      call(provider, "exec", "return await tools.memory__search({query: 'project'});")

    assert %{"status" => "completed", "value" => value} = result(context)
    assert_receive {:host, "/memory/sigma/call/search", %{"query" => "project"}}
    assert %{"is_error" => false, "content" => [%{"text" => json}]} = value

    assert %{"offline" => true, "results" => [%{"id" => "m1"}]} =
             value["details"]["structuredContent"]

    assert Formata.JSON.decode!(json) == value["details"]["structuredContent"]
    finish(provider)
  end

  test "turns pick up settings and a disabled connection cannot be called from an old catalog",
       ctx do
    agent = start_session(ctx)
    {provider, context} = prompt(agent)
    refute Enum.any?(context.tools, &(&1.name in @names))
    refute context.system_prompt =~ "Backplane Memory"
    finish(provider)
    refute_received {:host, _, _}

    configure(ctx, true)
    {provider, context} = prompt(agent)
    assert Enum.any?(context.tools, &(&1.name == "memory::remember"))
    configure(ctx, false)
    {provider, context} = call(provider, "memory::remember", %{"content" => "stale"})
    assert List.last(context.messages).is_error
    finish(provider)
    refute_received {:host, "/memory/sigma/call/remember", _}

    {provider, context} = prompt(agent)
    refute Enum.any?(context.tools, &(&1.name in @names))
    refute context.system_prompt =~ "Backplane Memory"
    finish(provider)
  end

  test "an unavailable Host Agent leaves local tools and the next turn usable", ctx do
    configure(%{ctx | url: "http://127.0.0.1:0"}, true)
    refute ConfigManager.backplane_memory().enabled
    configure(ctx, true)
    assert :ok = stop_supervised(:memory_host)
    agent = start_session(ctx)
    {provider, context} = prompt(agent)
    assert Enum.any?(context.tools, &(&1.name == "memories::search"))
    refute Enum.any?(context.tools, &(&1.name in @names))
    refute context.system_prompt =~ "Backplane Memory"
    finish(provider)
    assert ConfigManager.backplane_memory().enabled

    assert start_host(URI.new!(ctx.url).port, :canonical) == ctx.url
    {provider, context} = prompt(agent)
    assert @names -- Enum.map(context.tools, & &1.name) == []
    assert context.system_prompt =~ "Use memory::search"
    finish(provider)
  end

  test "an opted-in native session discovers only memory, retains provenance and stamps writes",
       ctx do
    configure(ctx, true)
    agent = start_session(ctx)
    {provider, context} = prompt(agent)

    names = Enum.map(context.tools, & &1.name)
    assert @names -- names == []
    assert "memories::read" in names
    refute "day__now" in names
    assert context.system_prompt =~ "Use memory::search before exploring a repository."
    assert context.system_prompt =~ "memories::add_ad_hoc_note"
    assert context.system_prompt =~ "Custom instructions"
    refute context.system_prompt =~ "A remembered fact"

    {provider, context} = call(provider, "memory::search", %{"query" => "project"})
    assert_receive {:host, "/memory/sigma/call/search", %{"query" => "project"} = args}
    assert args == %{"query" => "project"}
    assert %{"offline" => true, "source" => "local", "results" => [record]} = result(context)
    assert record["provenance"] == %{"host" => "workstation", "agent" => "codex"}
    assert record["kind"] == "fact"
    assert record["observed_at"] == "2026-12-01T00:00:00Z"
    assert record["content"] == "A remembered fact 中文"

    {provider, context} = call(provider, "memory::get", %{"id" => "m1"})
    assert %{"record" => ^record, "history" => []} = result(context)

    {provider, context} = call(provider, "memory::recent", %{"agent" => "codex", "limit" => 5})
    assert %{"results" => []} = result(context)
    assert_receive {:host, "/memory/sigma/call/recent", %{"agent" => "codex", "limit" => 5}}

    {provider, context} =
      call(provider, "memory::remember", %{"content" => "Keep this", "session_id" => "ignored"})

    assert_receive {:host, "/memory/sigma/call/remember", args}
    assert args["content"] == "Keep this"
    assert args["agent"] == "sigma"
    assert args["integration"] == "sigma"
    assert args["session_id"] == header_id(ctx)
    assert result(context)["sync"] == "pending"

    {provider, context} =
      call(provider, "memory::forget", %{"id" => "m2", "reason" => "outdated"})

    assert %{"id" => "m2", "status" => "forgotten"} = result(context)

    {provider, context} =
      call(provider, "memory::forget", %{"id" => "gone", "reason" => "outdated"})

    assert List.last(context.messages).is_error
    assert List.last(context.messages).content |> hd() |> Map.fetch!(:text) =~ "not_found"
    finish(provider)

    assert_receive {:host, "/memory/sigma/mcp", %{"method" => "initialize"}}
    assert_receive {:host, "/memory/sigma/mcp", %{"method" => "tools/list"}}
    refute_received {:host, "/memory/sigma/mcp", %{"method" => "tools/list"}}
    assert {:ok, messages} = Sigma.Session.Log.replay(Path.join(ctx.tmp_dir, "shared.jsonl"))

    assert Enum.any?(messages, fn
             %{role: :tool_result, tool_name: "memory::search", content: [%{text: json}]} ->
               Formata.JSON.decode!(json)["results"] == [record]

             _ ->
               false
           end)

    refute_received {:host, "/memory/sigma/call/remember", _}
    refute_received {:host, "/memory/sigma/call/search", _}
  end

  defp start_session(%{tmp_dir: dir}) do
    {:ok, handle} =
      Runtime.get_session(dir, "shared",
        cwd: dir,
        transcript_path: Path.join(dir, "shared.jsonl"),
        provider: Provider,
        model: %{id: "memory", provider: "memory", api: "openai-responses"},
        system_prompt: "Custom instructions",
        native_tools: true,
        native_plugins: nil,
        tools: [],
        hook_specs: [],
        options: [owner: self()]
      )

    :ok = Sigma.Agent.subscribe(handle.agent)
    handle.agent
  end

  defp configure(ctx, enabled) do
    File.write!(
      ctx.settings,
      Formata.JSON.encode!(%{"backplaneMemory" => %{"enabled" => enabled, "baseUrl" => ctx.url}})
    )
  end

  defp header_id(ctx), do: journal_id(Path.join(ctx.tmp_dir, "shared.jsonl"))

  defp journal_id(path) do
    path |> File.stream!() |> Enum.at(0) |> Formata.JSON.decode!() |> Map.fetch!("id")
  end

  defp prompt(agent) do
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "Check shared memory")
    request()
  end

  defp request do
    assert_receive {:request, "shared", provider, context}, 8_000
    {provider, context}
  end

  defp call(provider, name, arguments) do
    send_call(provider, name, arguments)
    request()
  end

  defp send_call(provider, name, arguments) do
    send(
      provider,
      {:reply,
       %{
         type: :tool_call,
         id: "call-#{System.unique_integer([:positive])}",
         name: name,
         arguments: arguments,
         input_kind: if(is_binary(arguments), do: :custom, else: :function)
       }}
    )
  end

  defp result(context) do
    assert %{role: :tool_result, content: [%{type: :text, text: json}]} =
             message = List.last(context.messages)

    refute message.is_error
    Formata.JSON.decode!(json)
  end

  defp finish(provider) do
    send(provider, {:reply, %{type: :text, text: "done"}})
    assert_receive {:agent_end, _}, 8_000
  end
end
