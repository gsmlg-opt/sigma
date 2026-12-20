defmodule Sigma.Agent.BackplaneCollaborationBindFunctionalTest do
  use ExUnit.Case, async: false

  alias Backplane.AgentRuntime.Codex.Session
  alias Sigma.Agent.Backplane.GoalStore
  alias Sigma.Agent.{Runtime, Subagents}
  alias Sigma.Session.{Log, Writer}

  @moduletag :tmp_dir
  @moduletag :collaboration_bind_functional

  defmodule Provider do
    @behaviour Sigma.Ai.Provider

    def stream(params) do
      send(params.options[:test_pid], {:collaboration_bind_provider, self(), params})

      receive do
        :finish_collaboration_bind ->
          message = %{
            role: :assistant,
            content: [%{type: :text, text: "Bind recovered"}],
            timestamp: System.system_time(:millisecond),
            usage: %{input: 5, output: 2, total_tokens: 7},
            stop_reason: :stop,
            api: "openai-responses",
            model: "collaboration-bind",
            provider: "collaboration-bind"
          }

          [{:start, %{message | content: []}}, {:done, :stop, message}]
      end
    end
  end

  test "a collaboration bind timeout closes the reserved Session before a subsequent real prompt",
       %{tmp_dir: dir} do
    path = Path.join(dir, "source.jsonl")
    goal_root = Path.join(path <> ".subagents", "goal")

    assert {:ok, handle} =
             Runtime.get_session(dir, "source",
               cwd: dir,
               transcript_path: path,
               native_tools: true,
               native_plugins: nil,
               native_memory_root: Path.join(dir, "memories"),
               provider: Provider,
               model: %{
                 id: "collaboration-bind",
                 provider: "collaboration-bind",
                 api: "openai-responses"
               },
               tools: [],
               hook_specs: [],
               permission_config: %{default: :allow, rules: %{}},
               options: [test_pid: self()]
             )

    on_exit(fn ->
      case Runtime.lookup(dir, :supervisor) do
        nil -> :ok
        pid -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
      end

      assert :ok = GoalStore.retire(goal_root)
    end)

    assert :ok = Sigma.Agent.subscribe(handle.agent)
    writer = Runtime.lookup(dir, "source", :writer)
    host = Runtime.lookup(dir, "source", :subagents)

    # Stop the first generation before its bind task starts. Once the task
    # exits, cleanup must wait for the real, still-reserved Session.
    assert :ok = :sys.install(host, {:bind_probe, &observe_bind/3, {:prepare, self()}})

    assert {:accepted, %{turn_id: failed_turn}} =
             Sigma.Agent.prompt(handle.agent, "Fail bind once")

    assert_receive {:skills_suspended, skills, reserved_session}, 5_000

    try do
      assert_receive {:bind_timeout, ^reserved_session}, 8_000
      assert %{phase: :reserved} = Session.status(reserved_session)
      assert {:ok, %{available: false}} = Subagents.snapshot(host)
      refute_receive {:collaboration_bind_provider, _, _}, 0
    after
      :ok = :sys.resume(skills)
    end

    assert_receive {:turn_error, error}, 60_000
    refute_receive {:collaboration_bind_provider, _, _}, 0
    assert error_message(error) =~ "subagent control operation failed"
    assert_receive {:agent_end, _}, 60_000

    assert is_pid(reserved_session)
    refute Process.alive?(reserved_session)
    assert {:ok, %{available: true}} = Subagents.snapshot(host)
    assert {:ok, %{status: :confirmed}} = Subagents.close(host)
    refute Process.alive?(reserved_session)

    assert {:accepted, %{turn_id: next_turn}} =
             Sigma.Agent.prompt(handle.agent, "Continue after the bind timeout")

    refute next_turn == failed_turn
    refute_receive {:turn_error, %{message: "runtime run not found"}}, 0

    assert_receive {:collaboration_bind_provider, provider, %{turn_id: ^next_turn}}, 60_000

    assert {:ok, ready_tree} =
             Subagents.message_board_context(host, "/root", %{
               run_id: next_turn,
               incarnation: 1
             })

    refute ready_tree.root_binding.session == reserved_session
    assert %{phase: :active} = Session.status(ready_tree.root_binding.session)
    send(provider, :finish_collaboration_bind)
    assert_receive {:agent_end, _}, 60_000
    assert Sigma.Agent.status(handle.agent).phase == :completed
    assert {:ok, _} = Writer.flush(writer)
    assert {:ok, snapshot} = Log.snapshot(path)

    assert Enum.count(snapshot.messages, fn message ->
             message.role == :assistant and
               Enum.any?(message.content, &(&1[:text] == "Bind recovered"))
           end) == 1

    refute_receive {:turn_error, _}, 0
    refute_receive {:collaboration_bind_provider, _, _}, 0
  end

  defp observe_bind(
         {:prepare, test},
         {:in, {ref, {:ok, %{codex_resources: resources, session: session}}}},
         _host
       )
       when is_reference(ref) do
    %{skill_resources: skills} = :sys.get_state(resources)
    :ok = :sys.suspend(skills)
    send(test, {:skills_suspended, skills, session})
    {:binding, test, resources, session}
  end

  defp observe_bind(
         {:binding, test, resources, session},
         {:in,
          {:DOWN, _, :process, _, {:timeout, {GenServer, :call, [resources, {:bind, _, _}, _]}}}},
         _host
       ) do
    send(test, {:bind_timeout, session})
    :done
  end

  defp observe_bind(state, _event, _host), do: state

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(error), do: inspect(error)
end
