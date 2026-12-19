defmodule Sigma.Agent.BackplaneCommandHandleFunctionalTest do
  use ExUnit.Case, async: false

  alias Backplane.AgentRuntime.{Command, Error}
  alias Sigma.Agent.{Runtime, Subagents}
  alias Sigma.Agent.Backplane.{ChildIO, PlainCommand, Store}
  alias Sigma.Session.Log

  @moduletag :tmp_dir

  defmodule Provider do
    @behaviour Sigma.Ai.Provider

    def stream(params) do
      send(params.options[:test_pid], {:command_handle_provider, self(), params})

      receive do
        {:command_handle_response, content} ->
          reason = if Enum.any?(content, &(&1.type == :tool_call)), do: :tool_use, else: :stop

          message = %{
            role: :assistant,
            content: content,
            stop_reason: reason,
            usage: %{input: 1, output: 1, total_tokens: 2},
            model: "test",
            provider: "test",
            api: "openai-responses",
            timestamp: System.system_time(:millisecond)
          }

          [{:start, %{message | content: []}}, {:done, reason, message}]
      end
    end
  end

  setup %{tmp_dir: dir} do
    on_exit(fn ->
      case Runtime.lookup(dir, :supervisor) do
        nil -> :ok
        pid -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
      end
    end)

    path = Path.join(dir, "command-handles.jsonl")

    assert {:ok, handle} =
             Runtime.get_session(dir, "command-handles",
               cwd: dir,
               transcript_path: path,
               provider: Provider,
               model: %{id: "test", provider: "test", api: "openai-responses"},
               native_tools: true,
               native_memory_root: Path.join(dir, "memories"),
               tools: [],
               hook_specs: [],
               options: [test_pid: self()]
             )

    :ok = Sigma.Agent.subscribe(handle.agent)
    assert {:accepted, _} = Sigma.Agent.prompt(handle.agent, "Finish a retained command")
    %{agent: handle.agent, path: path, dir: dir, provider: provider!()}
  end

  @tag timeout: 45_000
  test "initial wait yields a retained command and the same turn finishes it through stdin", c do
    send_call(c.provider, "exec_command", %{
      "cmd" => "printf started; read -r answer; printf 'finished:%s' \"$answer\"",
      "yield_time_ms" => 1_800_000
    })

    provider = provider!(c.provider.params.session_id, 32_000)

    assert %{"status" => "running", "session_id" => handle, "command_id" => handle} =
             provider |> result!("exec_command") |> value!()

    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle,
        "chars" => "answer\n",
        "yield_time_ms" => 1_000
      })

    assert %{
             "command_id" => ^handle,
             "exit_code" => 0,
             "output" => "finished:answer",
             "cleanup_status" => "confirmed"
           } = provider |> result!("write_stdin") |> value!()

    finish!(provider)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed

    assert {:ok, saved} = Log.snapshot(c.path)

    assert Enum.count(
             saved.messages,
             &(&1.role == :tool_result and &1.tool_name == "exec_command")
           ) ==
             1
  end

  test "EOF closes a real command input and retains its output and cleanup", c do
    provider =
      call!(c.provider, "exec_command", %{
        "cmd" => "printf READY; cat; printf END",
        "yield_time_ms" => 20
      })

    assert %{"status" => "running", "session_id" => handle} =
             provider |> result!("exec_command") |> value!()

    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle,
        "chars" => "payload",
        "yield_time_ms" => 20
      })

    assert %{"status" => "running"} = provider |> result!("write_stdin") |> value!()

    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle,
        "chars" => "",
        "eof" => true,
        "yield_time_ms" => 5_000
      })

    completed = result!(provider, "write_stdin")
    refute completed.is_error

    assert %{"status" => "completed", "exit_code" => 0, "cleanup_status" => "confirmed"} =
             value!(completed)

    assert value!(completed)["output"] =~ "END"
    provider = call!(provider, "exec_command", %{"cmd" => "printf after-eof"})
    next = result!(provider, "exec_command")
    refute next.is_error
    assert value!(next)["output"] == "after-eof"
    finish!(provider)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed
  end

  test "unsupported PTY EOF rejects nonempty input before writing and the same turn continues",
       c do
    provider =
      call!(c.provider, "exec_command", %{
        "cmd" => "stty -echo; printf 'ready\\n'; read line; printf '%s' \"$line\"",
        "tty" => true,
        "yield_time_ms" => 500
      })

    assert %{"status" => "running", "session_id" => handle, "output" => initial_output} =
             provider |> result!("exec_command") |> value!()

    provider = wait_pty_ready(provider, handle, initial_output)

    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle,
        "chars" => "must-not-write\n",
        "eof" => true
      })

    error = result!(provider, "write_stdin")
    assert error.is_error
    assert value!(error)["error"]["class"] == "unsupported_capability"

    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle,
        "chars" => "accepted\n",
        "yield_time_ms" => 5_000
      })

    completed = result!(provider, "write_stdin")
    refute completed.is_error

    assert %{"status" => "completed", "exit_code" => 0, "output" => "accepted"} =
             value!(completed)

    finish!(provider)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed
  end

  defp wait_pty_ready(provider, handle, output) do
    if String.contains?(output, "ready") do
      provider
    else
      provider =
        call!(provider, "write_stdin", %{
          "session_id" => handle,
          "chars" => "",
          "yield_time_ms" => 500
        })

      %{"output" => next_output} = provider |> result!("write_stdin") |> value!()
      wait_pty_ready(provider, handle, output <> next_output)
    end
  end

  test "a completed command handle returns a model error and the same turn can run another command",
       c do
    {provider, handle} = completed_handle!(c.provider)
    provider = call!(provider, "write_stdin", %{"session_id" => handle, "chars" => "unused\n"})
    error = result!(provider, "write_stdin")
    assert error.is_error
    assert value!(error)["error"]["class"] == "not_found"

    provider = call!(provider, "exec_command", %{"cmd" => "printf 'after-expiry'"})
    next = result!(provider, "exec_command")
    refute next.is_error
    assert value!(next)["output"] == "after-expiry"
    finish!(provider)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed

    assert {:ok, snapshot} = Log.snapshot(c.path)
    errors = Enum.filter(snapshot.messages, &(&1.role == :tool_result and &1.is_error))
    assert length(errors) == 1
    assert hd(errors).metadata["structured_result"]["error"]["class"] == "not_found"
  end

  test "integer-valued JSON numbers resume a command after fractional input is rejected", c do
    provider =
      call!(c.provider, "exec_command", %{
        "cmd" => "read line; printf '%s' \"$line\"",
        "yield_time_ms" => 20
      })

    assert %{"status" => "running", "session_id" => handle} =
             provider |> result!("exec_command") |> value!()

    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle + 0.25,
        "chars" => "unexpected\n"
      })

    error = result!(provider, "write_stdin")
    assert error.is_error
    assert value!(error)["error"]["class"] == "validation"

    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle / 1,
        "chars" => "resumed\n",
        "yield_time_ms" => 1_000.0
      })

    result = result!(provider, "write_stdin")
    refute result.is_error
    assert %{"exit_code" => 0, "output" => "resumed"} = value!(result)
    finish!(provider)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed

    assert {:ok, snapshot} = Log.snapshot(c.path)

    call =
      snapshot.messages
      |> Enum.filter(&(&1.role == :assistant))
      |> Enum.flat_map(& &1.content)
      |> Enum.find(&(Map.get(&1, :id) == result.tool_call_id))

    assert call.arguments["session_id"] === handle / 1
    assert call.arguments["yield_time_ms"] === 1_000.0
  end

  @tag timeout: 60_000
  test "real QuickBEAM settles both nested calls and continues after a completed handle error",
       c do
    Sigma.Agent.TestCodeMode.assert_available!()
    {provider, handle} = completed_handle!(c.provider)

    code = """
    const results = await Promise.allSettled([
      tools.write_stdin({session_id: #{handle}, chars: "unused\\n"}),
      tools.exec_command({cmd: "printf 'sibling-result'"})
    ]);
    const next = await tools.exec_command({cmd: "printf 'nested-after-expiry'"});
    return {results, output: next.output};
    """

    provider = call!(provider, "exec", code)
    result = result!(provider, "exec")
    refute result.is_error
    value = value!(result)
    assert value["status"] == "completed"
    assert value["value"]["output"] == "nested-after-expiry"

    assert [
             %{
               "status" => "fulfilled",
               "value" => %{"is_error" => true, "error" => %{"class" => "not_found"}}
             },
             %{"status" => "fulfilled", "value" => %{"output" => "sibling-result"}}
           ] = value["value"]["results"]

    finish!(provider)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed
  end

  test "a real child continues after direct and QuickBEAM completed-handle errors", c do
    Sigma.Agent.TestCodeMode.assert_available!()

    send_call(c.provider, "spawn_agent", %{
      "task_name" => "completed_handle_child",
      "message" => "Complete a command and continue after its handle expires",
      "fork_turns" => "none"
    })

    child = provider!(:child)
    root = provider!(c.provider.params.session_id)
    refute result!(root, "spawn_agent").is_error
    {child, handle} = completed_handle!(child)
    child = call!(child, "write_stdin", %{"session_id" => handle, "chars" => "unused\n"})
    direct = result!(child, "write_stdin")
    assert direct.is_error
    assert value!(direct)["error"]["class"] == "not_found"

    child =
      call!(child, "exec", """
      const [expired, sibling] = await Promise.all([
        tools.write_stdin({session_id: #{handle}, chars: "unused\\n"}),
        tools.exec_command({cmd: "printf 'child-sibling'"})
      ]);
      const next = await tools.exec_command({cmd: "printf 'child-after-expiry'"});
      return {expired, sibling: sibling.output, output: next.output};
      """)

    nested = result!(child, "exec")
    refute nested.is_error

    assert %{
             "status" => "completed",
             "value" => %{
               "expired" => %{"is_error" => true, "error" => %{"class" => "not_found"}},
               "sibling" => "child-sibling",
               "output" => "child-after-expiry"
             }
           } = value!(nested)

    finish!(child)
    host = Runtime.lookup(c.dir, "command-handles", :subagents)

    assert eventually(fn ->
             case Subagents.snapshot(host) do
               {:ok, %{subagents: %{agents: [row]}}} -> row.status == :completed
               _ -> false
             end
           end)

    assert {:ok, sources} = Subagents.archive_sources(host)
    [source] = sources.children
    assert source.identity.child_session_id == child.params.session_id
    assert {:ok, store} = ChildIO.store(source.io)
    assert {:ok, %{run: %{state: :completed}}} = Store.load(store, source.identity.run_id)

    child_path = Path.join([c.path <> ".subagents", child.params.session_id, "session.jsonl"])
    assert {:ok, saved} = Log.snapshot(child_path)

    for result <- [direct, nested] do
      persisted =
        Enum.find(
          saved.messages,
          &(&1.role == :tool_result and &1.tool_call_id == result.tool_call_id)
        )

      assert persisted
      assert persisted.is_error == result.is_error
      assert persisted.metadata["structured_result"] == value!(result)
    end

    finish!(root)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed
  end

  defp completed_handle!(provider) do
    provider =
      call!(provider, "exec_command", %{
        "cmd" => "read line; printf '%s' \"$line\"",
        "yield_time_ms" => 20
      })

    started = result!(provider, "exec_command")
    refute started.is_error
    assert %{"status" => "running", "session_id" => handle} = value!(started)

    finish_command!(provider, handle, "finished\n", "", 5)
  end

  defp finish_command!(provider, handle, chars, output, attempts) do
    provider =
      call!(provider, "write_stdin", %{
        "session_id" => handle,
        "chars" => chars,
        "yield_time_ms" => 1_000
      })

    result = result!(provider, "write_stdin")
    refute result.is_error
    value = value!(result)
    assert %{"command_id" => ^handle, "output" => chunk} = value

    case value do
      %{"status" => "running", "session_id" => ^handle} when attempts > 1 ->
        finish_command!(provider, handle, "", output <> chunk, attempts - 1)

      _ ->
        assert %{"status" => "completed", "exit_code" => 0} = value
        assert output <> chunk == "finished"
        {provider, handle}
    end
  end

  test "pre-dispatch empty cmd returns ordinary error in root and child turns while dispatched invocations stay unrefusable (backplane#182)",
       c do
    # 1. Root session: provably pre-dispatch empty cmd returns ordinary is_error tool result in the same turn
    provider = call!(c.provider, "exec_command", %{"cmd" => ""})
    root_err = result!(provider, "exec_command")
    assert root_err.is_error
    assert %{"error" => %{"class" => "validation"}} = value!(root_err)

    # Same turn continues and executes a valid command cleanly
    provider = call!(provider, "exec_command", %{"cmd" => "printf 'root-recovered'"})
    root_ok = result!(provider, "exec_command")
    refute root_ok.is_error
    assert %{"exit_code" => 0, "output" => "root-recovered"} = value!(root_ok)

    # 2. Managed child session: same pre-dispatch refusal + subsequent valid command in the same turn
    send_call(provider, "spawn_agent", %{
      "task_name" => "refusal_child",
      "message" => "Verify pre-dispatch command refusal and recovery",
      "fork_turns" => "none"
    })

    child = provider!(:child)
    provider = provider!(c.provider.params.session_id)
    refute result!(provider, "spawn_agent").is_error

    child = call!(child, "exec_command", %{"cmd" => ""})
    child_err = result!(child, "exec_command")
    assert child_err.is_error
    assert %{"error" => %{"class" => "validation"}} = value!(child_err)

    child = call!(child, "exec_command", %{"cmd" => "printf 'child-recovered'"})
    child_ok = result!(child, "exec_command")
    refute child_ok.is_error
    assert %{"exit_code" => 0, "output" => "child-recovered"} = value!(child_ok)

    finish!(child)
    finish!(provider)
    assert_receive {:agent_end, _}, 10_000
    assert Sigma.Agent.status(c.agent).phase == :completed

    # 3. Potentially dispatched command invocation cannot be settled as a pre-dispatch refusal
    {:ok, server} = PlainCommand.start_link(owner_pid: self())
    {:ok, command} = PlainCommand.command(server)

    invocation = %{
      owner_run_id: "refusal-check",
      incarnation: 1,
      session_id: 1,
      executable: "/bin/sh",
      arguments: ["-c", "printf dispatched"],
      workspace: c.dir,
      cwd: c.dir,
      tty: false,
      terminal: nil
    }

    assert :ok = Command.reserve(command, invocation)

    assert {:ok, job} =
             Command.start(command, invocation, deadline_limit: 5_000, output_limit: 65_536)

    refusal_error = Error.new(:execution_failure, "simulated failure after dispatch")

    assert {:error, %Error{class: :unknown_outcome}} =
             Command.validate_refusal(command, invocation, refusal_error)

    assert :ok = Command.cancel(command, invocation)
    assert :ok = Command.cancel_confirmed(command, invocation, 5_000)
    assert :ok = Command.acknowledge_release(command, invocation)
    assert is_map(job)
    assert :ok = PlainCommand.stop(server)
  end

  defp call!(provider, name, args) do
    send_call(provider, name, args)
    provider!(provider.params.session_id)
  end

  defp send_call(provider, name, args) do
    send(provider.pid, {
      :command_handle_response,
      [
        %{
          type: :tool_call,
          id: "command-handle-#{System.unique_integer([:positive])}",
          name: name,
          arguments: args,
          input_kind: if(is_binary(args), do: :custom, else: :function)
        }
      ]
    })
  end

  defp provider!(session \\ :any, timeout \\ 10_000) do
    receive do
      {:command_handle_provider, pid, params} when session == :any ->
        %{pid: pid, params: params}

      {:command_handle_provider, pid, %{session_id: "child_" <> _} = params}
      when session == :child ->
        %{pid: pid, params: params}

      {:command_handle_provider, pid, %{session_id: ^session} = params} ->
        %{pid: pid, params: params}

      {:turn_error, error} ->
        flunk("command turn failed: #{inspect(error)}")
    after
      timeout -> flunk("command Provider did not start")
    end
  end

  defp result!(provider, name),
    do:
      Enum.find(
        Enum.reverse(provider.params.context.messages),
        &(Map.get(&1, :tool_name) == name)
      )

  defp value!(message) do
    assert [%{type: :text, text: json}] = message.content
    Formata.JSON.decode!(json)
  end

  defp finish!(provider),
    do: send(provider.pid, {:command_handle_response, [%{type: :text, text: "done"}]})

  defp eventually(fun, attempts \\ 150)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.(),
      do: true,
      else:
        (
          Process.sleep(20)
          eventually(fun, attempts - 1)
        )
  end
end
