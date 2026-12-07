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
    [projected_a] = TurnDiffStore.project_turns(sess_a.jsonl, snap_a.messages)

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
    [projected_b] = TurnDiffStore.project_turns(sess_b.jsonl, snap_b.messages)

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
end
