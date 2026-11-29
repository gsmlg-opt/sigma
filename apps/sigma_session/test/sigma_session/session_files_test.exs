defmodule Sigma.Session.SessionFilesTest do
  use ExUnit.Case, async: true

  alias Sigma.Agent.Message
  alias Sigma.Session.Log
  alias Sigma.Session.Metrics
  alias Sigma.Session.SessionFiles
  alias Sigma.Session.Storage.JsonlFile

  @moduletag :tmp_dir

  test "jsonl_path rejects traversal and slash-containing ids", %{tmp_dir: tmp_dir} do
    assert {:error, :invalid_session_id} = SessionFiles.jsonl_path(tmp_dir, "../escape")
    assert {:error, :invalid_session_id} = SessionFiles.jsonl_path(tmp_dir, "nested/name")
    assert {:error, :invalid_session_id} = SessionFiles.jsonl_path(tmp_dir, "nested\\name")
    assert {:error, :invalid_session_id} = SessionFiles.jsonl_path(tmp_dir, "bad" <> <<0>>)
    assert {:error, :invalid_session_id} = SessionFiles.meta_path(tmp_dir, "..")

    assert {:ok, pr_path} = SessionFiles.jsonl_path(tmp_dir, "PR#5")
    assert pr_path == Path.join(tmp_dir, "PR#5.jsonl")

    assert {:ok, path} = SessionFiles.jsonl_path(tmp_dir, "session.1_ok-2")
    assert path == Path.join(tmp_dir, "session.1_ok-2.jsonl")
  end

  test "create publishes a new journal and structural metadata", %{tmp_dir: tmp_dir} do
    metadata = %{
      cwd: "/tmp/project",
      branch: "main",
      worktree: false,
      mcp_server_ids: ["local"]
    }

    assert :ok =
             SessionFiles.create(tmp_dir, "new", metadata, "/tmp/project",
               model: {"anthropic", "opus"}
             )

    assert %{"source" => "provisional", "generation" => %{"status" => "idle"}} =
             read_meta!(tmp_dir, "new")["title_state"]

    assert Map.delete(read_meta!(tmp_dir, "new"), "title_state") == %{
             "cwd" => "/tmp/project",
             "branch" => "main",
             "worktree" => false,
             "mcp_server_ids" => ["local"]
           }

    assert {:ok, snapshot} = Log.snapshot(jsonl_path(tmp_dir, "new"))

    assert %{
             header: %{"cwd" => "/tmp/project"},
             provider_id: "anthropic",
             model_id: "opus"
           } = snapshot
  end

  test "create never overwrites or cleans up a colliding session ID", %{tmp_dir: tmp_dir} do
    jsonl_path = jsonl_path(tmp_dir, "collision")
    meta_path = meta_path(tmp_dir, "collision")
    File.write!(jsonl_path, "existing journal\n")
    File.write!(meta_path, "existing metadata")

    assert {:error, :already_exists} =
             SessionFiles.create(
               tmp_dir,
               "collision",
               %{cwd: "/tmp/new"},
               "/tmp/new",
               model: {"openai", "smart"}
             )

    assert File.read!(jsonl_path) == "existing journal\n"
    assert File.read!(meta_path) == "existing metadata"
  end

  test "create rolls back its journal when metadata races publication", %{tmp_dir: tmp_dir} do
    with_session_file_hook(
      fn
        :before_meta_publish, %{target: target} -> File.write!(target, "raced metadata")
        _event, _paths -> :ok
      end,
      fn ->
        assert {:error, :already_exists} =
                 SessionFiles.create(tmp_dir, "raced", %{cwd: "/tmp/new"}, "/tmp/new")
      end
    )

    refute File.exists?(jsonl_path(tmp_dir, "raced"))
    assert File.read!(meta_path(tmp_dir, "raced")) == "raced metadata"
  end

  test "create publishes the discoverable journal only after metadata", %{tmp_dir: tmp_dir} do
    test_pid = self()

    create =
      Task.async(fn ->
        Process.put({SessionFiles, :operation_hook}, fn
          :before_meta_publish, _paths ->
            send(test_pid, {:metadata_publish_blocked, self()})

            receive do
              :release_metadata_publish -> :ok
            end

          _event, _paths ->
            :ok
        end)

        SessionFiles.create(tmp_dir, "pending", %{cwd: "/tmp/new"}, "/tmp/new")
      end)

    assert_receive {:metadata_publish_blocked, owner}
    assert {:ok, []} = Log.list_sessions(tmp_dir)

    send(owner, :release_metadata_publish)
    assert :ok = Task.await(create)
    assert {:ok, ["pending"]} = Log.list_sessions(tmp_dir)
  end

  test "create removes only its metadata when the journal races publication", %{tmp_dir: tmp_dir} do
    with_session_file_hook(
      fn
        :before_jsonl_publish, %{target: target} -> File.write!(target, "raced journal\n")
        _event, _paths -> :ok
      end,
      fn ->
        assert {:error, :already_exists} =
                 SessionFiles.create(tmp_dir, "raced-log", %{cwd: "/tmp/new"}, "/tmp/new")
      end
    )

    assert File.read!(jsonl_path(tmp_dir, "raced-log")) == "raced journal\n"
    refute File.exists?(meta_path(tmp_dir, "raced-log"))
  end

  test "rename moves jsonl and metadata together", %{tmp_dir: tmp_dir} do
    metadata = %{
      "cwd" => "/tmp/worktree",
      "branch" => "feature/session-files",
      "worktree" => true,
      "mcp_server_ids" => ["local"]
    }

    File.write!(jsonl_path(tmp_dir, "old"), "log\n")
    write_meta!(tmp_dir, "old", metadata)

    assert :ok = SessionFiles.rename(tmp_dir, "old", "new")

    assert File.read!(jsonl_path(tmp_dir, "new")) == "log\n"
    assert read_meta!(tmp_dir, "new") == metadata
    refute File.exists?(jsonl_path(tmp_dir, "old"))
    refute File.exists?(meta_path(tmp_dir, "old"))
  end

  test "rename moves retained child transcripts and runtime sidecars", %{tmp_dir: dir} do
    write_session!(dir, "old")
    child = write_child_artifacts!(jsonl_path(dir, "old"))

    assert :ok = SessionFiles.rename(dir, "old", "new")

    assert File.read!(Path.join(jsonl_path(dir, "new") <> ".subagents", "child/session.jsonl")) ==
             "child transcript\n"

    assert File.read!(
             Path.join(jsonl_path(dir, "new") <> ".subagents", "child/runtime/run.runtime")
           ) == "runtime evidence"

    refute File.exists?(child)
  end

  test "rename rolls child artifacts back when metadata publication fails", %{tmp_dir: dir} do
    write_session!(dir, "old")
    write_meta!(dir, "old", %{"cwd" => "/tmp/original"})
    child = write_child_artifacts!(jsonl_path(dir, "old"))

    with_session_file_hook(
      fn
        :before_meta_move, _ -> {:error, :injected_metadata_failure}
        _, _ -> :ok
      end,
      fn ->
        assert {:error, :injected_metadata_failure} = SessionFiles.rename(dir, "old", "new")
      end
    )

    assert File.read!(Path.join(child, "child/session.jsonl")) == "child transcript\n"
    assert File.exists?(jsonl_path(dir, "old"))
    refute File.exists?(jsonl_path(dir, "new"))
    refute File.exists?(jsonl_path(dir, "new") <> ".subagents")
  end

  test "rename preserves a child target created after preflight", %{tmp_dir: dir} do
    write_session!(dir, "old")
    write_child_artifacts!(jsonl_path(dir, "old"))
    target = jsonl_path(dir, "new") <> ".subagents"

    with_session_file_hook(
      fn
        :before_subagents_move, %{target: path} ->
          File.mkdir_p!(path)
          File.write!(Path.join(path, "foreign"), "racing owner")

        _, _ ->
          :ok
      end,
      fn ->
        assert {:error, :already_exists} = SessionFiles.rename(dir, "old", "new")
      end
    )

    assert File.read!(Path.join(target, "foreign")) == "racing owner"
    assert File.exists?(jsonl_path(dir, "old"))
    assert File.exists?(jsonl_path(dir, "old") <> ".subagents")
    refute File.exists?(jsonl_path(dir, "new"))
  end

  test "rename rollback does not claim a raced child directory when source had none", %{
    tmp_dir: dir
  } do
    write_session!(dir, "old")
    target = jsonl_path(dir, "new") <> ".subagents"

    with_session_file_hook(
      fn
        :before_meta_move, _ ->
          File.mkdir_p!(target)
          File.write!(Path.join(target, "foreign"), "racing owner")
          {:error, :injected_metadata_failure}

        _, _ ->
          :ok
      end,
      fn ->
        assert {:error, :injected_metadata_failure} = SessionFiles.rename(dir, "old", "new")
      end
    )

    assert File.read!(Path.join(target, "foreign")) == "racing owner"
    refute File.exists?(jsonl_path(dir, "old") <> ".subagents")
  end

  test "rename preserves foreign contents added after child target reservation", %{tmp_dir: dir} do
    source = write_session!(dir, "old")
    original_log = File.read!(source)
    child = write_child_artifacts!(source)
    target = jsonl_path(dir, "new") <> ".subagents"

    with_session_file_hook(
      fn
        :after_subagents_reserve, %{target: path} ->
          File.write!(Path.join(path, "foreign"), "racing owner")

        _, _ ->
          :ok
      end,
      fn ->
        assert {:error,
                {:subagents_cleanup_uncertain, {:error, rename_reason}, {:error, cleanup_reason},
                 ^target}} = SessionFiles.rename(dir, "old", "new")

        assert rename_reason in [:eexist, :enotempty]
        assert cleanup_reason in [:eexist, :enotempty]
      end
    )

    assert File.read!(Path.join(target, "foreign")) == "racing owner"
    assert File.read!(Path.join(child, "child/session.jsonl")) == "child transcript\n"
    assert File.read!(Path.join(child, "child/runtime/run.runtime")) == "runtime evidence"
    assert File.read!(source) == original_log
    refute File.exists?(jsonl_path(dir, "new"))
  end

  test "rename removes an empty child reservation when the operation hook fails", %{tmp_dir: dir} do
    source = write_session!(dir, "old")
    child = write_child_artifacts!(source)

    with_session_file_hook(
      fn
        :after_subagents_reserve, _ -> {:error, :injected_reservation_failure}
        _, _ -> :ok
      end,
      fn ->
        assert {:error, :injected_reservation_failure} = SessionFiles.rename(dir, "old", "new")
      end
    )

    assert File.exists?(source)
    assert File.exists?(child)
    refute File.exists?(jsonl_path(dir, "new") <> ".subagents")
  end

  @tag skip: not File.dir?("/dev/shm")
  test "cross-device adoption preserves foreign contents on child copy conflict", %{tmp_dir: dir} do
    source_dir = Path.join(dir, "source")
    File.mkdir_p!(source_dir)
    source = write_session!(source_dir, "session")
    original_log = File.read!(source)
    child = write_child_artifacts!(source)

    target_dir =
      Path.join("/dev/shm", "sigma-session-files-#{System.unique_integer([:positive])}")

    File.mkdir!(target_dir)
    on_exit(fn -> File.rm_rf!(target_dir) end)
    assert File.stat!(source_dir).major_device != File.stat!(target_dir).major_device
    target = jsonl_path(target_dir, "session") <> ".subagents"

    with_session_file_hook(
      fn
        :after_subagents_reserve, %{target: path} ->
          File.mkdir_p!(Path.join(path, "child"))
          File.write!(Path.join(path, "child/session.jsonl"), "foreign transcript\n")

        _, _ ->
          :ok
      end,
      fn ->
        assert {:error,
                {:subagents_cleanup_uncertain, {:error, :already_exists},
                 {:error, cleanup_reason},
                 ^target}} = SessionFiles.adopt(source_dir, target_dir, "session", dir)

        assert cleanup_reason in [:eexist, :enotempty]
      end
    )

    assert File.read!(Path.join(target, "child/session.jsonl")) == "foreign transcript\n"
    assert File.read!(Path.join(child, "child/session.jsonl")) == "child transcript\n"
    assert File.read!(Path.join(child, "child/runtime/run.runtime")) == "runtime evidence"
    assert File.read!(source) == original_log
    refute File.exists?(jsonl_path(target_dir, "session"))
    refute File.exists?(meta_path(target_dir, "session"))
  end

  test "adoption relocates child artifacts and rolls them back with failed source cleanup", %{
    tmp_dir: dir
  } do
    source = Path.join(dir, "source")
    target = Path.join(dir, "target")
    replacement = Path.join(dir, "replacement")
    File.mkdir_p!(source)
    File.mkdir_p!(replacement)
    write_session!(source, "session")
    child = write_child_artifacts!(jsonl_path(source, "session"))

    assert {:error, :injected_cleanup_failure} =
             SessionFiles.adopt(source, target, "session", replacement,
               operation_hook: fn
                 :before_adopt_source_cleanup, _ -> {:error, :injected_cleanup_failure}
                 _, _ -> :ok
               end
             )

    assert File.read!(Path.join(child, "child/runtime/run.runtime")) == "runtime evidence"
    refute File.exists?(jsonl_path(target, "session") <> ".subagents")

    assert :ok = SessionFiles.adopt(source, target, "session", replacement)

    assert File.read!(
             Path.join(jsonl_path(target, "session") <> ".subagents", "child/session.jsonl")
           ) == "child transcript\n"

    refute File.exists?(child)
  end

  test "artifact-only target conflicts block rename adoption and fork", %{tmp_dir: dir} do
    source = write_session!(dir, "source")
    target_artifacts = jsonl_path(dir, "target") <> ".subagents"
    File.mkdir_p!(target_artifacts)
    File.write!(Path.join(target_artifacts, "foreign"), "retained target")
    assert {:error, :already_exists} = SessionFiles.rename(dir, "source", "target")
    assert {:error, :already_exists} = SessionFiles.fork(dir, "source", "target", :all)

    target_dir = Path.join(dir, "adopted")
    File.mkdir_p!(jsonl_path(target_dir, "source") <> ".subagents")
    assert {:error, :already_exists} = SessionFiles.adopt(dir, target_dir, "source", dir)
    assert File.exists?(source)
    assert File.read!(Path.join(target_artifacts, "foreign")) == "retained target"
  end

  test "delete removes child artifacts and fork retains no child artifacts or roster", %{
    tmp_dir: dir
  } do
    source = write_session!(dir, "source")
    child = write_child_artifacts!(source)

    event = %{
      fact: :registered,
      event_id: "registered",
      revision: 1,
      observer_incarnation: "owner",
      data: %{
        agent_id: "child",
        agent_path: "/root/child",
        root_session_id: "source",
        parent_agent_id: "root",
        child_session_id: "child-session",
        origin_turn_id: "turn",
        origin_tool_call_id: "spawn",
        task: "child",
        depth: 1,
        agent_type: "default",
        run_id: "run",
        incarnation: 1,
        status: :pending_init,
        closure: :open
      }
    }

    writer =
      start_supervised!(
        {Sigma.Session.Writer, storage_id: source, session_id: "source", cwd: "/tmp/project"}
      )

    assert {:ok, _} = Sigma.Session.Writer.append(writer, {:subagent, event})
    assert {:ok, before_fork} = Log.snapshot(source)
    assert before_fork.subagents.agents != []

    assert {:ok, _} = SessionFiles.fork(dir, "source", "fork", :all)
    assert {:ok, forked} = Log.snapshot(jsonl_path(dir, "fork"))
    assert forked.subagents.agents == []
    refute File.exists?(jsonl_path(dir, "fork") <> ".subagents")
    assert File.exists?(child)
    assert :ok = SessionFiles.delete(dir, "source")
    refute File.exists?(child)
    assert File.exists?(jsonl_path(dir, "fork"))
  end

  defp write_child_artifacts!(root_jsonl) do
    directory = root_jsonl <> ".subagents"
    File.mkdir_p!(Path.join(directory, "child/runtime"))
    File.write!(Path.join(directory, "child/session.jsonl"), "child transcript\n")
    File.write!(Path.join(directory, "child/runtime/run.runtime"), "runtime evidence")
    directory
  end

  test "rename preserves metrics identity, ownership, and totals", %{tmp_dir: tmp_dir} do
    source_path = write_session!(tmp_dir, "old")
    assert {:ok, initial_snapshot} = Log.snapshot(source_path)
    stable_session_id = initial_snapshot.session_id

    :ok =
      Log.persist_event(
        source_path,
        {:request_finished,
         %{
           request_id: "own-request",
           session_id: stable_session_id,
           revision: 1,
           status: :completed,
           input_tokens_total: 7,
           output_tokens_total: 5
         }}
      )

    :ok =
      Log.persist_event(
        source_path,
        {:request_finished,
         %{
           request_id: "inherited-request",
           session_id: "parent-session",
           origin_session_id: "parent-session",
           revision: 1,
           status: :completed,
           input_tokens_total: 11,
           output_tokens_total: 2
         }}
      )

    write_meta!(tmp_dir, "old", %{"cwd" => "/tmp/project"})
    assert {:ok, before_snapshot} = Log.snapshot(source_path)
    before_projection = Metrics.snapshot(before_snapshot.metrics)

    assert before_projection.session_id == stable_session_id
    assert before_projection.own_usage.total_tokens == 12
    assert before_projection.inherited_usage.total_tokens == 13

    assert :ok = SessionFiles.rename(tmp_dir, "old", "new")
    assert {:ok, after_snapshot} = Log.snapshot(jsonl_path(tmp_dir, "new"))
    after_projection = Metrics.snapshot(after_snapshot.metrics)

    assert after_snapshot.session_id == stable_session_id
    assert after_snapshot.metrics == before_snapshot.metrics
    assert after_projection == before_projection
    assert after_projection.own_usage.total_tokens == 12
    assert after_projection.inherited_usage.total_tokens == 13
  end

  test "rename refuses an existing target jsonl", %{tmp_dir: tmp_dir} do
    File.write!(jsonl_path(tmp_dir, "old"), "old\n")
    File.write!(jsonl_path(tmp_dir, "new"), "new\n")
    write_meta!(tmp_dir, "old", %{"cwd" => "/tmp/old"})

    assert {:error, :already_exists} = SessionFiles.rename(tmp_dir, "old", "new")

    assert File.read!(jsonl_path(tmp_dir, "old")) == "old\n"
    assert File.read!(jsonl_path(tmp_dir, "new")) == "new\n"
    assert read_meta!(tmp_dir, "old") == %{"cwd" => "/tmp/old"}
  end

  test "rename refuses an existing target metadata file", %{tmp_dir: tmp_dir} do
    File.write!(jsonl_path(tmp_dir, "old"), "old\n")
    write_meta!(tmp_dir, "old", %{"cwd" => "/tmp/old"})
    write_meta!(tmp_dir, "new", %{"cwd" => "/tmp/new"})

    assert {:error, :already_exists} = SessionFiles.rename(tmp_dir, "old", "new")

    assert File.read!(jsonl_path(tmp_dir, "old")) == "old\n"
    assert read_meta!(tmp_dir, "old") == %{"cwd" => "/tmp/old"}
    assert read_meta!(tmp_dir, "new") == %{"cwd" => "/tmp/new"}
    refute File.exists?(jsonl_path(tmp_dir, "new"))
  end

  test "rename refuses a jsonl target created after preflight", %{tmp_dir: tmp_dir} do
    File.write!(jsonl_path(tmp_dir, "old"), "old\n")
    write_meta!(tmp_dir, "old", %{"cwd" => "/tmp/old"})

    with_session_file_hook(
      fn
        :before_jsonl_move, %{target: target} -> File.write!(target, "raced\n")
        _event, _paths -> :ok
      end,
      fn ->
        assert {:error, :already_exists} = SessionFiles.rename(tmp_dir, "old", "new")
      end
    )

    assert File.read!(jsonl_path(tmp_dir, "old")) == "old\n"
    assert File.read!(jsonl_path(tmp_dir, "new")) == "raced\n"
    assert read_meta!(tmp_dir, "old") == %{"cwd" => "/tmp/old"}
    refute File.exists?(meta_path(tmp_dir, "new"))
  end

  test "rename rolls back jsonl when metadata target appears after preflight", %{
    tmp_dir: tmp_dir
  } do
    File.write!(jsonl_path(tmp_dir, "old"), "old\n")
    write_meta!(tmp_dir, "old", %{"cwd" => "/tmp/old"})

    with_session_file_hook(
      fn
        :before_meta_move, %{target: target} ->
          File.write!(target, Formata.JSON.encode!(%{"cwd" => "/tmp/raced"}))

        _event, _paths ->
          :ok
      end,
      fn ->
        assert {:error, :already_exists} = SessionFiles.rename(tmp_dir, "old", "new")
      end
    )

    assert File.read!(jsonl_path(tmp_dir, "old")) == "old\n"
    refute File.exists?(jsonl_path(tmp_dir, "new"))
    assert read_meta!(tmp_dir, "old") == %{"cwd" => "/tmp/old"}
    assert read_meta!(tmp_dir, "new") == %{"cwd" => "/tmp/raced"}
  end

  test "rename reports a composite error when JSONL rollback loses a race", %{tmp_dir: tmp_dir} do
    File.write!(jsonl_path(tmp_dir, "old"), "original\n")
    write_meta!(tmp_dir, "old", %{"cwd" => "/tmp/old"})

    with_session_file_hook(
      fn
        :before_meta_move, %{target: target} ->
          File.write!(jsonl_path(tmp_dir, "old"), "racing owner\n")
          File.write!(target, Formata.JSON.encode!(%{"cwd" => "/tmp/raced"}))

        _event, _paths ->
          :ok
      end,
      fn ->
        assert {:error, {:rename_rollback_failed, {:error, :already_exists}, _rollback}} =
                 SessionFiles.rename(tmp_dir, "old", "new")
      end
    )

    assert File.read!(jsonl_path(tmp_dir, "old")) == "racing owner\n"
    assert File.read!(jsonl_path(tmp_dir, "new")) == "original\n"
  end

  test "delete removes jsonl and metadata together", %{tmp_dir: tmp_dir} do
    File.write!(jsonl_path(tmp_dir, "gone"), "log\n")
    write_meta!(tmp_dir, "gone", %{"cwd" => "/tmp/worktree"})

    assert :ok = SessionFiles.delete(tmp_dir, "gone")

    refute File.exists?(jsonl_path(tmp_dir, "gone"))
    refute File.exists?(meta_path(tmp_dir, "gone"))
  end

  test "delete preserves metadata when jsonl removal fails", %{tmp_dir: tmp_dir} do
    File.mkdir_p!(jsonl_path(tmp_dir, "broken"))
    metadata = %{"cwd" => "/tmp/worktree"}
    write_meta!(tmp_dir, "broken", metadata)

    assert {:error, _reason} = SessionFiles.delete(tmp_dir, "broken")

    assert read_meta!(tmp_dir, "broken") == metadata
    assert File.dir?(jsonl_path(tmp_dir, "broken"))
  end

  test "fork copies metadata and preserves worktree fields by default", %{tmp_dir: tmp_dir} do
    source_jsonl = jsonl_path(tmp_dir, "source")

    metadata = %{
      "cwd" => "/tmp/project/.trees/feature",
      "branch" => "feature",
      "worktree" => true,
      "mcp_server_ids" => ["project", "worktree"]
    }

    :ok = Log.persist_event(source_jsonl, {:agent_start, "/tmp/project"})
    :ok = Log.persist_event(source_jsonl, {:message_end, Message.user("msg_1", "hello")})

    :ok =
      Log.persist_event(
        source_jsonl,
        {:message_end, Message.assistant("msg_2", %{content: "done"})}
      )

    write_meta!(tmp_dir, "source", metadata)

    assert {:ok, _new_log_session_id} = SessionFiles.fork(tmp_dir, "source", "target", :all)

    assert %{"source" => "provisional", "auto_attempted" => false} =
             read_meta!(tmp_dir, "target")["title_state"]

    assert Map.delete(read_meta!(tmp_dir, "target"), "title_state") == metadata

    assert {:ok, entries} = JsonlFile.read(jsonl_path(tmp_dir, "target"))

    assert [%{"type" => "session", "cwd" => "/tmp/project/.trees/feature"} | _branch] =
             entries

    assert 1 == Enum.count(entries, &(&1["type"] == "session"))

    assert {:ok, [%Message{id: "msg_1"}, %Message{id: "msg_2"}]} =
             Log.replay(jsonl_path(tmp_dir, "target"))
  end

  test "fork refuses an existing target jsonl", %{tmp_dir: tmp_dir} do
    write_session!(tmp_dir, "source")
    File.write!(jsonl_path(tmp_dir, "target"), "existing\n")

    assert {:error, :already_exists} = SessionFiles.fork(tmp_dir, "source", "target", :all)

    assert File.read!(jsonl_path(tmp_dir, "target")) == "existing\n"
  end

  test "fork refuses an existing target metadata file", %{tmp_dir: tmp_dir} do
    write_session!(tmp_dir, "source")
    write_meta!(tmp_dir, "target", %{"cwd" => "/tmp/existing"})

    assert {:error, :already_exists} = SessionFiles.fork(tmp_dir, "source", "target", :all)

    refute File.exists?(jsonl_path(tmp_dir, "target"))
    assert read_meta!(tmp_dir, "target") == %{"cwd" => "/tmp/existing"}
  end

  test "fork refuses target metadata created after preflight and removes jsonl", %{
    tmp_dir: tmp_dir
  } do
    write_session!(tmp_dir, "source")
    write_meta!(tmp_dir, "source", %{"cwd" => "/tmp/source"})

    with_session_file_hook(
      fn
        :before_meta_publish, %{target: target} ->
          File.write!(target, Formata.JSON.encode!(%{"cwd" => "/tmp/raced"}))

        _event, _paths ->
          :ok
      end,
      fn ->
        assert {:error, :already_exists} = SessionFiles.fork(tmp_dir, "source", "target", :all)
      end
    )

    refute File.exists?(jsonl_path(tmp_dir, "target"))
    assert read_meta!(tmp_dir, "target") == %{"cwd" => "/tmp/raced"}
  end

  test "fork refuses a missing source jsonl", %{tmp_dir: tmp_dir} do
    write_meta!(tmp_dir, "source", %{"cwd" => "/tmp/source"})

    assert {:error, :enoent} = SessionFiles.fork(tmp_dir, "source", "target", :all)

    refute File.exists?(jsonl_path(tmp_dir, "target"))
    refute File.exists?(meta_path(tmp_dir, "target"))
  end

  test "fork rewrites copied metadata cwd only when explicitly requested", %{tmp_dir: tmp_dir} do
    source_jsonl = jsonl_path(tmp_dir, "source")

    metadata = %{
      "cwd" => "/tmp/project/.trees/feature",
      "branch" => "feature",
      "worktree" => true,
      "mcp_server_ids" => ["project", "worktree"]
    }

    :ok = Log.persist_event(source_jsonl, {:agent_start, "/tmp/project"})
    write_meta!(tmp_dir, "source", metadata)

    assert {:ok, _new_log_session_id} =
             SessionFiles.fork(tmp_dir, "source", "target", :all, rewrite_cwd: "/tmp/project")

    assert Map.delete(read_meta!(tmp_dir, "target"), "title_state") == %{
             metadata
             | "cwd" => "/tmp/project"
           }

    assert {:ok, entries} = JsonlFile.read(jsonl_path(tmp_dir, "target"))
    assert [%{"type" => "session", "cwd" => "/tmp/project"} | _branch] = entries
  end

  test "fork records an explicit target title without changing inherited metadata", %{
    tmp_dir: tmp_dir
  } do
    write_session!(tmp_dir, "source")
    write_meta!(tmp_dir, "source", %{"cwd" => "/tmp/project", "branch" => "main"})

    assert {:ok, _new_log_session_id} =
             SessionFiles.fork(tmp_dir, "source", "target", :all, title: "Investigate parser")

    assert %{"source" => "manual", "auto_attempted" => false} =
             read_meta!(tmp_dir, "target")["title_state"]

    assert Map.delete(read_meta!(tmp_dir, "target"), "title_state") == %{
             "cwd" => "/tmp/project",
             "branch" => "main",
             "title" => "Investigate parser"
           }
  end

  test "adopt relocates conversation bytes and preserves structural metadata", %{tmp_dir: tmp_dir} do
    source_dir = Path.join(tmp_dir, "source-sessions")
    target_dir = Path.join(tmp_dir, "target-sessions")
    replacement_cwd = Path.join(tmp_dir, "replacement-repo")
    File.mkdir_p!(source_dir)
    File.mkdir_p!(replacement_cwd)
    source_jsonl = write_session!(source_dir, "orphan")

    metadata = %{
      "cwd" => "/missing/original",
      "branch" => "feature/adopt",
      "worktree" => true,
      "mcp_server_ids" => ["local"]
    }

    write_meta!(source_dir, "orphan", metadata)
    conversation_bytes = File.read!(source_jsonl)

    assert :ok =
             SessionFiles.adopt(
               source_dir,
               target_dir,
               "orphan",
               replacement_cwd
             )

    refute File.exists?(jsonl_path(source_dir, "orphan"))
    refute File.exists?(meta_path(source_dir, "orphan"))
    assert File.read!(jsonl_path(target_dir, "orphan")) == conversation_bytes

    assert read_meta!(target_dir, "orphan") ==
             %{metadata | "cwd" => Path.expand(replacement_cwd)}
  end

  test "adopt refuses target conflicts without changing the source", %{tmp_dir: tmp_dir} do
    source_dir = Path.join(tmp_dir, "source-sessions")
    target_dir = Path.join(tmp_dir, "target-sessions")
    replacement_cwd = Path.join(tmp_dir, "replacement-repo")
    File.mkdir_p!(source_dir)
    File.mkdir_p!(target_dir)
    File.mkdir_p!(replacement_cwd)
    source_jsonl = write_session!(source_dir, "orphan")
    write_meta!(source_dir, "orphan", %{"cwd" => "/missing/original"})
    File.write!(jsonl_path(target_dir, "orphan"), "existing target\n")
    source_before = File.read!(source_jsonl)

    assert {:error, :already_exists} =
             SessionFiles.adopt(source_dir, target_dir, "orphan", replacement_cwd)

    assert File.read!(source_jsonl) == source_before
    assert read_meta!(source_dir, "orphan") == %{"cwd" => "/missing/original"}
    assert File.read!(jsonl_path(target_dir, "orphan")) == "existing target\n"
  end

  test "adopt rolls target publication back when source cleanup fails", %{tmp_dir: tmp_dir} do
    source_dir = Path.join(tmp_dir, "source-sessions")
    target_dir = Path.join(tmp_dir, "target-sessions")
    replacement_cwd = Path.join(tmp_dir, "replacement-repo")
    File.mkdir_p!(source_dir)
    File.mkdir_p!(replacement_cwd)
    source_jsonl = write_session!(source_dir, "orphan")
    write_meta!(source_dir, "orphan", %{"cwd" => "/missing/original", "branch" => "main"})
    source_before = File.read!(source_jsonl)

    hook = fn
      :before_adopt_source_cleanup, _paths -> {:error, :injected_cleanup_failure}
      _event, _paths -> :ok
    end

    assert {:error, :injected_cleanup_failure} =
             SessionFiles.adopt(source_dir, target_dir, "orphan", replacement_cwd,
               operation_hook: hook
             )

    assert File.read!(source_jsonl) == source_before

    assert read_meta!(source_dir, "orphan") == %{
             "cwd" => "/missing/original",
             "branch" => "main"
           }

    refute File.exists?(jsonl_path(target_dir, "orphan"))
    refute File.exists?(meta_path(target_dir, "orphan"))
    assert Path.wildcard(Path.join(target_dir, ".*.tmp")) == []
  end

  test "adopt never deletes a target created by a publication race", %{tmp_dir: tmp_dir} do
    source_dir = Path.join(tmp_dir, "source-sessions")
    target_dir = Path.join(tmp_dir, "target-sessions")
    replacement_cwd = Path.join(tmp_dir, "replacement-repo")
    File.mkdir_p!(source_dir)
    File.mkdir_p!(replacement_cwd)
    source_jsonl = write_session!(source_dir, "orphan")
    write_meta!(source_dir, "orphan", %{"cwd" => "/missing/original"})
    source_before = File.read!(source_jsonl)

    with_session_file_hook(
      fn
        :before_jsonl_publish, %{target: target} -> File.write!(target, "racing owner\n")
        _event, _paths -> :ok
      end,
      fn ->
        assert {:error, :already_exists} =
                 SessionFiles.adopt(source_dir, target_dir, "orphan", replacement_cwd)
      end
    )

    assert File.read!(source_jsonl) == source_before
    assert File.read!(jsonl_path(target_dir, "orphan")) == "racing owner\n"
    refute File.exists?(meta_path(target_dir, "orphan"))
  end

  test "update_metadata updates existing metadata while preserving other keys", %{
    tmp_dir: tmp_dir
  } do
    jsonl_path = jsonl_path(tmp_dir, "test-update")
    meta_path = meta_path(tmp_dir, "test-update")
    File.write!(jsonl_path, "session header\n")

    File.write!(
      meta_path,
      Formata.JSON.encode!(%{
        "cwd" => "/path/to/project",
        "title" => "Old Title",
        "branch" => "main"
      })
    )

    assert :ok = SessionFiles.update_metadata(tmp_dir, "test-update", %{"title" => "New Title"})

    assert %{"source" => "manual"} = read_meta!(tmp_dir, "test-update")["title_state"]

    assert Map.delete(read_meta!(tmp_dir, "test-update"), "title_state") == %{
             "cwd" => "/path/to/project",
             "title" => "New Title",
             "branch" => "main"
           }
  end

  test "update_metadata creates metadata file if missing when journal exists", %{tmp_dir: tmp_dir} do
    jsonl_path = jsonl_path(tmp_dir, "missing-meta")
    File.write!(jsonl_path, "session header\n")

    assert :ok =
             SessionFiles.update_metadata(tmp_dir, "missing-meta", %{"title" => "Created Title"})

    assert %{"source" => "manual"} = read_meta!(tmp_dir, "missing-meta")["title_state"]

    assert Map.delete(read_meta!(tmp_dir, "missing-meta"), "title_state") == %{
             "title" => "Created Title"
           }
  end

  test "update_metadata rejects invalid session id and non-existent journal", %{tmp_dir: tmp_dir} do
    assert {:error, :invalid_session_id} =
             SessionFiles.update_metadata(tmp_dir, "../escape", %{"title" => "Bad"})

    assert {:error, :enoent} =
             SessionFiles.update_metadata(tmp_dir, "does-not-exist", %{"title" => "Bad"})
  end

  test "update_metadata cleans up temp file when rename fails", %{tmp_dir: tmp_dir} do
    jsonl_path = jsonl_path(tmp_dir, "fail-replace")
    File.write!(jsonl_path, "session header\n")

    with_session_file_hook(
      fn
        :before_meta_update, _paths -> {:error, :simulated_failure}
        _event, _paths -> :ok
      end,
      fn ->
        assert {:error, :simulated_failure} =
                 SessionFiles.update_metadata(tmp_dir, "fail-replace", %{"title" => "Failed"})
      end
    )

    temp_files =
      tmp_dir
      |> File.ls!()
      |> Enum.filter(&String.ends_with?(&1, ".tmp"))

    assert temp_files == []
  end

  test "update_metadata returns error and preserves corrupt metadata intact", %{tmp_dir: tmp_dir} do
    jsonl_path = jsonl_path(tmp_dir, "corrupt-meta")
    meta_path = meta_path(tmp_dir, "corrupt-meta")
    File.write!(jsonl_path, "session header\n")
    File.write!(meta_path, "not valid json {")

    assert {:error, :invalid_session_metadata} =
             SessionFiles.update_metadata(tmp_dir, "corrupt-meta", %{"title" => "New Title"})

    assert File.read!(meta_path) == "not valid json {"
  end

  defp jsonl_path(dir, id), do: Path.join(dir, "#{id}.jsonl")
  defp meta_path(dir, id), do: Path.join(dir, "#{id}.meta.json")

  defp write_meta!(dir, id, metadata) do
    File.write!(meta_path(dir, id), Formata.JSON.encode!(metadata))
  end

  defp write_session!(dir, id) do
    jsonl_path = jsonl_path(dir, id)
    :ok = Log.persist_event(jsonl_path, {:agent_start, "/tmp/project"})
    :ok = Log.persist_event(jsonl_path, {:message_end, Message.user("msg_1", "hello")})

    :ok =
      Log.persist_event(
        jsonl_path,
        {:message_end, Message.assistant("msg_2", %{content: "done"})}
      )

    jsonl_path
  end

  defp with_session_file_hook(hook, fun) do
    Process.put({SessionFiles, :operation_hook}, hook)

    try do
      fun.()
    after
      Process.delete({SessionFiles, :operation_hook})
    end
  end

  defp read_meta!(dir, id) do
    dir
    |> meta_path(id)
    |> File.read!()
    |> Formata.JSON.decode!()
  end
end
