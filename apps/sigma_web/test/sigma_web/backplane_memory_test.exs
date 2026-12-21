defmodule Sigma.Web.BackplaneMemoryTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Sigma.Agent.{Memory, Runtime}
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

      {status, response} =
        if mode == :legacy and conn.path_info == ~w(capture v1 hooks sigma stop),
          do: {400, %{"ok" => false, "error" => "unsupported_hook"}},
          else: {status, response}

      if mode == :slow and conn.path_info == ~w(capture v1 hooks sigma session-start) do
        send(owner, {:blocked_capture, self()})

        receive do
          :release_capture -> :ok
        after
          3_000 -> :ok
        end
      end

      response =
        case {mode, args} do
          {:wrong_receipt, %{"event_id" => _}} ->
            Map.put(response, "event_id", "another-event")

          {:empty_project, %{"subject" => "repo:" <> _}} ->
            put_in(response, ["result", "results"], [])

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

    defp reply(["capture", "v1", "hooks", "sigma", _hook], %{"event_id" => id}) do
      {202, %{"ok" => true, "event_id" => id, "status" => "accepted"}}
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

    defp reply(["memory", "sigma", "call", "search"], %{"subject" => "repo:" <> repo}) do
      record =
        Map.merge(@record, %{
          "id" => "repo-1",
          "subjects" => [%{"type" => "repo", "key" => repo}],
          "content" => "Scoped repository procedure"
        })

      success(%{"results" => [@record, record], "offline" => true, "source" => "local"})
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

    defp reply(["memory", "sigma", "call", "forget"], %{"id" => id})
         when id in ["m2", "repo-1"],
         do: success(%{"id" => id, "status" => "forgotten"})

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
          {input, block} = Map.pop(block, :input_tokens, 1)
          reason = if block.type == :tool_call, do: :tool_use, else: :stop

          message = %{
            role: :assistant,
            model: "memory",
            provider: "memory",
            api: "openai-responses",
            content: [block],
            stop_reason: reason,
            usage: %{input: input, output: 1, total_tokens: input + 1},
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
    assert %{"lastWrite" => %{"status" => "unconfirmed"}} = Memory.status()["shared"]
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
    assert context.system_prompt =~ "Scoped repository procedure"
    assert context.system_prompt =~ "repo-1"
    expected = Path.basename(ctx.tmp_dir) |> String.downcase()

    assert_receive {:host, "/memory/sigma/call/search",
                    %{
                      "query" => ^expected,
                      "subject" => "repo:" <> ^expected,
                      "limit" => 5,
                      "token_budget" => 2000
                    }}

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

    assert %{"lastRead" => %{"status" => "gateway"}, "lastWrite" => %{"status" => "pending"}} =
             Memory.status()["shared"]

    {provider, context} =
      call(provider, "memory::forget", %{"id" => "m2", "reason" => "outdated"})

    assert %{"id" => "m2", "status" => "forgotten"} = result(context)
    assert get_in(Memory.status(), ["shared", "lastWrite", "status"]) == "acknowledged"

    {provider, context} =
      call(provider, "memory::forget", %{"id" => "gone", "reason" => "outdated"})

    assert List.last(context.messages).is_error
    assert List.last(context.messages).content |> hd() |> Map.fetch!(:text) =~ "not_found"
    finish(provider)
    assert get_in(Memory.status(), ["shared", "lastWrite", "status"]) == "failed"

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

  test "capture follows committed prompts and tools, never history reads", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, true, true)
    agent = start_session(ctx)
    refute_received {:host, "/capture/" <> _, _}
    {:accepted, turn} = Sigma.Agent.prompt(agent, "Capture 中文")
    {provider, _} = request()
    session = header_id(ctx)
    start = capture!("session-start", session)
    assert start["payload"] == %{}
    assert start["cwd"] == ctx.tmp_dir
    first = capture!("user-prompt-submit", session)
    assert first["payload"]["content"] == "Capture 中文"
    assert first["payload"]["message_id"] == turn.message_id
    {provider, context} = call(provider, "memory::get", %{"id" => "m1"})
    tool = capture!("post-tool-use", session)
    assert tool["payload"]["tool_name"] == "memory::get"
    assert tool["payload"]["tool_call_id"] =~ turn.turn_id
    assert tool["payload"]["tool_call_id"] =~ List.last(context.messages).tool_call_id
    assert tool["payload"]["is_error"] == false
    assert Formata.JSON.decode!(tool["payload"]["result"]) == result(context)
    finish(provider)
    first_stop = capture!("stop", session)
    assert first_stop["payload"] == %{"turn_id" => turn.turn_id}
    {provider, _} = prompt(agent)
    next = capture!("user-prompt-submit", session)
    refute next["payload"]["message_id"] == first["payload"]["message_id"]
    {provider, _} = call(provider, "memory::forget", %{"id" => "gone"})
    failed = capture!("post-tool-use", session)
    assert failed["payload"]["is_error"]
    assert failed["payload"]["result"] =~ "not_found"
    finish(provider)
    next_stop = capture!("stop", session)
    refute next_stop["payload"]["turn_id"] == turn.turn_id
    refute_received {:host, "/capture/" <> _, _}
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    closed = capture!("session-end", session)
    assert closed["payload"] == %{"reason" => "normal"}
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    path = Path.join(ctx.tmp_dir, "shared.jsonl")
    assert {:ok, _} = Sigma.Session.Log.replay(path)
    assert {:ok, _} = Sigma.Session.Log.snapshot(path)
    events = [start, first, tool, first_stop, next, failed, next_stop, closed]
    assert length(Enum.uniq_by(events, & &1["event_id"])) == 8
    refute_receive {:host, "/capture/" <> _, _}, 100
    # The first search is the only project lookup for this lifetime.
    assert_received {:host, "/memory/sigma/call/search", %{"subject" => "repo:" <> _}}
    refute_received {:host, "/memory/sigma/call/search", _}

    :ok =
      DynamicSupervisor.terminate_child(
        Sigma.Agent.DynamicSupervisor,
        Runtime.lookup(ctx.tmp_dir, :supervisor)
      )

    reopened = start_session(ctx)
    refute_receive {:host, "/capture/" <> _, _}, 50
    {provider, _} = prompt(reopened)
    later_start = capture!("session-start", session)
    refute later_start["event_id"] == start["event_id"]
    assert capture!("user-prompt-submit", session)["payload"]["content"] == "Check shared memory"
    finish(provider)
    capture!("stop", session)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(reopened)
    refute capture!("session-end", session)["event_id"] == closed["event_id"]
    refute_received {:host, "/capture/" <> _, _}
  end

  test "stopping during an active provider turn never reports a normal session end", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    agent = start_session(ctx)
    {_provider, _} = prompt(agent)
    session = header_id(ctx)
    capture!("session-start", session)
    capture!("user-prompt-submit", session)

    supervisor = Runtime.lookup(ctx.tmp_dir, :supervisor)
    assert :ok = DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, supervisor)
    refute_receive {:host, "/capture/" <> _, _}, 250
  end

  test "hook continuations get distinct stops without generating user prompts", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)

    hooks =
      for event <- [:stop, :subagent_stop] do
        %Sigma.Coding.Hooks.Spec{
          event: event,
          matcher: :any,
          handler: %Sigma.Coding.Hooks.Spec.Command{
            cmd: ~S"""
            if grep -q '"stop_hook_active":false'; then
              printf '%s' '{"decision":"block","reason":"continue this check"}'
            fi
            """,
            timeout_ms: 1_000
          },
          origin: {:user, ctx.tmp_dir},
          trusted?: true,
          dialect: :codex
        }
      end

    agent = start_session(Map.put(ctx, :hook_specs, hooks))
    {:accepted, turn} = Sigma.Agent.prompt(agent, "Delegate")
    {root, _} = request()
    parent = header_id(ctx)

    {root, _} =
      call(root, "spawn_agent", %{
        "task_name" => "continue",
        "message" => "Review",
        "fork_turns" => "none"
      })

    assert_receive {:request, "child_" <> _ = id, child, _}, 8_000
    journal = child_journal(ctx, id)
    send(child, {:reply, %{type: :text, text: "initial child answer"}})
    assert_receive {:request, ^id, child, _}, 8_000
    send(child, {:reply, %{type: :text, text: "final child answer"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})
    send(root, {:reply, %{type: :text, text: "initial root answer"}})
    {root, _} = request()
    finish(root)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)

    for {session, hook, payload} <- [
          {parent, "stop", %{"turn_id" => turn.turn_id}},
          {journal, "subagent-stop", %{"child_session_id" => id, "parent_session_id" => parent}}
        ] do
      assert_receive {:host, "/capture/v1/hooks/sigma/session-end", %{"session_id" => ^session}},
                     3_000

      path = "/capture/v1/hooks/sigma/" <> hook

      ids =
        for _ <- 1..2 do
          assert_receive {:host, ^path,
                          %{
                            "session_id" => ^session,
                            "payload" => ^payload,
                            "event_id" => event_id
                          }}

          event_id
        end

      assert length(Enum.uniq(ids)) == 2
      refute_received {:host, ^path, _}
    end

    for text <- ["Delegate", "Review"] do
      assert_receive {:host, "/capture/v1/hooks/sigma/user-prompt-submit",
                      %{"payload" => %{"content" => ^text}}}
    end

    refute_received {:host, "/capture/v1/hooks/sigma/user-prompt-submit", _}
    refute_received {:request, _, _, _}
  end

  test "root and child capture only the submitted text before prompt hooks add context", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)

    hook = %Sigma.Coding.Hooks.Spec{
      event: :user_prompt_submit,
      matcher: :any,
      handler: %Sigma.Coding.Hooks.Spec.Command{
        cmd:
          ~S(printf '%s' '{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"extra hook context"}}'),
        timeout_ms: 1_000
      },
      origin: {:user, ctx.tmp_dir},
      trusted?: true,
      dialect: :codex
    }

    agent = start_session(Map.put(ctx, :hook_specs, [hook]))
    {root, context} = prompt(agent)
    assert inspect(context.messages) =~ "extra hook context"
    parent = header_id(ctx)

    {root, _} =
      call(root, "spawn_agent", %{
        "task_name" => "check",
        "message" => "Review the change",
        "fork_turns" => "none"
      })

    assert_receive {:request, "child_" <> _ = id, child, context}, 8_000
    assert inspect(context.messages) =~ "extra hook context"
    journal = child_journal(ctx, id)
    send(child, {:reply, %{type: :text, text: "Reviewed"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})
    finish(root)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)

    for {session, text} <- [{parent, "Check shared memory"}, {journal, "Review the change"}] do
      assert_receive {:host, "/capture/v1/hooks/sigma/session-end", %{"session_id" => ^session}},
                     3_000

      assert_received {:host, "/capture/v1/hooks/sigma/user-prompt-submit",
                       %{"session_id" => ^session, "payload" => payload}}

      assert payload["content"] == text
    end

    refute_received {:host, "/capture/v1/hooks/sigma/user-prompt-submit", _}
  end

  test "manual compaction reports an attempt and only reports a committed summary", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)
    session = header_id(ctx)
    capture!("session-start", session)
    capture!("user-prompt-submit", session)
    finish(provider)
    capture!("stop", session)

    assert :ok = Sigma.Agent.begin_session_operation(agent)

    compact = fn text ->
      task = Task.async(fn -> Sigma.Agent.compact(agent) end)
      {provider, _} = request()
      pre = capture!("pre-compact", session)
      assert pre["payload"] == %{"trigger" => "manual"}
      send(provider, {:reply, %{type: :text, text: text}})
      {pre["event_id"], Task.await(task, 8_000)}
    end

    assert {first_id, {:error, :empty_summary}} = compact.("")
    refute_received {:host, "/capture/v1/hooks/sigma/post-compact", _}
    assert {second_id, {:ok, _}} = compact.("Committed summary")
    refute first_id == second_id
    assert capture!("post-compact", session)["payload"] == %{"trigger" => "manual"}
    assert :ok = Sigma.Agent.end_session_operation(agent)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    capture!("session-end", session)
    refute_received {:host, "/capture/" <> _, _}
  end

  test "automatic compaction captures only the trigger and preserves turn completion", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)
    session = header_id(ctx)
    capture!("session-start", session)
    capture!("user-prompt-submit", session)
    send(provider, {:reply, %{type: :text, text: "done", input_tokens: 1_000_000}})
    capture!("stop", session)
    {summary, _} = request()
    assert capture!("pre-compact", session)["payload"] == %{"trigger" => "auto"}
    send(summary, {:reply, %{type: :text, text: "Condensed history"}})
    assert_receive {:agent_end, _}, 8_000
    assert capture!("post-compact", session)["payload"] == %{"trigger" => "auto"}
    refute_received {:request, _, _, _}
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    capture!("session-end", session)
    refute_received {:host, "/capture/" <> _, _}
  end

  @tag host_mode: :legacy
  test "a host rejecting stop cannot restart a turn or prevent confirmed session end", ctx do
    before = Memory.status()["capture"]
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)
    session = header_id(ctx)
    capture!("session-start", session)
    capture!("user-prompt-submit", session)
    finish(provider)
    capture!("stop", session)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    capture!("session-end", session)
    refute_receive {:host, "/capture/" <> _, _}, 100
    refute_received {:request, _, _, _}
    status = Memory.status()["capture"]
    assert status["failed"] == before["failed"] + 1
    assert status["accepted"] == before["accepted"] + 3
    assert status["last_error"] == "unconfirmed_http_400"
  end

  test "local summary, usage and generation can be controlled independently", ctx do
    root = Path.join(ctx.tmp_dir, "memories")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "memory_summary.md"), "Injected summary 中文")
    agent = start_session(ctx)
    {provider, context} = prompt(agent)
    assert context.system_prompt =~ "Injected summary 中文"
    assert context.system_prompt =~ "<oai-mem-citation>"
    assert context.system_prompt =~ "historical data"
    refute context.system_prompt =~ "Backplane Memory"
    finish(provider)
    refute_received {:host, _, _}
    assert :ok = Memory.reset(true)
    {provider, context} = prompt(agent)
    refute context.system_prompt =~ "Injected summary 中文"
    finish(provider)
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    {provider, context} = prompt(agent)
    refute Enum.any?(context.tools, &String.starts_with?(&1.name, ["memory::", "memories::"]))
    refute context.system_prompt =~ "Memory references"
    refute_received {:host, "/memory/" <> _, _}
    session = header_id(ctx)
    capture!("session-start", session)
    capture!("user-prompt-submit", session)
    finish(provider)
    capture!("stop", session)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    capture!("session-end", session)
  end

  test "settings show observed shared results for the selected origin only", ctx do
    configure(ctx, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)
    {provider, _} = call(provider, "memory::remember", %{"content" => "Test note"})
    finish(provider)

    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)
    assert has_element?(view, "[data-memory-shared=lastRead]", "Offline · local cache")
    assert has_element?(view, "[data-memory-shared=lastWrite]", "Sync pending")
    assert has_element?(view, "[data-memory-shared=lastWrite] time[datetime]")
    refute render(view) =~ "Test note"

    configure(%{ctx | url: "http://127.0.0.1:1"}, false)
    view |> element("#refresh-memory-status") |> render_click()
    render_async(view)
    assert has_element?(view, "[data-memory-shared=lastRead]", "No result yet")
    assert has_element?(view, "[data-memory-shared=lastWrite]", "No result yet")
  end

  test "forgetting a recalled record refreshes the next turn without rewriting history", ctx do
    configure(ctx, true)
    agent = start_session(ctx)
    {provider, context} = prompt(agent)
    assert context.system_prompt =~ "Scoped repository procedure"
    assert_received {:host, "/memory/sigma/call/search", %{"subject" => "repo:" <> _}}

    {provider, context} =
      call(provider, "memory::forget", %{"id" => "repo-1", "reason" => "outdated"})

    assert %{"id" => "repo-1", "status" => "forgotten"} = result(context)
    finish(provider)

    assert :ok = stop_supervised(:memory_host)
    assert start_host(URI.new!(ctx.url).port, :empty_project) == ctx.url
    {provider, context} = prompt(agent)
    refute context.system_prompt =~ "Scoped repository procedure"
    assert_received {:host, "/memory/sigma/call/search", %{"subject" => "repo:" <> _}}

    assert Enum.any?(
             context.messages,
             &(&1.role == :tool_result and &1.tool_name == "memory::forget")
           )

    finish(provider)

    {provider, context} = prompt(agent)
    refute context.system_prompt =~ "Scoped repository procedure"
    refute_received {:host, "/memory/sigma/call/search", _}
    finish(provider)
  end

  test "summary injection limits UTF-8 bytes independently of the settings preview", ctx do
    root = Path.join(ctx.tmp_dir, "memories")
    File.mkdir_p!(root)
    text = String.duplicate("a", 9_999) <> "中文 visible only in preview"
    File.write!(Path.join(root, "memory_summary.md"), text)
    agent = start_session(ctx)
    {provider, context} = prompt(agent)
    assert context.system_prompt =~ String.duplicate("a", 9_999)
    refute context.system_prompt =~ "visible only in preview"
    assert String.valid?(context.system_prompt)
    assert {:ok, ^text} = Memory.read()
    finish(provider)
  end

  test "session modes apply on the next turn without enabling global generation", ctx do
    configure(ctx, true)
    agent = start_session(ctx, nil)
    path = Path.join(ctx.tmp_dir, "shared.jsonl")
    assert :ok = Memory.set_mode(path, "read_only")
    {provider, context} = prompt(agent)
    names = Enum.map(context.tools, & &1.name)
    assert "memories::read" in names
    assert "memory::search" in names
    refute "memory::forget" in names
    refute "memory::remember" in names
    refute "memories::add_ad_hoc_note" in names
    assert context.system_prompt =~ "Memory is read-only"
    refute context.system_prompt =~ "memory::remember"
    refute context.system_prompt =~ "Save durable memory"
    finish(provider)
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, true, true)
    assert :ok = Memory.set_mode(path, "disabled")
    {provider, context} = prompt(agent)
    refute Enum.any?(context.tools, &String.starts_with?(&1.name, ["memory::", "memories::"]))
    refute context.system_prompt =~ "Scoped repository procedure"
    refute context.system_prompt =~ "Memory references"
    finish(provider)
    assert :ok = Memory.set_mode(path, "read_only")
    {provider, _} = prompt(agent)
    finish(provider)
    refute_received {:host, "/capture/" <> _, _}
  end

  test "only the shared record fetched in the turn is verified live and on replay", ctx do
    configure(ctx, true)
    agent = start_session(ctx)
    {provider, context} = prompt(agent)
    assert context.system_prompt =~ "repo-1"
    assert context.system_prompt =~ "memory:RECORD_ID|note=["

    {provider, context} = call(provider, "memory::get", %{"id" => "m1"})
    assert %{"record" => %{"id" => "m1"}} = result(context)
    call_id = List.last(context.messages).tool_call_id

    answer = """
    Saved decision.
    <oai-mem-citation>
    <citation_entries>
    memory:m1|note=[fetched record]
    memory:repo-1|note=[summary only]
    </citation_entries>
    </oai-mem-citation>
    """

    send(provider, {:reply, %{type: :text, text: answer}})
    assert_receive {:agent_end, _}, 8_000
    messages = Sigma.Agent.messages(agent)

    live =
      Sigma.Agent.ProtocolEventMapper.public_message(List.last(messages), ["memory.v1"], messages)

    assert [%{"recordId" => "m1", "agent" => "codex", "toolCallId" => ^call_id}] =
             live["memoryCitations"]

    assert live["displayText"] == "Saved decision."
    assert live["unresolvedMemoryCitations"] == 1
    assert live["unresolvedMemoryCitationReasons"] == %{"shared_record_not_observed" => 1}

    assert :ok = stop_supervised(:memory_host)
    assert {:ok, replay} = Sigma.Session.Log.replay(Path.join(ctx.tmp_dir, "shared.jsonl"))
    assert [%{text: ^answer}] = List.last(replay).content

    assert Sigma.Agent.ProtocolEventMapper.public_message(
             List.last(replay),
             ["memory.v1"],
             replay
           ) == live
  end

  test "a bounded local read can be cited live and after journal replay", ctx do
    root = Path.join(ctx.tmp_dir, "memories")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "MEMORY.md"), "before\r\nproof\r\nafter\r\n")
    agent = start_session(ctx)

    assert {:ok, subscription} =
             Sigma.Agent.ProtocolSubscription.attach(agent, "shared", self(),
               capabilities: ["memory.v1"]
             )

    {provider, _} = prompt(agent)

    {provider, context} =
      call(provider, "memories::read", %{
        "path" => "MEMORY.md",
        "line_offset" => 2,
        "max_lines" => 1
      })

    assert %{"truncated" => true, "content" => "proof\r\n"} = result(context)

    answer =
      "Based on the saved note.\n<oai-mem-citation>\n<citation_entries>\nMEMORY.md:2|note=[proof]\nMEMORY.md:3|note=[unseen]\n</citation_entries>\n</oai-mem-citation>"

    send(provider, {:reply, %{type: :text, text: answer}})
    assert_receive {:agent_end, _}, 8_000

    assert_receive {:sigma_protocol, ^subscription,
                    %{
                      type: "message.completed",
                      payload: %{"message" => %{"memoryCitations" => citations} = message}
                    }},
                   3_000

    assert [%{"path" => "MEMORY.md", "startLine" => 2, "endLine" => 2}] = citations
    assert message["displayText"] == "Based on the saved note."
    assert message["unresolvedMemoryCitations"] == 1
    assert message["unresolvedMemoryCitationReasons"] == %{"lines_not_observed" => 1}
    assert :ok = Sigma.Agent.ProtocolSubscription.detach(subscription, self())

    assert {:ok, messages} = Sigma.Session.Log.replay(Path.join(ctx.tmp_dir, "shared.jsonl"))
    File.rm!(Path.join(root, "MEMORY.md"))

    replay =
      Sigma.Agent.ProtocolEventMapper.public_message(List.last(messages), ["memory.v1"], messages)

    assert replay["memoryCitations"] == citations
    assert replay["unresolvedMemoryCitations"] == 1
    assert replay["unresolvedMemoryCitationReasons"] == message["unresolvedMemoryCitationReasons"]
    assert [%{text: ^answer}] = List.last(messages).content
  end

  test "a retained child picks up the root memory mode on its next run", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, true, true)
    agent = start_session(ctx)
    path = Path.join(ctx.tmp_dir, "shared.jsonl")
    assert :ok = Memory.set_mode(path, "read_only")
    {root, _} = prompt(agent)

    {root, _} =
      call(root, "spawn_agent", %{
        "task_name" => "review",
        "message" => "Check context",
        "fork_turns" => "none"
      })

    assert_receive {:request, "child_" <> _ = id, child, context}, 8_000
    names = Enum.map(context.tools, & &1.name)
    assert "memories::read" in names
    assert "memory::get" in names
    refute "memories::add_ad_hoc_note" in names
    refute "memory::remember" in names
    refute "memory::forget" in names
    assert context.system_prompt =~ "Scoped repository procedure"
    send(child, {:reply, %{type: :text, text: "reviewed"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})
    finish(root)

    assert :ok = Memory.set_mode(path, "disabled")
    {root, _} = prompt(agent)

    {root, next} =
      call(root, "followup_task", %{"target" => "/root/review", "message" => "Check again"})

    refute List.last(next.messages).is_error
    assert_receive {:request, ^id, child, context}, 8_000
    refute Enum.any?(context.tools, &String.starts_with?(&1.name, ["memory::", "memories::"]))
    refute context.system_prompt =~ "Scoped repository procedure"
    refute context.system_prompt =~ "Memory references"
    send(child, {:reply, %{type: :text, text: "reviewed again"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})
    finish(root)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    refute_received {:host, "/capture/" <> _, _}
  end

  @tag host_mode: :wrong_receipt
  test "an ambiguous receipt never retries or prevents the turn", ctx do
    before = Memory.status()["capture"]
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)
    session = header_id(ctx)
    capture!("session-start", session)
    capture!("user-prompt-submit", session)
    finish(provider)
    capture!("stop", session)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    capture!("session-end", session)
    refute_receive {:host, "/capture/" <> _, _}, 100
    status = Memory.status()["capture"]
    assert status["failed"] == before["failed"] + 4
    assert status["pending"] == 0
    assert status["last_error"] == "unconfirmed_http_202"
  end

  @tag host_mode: :slow
  test "a blocked capture times out independently and expires queued events", ctx do
    before = Memory.status()["capture"]
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    agent = start_session(ctx)
    {provider, _} = prompt(agent)
    capture!("session-start", header_id(ctx))
    assert_receive {:blocked_capture, host}
    assert :ok = ConfigManager.configure_backplane_memory(false, ctx.url)
    finish(provider)
    assert Memory.status()["capture"]["pending"] == 2
    refute_receive {:host, "/capture/" <> _, _}, 2_100
    send(host, :release_capture)
    after_timeout = Memory.status()["capture"]
    assert after_timeout["pending"] == 0
    assert after_timeout["failed"] == before["failed"] + 1
    assert after_timeout["dropped"] == before["dropped"] + 1
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)
    refute_received {:host, "/capture/" <> _, _}
  end

  test "child capture uses its own journal and omits forked root history", ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, true, true)
    agent = start_session(ctx)
    {root, _} = prompt(agent)
    parent = header_id(ctx)
    capture!("session-start", parent)
    capture!("user-prompt-submit", parent)
    {root, previous} = call(root, "memory::get", %{"id" => "m1"})
    previous_result = List.last(previous.messages)
    previous_capture = capture!("post-tool-use", parent)
    assert previous_capture["payload"]["tool_name"] == "memory::get"

    send_call(root, "spawn_agent", %{
      "task_name" => "recall",
      "message" => "Inspect prior decisions",
      "fork_turns" => "all"
    })

    {root, context} = request()
    refute List.last(context.messages).is_error
    assert_receive {:request, "child_" <> _ = id, child, context}, 8_000
    assert context.system_prompt =~ "Scoped repository procedure"

    assert Enum.any?(context.messages, fn message ->
             message.role == :tool_result and message.tool_call_id == previous_result.tool_call_id and
               message.content == previous_result.content
           end)

    session = child_journal(ctx, id)
    refute session == parent

    assert_receive {:host, "/capture/v1/hooks/sigma/session-start", %{"session_id" => ^session}},
                   3_000

    relation = %{"child_session_id" => id, "parent_session_id" => parent}

    assert_receive {:host, "/capture/v1/hooks/sigma/subagent-start",
                    %{"session_id" => ^session, "payload" => ^relation}},
                   3_000

    assert_receive {:host, "/capture/v1/hooks/sigma/user-prompt-submit",
                    %{"session_id" => ^session, "payload" => payload}},
                   3_000

    assert payload["content"] =~ "Inspect prior decisions"
    refute payload["content"] =~ "Check shared memory"
    refute_received {:host, "/capture/v1/hooks/sigma/post-tool-use", %{"session_id" => ^session}}
    send_call(child, "memory::get", %{"id" => "m1"})
    assert_receive {:request, ^id, child, _}, 8_000

    assert_receive {:host, "/capture/v1/hooks/sigma/post-tool-use",
                    %{"session_id" => ^session, "payload" => %{"tool_name" => "memory::get"}}},
                   3_000

    send(child, {:reply, %{type: :text, text: "done"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})

    assert_receive {:host, "/capture/v1/hooks/sigma/subagent-stop",
                    %{"session_id" => ^session, "payload" => ^relation}},
                   3_000

    finish(root)
    assert_receive {:host, "/capture/v1/hooks/sigma/stop", %{"session_id" => ^parent}}, 3_000
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)

    for journal <- [parent, session] do
      assert_receive {:host, "/capture/v1/hooks/sigma/session-end", %{"session_id" => ^journal}},
                     3_000
    end

    refute_received {:host, "/capture/v1/hooks/sigma/user-prompt-submit", _}
    refute_received {:host, "/capture/v1/hooks/sigma/post-tool-use", %{"session_id" => ^session}}
    refute_received {:host, "/capture/v1/hooks/sigma/session-start", _}
    refute_received {:host, "/capture/v1/hooks/sigma/session-end", _}
  end

  test "nested children use the immediate parent journal and never submit result notifications",
       ctx do
    assert :ok = ConfigManager.configure_backplane_memory(true, ctx.url, false, true)
    agent = start_session(ctx)
    {root, _} = prompt(agent)

    {root, _} =
      call(root, "spawn_agent", %{
        "task_name" => "parent",
        "message" => "Delegate a detail",
        "fork_turns" => "none"
      })

    assert_receive {:request, "child_" <> _ = id, child, _}, 8_000

    send_call(child, "spawn_agent", %{
      "task_name" => "nested",
      "message" => "Check the detail",
      "fork_turns" => "none"
    })

    assert_receive {:request, ^id, child, _}, 8_000
    assert_receive {:request, "child_" <> _ = nested_id, nested, _}, 8_000
    parent = child_journal(ctx, id)
    journal = child_journal(ctx, nested_id)
    refute parent == header_id(ctx)
    relation = %{"child_session_id" => nested_id, "parent_session_id" => parent}

    assert_receive {:host, "/capture/v1/hooks/sigma/subagent-start",
                    %{"session_id" => ^journal, "payload" => ^relation}},
                   3_000

    send(nested, {:reply, %{type: :text, text: "Checked"}})
    send_call(child, "wait_agent", %{"timeout_ms" => 10_000})
    assert_receive {:request, ^id, child, context}, 12_000

    assert Enum.any?(
             context.messages,
             &match?(%{metadata: %{collaboration: %{kind: :result}}}, &1)
           )

    assert_receive {:host, "/capture/v1/hooks/sigma/subagent-stop",
                    %{"session_id" => ^journal, "payload" => ^relation}},
                   3_000

    send(child, {:reply, %{type: :text, text: "Reviewed"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})
    finish(root)

    assert_receive {:host, "/capture/v1/hooks/sigma/subagent-stop",
                    %{"session_id" => ^parent, "event_id" => first_stop}},
                   3_000

    {root, _} = prompt(agent)
    {root, _} = call(root, "followup_task", %{"target" => "/root/parent", "message" => "Recheck"})
    assert_receive {:request, ^id, child, _}, 8_000
    send(child, {:reply, %{type: :text, text: "Rechecked"}})
    {root, _} = call(root, "wait_agent", %{"timeout_ms" => 10_000})
    finish(root)
    assert {:ok, %{status: :confirmed}} = Sigma.Agent.retire_host(agent)

    assert_receive {:host, "/capture/v1/hooks/sigma/subagent-stop",
                    %{"session_id" => ^parent, "event_id" => second_stop}},
                   3_000

    refute first_stop == second_stop

    for session <- [parent, journal, header_id(ctx)] do
      assert_receive {:host, "/capture/v1/hooks/sigma/session-end", %{"session_id" => ^session}},
                     3_000
    end

    assert_receive {:host, "/capture/v1/hooks/sigma/subagent-start", %{"session_id" => ^parent}}
    refute_received {:host, "/capture/v1/hooks/sigma/subagent-start", _}

    for text <- ["Delegate a detail", "Recheck"] do
      assert_receive {:host, "/capture/v1/hooks/sigma/user-prompt-submit",
                      %{"session_id" => ^parent, "payload" => %{"content" => ^text}}}
    end

    refute_received {:host, "/capture/v1/hooks/sigma/user-prompt-submit",
                     %{"session_id" => ^parent}}
  end

  defp child_journal(ctx, id),
    do: journal_id(Path.join([ctx.tmp_dir, "shared.jsonl.subagents", id, "session.jsonl"]))

  defp capture!(name, session) do
    path = "/capture/v1/hooks/sigma/" <> name
    assert_receive {:host, "/capture/" <> _ = actual, body}, 3_000
    assert actual == path
    assert body["session_id"] == session
    assert body["schema_version"] == "1.0"
    assert body["agent_id"] == "sigma"
    assert {:ok, _, 0} = DateTime.from_iso8601(body["timestamp"])
    assert body["event_id"] =~ ~r/^[0-9a-f-]{36}$/
    body
  end

  defp start_session(%{tmp_dir: dir} = ctx, system_prompt \\ "Custom instructions") do
    {:ok, handle} =
      Runtime.get_session(dir, "shared",
        cwd: dir,
        transcript_path: Path.join(dir, "shared.jsonl"),
        provider: Provider,
        model: %{id: "memory", provider: "memory", api: "openai-responses"},
        system_prompt: system_prompt,
        native_tools: true,
        native_plugins: nil,
        tools: [],
        hook_specs: Map.get(ctx, :hook_specs, []),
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
