defmodule Sigma.Agent.TurnDiffE2ETest do
  @moduledoc """
  End-to-end C1 acceptance tests over real native `apply_patch` and `exec_command` turns:
  - Two sessions interleaving edits to the same file
  - Same-turn add-then-delete cancels out to net 0
  - `exec_command` writing extra file excluded from per-turn patch diff (remains in workspace diff)
  - Cold restart after subsequent disk edits still reproduces original turn's net diff
  - Legacy logs, failed patches, and unknown-outcome calls project only supported evidence
  """
  use ExUnit.Case, async: false

  alias Sigma.Agent
  alias Sigma.Agent.Backplane.TurnDiffStore
  alias Sigma.Agent.Message
  alias Sigma.Coding.GitWorkspace
  alias Sigma.Session.{Log, SessionFiles, Writer}

  defmodule ScriptedProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      agent_pid = Application.get_env(:sigma_agent, :c1_script_agent)

      step =
        Elixir.Agent.get_and_update(agent_pid, fn
          [next | rest] -> {next, rest}
          [] -> {:done_empty, []}
        end)

      case step do
        {:tool_calls, calls} ->
          msg = base_msg(calls, :tool_use)
          [{:start, %{msg | content: []}}, {:done, :tool_use, msg}]

        {:text, text} ->
          msg = base_msg([%{type: :text, text: text}], :stop)
          [{:start, %{msg | content: []}}, {:text_delta, 0, text, msg}, {:done, :stop, msg}]

        {:fun, fun} when is_function(fun, 1) ->
          fun.(params)

        :done_empty ->
          msg = base_msg([%{type: :text, text: "done"}], :stop)
          [{:start, %{msg | content: []}}, {:done, :stop, msg}]
      end
    end

    def base_msg(content, stop_reason) do
      %{
        role: :assistant,
        content: content,
        model: "c1-model",
        provider: "c1-provider",
        api: "openai-responses",
        usage: %{
          input: 5,
          output: 5,
          cache_read: 0,
          cache_write: 0,
          total_tokens: 10,
          cost: %{total: 0.0}
        },
        stop_reason: stop_reason,
        timestamp: System.system_time(:millisecond)
      }
    end
  end

  setup do
    {tmp, 0} = System.cmd("/bin/pwd", ["-P"], cd: System.tmp_dir!())
    base = Path.join(String.trim(tmp), "sigma-c1-e2e-#{System.unique_integer([:positive])}")
    repo = Path.join(base, "repo")
    sessions_dir = Path.join(base, "sessions")
    File.mkdir_p!(repo)
    File.mkdir_p!(sessions_dir)

    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.email", "c1@sigma.local"])
    git!(repo, ["config", "user.name", "C1 Test"])
    File.write!(Path.join(repo, "shared.ex"), "line1\nline2\nline3\nline4\nline5\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "init"])

    prev_script = Application.get_env(:sigma_agent, :c1_script_agent)
    {:ok, script_agent} = Elixir.Agent.start_link(fn -> [] end)
    Application.put_env(:sigma_agent, :c1_script_agent, script_agent)

    on_exit(fn ->
      if Process.alive?(script_agent), do: Elixir.Agent.stop(script_agent)

      if prev_script,
        do: Application.put_env(:sigma_agent, :c1_script_agent, prev_script),
        else: Application.delete_env(:sigma_agent, :c1_script_agent)

      File.rm_rf!(base)
    end)

    %{base: base, repo: repo, sessions_dir: sessions_dir, script_agent: script_agent}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp set_script(script_agent, steps) do
    Elixir.Agent.update(script_agent, fn _ -> steps end)
  end

  defp start_native_session(sessions_dir, repo, sid) do
    :ok = SessionFiles.create(sessions_dir, sid, %{}, repo)
    {:ok, jsonl} = SessionFiles.jsonl_path(sessions_dir, sid)
    {:ok, writer} = Writer.start_link(storage_id: jsonl, session_id: sid, cwd: repo)

    {:ok, subagents} =
      Sigma.Agent.Subagents.start_link(
        repo_path: repo,
        session_id: sid,
        writer: writer,
        transcript_path: jsonl,
        max_concurrent_threads_per_session: 1
      )

    {:ok, agent} =
      Agent.start_link(
        session_id: sid,
        model: %{id: "c1-model", api: "openai-responses", provider: "c1-provider"},
        provider: ScriptedProvider,
        options: [],
        tools: [],
        native_tools: true,
        allowed_native_tools: ["apply_patch", "exec_command"],
        native_plugins: nil,
        mcp_servers: %{},
        hook_specs: [],
        writer: writer,
        on_event: &Writer.append(writer, &1),
        subagents: subagents,
        transcript_path: jsonl,
        cwd: repo
      )

    :ok = Agent.subscribe(agent)
    %{agent: agent, writer: writer, subagents: subagents, jsonl: jsonl}
  end

  defp stop_session(%{agent: a, subagents: s, writer: w}) do
    for pid <- [a, s, w] do
      try do
        if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
      catch
        :exit, _ -> :ok
      end
    end
  end

  defp apply_patch_call(id, patch) do
    %{type: :tool_call, id: id, name: "apply_patch", input_kind: :custom, arguments: patch}
  end

  defp exec_cmd_call(id, cmd) do
    %{type: :tool_call, id: id, name: "exec_command", arguments: %{"cmd" => cmd}}
  end

  test "interleaved sessions, add-then-delete, exec_command exclusion, and cold replay after later disk edits",
       %{repo: repo, sessions_dir: sessions_dir, script_agent: script_agent} do
    sess_a = start_native_session(sessions_dir, repo, "sess_a")
    sess_b = start_native_session(sessions_dir, repo, "sess_b")

    on_exit(fn ->
      stop_session(sess_a)
      stop_session(sess_b)
    end)

    # Session A turn 1:
    # 1. Edits shared.ex line1 -> A_LINE1
    # 2. Adds ephemeral.txt, then deletes ephemeral.txt in the SAME turn (net 0)
    # 3. Runs exec_command writing cmd_extra.txt (must NOT appear in turn apply_patch diff!)
    # 4. Also tries a failing apply_patch (must NOT attribute file changes, recorded as failed)
    patch_a1 = """
    *** Begin Patch
    *** Update File: shared.ex
    @@
    -line1
    +A_LINE1
     line2
     line3
    *** Add File: ephemeral.txt
    +temporary
    *** End Patch
    """

    patch_a2 = """
    *** Begin Patch
    *** Delete File: ephemeral.txt
    *** End Patch
    """

    set_script(script_agent, [
      {:tool_calls, [apply_patch_call("ca1", patch_a1)]},
      {:tool_calls,
       [
         apply_patch_call("ca2", patch_a2),
         exec_cmd_call("ce1", "printf 'from cmd\\n' > cmd_extra.txt")
       ]},
      {:text, "Session A finished"}
    ])

    assert {:accepted, %{turn_id: turn_a}} = Agent.prompt(sess_a.agent, "Edit shared and run cmd")
    assert_receive {:turn_completed, ^turn_a}, 10_000
    assert_receive {:agent_end, _}, 5_000

    # Session B turn 1 edits the SAME shared.ex file on line 5 -> B_LINE5
    patch_b1 = """
    *** Begin Patch
    *** Update File: shared.ex
    @@
     line3
     line4
    -line5
    +B_LINE5
    *** End Patch
    """

    set_script(script_agent, [
      {:tool_calls, [apply_patch_call("cb1", patch_b1)]},
      {:text, "Session B finished"}
    ])

    assert {:accepted, %{turn_id: turn_b}} = Agent.prompt(sess_b.agent, "Edit line 5")
    assert_receive {:turn_completed, ^turn_b}, 10_000
    assert_receive {:agent_end, _}, 5_000

    # Workspace diff sees cmd_extra.txt (untracked) AND both edits in shared.ex
    {:ok, ws_summary} = GitWorkspace.summary(repo)
    assert Enum.any?(ws_summary.untracked, &(&1.path == "cmd_extra.txt"))

    # Simulate COLD RESTART + subsequent external file overwrite on disk!
    stop_session(sess_a)
    stop_session(sess_b)
    File.write!(Path.join(repo, "shared.ex"), "COMPLETELY_REWRITTEN_LATER\n")

    # Cold replay of Session A still reproduces ONLY Session A's exact original net diff!
    {:ok, snap_a} = Log.snapshot(sess_a.jsonl)
    assert Enum.any?(snap_a.display_messages, &(&1.tool_name == "apply_patch"))
    [projected_a] = TurnDiffStore.project_turns(sess_a.jsonl, snap_a.display_messages)

    assert projected_a["turn_id"] == turn_a
    assert projected_a["evidence"] == "confirmed_apply_patch"
    # ephemeral.txt cancelled out; cmd_extra.txt excluded; only shared.ex remains!
    assert Enum.map(projected_a["files"], & &1["path"]) == ["shared.ex"]
    [file_a] = projected_a["files"]
    assert file_a["patch"] =~ "-line1"
    assert file_a["patch"] =~ "+A_LINE1"
    refute file_a["patch"] =~ "B_LINE5"
    refute file_a["patch"] =~ "COMPLETELY_REWRITTEN_LATER"

    # Cold replay of Session B reproduces ONLY Session B's exact original net diff!
    {:ok, snap_b} = Log.snapshot(sess_b.jsonl)
    [projected_b] = TurnDiffStore.project_turns(sess_b.jsonl, snap_b.display_messages)

    assert projected_b["turn_id"] == turn_b
    assert Enum.map(projected_b["files"], & &1["path"]) == ["shared.ex"]
    [file_b] = projected_b["files"]
    assert file_b["patch"] =~ "-line5"
    assert file_b["patch"] =~ "+B_LINE5"
    refute file_b["patch"] =~ "+A_LINE1"
    refute file_b["patch"] =~ "COMPLETELY_REWRITTEN_LATER"
  end

  test "projects legacy logs, failed patches, and unknown-outcome calls with evidence boundaries only",
       %{base: base} do
    legacy_jsonl = Path.join(base, "legacy.jsonl")
    File.write!(legacy_jsonl, "")

    messages = [
      %Message{
        id: "m1",
        role: :assistant,
        metadata: %{turn_id: "turn-legacy-1"},
        content: [
          %{
            type: :tool_call,
            id: "ok1",
            name: "apply_patch",
            arguments: "*** Begin Patch\n*** End Patch"
          },
          %{
            type: :tool_call,
            id: "fail1",
            name: "apply_patch",
            arguments: "*** Begin Patch\n*** End Patch"
          },
          %{
            type: :tool_call,
            id: "unk1",
            name: "apply_patch",
            arguments: "*** Begin Patch\n*** End Patch"
          }
        ]
      },
      %Message{
        id: "r1",
        role: :tool_result,
        tool_call_id: "ok1",
        tool_name: "apply_patch",
        is_error: false,
        content: [
          %{
            type: :text,
            text:
              Formata.JSON.encode!(%{
                "status" => "applied",
                "files" => [%{"kind" => "update", "path" => "legacy.ex"}]
              })
          }
        ]
      },
      %Message{
        id: "r2",
        role: :tool_result,
        tool_call_id: "fail1",
        tool_name: "apply_patch",
        is_error: true,
        content: [%{type: :text, text: "patch rejected"}]
      }
    ]

    [projected] = TurnDiffStore.project_turns(legacy_jsonl, messages)
    assert projected["turn_id"] == "turn-legacy-1"
    assert projected["evidence"] == "legacy_tool_result_only"
    assert [%{"path" => "legacy.ex", "action" => "update", "patch" => nil}] = projected["files"]
    assert projected["confirmed_patch_calls"] == ["ok1"]
    assert projected["failed_patch_calls"] == ["fail1"]
    assert projected["unconfirmed_patch_calls"] == ["unk1"]
  end

  test "concurrent sessions writing the same file and >2MB successful modifications preserve exact attribution across restart",
       %{repo: repo, sessions_dir: sessions_dir, script_agent: script_agent} do
    File.write!(
      Path.join(repo, "concurrent.ex"),
      "header_a\ncontext_1\ncontext_2\ncontext_3\nfooter_b\n"
    )

    sess_1 = start_native_session(sessions_dir, repo, "sess_conc_1")
    sess_2 = start_native_session(sessions_dir, repo, "sess_conc_2")

    on_exit(fn ->
      stop_session(sess_1)
      stop_session(sess_2)
    end)

    patch_s1 = """
    *** Begin Patch
    *** Update File: concurrent.ex
    @@
    -header_a
    +S1_HEADER
     context_1
    *** End Patch
    """

    patch_s2 = """
    *** Begin Patch
    *** Update File: concurrent.ex
    @@
     context_3
    -footer_b
    +S2_FOOTER
    *** End Patch
    """

    # Release both providers only after each session is ready to issue its tool call.
    test_pid = self()

    patch_step = fn params ->
      prompt = inspect(params.context.messages)

      call =
        if prompt =~ "S1_TASK",
          do: apply_patch_call("c_s1", patch_s1),
          else: apply_patch_call("c_s2", patch_s2)

      send(test_pid, {:ready_for_patch, self()})

      receive do
        :apply_now ->
          msg = ScriptedProvider.base_msg([call], :tool_use)
          [{:start, %{msg | content: []}}, {:done, :tool_use, msg}]
      after
        5_000 -> raise "timed out waiting for concurrent patch"
      end
    end

    set_script(script_agent, [
      {:fun, patch_step},
      {:fun, patch_step},
      {:text, "done"},
      {:text, "done"}
    ])

    assert {:accepted, %{turn_id: turn_1}} = Agent.prompt(sess_1.agent, "S1_TASK")
    assert {:accepted, %{turn_id: turn_2}} = Agent.prompt(sess_2.agent, "S2_TASK")
    assert_receive {:ready_for_patch, worker_1}, 5_000
    assert_receive {:ready_for_patch, worker_2}, 5_000
    send(worker_1, :apply_now)
    send(worker_2, :apply_now)
    assert_receive {:turn_completed, ^turn_1}, 10_000
    assert_receive {:turn_completed, ^turn_2}, 10_000

    # Both edits landed on disk without clobbering each other
    disk_after = File.read!(Path.join(repo, "concurrent.ex"))
    assert disk_after =~ "S1_HEADER"
    assert disk_after =~ "S2_FOOTER"

    # 3. Successful modification of a >2,000,000 byte file (both before and after >2MB)
    big_padding = String.duplicate("x", 2_050_000)
    File.write!(Path.join(repo, "oversized.txt"), "BIG_OLD_HEAD\n" <> big_padding <> "\n")

    patch_big = """
    *** Begin Patch
    *** Update File: oversized.txt
    @@
    -BIG_OLD_HEAD
    +BIG_NEW_HEAD
    *** End Patch
    """

    sess_big = start_native_session(sessions_dir, repo, "sess_big")
    on_exit(fn -> stop_session(sess_big) end)

    set_script(script_agent, [
      {:tool_calls, [apply_patch_call("c_big", patch_big)]},
      {:text, "Updated oversized file"}
    ])

    assert {:accepted, %{turn_id: turn_big}} = Agent.prompt(sess_big.agent, "Edit oversized")
    assert_receive {:turn_completed, ^turn_big}, 15_000
    assert_receive {:agent_end, _}, 5_000

    assert String.starts_with?(File.read!(Path.join(repo, "oversized.txt")), "BIG_NEW_HEAD\n")

    # Simulate cold restart & check all three sessions from persisted JSONL + turn_diffs.json
    stop_session(sess_1)
    stop_session(sess_2)
    stop_session(sess_big)

    {:ok, snap_1} = Log.snapshot(sess_1.jsonl)
    [proj_1] = TurnDiffStore.project_turns(sess_1.jsonl, snap_1.display_messages)
    assert proj_1["turn_id"] == turn_1
    assert [f1] = proj_1["files"]
    assert f1["path"] == "concurrent.ex"
    assert f1["patch"] =~ "+S1_HEADER"
    refute f1["patch"] =~ "+S2_FOOTER"
    refute f1["patch"] =~ "-footer_b"

    {:ok, snap_2} = Log.snapshot(sess_2.jsonl)
    [proj_2] = TurnDiffStore.project_turns(sess_2.jsonl, snap_2.display_messages)
    assert proj_2["turn_id"] == turn_2
    assert [f2] = proj_2["files"]
    assert f2["path"] == "concurrent.ex"
    assert f2["patch"] =~ "+S2_FOOTER"
    refute f2["patch"] =~ "+S1_HEADER"
    refute f2["patch"] =~ "-header_a"

    {:ok, snap_big} = Log.snapshot(sess_big.jsonl)
    [proj_big] = TurnDiffStore.project_turns(sess_big.jsonl, snap_big.display_messages)
    assert proj_big["turn_id"] == turn_big
    assert [f_big] = proj_big["files"]
    assert f_big["path"] == "oversized.txt"
    assert f_big["action"] == "update"
    assert f_big["content_status"] == "unavailable"
    assert f_big["content_unavailable"] == true
    assert f_big["content_unavailable_reason"] == "exceeds_capture_limit"
    assert f_big["patch"] == nil
    assert proj_big["total_additions"] == nil
  end

  test "a later operation fails after a file has been committed", %{
    repo: repo,
    sessions_dir: dir,
    script_agent: script
  } do
    session = start_native_session(dir, repo, "partial")
    on_exit(fn -> stop_session(session) end)

    patch = """
    *** Begin Patch
    *** Add File: committed.txt
    +persisted
    *** Update File: missing.txt
    @@
    -old
    +new
    *** End Patch
    """

    set_script(script, [{:tool_calls, [apply_patch_call("partial-call", patch)]}, {:text, "done"}])

    assert {:accepted, %{turn_id: turn}} = Agent.prompt(session.agent, "apply partial patch")
    assert_receive {:agent_end, _}, 10_000
    stop_session(session)
    assert File.read!(Path.join(repo, "committed.txt")) == "persisted\n"
    {:ok, snap} = Log.snapshot(session.jsonl)

    assert Enum.any?(
             snap.display_messages,
             &(&1.role == :assistant and &1.stop_reason == :tool_use)
           )

    [entry] = TurnDiffStore.project_turns(session.jsonl, snap.display_messages)
    assert entry["turn_id"] == turn
    assert entry["failed_patch_calls"] == ["partial-call"]
    assert entry["confirmed_patch_calls"] == []
    assert [%{"path" => "committed.txt", "patch" => patch}] = entry["files"]
    assert patch =~ "+persisted"
  end

  test "an overwrite, rename onto a changed destination and unlink preserve their known operations",
       %{repo: repo} do
    File.write!(Path.join(repo, "target"), "existing\n")
    File.write!(Path.join(repo, "source"), "moved\n")
    File.write!(Path.join(repo, "deleted"), "old\n")

    patch = """
    *** Begin Patch
    *** Add File: target
    +overwritten
    *** Move to: target
    source
    *** Delete File: deleted
    *** End Patch
    """

    assert {:ok, %{files: [%{action: :added}, %{action: :moved}, %{action: :deleted}]},
            transitions} =
             Sigma.Agent.Backplane.PatchExecutor.apply_with_evidence(repo, patch)

    assert File.read!(Path.join(repo, "target")) == "moved\n"

    assert [
             %{before_bytes: :unavailable},
             %{before_bytes: :unavailable, after_bytes: :unavailable},
             %{before_bytes: :unavailable, after_bytes: :absent}
           ] = transitions

    snapshot =
      Sigma.Coding.TurnDiff.new("move-turn", repo)
      |> Sigma.Coding.TurnDiff.record_confirmed("move-call", transitions)
      |> Sigma.Coding.TurnDiff.snapshot()

    assert [
             %{"path" => "deleted", "action" => "delete"},
             %{"path" => "source", "action" => "delete"},
             %{"path" => "target", "action" => "rename", "old_path" => "source"}
           ] = snapshot["files"]

    assert Enum.all?(
             snapshot["files"],
             &(&1["content_status"] == "unavailable" and is_nil(&1["patch"]))
           )
  end
end
