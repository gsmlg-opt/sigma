defmodule Sigma.Agent.TurnContextTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @model %{id: "initial", provider: "fixture", api: "fixture", context_window: 16_384}

  defmodule Provider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      send(params.options[:test_pid], {:request, params.model, params.context.messages})

      message = %{
        role: :assistant,
        content: [%{type: :text, text: "done"}],
        model: params.model.id,
        provider: params.model.provider,
        usage: %{input: 45, output: 1, total_tokens: 46},
        stop_reason: :stop,
        timestamp: System.system_time(:millisecond)
      }

      [{:start, %{message | content: []}}, {:done, :stop, message}]
    end
  end

  setup %{tmp_dir: dir} do
    owner = self()

    on_event = fn
      {:message_end, %{role: :user, content: "first"}} ->
        send(owner, {:writing, self()})

        receive do
          {:append, result} -> result
        end

      _ ->
        :ok
    end

    agent =
      start_supervised!(
        {Sigma.Agent,
         model: @model,
         provider: Provider,
         hook_specs: [],
         options: [test_pid: owner],
         on_event: on_event,
         backplane_runtime_path: Path.join(dir, "runtime")}
      )

    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, %{turn_id: turn}} = Sigma.Agent.prompt(agent, "first")
    assert_receive {:writing, worker}
    %{agent: agent, turn: turn, worker: worker}
  end

  test "strict steering cannot enter a cancelling turn", c do
    owner = self()
    resource = %{root: c.tmp_dir, release: fn -> send(owner, :released) end}
    assert {:cancelling, _} = Sigma.Agent.cancel(c.agent)

    assert {:rejected, :turn_mismatch} =
             Sigma.Agent.steer(c.agent, "too late",
               expected_turn_id: c.turn,
               prepared_resources: [resource]
             )

    assert_received :released
    send(c.worker, {:append, :ok})
    assert_receive {:turn_cancelled}
    refute_received :released
    assert Sigma.Agent.status(c.agent).steering_queue_count == 0
  end

  for outcome <- [:cancelled, :failed] do
    test "unconsumed strict steering expires before a follow-up after #{outcome}", c do
      owner = self()
      resource = %{root: c.tmp_dir, release: fn -> send(owner, :released) end}

      assert {:queued_as_steering, %{message_id: id}} =
               Sigma.Agent.steer(c.agent, "only first",
                 expected_turn_id: c.turn,
                 prepared_resources: [resource]
               )

      assert {:queued_as_follow_up, %{turn_id: next}} = Sigma.Agent.follow_up(c.agent, "next")

      case unquote(outcome) do
        :cancelled ->
          assert {:cancelling, _} = Sigma.Agent.cancel(c.agent)
          send(c.worker, {:append, :ok})
          assert_receive {:turn_cancelled}

        :failed ->
          send(c.worker, {:append, {:error, :disk_full}})
          assert_receive {:turn_failed, _}
      end

      assert_receive {:turn_completed, ^next}
      assert_received {:prompt_rejected, ^id, :turn_mismatch}
      assert_received :released
      refute_received :released
      refute_received {:prompt_consumed, :steering, %{message_id: ^id}}
      assert Sigma.Agent.status(c.agent).steering_queue_count == 0
      refute Enum.any?(Sigma.Agent.messages(c.agent), &(&1.id == id))
    end
  end

  test "a strict message consumed on its target turn is not rejected at settlement", c do
    assert {:queued_as_steering, %{message_id: id}} =
             Sigma.Agent.steer(c.agent, "within turn", expected_turn_id: c.turn)

    send(c.worker, {:append, :ok})
    assert_receive {:prompt_consumed, :steering, %{message_id: ^id, turn_id: turn}}
    assert turn == c.turn
    assert_receive {:turn_completed, ^turn}
    refute_received {:prompt_rejected, ^id, _}
    assert Enum.count(Sigma.Agent.messages(c.agent), &(&1.id == id)) == 1
  end

  test "retry metadata without a separate display checkpoint uses the current transcript", c do
    send(c.worker, {:append, :ok})
    assert_receive {:turn_completed, _}
    prefix = Sigma.Agent.messages(c.agent)

    assert {:accepted, %{turn_id: turn}} =
             Sigma.Agent.prompt(c.agent, "again", retry_of_turn_id: c.turn)

    assert_receive {:retry_committed, ^turn, display}
    assert Enum.drop(display, -1) == prefix
    assert List.last(display).content == "again"
    assert_receive {:turn_completed, ^turn}
  end

  test "completion keeps the next model and the actual previous request measurement", c do
    model = %{@model | id: "replacement", context_window: 8192}

    for n <- 1..10, do: Sigma.Agent.set_model(c.agent, %{@model | id: "choice-#{n}"})

    assert :ok =
             Sigma.Agent.change_provider(c.agent, Provider, model, [test_pid: self()], fn ->
               :ok
             end)

    changed = Sigma.Agent.status(c.agent).context_snapshot
    assert changed.model == model
    send(c.worker, {:append, :ok})
    assert_receive {:request, @model, _}
    assert_receive {:agent_end, _}
    status = Sigma.Agent.status(c.agent)
    assert status.context_snapshot.model == model
    assert status.context_snapshot.source == :model_change
    assert status.context_snapshot.stale
    assert status.context_snapshot.last_request_input_tokens == 45
    assert status.context_snapshot.context_revision > changed.context_revision
    assert status.context_policy.context_window == 8192

    assert {:accepted, _} = Sigma.Agent.prompt(c.agent, "next")
    assert_receive {:request, ^model, _}
    assert_receive {:agent_end, _}
  end
end
