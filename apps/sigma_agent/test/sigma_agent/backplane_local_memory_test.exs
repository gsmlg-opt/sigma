defmodule Sigma.Agent.Backplane.LocalMemoryTest do
  use ExUnit.Case, async: false

  alias Backplane.AgentRuntime.{Error, ToolRegistry}
  alias Backplane.AgentRuntime.Codex.Session
  alias Sigma.Agent.Backplane.{LocalMemory, MemoryResources}

  @moduletag :tmp_dir
  @filename "2026-12-17T00-00-00-local-preference.md"
  @tools ~w(memories::add_ad_hoc_note memories::list memories::read memories::search)

  defmodule BlockingFileSystem do
    def create_exclusive(owner, path, contents) do
      File.write!(path, contents, [:exclusive])

      unless Process.get(:local_memory_write_seen) do
        Process.put(:local_memory_write_seen, true)
        send(owner, {:write_waiting, self()})

        receive do
          :finish_write -> :ok
        end
      end

      :ok
    end
  end

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "memories")
    resources = start_supervised!({MemoryResources, root: root}, restart: :temporary)
    session = start_supervised!({Session, owner_pid: self()}, id: make_ref())
    authority = %{caller: "local-memory-test", run_id: "run", grants: @tools, tool_revision: 1}
    assert {:ok, binding} = Session.bind(session, authority)
    assert :ok = Session.attach(binding, %{authority: authority, registry: %ToolRegistry{}})
    {:ok, root: root, resources: resources, binding: binding}
  end

  test "summary leaves absent storage absent and ignores empty summaries", ctx do
    assert {:ok, nil} = LocalMemory.summary(ctx.root)
    refute File.exists?(ctx.root)
    File.mkdir_p!(ctx.root)
    File.write!(Path.join(ctx.root, "memory_summary.md"), " \n\t\r\n")
    assert {:ok, nil} = LocalMemory.summary(ctx.root)
    File.write!(Path.join(ctx.root, "memory_summary.md"), "  v1\nPreferences 中文\r\n  ")
    assert {:ok, "v1\nPreferences 中文"} = LocalMemory.summary(ctx.root)
  end

  test "summary reads a bounded UTF-8 prefix without changing the source", ctx do
    File.mkdir_p!(ctx.root)
    text = String.duplicate("a", 31_999) <> "中文" <> String.duplicate("z", 60_000)
    path = Path.join(ctx.root, "memory_summary.md")
    File.write!(path, text)
    assert {:ok, summary} = LocalMemory.summary(ctx.root)
    assert summary == String.duplicate("a", 31_999)
    assert byte_size(summary) <= 32_000
    assert String.valid?(summary)
    assert File.read!(path) == text
  end

  test "invalid summary bytes return an error", ctx do
    File.mkdir_p!(ctx.root)
    File.write!(Path.join(ctx.root, "memory_summary.md"), <<"broken", 255>>)
    assert {:error, %Error{class: :execution_failure}} = LocalMemory.summary(ctx.root)
  end

  test "reset clears local files and cursors and the same writer accepts new notes", ctx do
    File.mkdir_p!(ctx.root)

    for name <- ["a.md", "b.md", "memory_summary.md"],
        do: File.write!(Path.join(ctx.root, name), "before")

    assert {:ok, %{}} = note(ctx, "explicit preference")
    assert {:ok, %{next_cursor: cursor}} = call(ctx, "memories::list", %{"max_results" => 1})
    assert is_binary(cursor)
    sibling = Path.join(Path.dirname(ctx.root), "notes.json")
    File.write!(sibling, "unrelated")

    assert :ok = LocalMemory.reset(ctx.root)
    assert File.ls!(ctx.root) == []
    assert File.read!(sibling) == "unrelated"
    assert {:ok, nil} = LocalMemory.summary(ctx.root)
    assert Process.alive?(ctx.resources)

    for name <- ["a.md", "b.md", "memory_summary.md"],
        do: File.write!(Path.join(ctx.root, name), "before")

    assert {:error, %Error{class: :validation, message: message}} =
             call(ctx, "memories::list", %{"max_results" => 1, "cursor" => cursor})

    assert message == "unknown, expired or invalid memory cursor"
    assert {:ok, %{}} = note(ctx, "after reset")

    assert File.read!(Path.join(ctx.root, "extensions/ad_hoc/notes/" <> @filename)) ==
             "after reset"
  end

  test "reset does not create an absent root and survives writer reopen", ctx do
    assert :ok = LocalMemory.reset(ctx.root)
    refute File.exists?(ctx.root)
    assert {:ok, %{}} = note(ctx, "before reset")
    assert :ok = LocalMemory.reset(ctx.root)
    assert :ok = stop_supervised(MemoryResources)

    reopened =
      start_supervised!({MemoryResources, root: ctx.root}, id: :reopened, restart: :temporary)

    assert {:ok, nil} = LocalMemory.summary(ctx.root)
    assert {:ok, %{entries: []}} = call(%{ctx | resources: reopened}, "memories::list", %{})
    assert {:ok, %{}} = note(%{ctx | resources: reopened}, "new memory")
  end

  test "reset waits for an in-flight write acknowledgement", ctx do
    assert :ok = stop_supervised(MemoryResources)

    resources =
      start_supervised!(
        {MemoryResources, root: ctx.root, filesystem: {BlockingFileSystem, self()}},
        id: :blocking_memory,
        restart: :temporary
      )

    ctx = %{ctx | resources: resources}
    writing = Task.async(fn -> note(ctx, "before reset") end)
    assert_receive {:write_waiting, ^resources}
    resetting = Task.async(fn -> LocalMemory.reset(ctx.root) end)
    assert Task.yield(resetting, 20) == nil

    assert File.read!(Path.join(ctx.root, "extensions/ad_hoc/notes/" <> @filename)) ==
             "before reset"

    send(resources, :finish_write)
    assert {:ok, %{}} = Task.await(writing)
    assert :ok = Task.await(resetting)
    assert File.ls!(ctx.root) == []
    assert {:ok, %{}} = note(ctx, "after reset")
  end

  defp note(ctx, text),
    do: call(ctx, "memories::add_ad_hoc_note", %{"filename" => @filename, "note" => text})

  defp call(ctx, name, args) do
    operation = %{
      tool_name: name,
      arguments: args,
      run_id: ctx.binding.run_id,
      incarnation: ctx.binding.run_incarnation
    }

    MemoryResources.execute(operation, %{}, %{resources: ctx.resources, binding: ctx.binding})
  end
end
