defmodule Sigma.Agent.ProtocolMemoryTest do
  use ExUnit.Case, async: false

  alias Sigma.Agent.{PublicRuntime, Runtime}
  alias Sigma.Protocol.{Codec, Envelope}
  alias Sigma.Session.SessionFiles

  @moduletag :tmp_dir
  @session "memory-protocol"

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:sigma_session, :agent_dir)
    agent_dir = Path.join(dir, "agent")
    repo = Path.join(dir, "repo")
    sessions_dir = Path.join(dir, "sessions")
    root = Path.join(agent_dir, "memories")
    File.mkdir_p!(repo)
    File.mkdir_p!(sessions_dir)
    File.mkdir_p!(root)
    Application.put_env(:sigma_session, :agent_dir, agent_dir)

    assert :ok = SessionFiles.create(sessions_dir, @session, %{"cwd" => repo}, repo)
    assert {:ok, journal} = SessionFiles.jsonl_path(sessions_dir, @session)
    assert {:ok, metadata} = SessionFiles.meta_path(sessions_dir, @session)

    on_exit(fn ->
      case Registry.lookup(Sigma.Agent.RepositoryRegistry, {:memory_resources, root}) do
        [{pid, _}] -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
        [] -> :ok
      end

      case previous do
        {:ok, value} -> Application.put_env(:sigma_session, :agent_dir, value)
        :error -> Application.delete_env(:sigma_session, :agent_dir)
      end
    end)

    {:ok,
     context: %{repo_path: repo, sessions_dir: sessions_dir},
     root: root,
     journal: journal,
     metadata: metadata}
  end

  test "stopped session status and summary reads preserve the journal and metadata", ctx do
    summary = "# Preferences\n\nUse explicit data flow 中文."
    File.write!(Path.join(ctx.root, "memory_summary.md"), summary)
    before = {file_state(ctx.journal), file_state(ctx.metadata)}

    assert {:ok, status} = execute("memory.status", %{}, ctx.context)
    assert status.type == "memory.status.result"
    assert status.payload["mode"] == "inherit"
    assert status.payload["useMemories"] == true
    assert status.payload["generateMemories"] == false

    assert {:ok, event} = execute("memory.read", %{}, ctx.context)
    assert event.type == "memory.summary"
    assert event.payload == %{"summary" => summary}
    assert {file_state(ctx.journal), file_state(ctx.metadata)} == before
    assert Runtime.lookup(ctx.context.repo_path, @session, :agent) == nil
  end

  test "session modes persist independently of conversation history", ctx do
    journal = file_state(ctx.journal)

    for mode <- ["read_only", "disabled", "inherit"] do
      assert {:ok, event} = execute("memory.mode.set", %{"mode" => mode}, ctx.context)
      assert event.type == "memory.mode.changed"
      assert event.payload == %{"mode" => mode, "status" => "updated"}
      assert Formata.JSON.decode!(File.read!(ctx.metadata))["memory_mode"] == mode
      assert {:ok, status} = execute("memory.status", %{}, ctx.context)
      assert status.payload["mode"] == mode

      if mode == "disabled" do
        assert status.payload["useMemories"] == false
        assert status.payload["generateMemories"] == false
      end
    end

    assert file_state(ctx.journal) == journal
    assert Runtime.lookup(ctx.context.repo_path, @session, :agent) == nil
  end

  test "confirmed reset clears Sigma local memory and preserves session files", ctx do
    File.write!(Path.join(ctx.root, "memory_summary.md"), "Old summary")
    File.write!(Path.join(ctx.root, "MEMORY.md"), "Old notes")
    before = {file_state(ctx.journal), file_state(ctx.metadata)}

    assert {:ok, event} = execute("memory.reset", %{"confirm" => true}, ctx.context)
    assert event.type == "memory.reset.complete"
    assert event.payload == %{"scope" => "local", "status" => "reset"}
    assert File.ls!(ctx.root) == []
    assert {:ok, summary} = execute("memory.read", %{}, ctx.context)
    assert summary.payload == %{"summary" => nil}
    assert {file_state(ctx.journal), file_state(ctx.metadata)} == before
  end

  test "memory status negotiates its capability before reading session state", ctx do
    assert {:ok, command} = Envelope.command("memory.status", @session, %{})
    assert {:error, error} = PublicRuntime.execute(command, ctx.context)
    assert error.type == "session.error"
    assert error.error.code == "required_capability_missing"
  end

  defp execute(type, payload, context) do
    payload = Map.put(payload, "requiredCapabilities", ["memory.v1"])
    assert {:ok, command} = Envelope.command(type, @session, payload)
    assert {:ok, encoded} = Codec.encode(command)
    assert {:ok, decoded} = Codec.decode(encoded)
    result = PublicRuntime.execute(decoded, context)

    case result do
      {_status, %Envelope{} = event} ->
        assert {:ok, encoded} = Codec.encode(event)
        assert {:ok, ^event} = Codec.decode(encoded)

      _ ->
        :ok
    end

    result
  end

  defp file_state(path) do
    stat = File.stat!(path, time: :posix)
    {File.read!(path), stat.mtime, stat.inode}
  end
end
