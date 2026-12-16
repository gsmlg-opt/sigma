defmodule Sigma.Agent.TurnDiffStoreTest do
  use ExUnit.Case, async: true

  alias Sigma.Agent.Backplane.TurnDiffStore
  alias Sigma.Agent.{Message, Runtime}
  alias Sigma.Coding.TurnDiff
  alias Sigma.Session.{Log, SessionFiles}

  @moduletag :tmp_dir

  test "a damaged historical diff cannot be silently replaced on the next turn", %{tmp_dir: dir} do
    path = Path.join(dir, "source.jsonl")
    file = TurnDiffStore.path(path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "truncated")
    assert {:error, _} = TurnDiffStore.put_turn(path, diff(dir, "new", ["a"]))
    assert File.read!(file) == "truncated"
    assert {:error, :invalid_turn_diffs} = TurnDiffStore.fork(path, Path.join(dir, "new.jsonl"))
    future = ~s({"version":99,"turns":{}})
    File.write!(file, future)
    assert {:error, _} = TurnDiffStore.put_turn(path, diff(dir, "new", ["a"]))
    assert File.read!(file) == future
  end

  test "a Code Mode call can only expose patches from its own selected assistant messages",
       %{tmp_dir: dir} do
    path = Path.join(dir, "source.jsonl")
    exec = code_call("exec", "e")
    wait = code_call("wait", "w")
    stored = diff(dir, "t", ["n1", "n2"])
    identified = Map.put(stored, "nested_patch_parents", %{"n1" => exec.id, "n2" => wait.id})
    :ok = TurnDiffStore.put_turn(path, identified)
    assert [] = TurnDiffStore.project_turns(path, [exec])
    assert [] = TurnDiffStore.project_turns(path, [code_call("exec_command", "e"), wait])
    assert [^identified] = TurnDiffStore.project_turns(path, [exec, wait])

    # Older records cannot identify nested calls across a partial turn.
    :ok = TurnDiffStore.put_turn(path, stored)

    done =
      Message.assistant("done", %{metadata: %{turn_id: "t"}, content: "done", stop_reason: :stop})

    assert [] = TurnDiffStore.project_turns(path, [exec])
    assert [] = TurnDiffStore.project_turns(path, [done])
    assert [^stored] = TurnDiffStore.project_turns(path, [exec, wait, done])
  end

  test "malformed patch results stay unconfirmed" do
    for file <- [1, %{"path" => %{}}, %{"path" => "abc", "action" => []}, %{"path" => ""}] do
      text = Formata.JSON.encode!(%{"status" => "applied", "files" => [file]})
      [turn] = TurnDiffStore.project_turns(nil, [call("t", "id")], %{"id" => {text, false}})
      assert turn["unconfirmed_patch_calls"] == ["id"]
      assert turn["files"] == []
    end
  end

  test "native unknown outcomes stay distinct from failures even when the error flag is set" do
    unknown = ~s({"error":{"class":"unknown_outcome","message":"contents may have changed"}})
    error = ~s({"error":{"class":"validation","message":"bad patch"}})

    for flag <- [false, true] do
      [turn] =
        TurnDiffStore.project_turns(nil, [call("t", "a"), call("t", "b")], %{
          "a" => {unknown, flag},
          "b" => {error, flag}
        })

      assert turn["unconfirmed_patch_calls"] == ["a"]
      assert turn["failed_patch_calls"] == ["b"]
      assert turn["files"] == []
    end
  end

  test "a selected branch cannot show a superseded answer or a later patch from the same turn",
       %{tmp_dir: dir} do
    path = Path.join(dir, "source.jsonl")
    old = diff(dir, "old", ["a"])
    current = diff(dir, "new", ["b", "c"])
    :ok = TurnDiffStore.put_turn(path, old)
    :ok = TurnDiffStore.put_turn(path, current)
    before = File.read!(TurnDiffStore.path(path))

    assert [^old] = TurnDiffStore.project_turns(path, [call("old", "a")])
    assert [] = TurnDiffStore.project_turns(path, [Message.user("prompt", "start")])
    assert [partial] = TurnDiffStore.project_turns(path, [call("new", "b")])
    assert partial["unconfirmed_patch_calls"] == ["b"]
    assert partial["files"] == []
    assert [^current] = TurnDiffStore.project_turns(path, [call("new", "b"), call("new", "c")])
    assert File.read!(TurnDiffStore.path(path)) == before
  end

  test "a fork carries only selected, independent net diffs across source removal", %{
    tmp_dir: dir
  } do
    on_exit(fn ->
      if pid = Runtime.lookup(dir, :supervisor) do
        DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
      end
    end)

    :ok = SessionFiles.create(dir, "source", %{}, dir)
    {:ok, path} = SessionFiles.jsonl_path(dir, "source")
    {:ok, target} = SessionFiles.jsonl_path(dir, "target")

    for turn <- ["one", "two"] do
      for msg <- [
            Message.user("ask-" <> turn, "edit"),
            call(turn, turn),
            result(turn, turn),
            Message.assistant("done-" <> turn, %{content: "done", metadata: %{turn_id: turn}})
          ] do
        :ok = Log.persist_event(path, {:message_end, msg})
      end

      :ok = TurnDiffStore.put_turn(path, diff(dir, turn, [turn]))
    end

    original = TurnDiffStore.load(path)["one"]
    {:ok, source} = Log.snapshot(path)

    assert {:ok, _} =
             Runtime.fork_session(dir, "source", "target", dir, "done-one",
               operation_id: "fork-first-turn",
               expected_source_revision: length(source.branch_entry_ids) + 1,
               expected_source_leaf: source.active_leaf_id
             )

    assert :ok = SessionFiles.delete(dir, "source")
    assert %{"one" => ^original} = saved = TurnDiffStore.load(target)
    assert map_size(saved) == 1
    assert {:ok, fork} = Log.snapshot(target)
    assert [^original] = TurnDiffStore.project_turns(target, fork.display_messages)
  end

  test "a reused call id does not confirm an unfinished patch in another turn" do
    [first, second] =
      TurnDiffStore.project_turns(nil, [
        call("first", "id"),
        result("first", "id"),
        call("second", "id")
      ])

    assert first["confirmed_patch_calls"] == ["id"]
    assert second["unconfirmed_patch_calls"] == ["id"]
    assert second["files"] == []
  end

  test "a live patch result needs an unambiguous owner" do
    messages = [call("first", "id"), call("second", "id")]
    value = {~s({"status":"applied","files":[{"path":"changed"}]}), false, []}
    [first, second] = TurnDiffStore.project_turns(nil, messages, %{"id" => value})
    assert first["unconfirmed_patch_calls"] == ["id"]
    assert second["unconfirmed_patch_calls"] == ["id"]
    [first, second] = TurnDiffStore.project_turns(nil, messages, %{{"second", "id"} => value})
    assert first["unconfirmed_patch_calls"] == ["id"]
    assert second["confirmed_patch_calls"] == ["id"]
    assert [only] = TurnDiffStore.project_turns(nil, [hd(messages)], %{"id" => value})
    assert only["confirmed_patch_calls"] == ["id"]
  end

  test "history ignores orphaned results and keeps the first matching outcome" do
    patch = call("t", "a")
    success = result("t", "a")
    [early] = TurnDiffStore.project_turns(nil, [success, patch])
    assert early["unconfirmed_patch_calls"] == ["a"]

    for id <- ["again", success.id] do
      duplicate = %{success | id: id, is_error: true}
      [settled] = TurnDiffStore.project_turns(nil, [patch, success, duplicate])
      assert settled["confirmed_patch_calls"] == ["a"]
    end
  end

  test "two turns can share both the call id and the result message id" do
    success = result("first", "id")
    failure = %{result("second", "id") | id: success.id, is_error: true}

    [first, second] =
      TurnDiffStore.project_turns(nil, [
        call("first", "id"),
        success,
        call("second", "id"),
        failure
      ])

    assert first["confirmed_patch_calls"] == ["id"]
    assert [%{"path" => "first"}] = first["files"]
    assert second["failed_patch_calls"] == ["id"]
    assert second["files"] == []
  end

  test "a previous snapshot cannot stand for a newer successful patch", %{tmp_dir: dir} do
    path = Path.join(dir, "source.jsonl")
    :ok = TurnDiffStore.put_turn(path, diff(dir, "t", ["a"]))

    messages = [
      call("t", "a"),
      result("t", "a"),
      call("t", "b"),
      %{result("t", "b") | id: "b-result"}
    ]

    [turn] = TurnDiffStore.project_turns(path, messages)
    assert turn["evidence"] == "legacy_tool_result_only"
    assert turn["confirmed_patch_calls"] == ["a", "b"]
    assert turn["total_additions"] == nil
  end

  test "malformed stored files fall back to journal evidence without rewriting the sidecar", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "source.jsonl")
    file = TurnDiffStore.path(path)
    File.mkdir_p!(Path.dirname(file))
    saved = diff(dir, "t", ["a"])
    [valid] = saved["files"]

    for entry <- [
          1
          | Enum.map(
              ~w(path action old_path patch content_unavailable_reason),
              &Map.put(valid, &1, %{})
            )
        ] do
      corrupt = put_in(saved, ["files"], [entry])
      bytes = Formata.JSON.encode!(%{"version" => 1, "turns" => %{"t" => corrupt}})
      File.write!(file, bytes)
      [projected] = TurnDiffStore.project_turns(path, [call("t", "a"), result("t", "a")])
      assert projected["evidence"] == "legacy_tool_result_only"
      assert [%{"path" => "t", "patch" => nil}] = projected["files"]
      assert {:error, :invalid_turn_diffs} = TurnDiffStore.put_turn(path, saved)
      assert File.read!(file) == bytes
    end
  end

  defp call(turn, id) do
    Message.assistant("call-" <> turn <> id, %{
      metadata: %{turn_id: turn},
      content: [
        %{type: :tool_call, name: "apply_patch", id: id, input_kind: :custom, arguments: "patch"}
      ]
    })
  end

  defp code_call(name, id) do
    Message.assistant(id, %{
      metadata: %{turn_id: "t"},
      content: [%{type: :tool_call, name: name, id: id, arguments: %{}}]
    })
  end

  defp result(turn, id) do
    text = Formata.JSON.encode!(%{"status" => "applied", "files" => [%{"path" => turn}]})

    Message.tool_result("result-" <> turn, %{
      metadata: %{turn_id: turn},
      tool_call_id: id,
      tool_name: "apply_patch",
      content: [%{type: :text, text: text}],
      is_error: false
    })
  end

  defp diff(dir, turn, ids) do
    Enum.reduce(ids, TurnDiff.new(turn, dir), fn id, acc ->
      TurnDiff.record_confirmed(acc, id, [
        %{kind: :add, path: id, destination: nil, before_bytes: :absent, after_bytes: "changed\n"}
      ])
    end)
    |> TurnDiff.snapshot()
  end
end
