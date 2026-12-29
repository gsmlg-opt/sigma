defmodule Sigma.Agent.BackplaneHostedProductionTest do
  use ExUnit.Case, async: false

  alias Sigma.Agent.{Runtime, Subagents}
  alias Sigma.Agent.Backplane.{HostedTools, LifetimeEvidence, ProviderIsolation, Store}
  alias Sigma.Ai.Providers.{Anthropic, OpenAIResponses}
  alias Sigma.Session.{Log, Writer}

  @moduletag :tmp_dir
  @model %{id: "hosted-model", provider: "hosted-provider", api: "openai-responses"}
  @enabled %{supported: true, enabled: true, mode: :cached}

  @tag :provider_loss
  test "a cold host continues a fenced Provider request once without replaying it", %{
    tmp_dir: dir
  } do
    if :os.type() == {:unix, :linux} do
      with_server(
        fn base_url, server ->
          source = crash_provider!(dir, base_url, server)
          path = transcript_path(dir)
          original = runtime_record(path, source)
          original_transcript = File.read!(path)
          assert {:ok, log} = Log.snapshot(path)
          assert Enum.any?(log.messages, &(&1.role == :user))

          handle =
            session!(dir, base_url,
              native_plugins: nil,
              messages: log.messages,
              context_messages: log.context_messages
            )

          refute_receive {:hosted_http, ^server, _, _, _}, 100
          assert File.read!(path) == original_transcript
          assert runtime_record(path, source) == original

          assert {:error, %{class: :resource_conflict}} =
                   ProviderIsolation.acquire(path <> ".runtime")

          assert {:accepted, %{turn_id: target}} =
                   Sigma.Agent.prompt(handle.agent, "Only the fresh instruction")

          wire = request!(server, 2) |> Formata.JSON.encode!()
          assert wire =~ "Only the fresh instruction"
          assert wire =~ "Provider request has an unknown outcome"
          refute wire =~ "Original unanswered request"
          finished!(handle.agent)

          refute target == source
          assert {:ok, _} = Writer.flush(handle.writer)
          assert runtime_record(path, source) == original
          assert String.starts_with?(File.read!(path), original_transcript)
          {:ok, store} = Store.open(path: path <> ".runtime")

          assert {:ok, %{run: %{state: :running}, revision: revision, incarnation: incarnation}} =
                   Store.load(store, source)

          assert {:error, %{class: :resource_conflict}} =
                   Store.fence(store, source, revision, incarnation, incarnation + 1)

          assert {:ok,
                  %{
                    "mode" => "isolated_provider_loss",
                    "target" => %{"run_id" => ^target},
                    "historical_outcome" => %{"certainty" => "unknown"}
                  }} =
                   LifetimeEvidence.read_continuation(path, %{
                     thread_id: log.session_id,
                     run_id: source,
                     incarnation: 1
                   })

          assert {:already_admitted, %{turn_id: ^target}} =
                   Sigma.Agent.prompt(handle.agent, "Only the fresh instruction",
                     continuation_source: source
                   )

          supervisor = Runtime.lookup(dir, "hosted", :supervisor)

          assert :ok =
                   DynamicSupervisor.terminate_child(Runtime.lookup(dir, :sessions), supervisor)

          assert {:ok, reopened_log} = Log.snapshot(path)

          reopened =
            session!(dir, base_url,
              native_plugins: nil,
              messages: reopened_log.messages,
              context_messages: reopened_log.context_messages
            )

          refute reopened.agent == handle.agent
          assert runtime_record(path, source) == original
          refute_receive {:hosted_http, ^server, _, _, _}, 100

          assert {:accepted, %{turn_id: later}} =
                   Sigma.Agent.prompt(reopened.agent, "Continue ordinary work")

          refute later in [source, target]
          wire = request!(server, 3) |> Formata.JSON.encode!()
          assert wire =~ "Continue ordinary work"
          refute wire =~ "Original unanswered request"
          finished!(reopened.agent)
          assert runtime_record(path, source) == original
        end,
        fn
          1, _ -> :pause
          index, _ -> response_frames(index)
        end
      )
    end
  end

  @tag :provider_loss
  test "a crashed scope with configured effects retains its unresolved source", %{tmp_dir: dir} do
    if :os.type() == {:unix, :linux} do
      with_server(
        fn base_url, server ->
          source = crash_provider!(dir, base_url, server, "hook")
          path = transcript_path(dir)
          original = runtime_record(path, source)

          assert {:error, reason} =
                   Runtime.get_session(dir, "hosted",
                     cwd: dir,
                     transcript_path: path,
                     native_tools: true,
                     native_plugins: nil,
                     hook_specs: [],
                     provider: OpenAIResponses,
                     model: @model,
                     options: provider_options(base_url)
                   )

          assert inspect(reason) =~ "root recovery requires all host retirement receipts"
          assert runtime_record(path, source) == original
          refute_receive {:hosted_http, ^server, _, _, _}, 100
        end,
        fn _, _ -> :pause end
      )
    end
  end

  setup %{tmp_dir: dir} do
    on_exit(fn ->
      case Runtime.lookup(dir, :supervisor) do
        nil -> :ok
        pid -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
      end
    end)

    :ok
  end

  test "an unrecognized Responses endpoint gets JSON tools without Code Mode",
       %{tmp_dir: dir} do
    with_server(fn base_url, server ->
      handle = session!(dir, base_url, model: @model)
      assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Find a source")
      tools = request!(server, 1) |> local_declarations()

      assert Enum.all?(tools, &(&1["type"] == "function"))
      assert Enum.any?(tools, &(&1["name"] == "exec_command"))
      assert Enum.any?(tools, &(&1["name"] == "write_stdin"))
      refute Enum.any?(tools, &(&1["name"] in ["apply_patch", "exec", "wait"]))
      finished!(handle.agent)
    end)
  end

  test "a real Sigma session consumes Anthropic hosted search and switches provider in both directions",
       %{tmp_dir: dir} do
    with_server(
      fn base_url, server ->
        handle = session!(dir, base_url, native_plugins: nil)
        assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Use Responses search")
        request!(server, 1)
        finished!(handle.agent)
        log_before = File.read!(transcript_path(dir))

        anthropic = %{
          id: "claude-fixture",
          provider: "anthropic-fixture",
          api: "anthropic-messages"
        }

        options = [
          base_url: base_url,
          api_key: "fixture",
          hosted_web_search: %{
            supported: true,
            enabled: true,
            mode: :live,
            anthropic_version: "web_search_20250305"
          }
        ]

        assert {:ok, _} =
                 Runtime.change_model(
                   dir,
                   "hosted",
                   anthropic.provider,
                   anthropic.id,
                   Anthropic,
                   anthropic,
                   options
                 )

        assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Use Anthropic search")
        assert_receive {:hosted_http, ^server, 2, "/v1/messages", request}, 8_000
        assert Enum.any?(request["tools"], &(&1["type"] == "web_search_20250305"))
        history = Formata.JSON.encode!(request["messages"])
        assert history =~ "Historical provider-hosted web search evidence"
        assert history =~ "openai_responses"
        assert history =~ "Original provider hosted-provider, model hosted-model"
        assert history =~ "https://example.com/source"
        refute history =~ "opaque-persisted-reasoning"

        events = finished!(handle.agent)

        assert Enum.any?(
                 events,
                 &match?({:provider_hosted_event, "web_search", %{"status" => "completed"}}, &1)
               )

        assert {:ok, _} = Writer.flush(handle.writer)
        assert String.starts_with?(File.read!(transcript_path(dir)), log_before)

        assert Enum.any?(journal_messages(dir), fn message ->
                 match?(
                   %{
                     "searches" => [%{"source_protocol" => "anthropic", "status" => "completed"}],
                     "citations" => [%{"citation" => %{"url" => "https://elixir-lang.org/"}}]
                   },
                   get_in(message, ["metadata", "provider_hosted_search"])
                 )
               end)

        assert {:ok, _} =
                 Runtime.change_model(
                   dir,
                   "hosted",
                   @model.provider,
                   @model.id,
                   OpenAIResponses,
                   @model,
                   provider_options(base_url)
                 )

        assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Use the evidence")
        history = server |> request!(3) |> Map.fetch!("input") |> Formata.JSON.encode!()
        assert history =~ "Historical provider-hosted web search evidence"
        assert history =~ "anthropic"
        assert history =~ "Original provider anthropic-fixture, model claude-fixture"
        assert history =~ "https://elixir-lang.org/"
        refute history =~ "opaque-search-source"
        finished!(handle.agent)
        refute_receive {:hosted_http, ^server, _, _, _}, 100
        refute Enum.any?(journal_messages(dir), &(&1["role"] == "tool_result"))
      end,
      fn index, path ->
        if path == "/v1/messages", do: anthropic_search_frames(), else: response_frames(index)
      end
    )
  end

  test "an interrupted hosted search stays unresolved after reopening and switching Provider",
       %{tmp_dir: dir} do
    with_server(
      fn base_url, server ->
        anthropic = %{
          id: "claude-fixture",
          provider: "anthropic-fixture",
          api: "anthropic-messages"
        }

        options = [
          base_url: base_url,
          api_key: "fixture",
          hosted_web_search: %{
            supported: true,
            enabled: true,
            mode: :live,
            anthropic_version: "web_search_20250305"
          }
        ]

        handle =
          session!(dir, base_url,
            native_plugins: nil,
            provider: Anthropic,
            model: anthropic,
            options: options
          )

        assert {:accepted, _} =
                 Sigma.Agent.prompt(handle.agent, "Start a search that loses its stream")

        assert_receive {:hosted_http, ^server, 1, "/v1/messages", _}, 8_000
        events = collect_turn()
        assert Enum.any?(events, &match?({:turn_error, _}, &1))
        refute_local_effects(events)
        assert {:ok, _} = Writer.flush(handle.writer)
        path = transcript_path(dir)
        saved = File.read!(path)

        assert Enum.any?(journal_messages(dir), fn message ->
                 match?(
                   %{"searches" => [%{"id" => "srv_search", "status" => "unresolved"}]},
                   get_in(message, ["metadata", "provider_hosted_search"])
                 )
               end)

        supervisor = Runtime.lookup(dir, "hosted", :supervisor)
        assert :ok = DynamicSupervisor.terminate_child(Runtime.lookup(dir, :sessions), supervisor)
        assert {:ok, journal} = Log.snapshot(path)

        reopened =
          session!(dir, base_url,
            native_plugins: nil,
            messages: journal.messages,
            context_messages: journal.context_messages
          )

        assert {:accepted, _} = Sigma.Agent.prompt(reopened.agent, "Summarize the known outcome")
        request = request!(server, 2)
        history = Formata.JSON.encode!(request["input"])
        assert history =~ "unresolved"
        assert history =~ "srv_search"
        refute Enum.any?(request["input"], &(&1["type"] == "web_search_call"))
        finished!(reopened.agent)
        assert {:ok, _} = Writer.flush(reopened.writer)
        assert String.starts_with?(File.read!(path), saved)
        refute_receive {:hosted_http, ^server, _, _, _}, 100
      end,
      fn
        1, "/v1/messages" -> Enum.take(anthropic_search_frames(), 3)
        index, "/responses" -> response_frames(index)
      end
    )
  end

  test "a Responses model can declare text custom tool support", %{tmp_dir: dir} do
    with_server(fn base_url, server ->
      model = Map.put(@model, "customToolFormat", "text")
      handle = session!(dir, base_url, model: model)
      assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Find a source")

      custom =
        request!(server, 1)
        |> local_declarations()
        |> Map.new(&{&1["name"], &1})

      for name <- ["apply_patch", "exec"] do
        assert %{"type" => "custom", "format" => %{"type" => "text"}} = custom[name]
      end

      assert %{"type" => "function"} = custom["wait"]
      finished!(handle.agent)
    end)
  end

  test "a catalog hint alone cannot enable custom tools, and direct mode omits Code Mode",
       %{tmp_dir: dir} do
    for {mode, format, patch, expected} <- [
          {"code_mode_only", nil, "freeform", ~w(exec_command write_stdin)},
          {"direct", "text", "freeform", ~w(exec_command write_stdin apply_patch)},
          {"direct", "text", "function", ~w(exec_command write_stdin)},
          {"code_mode", "grammar", "freeform", ~w(exec_command write_stdin apply_patch exec wait)}
        ] do
      with_server(fn base_url, server ->
        model =
          Map.merge(@model, %{
            "toolMode" => mode,
            "applyPatchToolType" => patch,
            "catalogCustomToolFormat" =>
              format && OpenAIResponses.catalog_tool_format(format, base_url)
          })

        root = Path.join(dir, mode <> "-" <> patch)
        File.mkdir_p!(root)

        on_exit(fn ->
          if pid = Runtime.lookup(root, :supervisor),
            do: DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
        end)

        handle = session!(root, base_url, model: model)
        assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Show tools")
        names = request!(server, 1) |> local_declarations() |> Enum.map(& &1["name"])

        assert Enum.sort(
                 Enum.filter(names, &(&1 in ~w(exec_command write_stdin apply_patch exec wait)))
               ) == Enum.sort(expected)

        finished!(handle.agent)
      end)
    end
  end

  test "managed children use the same Code Mode Only projection as the root",
       %{tmp_dir: dir} do
    spawn_call = %{
      "type" => "function_call",
      "name" => "spawn_agent",
      "id" => "spawn",
      "call_id" => "start-child",
      "arguments" =>
        Formata.JSON.encode!(%{
          task_name: "worker",
          message: "Check the tools",
          fork_turns: "none"
        }),
      "status" => "completed"
    }

    with_server(
      fn base_url, server ->
        model =
          Map.merge(@model, %{"toolMode" => "code_mode_only", "customToolFormat" => "grammar"})

        handle = session!(dir, base_url, model: model)
        assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Delegate a check")
        root = request!(server, 1)
        # The child's first request may race the parent's spawn result.
        {[child], [parent]} =
          Enum.split_with([request!(server, 2), request!(server, 3)], fn req ->
            not Enum.any?(req["tools"], &(&1["type"] == "web_search"))
          end)

        assert Formata.JSON.encode!(child["input"]) =~ "Check the tools"

        assert Enum.any?(
                 parent["input"],
                 &(&1["type"] == "function_call_output" and &1["call_id"] == "start-child")
               )

        for request <- [root, child, parent] do
          tools = Map.new(local_declarations(request), &{&1["name"], &1})
          assert %{"format" => %{"type" => "grammar"}} = tools["exec"]
          assert tools["exec"]["description"] =~ "tools.apply_patch(raw string)"
          assert %{"type" => "function"} = tools["wait"]
          refute Enum.any?(~w(apply_patch exec_command write_stdin), &Map.has_key?(tools, &1))
        end

        assert {:agent_end, _} = List.last(collect_turn())
        assert Sigma.Agent.status(handle.agent).phase == :completed
      end,
      fn
        1, _ -> [terminal([spawn_call], 1)]
        index, _ -> response_frames(index)
      end
    )
  end

  @tag timeout: 60_000
  test "Code Mode Only exposes exec and wait, runs nested patches and reopens without replay",
       %{tmp_dir: dir} do
    Sigma.Agent.TestCodeMode.assert_available!()
    patch = "*** Begin Patch\n*** Add File: nested.txt\n+catalog patch\n*** End Patch\n"
    code = "return await tools.apply_patch(#{Formata.JSON.encode!(patch)});"

    model = Map.merge(@model, %{"toolMode" => "code_mode_only", "customToolFormat" => "text"})

    with_server(
      fn base_url, server ->
        handle = session!(dir, base_url, model: model)
        assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Apply the patch")
        request = request!(server, 1)
        tools = Map.new(local_declarations(request), &{&1["name"], &1})
        assert %{"type" => "custom", "format" => %{"type" => "text"}} = tools["exec"]
        assert tools["exec"]["description"] =~ "tools.apply_patch(raw string)"
        assert tools["exec"]["description"] =~ "tools.exec_command("
        refute tools["exec"]["description"] =~ "history__list_windows"
        assert %{"type" => "function"} = tools["wait"]
        assert tools["list_windows"] && tools["read_file"] && tools["spawn_agent"]
        refute Enum.any?(~w(apply_patch exec_command write_stdin), &Map.has_key?(tools, &1))
        assert Enum.any?(request["tools"], &(&1["type"] == "web_search"))
        result = request!(server, 2)["input"] |> List.last()
        assert %{"type" => "custom_tool_call_output", "call_id" => "nested-patch"} = result
        assert result["output"] =~ "applied"
        assert {:agent_end, _} = List.last(collect_turn())
        assert Sigma.Agent.status(handle.agent).phase == :completed
        assert {:ok, _} = Writer.flush(handle.writer)
        path = Path.join(dir, "nested.txt")
        assert File.read!(path) == "catalog patch\n"
        File.write!(path, "edited after patch\n")

        assert :ok =
                 DynamicSupervisor.terminate_child(
                   Sigma.Agent.DynamicSupervisor,
                   Runtime.lookup(dir, :supervisor)
                 )

        assert {:ok, snapshot} = Log.snapshot(transcript_path(dir))
        assert Enum.count(snapshot.messages, &(Map.get(&1, :tool_name) == "exec")) == 1

        reopened =
          session!(dir, base_url,
            model: model,
            messages: snapshot.messages,
            context_messages: snapshot.context_messages
          )

        refute_receive {:hosted_http, ^server, _, _, _}, 100
        assert {:accepted, _} = Sigma.Agent.prompt(reopened.agent, "Read prior result")
        assert Enum.count(request!(server, 3)["input"], &(&1 == result)) == 1
        finished!(reopened.agent)
        assert File.read!(path) == "edited after patch\n"
      end,
      fn
        1, _ ->
          [
            terminal(
              [
                %{
                  "type" => "custom_tool_call",
                  "name" => "exec",
                  "id" => "item1",
                  "call_id" => "nested-patch",
                  "input" => code,
                  "status" => "completed"
                }
              ],
              1
            )
          ]

        index, _ ->
          response_frames(index)
      end
    )
  end

  test "real Runtime streams hosted observations and replays persisted native history after reopen",
       %{tmp_dir: dir} do
    with_server(fn base_url, server ->
      handle = session!(dir, base_url)
      assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Find a source")
      request = request!(server, 1)
      assert_declarations(request)
      events = finished!(handle.agent)

      assert Enum.any?(events, fn
               {:provider_hosted_event, "web_search", %{"type" => "response.output_item.done"}} ->
                 true

               _ ->
                 false
             end)

      [assistant] = Enum.filter(Sigma.Agent.messages(handle.agent), &(&1.role == :assistant))
      assert [%{type: :text, text: "Found it"}] = assistant.content
      assert is_nil(assistant.usage.input)
      assert is_nil(assistant.usage.output)
      assert is_nil(assistant.usage.input_tokens)
      envelope = assistant.metadata["openai_responses_hosted"]
      assert envelope["version"] == 1
      assert envelope["origin"]["provider"] == @model.provider
      assert envelope["origin"]["model"] == @model.id
      assert envelope["origin"]["endpoint_sha256"] =~ ~r/^[0-9a-f]{64}$/
      expected = native_output()

      assert envelope["items"] ==
               Enum.with_index(expected, fn item, index ->
                 %{"output_index" => index, "item" => item}
               end)

      assert {:ok, _checkpoint} = Writer.flush(handle.writer)
      journal = journal_messages(dir)
      persisted = Enum.find(journal, &(&1["role"] == "assistant"))
      assert persisted["metadata"]["openai_responses_hosted"] == envelope
      refute Enum.any?(journal, &(&1["role"] == "tool_result"))

      assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Follow up")
      follow_up = request!(server, 2)
      assert_declarations(follow_up)
      assert_native_history(follow_up, expected)
      finished!(handle.agent)
      assert {:ok, _checkpoint} = Writer.flush(handle.writer)

      supervisor = Runtime.lookup(dir, "hosted", :supervisor)
      monitor = Process.monitor(handle.agent)
      assert {:ok, %{retained_history?: false}} = Runtime.can_stop_session(dir, "hosted")

      assert :ok =
               DynamicSupervisor.terminate_child(Runtime.lookup(dir, :sessions), supervisor)

      assert_receive {:DOWN, ^monitor, :process, old_agent, _reason}, 5_000
      assert old_agent == handle.agent
      assert {:ok, snapshot} = Log.snapshot(transcript_path(dir))

      reopened =
        session!(dir, base_url,
          messages: snapshot.messages,
          context_messages: snapshot.context_messages,
          context_window: snapshot.context_window,
          active_leaf: snapshot.active_leaf_id,
          context_revision: length(snapshot.branch_entry_ids),
          context_source: :journal_replay
        )

      refute reopened.agent == handle.agent

      assert Enum.any?(Sigma.Agent.messages(reopened.agent), fn message ->
               message.metadata["openai_responses_hosted"] == envelope
             end)

      assert {:accepted, _} = Sigma.Agent.prompt(reopened.agent, "Continue after reopen")
      replayed = request!(server, 3)
      assert_declarations(replayed)
      assert_native_history(replayed, expected)
      finished!(reopened.agent)
      assert {:ok, _checkpoint} = Writer.flush(reopened.writer)
      refute Enum.any?(journal_messages(dir), &(&1["role"] == "tool_result"))
      refute_receive {:hosted_http, ^server, _index, _path, _body}, 100
    end)
  end

  test "changing provider identity, model or actual endpoint rejects hosted history before HTTP",
       %{tmp_dir: dir} do
    with_server(fn base_url, server ->
      with_server(fn other_url, other_server ->
        handle = session!(dir, base_url)
        assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Find a source")
        request!(server, 1)
        finished!(handle.agent)

        for {model, endpoint} <- [
              {%{@model | provider: "other-provider"}, base_url},
              {%{@model | id: "other-model"}, base_url},
              {@model, other_url}
            ] do
          assert {:ok, entry_id} =
                   Runtime.change_model(
                     dir,
                     "hosted",
                     model.provider,
                     model.id,
                     OpenAIResponses,
                     model,
                     provider_options(endpoint)
                   )

          assert is_binary(entry_id) and entry_id != ""
          assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Use changed origin")
          events = collect_turn()

          assert Enum.any?(events, fn
                   {:turn_error, %{kind: :invalid_request, message: message}} ->
                     message =~ "hosted_history_origin"

                   _ ->
                     false
                 end)

          assert_failed(handle.agent, System.monotonic_time(:millisecond) + 5_000)
          refute_local_effects(events)
          refute_receive {:hosted_http, ^server, _index, _path, _body}, 100
          refute_receive {:hosted_http, ^other_server, _index, _path, _body}, 100
        end
      end)
    end)
  end

  test "child configuration omits root hosted enablement while retaining ordinary provider options" do
    root = %{
      provider: OpenAIResponses,
      model: @model,
      native_tools: true,
      provider_options: [
        hosted_web_search: @enabled,
        api_key: "fixture",
        base_url: "http://127.0.0.1:4580"
      ],
      mcp_session: %{clients: %{}}
    }

    child = Subagents.configuration(root)
    refute Keyword.has_key?(child.provider_options, :hosted_web_search)
    assert child.provider_options[:api_key] == "fixture"
    assert child.provider_options[:base_url] == "http://127.0.0.1:4580"
    assert child.provider == OpenAIResponses
    assert child.native_tools

    assert {:ok, root_hosted} =
             HostedTools.configuration(root.provider, root.model, root.provider_options)

    assert {:ok, [%{type: "web_search"}]} =
             Backplane.AgentRuntime.Codex.Hosted.declarations(%{provider_hosted: root_hosted})

    assert {:ok, child_hosted} =
             HostedTools.configuration(child.provider, child.model, child.provider_options)

    assert is_nil(child_hosted)

    assert {:ok, []} =
             Backplane.AgentRuntime.Codex.Hosted.declarations(%{provider_hosted: child_hosted})
  end

  defp session!(dir, base_url, opts \\ []) do
    defaults = [
      cwd: dir,
      transcript_path: transcript_path(dir),
      provider: OpenAIResponses,
      model: Map.put(@model, "customToolFormat", "grammar"),
      native_tools: true,
      native_memory_root: Path.join(dir, "memories"),
      tools: [],
      hook_specs: [],
      options: provider_options(base_url)
    ]

    assert {:ok, handle} = Runtime.get_session(dir, "hosted", Keyword.merge(defaults, opts))
    assert :ok = Sigma.Agent.subscribe(handle.agent)
    handle
  end

  defp provider_options(base_url),
    do: [
      base_url: base_url,
      api_key: "fixture",
      receive_timeout: 2_000,
      hosted_web_search: @enabled
    ]

  defp transcript_path(dir), do: Path.join(dir, "hosted.jsonl")

  defp journal_messages(dir) do
    dir
    |> transcript_path()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Formata.JSON.decode!/1)
    |> Enum.filter(&(&1["type"] == "message"))
    |> Enum.map(& &1["message"])
  end

  defp assert_declarations(request) do
    assert Enum.filter(request["tools"], &(&1["type"] == "web_search")) == [
             %{"type" => "web_search", "external_web_access" => false}
           ]

    # Qualified local names become OpenAI namespace declarations on the wire.
    namespaces = Enum.filter(request["tools"], &(&1["type"] == "namespace"))
    assert [%{"tools" => clock}] = Enum.filter(namespaces, &(&1["name"] == "clock"))
    assert Enum.any?(clock, &(&1["name"] == "curr_time" and &1["type"] == "function"))

    local = local_declarations(request)

    assert Enum.all?(local, &(&1["type"] in ["function", "custom"]))

    for name <- ["apply_patch", "exec"] do
      assert %{"type" => "custom", "format" => %{"type" => "grammar", "syntax" => "lark"}} =
               Enum.find(local, &(&1["name"] == name))
    end

    refute Enum.any?(local, &(&1["name"] == "web_search"))
    refute Enum.any?(namespaces, &(&1["name"] == "web_search"))
  end

  defp local_declarations(request) do
    Enum.flat_map(request["tools"], fn
      %{"type" => "namespace", "tools" => tools} -> tools
      %{"type" => type} = tool when type in ["function", "custom"] -> [tool]
      _tool -> []
    end)
  end

  defp assert_native_history(request, expected) do
    positions =
      Enum.map(expected, fn item ->
        assert Enum.count(request["input"], &(&1 == item)) == 1
        Enum.find_index(request["input"], &(&1 == item))
      end)

    assert positions == Enum.sort(positions)
    assert Enum.at(positions, 1) == hd(positions) + 1
  end

  defp finished!(agent) do
    events = collect_turn()
    refute Enum.any?(events, &match?({:turn_error, _}, &1))
    assert Sigma.Agent.status(agent).phase == :completed
    refute_local_effects(events)
    events
  end

  defp assert_failed(agent, deadline) do
    phase = Sigma.Agent.status(agent).phase

    if phase == :failed or System.monotonic_time(:millisecond) >= deadline do
      assert phase == :failed
    else
      Process.sleep(10)
      assert_failed(agent, deadline)
    end
  end

  defp refute_local_effects(events) do
    refute Enum.any?(events, &match?({:hosted_http, _, _, _, _}, &1))

    refute Enum.any?(events, fn
             {:tool_execution_start, _, _, _} -> true
             {:tool_execution_end, _, _, _, _} -> true
             _ -> false
           end)
  end

  defp collect_turn(events \\ []) do
    receive do
      {:agent_end, _messages} = event -> Enum.reverse([event | events])
      event -> collect_turn([event | events])
    after
      8_000 -> flunk("Runtime did not finish the hosted turn")
    end
  end

  defp request!(server, index) do
    assert_receive {:hosted_http, ^server, ^index, "/responses", body}, 8_000
    body
  end

  defp native_output do
    [
      %{
        "type" => "reasoning",
        "id" => "rs1",
        "summary" => [%{"type" => "summary_text", "text" => "Check the source"}],
        "encrypted_content" => "opaque-persisted-reasoning"
      },
      %{
        "type" => "web_search_call",
        "id" => "ws1",
        "status" => "completed",
        "action" => %{"type" => "search", "query" => "example"}
      },
      %{
        "type" => "message",
        "id" => "msg1",
        "role" => "assistant",
        "status" => "completed",
        "content" => [
          %{
            "type" => "output_text",
            "text" => "Found it",
            "annotations" => [
              %{
                "type" => "url_citation",
                "start_index" => 0,
                "end_index" => 5,
                "url" => "https://example.com/source",
                "title" => "Source"
              }
            ]
          }
        ]
      }
    ]
  end

  defp response_frames(1) do
    output = native_output()

    [
      %{"type" => "response.output_item.done", "output_index" => 0, "item" => hd(output)},
      %{"type" => "response.output_item.done", "output_index" => 1, "item" => Enum.at(output, 1)},
      %{"type" => "response.output_text.delta", "delta" => "Found it"},
      terminal(output, 1)
    ]
  end

  defp response_frames(index) do
    text = "Follow-up #{index}"

    output = [
      %{
        "type" => "message",
        "id" => "msg#{index}",
        "role" => "assistant",
        "status" => "completed",
        "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
      }
    ]

    [%{"type" => "response.output_text.delta", "delta" => text}, terminal(output, index)]
  end

  defp anthropic_search_frames do
    call = %{
      "type" => "server_tool_use",
      "id" => "srv_search",
      "name" => "web_search",
      "input" => %{"query" => "Elixir"}
    }

    result = %{
      "type" => "web_search_tool_result",
      "tool_use_id" => "srv_search",
      "content" => [
        %{
          "type" => "web_search_result",
          "url" => "https://elixir-lang.org/",
          "title" => "Elixir",
          "encrypted_content" => "opaque-search-source"
        }
      ]
    }

    citation = %{
      "type" => "web_search_result_location",
      "url" => "https://elixir-lang.org/",
      "title" => "Elixir",
      "encrypted_index" => "opaque-index",
      "cited_text" => "Elixir"
    }

    start = fn index, block ->
      %{"type" => "content_block_start", "index" => index, "content_block" => block}
    end

    stop = fn index -> %{"type" => "content_block_stop", "index" => index} end

    [
      %{
        "type" => "message_start",
        "message" => %{
          "id" => "msg_search",
          "usage" => %{"input_tokens" => 1, "output_tokens" => 0}
        }
      },
      start.(0, call),
      stop.(0),
      start.(1, result),
      stop.(1),
      start.(2, %{"type" => "text", "text" => ""}),
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "text_delta", "text" => "Elixir"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "citations_delta", "citation" => citation}
      },
      stop.(2),
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "end_turn"},
        "usage" => %{"output_tokens" => 1}
      },
      %{"type" => "message_stop"}
    ]
  end

  defp terminal(output, index) do
    %{
      "type" => "response.completed",
      "response" => %{"id" => "resp#{index}", "status" => "completed", "output" => output}
    }
  end

  defp with_server(fun, respond \\ fn index, _path -> response_frames(index) end) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    owner = self()
    server = make_ref()
    worker = Task.async(fn -> serve(listener, owner, server, 1, respond) end)

    try do
      fun.("http://127.0.0.1:#{port}", server)
    after
      :gen_tcp.close(listener)
      Task.shutdown(worker, :brutal_kill)
    end
  end

  defp serve(listener, owner, server, index, respond) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        try do
          request = receive_request(socket, "")
          [headers, request_body] = String.split(request, "\r\n\r\n", parts: 2)
          [_, path, _] = headers |> String.split("\r\n", parts: 2) |> hd() |> String.split(" ")
          send(owner, {:hosted_http, server, index, path, Formata.JSON.decode!(request_body)})

          case respond.(index, path) do
            :pause -> :gen_tcp.recv(socket, 0, 20_000)
            frames -> send_sse(socket, frames)
          end
        after
          :gen_tcp.close(socket)
        end

        serve(listener, owner, server, index + 1, respond)

      {:error, :closed} ->
        :ok
    end
  end

  defp send_sse(socket, frames) do
    body = Enum.map_join(frames, &("data: " <> Formata.JSON.encode!(&1) <> "\n\n"))

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n",
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
        body
      ])
  end

  defp crash_provider!(dir, base_url, server, hook_mode \\ "clean") do
    executable = System.find_executable("elixir")
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    script = Path.expand("../support/provider_loss_probe.exs", __DIR__)

    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4096},
        {:args, ["--erl", "+S 2:2"] ++ paths ++ [script, dir, base_url, hook_mode]}
      ])

    try do
      assert_receive {^port, {:data, {:eol, "running " <> info}}}, 15_000
      [pid, source] = String.split(info)
      request = request!(server, 1) |> Formata.JSON.encode!()
      assert request =~ "Original unanswered request"
      assert {_, 0} = System.cmd("kill", ["-KILL", pid])
      assert_receive {^port, {:exit_status, _}}, 5_000
      source
    after
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> System.cmd("kill", ["-KILL", Integer.to_string(pid)])
        nil -> :ok
      end
    end
  end

  defp runtime_record(path, source) do
    name =
      Base.url_encode64(:crypto.hash(:sha256, :erlang.term_to_binary(source)), padding: false) <>
        ".runtime"

    File.read!(Path.join(path <> ".runtime", name))
  end

  defp receive_request(socket, acc) do
    {:ok, bytes} = :gen_tcp.recv(socket, 0, 2_000)
    acc = acc <> bytes

    case String.split(acc, "\r\n\r\n", parts: 2) do
      [headers, body] ->
        [_, length] = Regex.run(~r/content-length: (\d+)/i, headers)

        if byte_size(body) >= String.to_integer(length),
          do: acc,
          else: receive_request(socket, acc)

      _ ->
        receive_request(socket, acc)
    end
  end
end
