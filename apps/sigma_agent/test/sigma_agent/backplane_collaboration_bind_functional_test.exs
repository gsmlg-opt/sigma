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

    assert {:accepted, %{turn_id: failed_turn}} =
             Sigma.Agent.prompt(handle.agent, "Fail bind once")

    # CodexResources starts during prepare_root. Suspend SkillResources as
    # soon as that host exists so bind exceeds its 5s caller timeout after
    # the native Session is reserved.
    {skills, reserved_session} = capture_and_suspend_skills!(host)
    await_reserved!(reserved_session)
    await_bind_timeout!(host)
    assert :ok = :sys.resume(skills)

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

    assert Enum.any?(snapshot.messages, fn message ->
             message.role == :assistant and
               Enum.any?(message.content, &(&1[:text] == "Bind recovered"))
           end)

    refute_receive {:turn_error, _}, 0
    refute_receive {:collaboration_bind_provider, _, _}, 0
  end

  defp capture_and_suspend_skills!(host) do
    await!(
      fn ->
        Enum.find_value(Process.list(), fn pid ->
          if owned_codex_resources?(pid, host) do
            case bind_owners(pid) do
              {skills, session} ->
                assert :ok = :sys.suspend(skills)
                {skills, session}

              nil ->
                nil
            end
          end
        end)
      end,
      5_000
    )
  end

  defp owned_codex_resources?(pid, host) do
    with {:dictionary, dict} <- Process.info(pid, :dictionary),
         {Sigma.Agent.Backplane.CodexResources, :init, 1} <- dict[:"$initial_call"],
         {:monitors, monitors} <- Process.info(pid, :monitors) do
      {:process, host} in monitors
    else
      _ -> false
    end
  end

  defp bind_owners(pid) do
    try do
      state = :sys.get_state(pid, 20)

      if is_map(state) and is_pid(state[:skill_resources]) and is_pid(state[:session]) do
        {state.skill_resources, state.session}
      end
    catch
      :exit, _ -> nil
    end
  end

  defp await_reserved!(session) do
    await!(
      fn ->
        Process.alive?(session) and Session.status(session).phase in [:reserved, :active]
      end,
      2_000
    )
  end

  defp await_bind_timeout!(host) do
    await!(
      fn ->
        match?({:ok, %{available: false}}, Subagents.snapshot(host))
      end,
      8_000
    )
  end

  defp await!(fun, remaining)

  defp await!(_fun, 0), do: flunk("timed out waiting for collaboration bind owners")

  defp await!(fun, remaining) do
    case fun.() do
      nil ->
        Process.sleep(1)
        await!(fun, remaining - 1)

      false ->
        Process.sleep(1)
        await!(fun, remaining - 1)

      result ->
        result
    end
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(error), do: inspect(error)
end
