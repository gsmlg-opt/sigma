defmodule Sigma.Web.SessionLiveMemoryCitationsTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Sigma.Agent.{MemoryCitations, Message, Runtime}
  alias Sigma.Session.{ConfigManager, RepoManager}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:sigma_session, :agent_dir)
    workdir = Path.join(dir, "repository")
    File.mkdir_p!(workdir)
    Application.put_env(:sigma_session, :agent_dir, Path.join(dir, "agent"))
    {:ok, _} = RepoManager.add_repo(workdir, name: "Memory citation fixture")

    on_exit(fn ->
      if pid = Runtime.lookup(workdir, :supervisor),
        do: DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)

      case previous do
        {:ok, value} -> Application.put_env(:sigma_session, :agent_dir, value)
        :error -> Application.delete_env(:sigma_session, :agent_dir)
      end
    end)

    %{workdir: workdir}
  end

  test "live and replay link settled sources", ctx do
    {view, sid} = open_session(ctx)
    record = record("synced")
    raw = Formata.JSON.encode!(%{"results" => [record]})

    call =
      assistant("lookup", [
        %{
          type: :tool_call,
          id: "search",
          name: "memory::search",
          arguments: %{"query" => "procedure"}
        }
      ])

    result = tool_result("search", raw)

    citation =
      "Procedure recalled.\n\n<oai-mem-citation>\n<citation_entries>\nmemory:shared-1|note=[earlier procedure]\nmemory:missing|note=[unknown]\n</citation_entries>\n</oai-mem-citation>"

    answer = assistant("answer", [%{type: :text, text: citation}])

    send(view.pid, {:message_end, call})
    send(view.pid, {:message_end, result})
    send(view.pid, {:message_end, answer})

    assert [%{content: "Procedure recalled.", metadata: metadata, tools: [tool]}] =
             snapshot(view, sid).messages

    assert [
             %{
               recordId: "shared-1",
               host: "host-a",
               agent: "codex",
               label: "Build",
               anchor: anchor
             }
           ] = metadata.memoryCitations

    assert anchor == MemoryCitations.anchor(%{message_id: "lookup", tool_call_id: "search"})
    assert tool.memoryAnchor == anchor
    assert metadata.unresolvedMemoryCitations == 1
    assert metadata.unresolvedMemoryCitationReasons == %{"shared_record_not_observed" => 1}
    assert tool.result == raw
    assert tool.output =~ "Synced"

    send(view.pid, {:retry_committed, "reload", [call, result, answer]})

    assert [%{content: "Procedure recalled.", metadata: ^metadata, tools: [^tool]}] =
             snapshot(view, sid).messages

    assert answer.content == [%{type: :text, text: citation}]
  end

  test "grouped replies sum reasons without surfacing unverified source labels", ctx do
    {view, sid} = open_session(ctx)

    messages =
      for {id, entry} <- [{"first", "invented.md:2|note=[unknown]"}, {"last", "malformed"}] do
        text = """
        #{id}
        <oai-mem-citation>
        <citation_entries>
        memory:unseen|note=[guess]
        #{entry}
        </citation_entries>
        </oai-mem-citation>
        """

        assistant(id, [%{type: :text, text: text}])
      end

    Enum.each(messages, &send(view.pid, {:message_end, &1}))
    assert [%{metadata: metadata, content: "first\n\nlast"}] = snapshot(view, sid).messages
    assert metadata.memoryCitations == []
    assert metadata.unresolvedMemoryCitations == 4

    assert metadata.unresolvedMemoryCitationReasons == %{
             "shared_record_not_observed" => 2,
             "local_file_not_observed" => 1,
             "invalid_format" => 1
           }

    send(view.pid, {:retry_committed, "reload", messages})
    assert [%{metadata: ^metadata}] = snapshot(view, sid).messages
  end

  test "separate sync labels retain raw results", ctx do
    {view, sid} = open_session(ctx)
    records = Enum.map(["pending", "failed", "synced"], &record/1)
    raw = Formata.JSON.encode!(%{"results" => records, "offline" => true})

    call =
      assistant("lookup", [
        %{
          type: :tool_call,
          id: "search",
          name: "memory::search",
          arguments: %{"query" => "procedure"}
        }
      ])

    send(view.pid, {:message_end, call})
    send(view.pid, {:message_end, tool_result("search", raw)})

    assert [%{tools: [%{result: ^raw, output: output, status: "success"}]}] =
             snapshot(view, sid).messages

    assert output =~ "Sync pending"
    assert output =~ "Sync failed"
    assert output =~ "Synced"
    assert output =~ "Offline · local cache"
  end

  test "only the trailing citation is hidden, including across text blocks", ctx do
    {view, sid} = open_session(ctx)
    example = "<oai-mem-citation>example</oai-mem-citation>"

    answer =
      assistant("split", [
        %{type: :text, text: example},
        %{type: :text, text: "Explanation.\n\n<oai-mem-citation>"},
        %{
          type: :text,
          text: "<citation_entries>memory:missing|note=[unobserved]</citation_entries>"
        },
        %{type: :text, text: "</oai-mem-citation>"}
      ])

    send(view.pid, {:message_end, answer})
    assert [%{content: text, blocks: blocks, metadata: metadata}] = snapshot(view, sid).messages
    assert text == example <> "\nExplanation."
    assert Enum.map(blocks, & &1.text) == [example, "Explanation."]
    assert metadata.unresolvedMemoryCitations == 1
  end

  test "a compact write receipt still distinguishes failed sync", ctx do
    {view, sid} = open_session(ctx)
    raw = Formata.JSON.encode!(%{"id" => "receipt", "sync" => "failed"})

    call =
      assistant("write", [
        %{type: :tool_call, id: "save", name: "memory::remember", arguments: %{}}
      ])

    send(view.pid, {:message_end, call})
    send(view.pid, {:message_end, %{tool_result("save", raw) | tool_name: "memory::remember"}})

    assert [%{tools: [%{result: ^raw, output: output}]}] = snapshot(view, sid).messages
    assert output =~ "Sync failed"
    assert output =~ "receipt"
  end

  test "session memory mode survives reloading", ctx do
    {view, sid} = open_session(ctx)
    path = Path.join(ConfigManager.sessions_dir(ctx.workdir), sid <> ".jsonl")
    assert has_element?(view, "#session-memory-mode")
    assert Sigma.Agent.Memory.mode(path) == "inherit"

    for mode <- ["read_only", "disabled"] do
      view |> form("#session-memory-form", memory_mode: mode) |> render_change()
      assert Sigma.Agent.Memory.mode(path) == mode
      assert has_element?(view, "#session-memory-mode option[selected][value=#{mode}]")
    end

    {view, ^sid} = open_session(ctx)
    assert has_element?(view, "#session-memory-mode option[selected][value=disabled]")
  end

  test "mode changes reach other tabs and Protocol clients without reloading", ctx do
    {view, sid} = open_session(ctx)
    {second, ^sid} = open_session(ctx)
    context = %{repo_path: ctx.workdir, sessions_dir: ConfigManager.sessions_dir(ctx.workdir)}
    payload = %{"requiredCapabilities" => ["memory.v1"]}

    assert {:ok, change} =
             Sigma.Protocol.Envelope.command(
               "memory.mode.set",
               sid,
               Map.put(payload, "mode", "read_only")
             )

    assert {:ok, %{type: "memory.mode.changed"}} =
             Sigma.Agent.PublicRuntime.execute(change, context)

    assert has_element?(view, "#session-memory-mode option[selected][value=read_only]")
    assert has_element?(second, "#session-memory-mode option[selected][value=read_only]")

    view |> form("#session-memory-form", memory_mode: "disabled") |> render_change()
    assert has_element?(second, "#session-memory-mode option[selected][value=disabled]")
    assert {:ok, status} = Sigma.Protocol.Envelope.command("memory.status", sid, payload)

    assert {:ok, %{payload: %{"mode" => "disabled"}}} =
             Sigma.Agent.PublicRuntime.execute(status, context)
  end

  defp record(sync) do
    %{
      "id" => "shared-1",
      "title" => "Build",
      "kind" => "procedure",
      "content" => "Run mix test",
      "observed_at" => "2026-12-16T00:00:00Z",
      "sync" => sync,
      "provenance" => %{"host" => "host-a", "agent" => "codex"}
    }
  end

  defp assistant(id, content),
    do: %Message{
      id: id,
      role: :assistant,
      content: content,
      metadata: %{turn_id: "turn"},
      timestamp: 1000
    }

  defp tool_result(id, raw),
    do: %Message{
      id: "result",
      role: :tool_result,
      tool_call_id: id,
      tool_name: "memory::search",
      is_error: false,
      content: [%{type: :text, text: raw}],
      metadata: %{turn_id: "turn"},
      timestamp: 2000
    }

  defp open_session(ctx) do
    id = "memory-citations"
    key = ConfigManager.repository_key(ctx.workdir)
    {:ok, view, _} = live(ctx.conn, "/repository/#{key}/sessions/#{id}")
    render_async(view, 3_000)
    {view, id}
  end

  defp snapshot(view, session_id) do
    %{proxy: {ref, _topic, _}} = view
    send(view.pid, :flush_chat)
    render(view)
    drain_snapshots(ref)
    render_hook(view, "chat.sync", %{"id" => "messages", "conversation_id" => session_id})
    assert_push_event(view, "chat:event", %{type: "chat.snapshot"} = snapshot)
    snapshot
  end

  defp drain_snapshots(ref) do
    receive do
      {^ref, {:push_event, "chat:event", %{type: "chat.snapshot"}}} -> drain_snapshots(ref)
    after
      0 -> :ok
    end
  end
end
