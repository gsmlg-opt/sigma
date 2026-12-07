defmodule Sigma.Agent.LifecycleHooksTest do
  @moduledoc """
  Counting hook verification for B3 lifecycle contract (`docs/contracts/codex-hooks.md`):
  - `SessionStart` fires ONCE before the first admitted prompt (not on mount/attach/history read/fork write)
  - Explicit `clear` / `fork` lifecycle boundaries pass `source: "clear"` / `"fork"`
  - In-place compaction fires `PreCompact` then post-commit `PostCompact`, never a second `SessionStart`
  """
  use ExUnit.Case, async: false

  alias Sigma.Agent
  alias Sigma.Coding.Hooks.Spec
  alias Sigma.Session.{Log, SessionFiles, Writer}

  defmodule HookTestProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      text =
        if params.purpose == :compaction,
          do: "Compacted summary of conversation.",
          else: "Hello back."

      msg = %{
        role: :assistant,
        content: [%{type: :text, text: text}],
        model: "hook-model",
        provider: "hook-provider",
        api: "mock",
        usage: %{
          input: 5,
          output: 5,
          cache_read: 0,
          cache_write: 0,
          total_tokens: 10,
          cost: %{total: 0.0}
        },
        stop_reason: :stop,
        timestamp: System.system_time(:millisecond)
      }

      [{:start, %{msg | content: []}}, {:text_delta, 0, text, msg}, {:done, :stop, msg}]
    end
  end

  setup do
    {tmp, 0} = System.cmd("/bin/pwd", ["-P"], cd: System.tmp_dir!())

    base =
      Path.join(String.trim(tmp), "sigma-lifecycle-hooks-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base)
    log_file = Path.join(base, "hook_events.jsonl")

    hook_script = Path.join(base, "record_hook.sh")

    File.write!(hook_script, """
    #!/bin/sh
    cat >> #{inspect(log_file)}
    printf '\\n' >> #{inspect(log_file)}
    exit 0
    """)

    File.chmod!(hook_script, 0o755)

    specs =
      for event <- [:session_start, :pre_compact, :post_compact] do
        %Spec{
          event: event,
          matcher: :any,
          handler: %Spec.Command{cmd: hook_script, timeout_ms: 5_000},
          origin: {:project, Path.join(base, ".pi/hooks.json")},
          dialect: :codex,
          trusted?: true
        }
      end

    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base, log_file: log_file, specs: specs}
  end

  defp read_hook_events(log_file) do
    case File.read(log_file) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.map(&Formata.JSON.decode!/1)

      {:error, :enoent} ->
        []
    end
  end

  defp stop_safe(pid) do
    try do
      if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000)
    catch
      :exit, _ -> :ok
    end
  end

  defp wait_idle(agent, attempts \\ 40) do
    Enum.reduce_while(1..attempts, :ok, fn _, _ ->
      if Agent.status(agent).phase in [:idle, :completed, :failed, :cancelled] do
        {:halt, :ok}
      else
        Process.sleep(25)
        {:cont, :ok}
      end
    end)
  end

  test "SessionStart fires once before first admitted prompt with startup/clear/fork sources, and compaction fires PreCompact -> PostCompact",
       %{base: base, log_file: log_file, specs: specs} do
    sessions_dir = Path.join(base, "sessions")
    File.mkdir_p!(sessions_dir)
    :ok = SessionFiles.create(sessions_dir, "s1", %{}, base)
    {:ok, jsonl1} = SessionFiles.jsonl_path(sessions_dir, "s1")
    {:ok, writer1} = Writer.start_link(storage_id: jsonl1, session_id: "s1", cwd: base)

    {:ok, agent1} =
      Agent.start_link(
        session_id: "s1",
        model: %{id: "hook-model", api: "mock", provider: "mock"},
        provider: HookTestProvider,
        options: [],
        tools: [],
        native_tools: false,
        native_plugins: nil,
        mcp_servers: %{},
        hook_specs: specs,
        writer: writer1,
        transcript_path: jsonl1,
        cwd: base
      )

    # Merely starting, subscribing, and reading history must NOT fire SessionStart
    :ok = Agent.subscribe(agent1)
    assert {:ok, _snap} = Log.snapshot(jsonl1)
    assert read_hook_events(log_file) == []

    # First prompt -> SessionStart fires once with source: "startup"
    assert {:accepted, _} = Agent.prompt(agent1, "First prompt")
    assert_receive {:turn_completed, _}, 5_000
    assert_receive {:agent_end, _}, 5_000

    assert [%{"hook_event_name" => "SessionStart", "source" => "startup"}] =
             read_hook_events(log_file)

    # Second prompt on same session must NOT fire SessionStart again
    assert {:accepted, _} = Agent.prompt(agent1, "Second prompt")
    assert_receive {:turn_completed, _}, 5_000
    assert_receive {:agent_end, _}, 5_000

    assert length(read_hook_events(log_file)) == 1

    # In-place manual compaction fires PreCompact then PostCompact (no second SessionStart)
    wait_idle(agent1)
    assert :ok = Agent.begin_session_operation(agent1)

    try do
      assert {:ok, _compacted} = Agent.compact(agent1, force: true)
    after
      Agent.end_session_operation(agent1)
    end

    events_after_compact = read_hook_events(log_file)

    assert Enum.map(events_after_compact, & &1["hook_event_name"]) == [
             "SessionStart",
             "PreCompact",
             "PostCompact"
           ]

    stop_safe(agent1)
    stop_safe(writer1)

    # Writing a fork journal and reading its history must NOT fire SessionStart
    {:ok, _header_id} =
      SessionFiles.fork(sessions_dir, "s1", "s_fork", :all,
        fallback_cwd: base,
        session_start_source: "fork"
      )

    {:ok, fork_jsonl} = SessionFiles.jsonl_path(sessions_dir, "s_fork")
    assert {:ok, fork_snap} = Log.snapshot(fork_jsonl)
    assert length(read_hook_events(log_file)) == 3

    # Opening forked session with resume_source: :fork fires SessionStart once on first prompt
    {:ok, fork_writer} =
      Writer.start_link(storage_id: fork_jsonl, session_id: "s_fork", cwd: base)

    {:ok, fork_agent} =
      Agent.start_link(
        session_id: "s_fork",
        model: %{id: "hook-model", api: "mock", provider: "mock"},
        provider: HookTestProvider,
        options: [],
        tools: [],
        native_tools: false,
        native_plugins: nil,
        mcp_servers: %{},
        hook_specs: specs,
        messages: fork_snap.messages,
        resume_source: :fork,
        writer: fork_writer,
        transcript_path: fork_jsonl,
        cwd: base
      )

    :ok = Agent.subscribe(fork_agent)
    assert length(read_hook_events(log_file)) == 3
    assert {:accepted, _} = Agent.prompt(fork_agent, "Prompt after fork")
    assert_receive {:turn_completed, _}, 5_000
    assert_receive {:agent_end, _}, 5_000

    stop_safe(fork_agent)
    stop_safe(fork_writer)

    # Cleared session with resume_source: :clear fires SessionStart once with source: "clear"
    :ok = SessionFiles.create(sessions_dir, "s_clear", %{"session_start_source" => "clear"}, base)
    {:ok, clear_jsonl} = SessionFiles.jsonl_path(sessions_dir, "s_clear")

    {:ok, clear_writer} =
      Writer.start_link(storage_id: clear_jsonl, session_id: "s_clear", cwd: base)

    {:ok, clear_agent} =
      Agent.start_link(
        session_id: "s_clear",
        model: %{id: "hook-model", api: "mock", provider: "mock"},
        provider: HookTestProvider,
        options: [],
        tools: [],
        native_tools: false,
        native_plugins: nil,
        mcp_servers: %{},
        hook_specs: specs,
        resume_source: :clear,
        writer: clear_writer,
        transcript_path: clear_jsonl,
        cwd: base
      )

    :ok = Agent.subscribe(clear_agent)
    assert {:accepted, _} = Agent.prompt(clear_agent, "Prompt after clear")
    assert_receive {:turn_completed, _}, 5_000
    assert_receive {:agent_end, _}, 5_000

    stop_safe(clear_agent)
    stop_safe(clear_writer)

    final_events = read_hook_events(log_file)

    assert Enum.map(final_events, &{&1["hook_event_name"], &1["source"]}) == [
             {"SessionStart", "startup"},
             {"PreCompact", nil},
             {"PostCompact", nil},
             {"SessionStart", "fork"},
             {"SessionStart", "clear"}
           ]
  end
end
