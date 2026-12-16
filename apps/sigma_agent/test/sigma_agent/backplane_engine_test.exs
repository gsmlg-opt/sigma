defmodule Sigma.Agent.BackplaneEngineTest do
  use ExUnit.Case, async: true

  alias Backplane.AgentRuntime.InputSchema
  alias Sigma.Agent.Message

  defmodule ToolProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      send(params.options[:test_pid], {:backplane_provider, params.context.messages})

      {content, stop_reason} =
        case List.last(params.context.messages) do
          %{role: :tool_result} ->
            {[%{type: :text, text: "written"}], :stop}

          _message ->
            call =
              Keyword.get_lazy(params.options, :tool_call, fn ->
                %{
                  type: :tool_call,
                  id: "write-1",
                  name: "backplane_test_write",
                  arguments: %{"path" => params.options[:path], "count" => 1}
                }
              end)

            {[call], :tool_use}
        end

      message = %{
        role: :assistant,
        content: content,
        model: "mock-model",
        provider: "mock-provider",
        api: "mock-api",
        usage: %{
          input: 2,
          output: 1,
          cache_read: 0,
          cache_write: 0,
          total_tokens: 3,
          cost: %{total: 0.0}
        },
        stop_reason: stop_reason,
        timestamp: System.system_time(:millisecond)
      }

      [{:start, %{message | content: []}}, {:done, stop_reason, message}]
    end
  end

  defmodule WriteTool do
    @behaviour Sigma.Coding.Tool

    @impl true
    def name, do: "backplane_test_write"
    @impl true
    def description, do: "Writes a deterministic integration-test file"

    @impl true
    def schema do
      %{
        "type" => "object",
        "required" => ["path", "count"],
        "properties" => %{
          "path" => %{"type" => "string"},
          "count" => %{"type" => "integer", "minimum" => 1}
        }
      }
    end

    @impl true
    def metadata,
      do: %{effect: :filesystem, concurrency: :exclusive, default_deadline_ms: 5_000}

    @impl true
    def execute(_id, %{"path" => path, "count" => 1}, _opts) do
      :ok = File.write(path, "backplane")
      {:ok, %{content: [%{type: :text, text: "ok"}], details: %{path: path}}}
    end
  end

  defmodule DefaultSchemaTool do
    @behaviour Sigma.Coding.Tool

    @impl true
    def name, do: "backplane_default_schema"

    @impl true
    def description, do: "Exercises an optional schema default"

    @impl true
    def schema do
      %{
        "type" => "object",
        "required" => ["path"],
        "properties" => %{
          "path" => %{"type" => "string"},
          "mode" => %{"type" => "string", "default" => "safe"}
        }
      }
    end

    @impl true
    def execute(_id, %{"path" => path} = arguments, _opts) when map_size(arguments) == 1 do
      :ok = File.write(path, "default schema")
      {:ok, %{content: [%{type: :text, text: "ok"}], details: %{path: path}}}
    end

    def execute(_id, arguments, _opts),
      do: raise("unexpected default insertion: #{inspect(arguments)}")
  end

  defmodule OneOfSchemaTool do
    @behaviour Sigma.Coding.Tool

    @impl true
    def name, do: "backplane_one_of_schema"

    @impl true
    def description, do: "Exercises oneOf alongside object constraints"

    @impl true
    def schema do
      %{
        "type" => "object",
        "required" => ["path", "item"],
        "properties" => %{
          "path" => %{"type" => "string"},
          "item" => %{
            "type" => "object",
            "properties" => %{"kind" => %{"type" => "string"}},
            "required" => ["kind"],
            "additionalProperties" => false,
            "oneOf" => [%{"type" => "object"}]
          }
        }
      }
    end

    @impl true
    def execute(_id, %{"path" => path, "item" => %{"kind" => "write"}}, _opts) do
      :ok = File.write(path, "oneOf schema")
      {:ok, %{content: [%{type: :text, text: "ok"}], details: %{path: path}}}
    end
  end

  defmodule EnumStateTool do
    @moduledoc false
    @behaviour Sigma.Coding.Tool

    def name, do: "test_fixture_enum_state"
    def description, do: "Record validated arguments in test session state"

    def schema do
      %{
        "type" => "object",
        "properties" => %{
          "content" => %{"type" => "string"},
          "status" => %{"type" => "string", "enum" => ["pending", "in_progress", "completed"]}
        },
        "required" => ["content", "status"]
      }
    end

    def metadata,
      do: %{effect: :write, concurrency: :sequential, default_deadline_ms: 5_000}

    def execute(_id, arguments, opts) do
      :ets.insert(Keyword.fetch!(opts, :tool_state), {:enum_fixture, arguments})
      {:ok, %{content: [%{type: :text, text: "Recorded fixture state"}], details: arguments}}
    end
  end

  defmodule BlockingProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      last = List.last(params.context.messages)
      send(params.options[:test_pid], {:backplane_provider_messages, params.context.messages})
      send(params.options[:test_pid], {:backplane_provider_waiting, self(), last.content})

      receive do
        {:release_backplane_provider, text} ->
          message = %{
            role: :assistant,
            content: [%{type: :text, text: text}],
            model: "mock-model",
            provider: "mock-provider",
            api: "mock-api",
            usage: %{input: 1, output: 1, cache_read: 0, cache_write: 0, total_tokens: 2},
            stop_reason: :stop,
            timestamp: System.system_time(:millisecond)
          }

          [{:start, %{message | content: []}}, {:done, :stop, message}]
      end
    end
  end

  @tag :tmp_dir
  test "ordinary turns have no whole-run deadline", %{tmp_dir: dir} do
    {:ok, agent} =
      start_supervised(
        {Sigma.Agent,
         backplane_runtime_path: Path.join(dir, "runtime"),
         model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
         provider: BlockingProvider,
         options: [test_pid: self()]}
      )

    :ok = Sigma.Agent.subscribe(agent)
    started_at = System.system_time(:millisecond)
    assert {:accepted, %{turn_id: turn_id}} = Sigma.Agent.prompt(agent, "long task")
    assert_receive {:backplane_provider_waiting, worker, "long task"}, 5_000

    store = :sys.get_state(agent).backplane_store
    assert {:ok, %{run: run}} = Sigma.Agent.Backplane.Store.load(store, turn_id)

    assert run.deadline == :infinity

    assert :ok =
             Backplane.AgentRuntime.Execution.validate_deadline(run,
               wall_now: fn -> started_at + :timer.hours(48) end
             )

    send(worker, {:release_backplane_provider, "long task completed"})
    assert_receive {:turn_completed, ^turn_id}, 5_000
    assert Sigma.Agent.status(agent).phase == :completed
  end

  @tag :tmp_dir
  test "opt-in prompt runs the provider/tool conversation and keeps Sigma events", %{
    tmp_dir: tmp_dir
  } do
    output_path = Path.join(tmp_dir, "result.txt")

    {:ok, agent} =
      Sigma.Agent.start_link(
        session_id: "backplane-engine-test",
        backplane_runtime_path: Path.join(tmp_dir, "runtime"),
        model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
        provider: ToolProvider,
        tools: [WriteTool],
        options: [test_pid: self(), path: output_path]
      )

    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, %{turn_id: turn_id}} = Sigma.Agent.prompt(agent, "write it")

    assert_receive {:agent_start, _cwd}, 5_000
    assert_receive {:message_start, %Message{role: :user, content: "write it"}}, 5_000
    assert_receive {:backplane_provider, [%{role: :user, content: "write it"}]}, 5_000
    assert_receive {:tool_execution_start, "write-1", "backplane_test_write", _}, 5_000
    assert_receive {:tool_execution_end, "write-1", "backplane_test_write", _, false}, 5_000

    assert_receive {:agent_end,
                    [
                      %Message{role: :user},
                      %Message{role: :assistant},
                      %Message{role: :tool_result},
                      %Message{role: :assistant, content: [%{type: :text, text: "written"}]}
                    ]},
                   5_000

    assert_receive {:turn_end, %{role: :assistant}, [%{role: :tool_result}]}
    assert_receive {:metrics, :tool_finished, fact}
    assert is_binary(fact.request_id)
    assert File.read!(output_path) == "backplane"

    assert %{turn_id: ^turn_id, phase: :completed} = Sigma.Agent.status(agent)
  end

  @tag :tmp_dir
  test "steering stays in the active run and follow-up starts a new run", %{tmp_dir: tmp_dir} do
    {:ok, agent} =
      Sigma.Agent.start_link(
        session_id: "backplane-queues-test",
        backplane_runtime_path: Path.join(tmp_dir, "runtime"),
        model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
        provider: BlockingProvider,
        options: [test_pid: self()]
      )

    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, %{turn_id: first_turn}} = Sigma.Agent.prompt(agent, "initial")
    assert_receive {:backplane_provider_waiting, first_provider, "initial"}, 5_000

    assert {:queued_as_steering, %{message_id: steering_id, turn_id: ^first_turn}} =
             Sigma.Agent.steer(agent, "steer")

    assert {:queued_as_follow_up, %{message_id: follow_up_id}} =
             Sigma.Agent.follow_up(agent, "follow")

    send(first_provider, {:release_backplane_provider, "initial response"})
    assert_receive {:backplane_provider_waiting, steering_provider, "steer"}, 5_000
    send(steering_provider, {:release_backplane_provider, "steering response"})

    assert_receive {:agent_end, first_messages}, 5_000
    assert Enum.find(first_messages, &(&1.id == steering_id and &1.content == "steer"))

    assert_receive {:backplane_provider_waiting, follow_up_provider, "follow"}, 5_000
    send(follow_up_provider, {:release_backplane_provider, "follow-up response"})
    assert_receive {:agent_end, all_messages}, 5_000
    assert Enum.find(all_messages, &(&1.id == follow_up_id and &1.content == "follow"))
  end

  for action <- [:cancel, :crash] do
    @tag :tmp_dir
    test "#{action} during a provider request closes metrics and classifies the outcome", %{
      tmp_dir: tmp_dir
    } do
      action = Map.get(%{action: unquote(action)}, :action)

      {:ok, agent} =
        Sigma.Agent.start_link(
          backplane_runtime_path: Path.join(tmp_dir, "runtime"),
          model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
          provider: BlockingProvider,
          options: [test_pid: self()]
        )

      :ok = Sigma.Agent.subscribe(agent)
      assert {:accepted, _} = Sigma.Agent.prompt(agent, "initial")
      assert_receive {:backplane_provider_waiting, worker, "initial"}, 5_000
      assert_receive {:metrics, :request_started, started}, 5_000
      if action == :cancel, do: Sigma.Agent.cancel(agent), else: Process.exit(worker, :kill)
      expected = if action == :cancel, do: :cancelled, else: :failed
      assert_receive {:metrics, :request_finished, finished}, 5_000
      assert finished.request_id == started.request_id
      assert finished.status == expected
      assert_receive {:agent_end, _}, 5_000
      assert Sigma.Agent.status(agent).phase == expected
    end
  end

  defmodule ReferencedSchemaTool do
    defdelegate name(), to: DefaultSchemaTool
    defdelegate description(), to: DefaultSchemaTool
    defdelegate execute(id, arguments, opts), to: DefaultSchemaTool

    def schema do
      %{
        "type" => "object",
        "$defs" => %{"path" => %{"type" => "string", "minLength" => 1}},
        "required" => ["path"],
        "properties" => %{"path" => %{"$ref" => "#/$defs/path"}}
      }
    end
  end

  @tag :tmp_dir
  test "referenced schemas permit tool execution and retain argument constraints", %{tmp_dir: dir} do
    schema = ReferencedSchemaTool.schema()
    assert :ok = InputSchema.validate_schema(schema)
    assert {:error, %{class: :validation}} = InputSchema.validate(schema, %{"path" => ""})

    output_path = Path.join(dir, "referenced-schema.txt")

    {:ok, agent} =
      Sigma.Agent.start_link(
        backplane_runtime_path: Path.join(dir, "runtime"),
        model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
        provider: ToolProvider,
        tools: [ReferencedSchemaTool],
        options: [
          test_pid: self(),
          tool_call: %{
            type: :tool_call,
            id: "ref-1",
            name: ReferencedSchemaTool.name(),
            arguments: %{"path" => output_path}
          }
        ]
      )

    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "write it")
    assert_receive {:tool_execution_end, "ref-1", "backplane_default_schema", _, false}, 5_000
    assert_receive {:agent_end, _}, 5_000
    assert File.read!(output_path) == "default schema"
    assert Sigma.Agent.status(agent).phase == :completed
  end

  defmodule UnsupportedTool do
    def name, do: "unsupported"
    def description, do: "Unsupported schema fixture"

    def schema,
      do: %{"type" => "object", "$schema" => "http://json-schema.org/draft-07/schema#"}

    def execute(_, _, _), do: raise("unsupported tool must never run")
  end

  defmodule InvalidSchemaTool do
    def name, do: "invalid_schema"
    def description, do: "Invalid schema fixture"

    def schema,
      do: %{"type" => "object", "properties" => %{"mode" => %{"$ref" => "#/$defs/missing"}}}

    def execute(_, _, _), do: raise("invalid schema tool must never run")
  end

  @tag :tmp_dir
  test "unsupported schema dialects are quarantined while valid tools still execute", %{
    tmp_dir: dir
  } do
    output_path = Path.join(dir, "quarantine-schema.txt")

    {:ok, agent} =
      Sigma.Agent.start_link(
        backplane_runtime_path: Path.join(dir, "runtime"),
        model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
        provider: ToolProvider,
        tools: [UnsupportedTool, DefaultSchemaTool],
        options: [
          test_pid: self(),
          path: output_path,
          tool_call: %{
            type: :tool_call,
            id: "quarantine-1",
            name: DefaultSchemaTool.name(),
            arguments: %{"path" => output_path}
          }
        ]
      )

    Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "write it")
    assert_receive {:backplane_provider, _}, 5_000

    assert_receive {:tool_execution_end, "quarantine-1", "backplane_default_schema", _, false},
                   5_000

    assert_receive {:agent_end, _}, 5_000
    assert File.read!(output_path) == "default schema"
    assert Sigma.Agent.status(agent).phase == :completed
  end

  @tag :tmp_dir
  test "invalid schemas fail before starting the provider", %{tmp_dir: dir} do
    {:ok, agent} = start_blocking_agent(dir, tools: [InvalidSchemaTool])
    Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "initial")
    assert_receive {:turn_error, error}, 5_000
    assert inspect(error) =~ "missing"
    assert_receive {:agent_end, _}, 5_000
    refute_receive {:backplane_provider_waiting, _, _}
    assert Sigma.Agent.status(agent).phase == :failed
  end

  @tag :tmp_dir
  test "optional schema defaults permit a provider and tool turn without argument insertion", %{
    tmp_dir: dir
  } do
    output_path = Path.join(dir, "default-schema.txt")

    {:ok, agent} =
      Sigma.Agent.start_link(
        session_id: "backplane-default-schema-test",
        backplane_runtime_path: Path.join(dir, "runtime"),
        model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
        provider: ToolProvider,
        tools: [DefaultSchemaTool],
        options: [
          test_pid: self(),
          path: output_path,
          tool_call: %{
            type: :tool_call,
            id: "default-1",
            name: "backplane_default_schema",
            arguments: %{"path" => output_path}
          }
        ]
      )

    Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "write it")
    assert_receive {:backplane_provider, _}, 5_000
    assert_receive {:tool_execution_end, "default-1", "backplane_default_schema", _, false}, 5_000
    assert_receive {:agent_end, _}, 5_000
    assert File.read!(output_path) == "default schema"
    assert Sigma.Agent.status(agent).phase == :completed
  end

  @tag :tmp_dir
  test "oneOf object schemas retain sibling constraints through provider and tool execution", %{
    tmp_dir: dir
  } do
    output_path = Path.join(dir, "one-of-schema.txt")
    arguments = %{"path" => output_path, "item" => %{"kind" => "write"}}

    {:ok, agent} =
      Sigma.Agent.start_link(
        session_id: "backplane-one-of-schema-test",
        backplane_runtime_path: Path.join(dir, "runtime"),
        model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
        provider: ToolProvider,
        tools: [OneOfSchemaTool],
        options: [
          test_pid: self(),
          path: output_path,
          tool_call: %{
            type: :tool_call,
            id: "one-of-1",
            name: "backplane_one_of_schema",
            arguments: arguments
          }
        ]
      )

    Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "write it")
    assert_receive {:backplane_provider, _}, 5_000
    assert_receive {:tool_execution_end, "one-of-1", "backplane_one_of_schema", _, false}, 5_000
    assert_receive {:agent_end, _}, 5_000
    assert File.read!(output_path) == "oneOf schema"
    assert Sigma.Agent.status(agent).phase == :completed

    assert {:error, %{class: :validation}} =
             InputSchema.validate(OneOfSchemaTool.schema(), %{
               "path" => output_path,
               "item" => %{"kind" => "write", "unexpected" => true}
             })

    assert {:error, %{class: :validation}} =
             InputSchema.validate(one_of_schema([kind_schema("other")]), arguments)

    assert {:error, %{class: :validation}} =
             InputSchema.validate(
               one_of_schema([kind_schema("write"), kind_schema("write")]),
               arguments
             )
  end

  @tag :tmp_dir
  test "prompt hook context is applied once and preserves image content", %{tmp_dir: dir} do
    {:ok, agent} = start_blocking_agent(dir)
    Sigma.Agent.subscribe(agent)

    # Consume the payload before responding so the fixture cannot exit before Port.command/2.
    spec =
      hook_spec(
        :user_prompt_submit,
        ~S(sh -c 'dd bs=65536 count=1 of=/dev/null 2>/dev/null; echo "{\"hookSpecificOutput\":{\"additionalContext\":\"extra\"}}"')
      )

    :sys.replace_state(agent, &%{&1 | hook_specs: [spec]})
    image = %{type: :image, data: "iVBORw0KGgo=", mime_type: "image/png"}
    assert {:accepted, _} = Sigma.Agent.prompt(agent, [%{type: :text, text: "Describe"}, image])
    assert_receive {:backplane_provider_waiting, worker, content}, 5_000

    assert content == [
             %{type: :text, text: "Describe\n\n[Additional context from hook]\nextra"},
             image
           ]

    send(worker, {:release_backplane_provider, "done"})
    assert_receive {:agent_end, [%{content: ^content}, _]}, 5_000
  end

  @tag :tmp_dir
  test "stop hook can use its active flag to finish a canonical continuation", %{tmp_dir: dir} do
    {:ok, agent} = start_blocking_agent(dir)
    Sigma.Agent.subscribe(agent)

    spec =
      hook_spec(
        :stop,
        ~S"""
        sh -c 'input=$(cat); case "$input" in *\"stop_hook_active\":true*) exit 0 ;; *) printf continue >&2; exit 2 ;; esac'
        """
      )

    :sys.replace_state(agent, &%{&1 | hook_specs: [spec]})
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "initial")
    assert_receive {:backplane_provider_waiting, first, "initial"}, 5_000
    send(first, {:release_backplane_provider, "first"})
    assert_receive {:backplane_provider_waiting, second, reason}, 5_000
    assert reason =~ "continue"
    send(second, {:release_backplane_provider, "second"})
    assert_receive {:agent_end, [_, _, %{role: :user, content: ^reason}, _]}, 5_000
    refute_receive {:backplane_provider_waiting, _, _}
  end

  @tag :tmp_dir
  test "a second owner cannot borrow and later lose another agent's sidecar", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    {:ok, first} = start_blocking_agent(dir)
    assert {:error, :backplane_runtime_path_in_use} = start_blocking_agent(dir)
    Sigma.Agent.subscribe(first)
    assert {:accepted, _} = Sigma.Agent.prompt(first, "still running")
    assert_receive {:backplane_provider_waiting, worker, "still running"}, 5_000
    send(worker, {:release_backplane_provider, "done"})
    assert_receive {:agent_end, _}, 5_000
    GenServer.stop(first)
    assert {:ok, _second} = start_blocking_agent(dir)
  end

  @tag :tmp_dir
  test "explicitly injected stores stay alive when an agent stops", %{tmp_dir: dir} do
    {:ok, store} = start_supervised({Sigma.Agent.Backplane.Store, path: Path.join(dir, "shared")})
    {:ok, first} = start_blocking_agent(dir, backplane_store: store)
    {:ok, second} = start_blocking_agent(dir, backplane_store: store)
    GenServer.stop(first)
    assert Process.alive?(store)
    Sigma.Agent.subscribe(second)
    assert {:accepted, _} = Sigma.Agent.prompt(second, "still running")
    assert_receive {:backplane_provider_waiting, worker, "still running"}, 5_000
    send(worker, {:release_backplane_provider, "done"})
    assert_receive {:agent_end, _}, 5_000
  end

  @tag :tmp_dir
  test "missing and unavailable stores return explicit start errors", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)

    assert {:error, :backplane_runtime_path_required} =
             Sigma.Agent.start_link([])

    assert {:error, :invalid_backplane_store} =
             start_blocking_agent(dir, backplane_store: :invalid)

    File.write!(Path.join(dir, "runtime"), "not a directory")
    assert {:error, {:backplane_store_unavailable, _}} = start_blocking_agent(dir)
  end

  @tag :tmp_dir
  test "a retired tool call is rejected by the empty runtime catalog", %{tmp_dir: dir} do
    output_path = Path.join(dir, "must-not-exist.txt")

    {:ok, agent} =
      start_supervised(
        {Sigma.Agent,
         backplane_runtime_path: Path.join(dir, "runtime"),
         model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
         provider: ToolProvider,
         tools: [],
         options: [
           test_pid: self(),
           tool_call: %{
             type: :tool_call,
             id: "retired-write",
             name: "write",
             arguments: %{"path" => output_path, "content" => "must not execute"}
           }
         ]}
      )

    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "Chat without built-in tools")
    assert_receive {:agent_end, [_, _, %Message{role: :tool_result, is_error: true}, _]}, 5_000
    assert Sigma.Agent.status(agent).phase == :completed
    refute File.exists?(output_path)
    refute_receive {:metrics, :tool_finished, _}
  end

  @tag :tmp_dir
  test "enum schema reaches the real dispatcher and updates session state", %{tmp_dir: dir} do
    {:ok, agent} =
      start_enum_agent(dir, %{
        "content" => "Ship runtime update",
        "status" => "in_progress"
      })

    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "Track this task")
    assert_receive {:agent_end, [_, _, %Message{role: :tool_result, is_error: false}, _]}, 5_000
    assert_receive {:metrics, :tool_finished, _}
    assert Sigma.Agent.status(agent).phase == :completed

    assert :ets.lookup(:sys.get_state(agent).tool_state, :enum_fixture) == [
             {:enum_fixture, %{"content" => "Ship runtime update", "status" => "in_progress"}}
           ]
  end

  @tag :tmp_dir
  test "invalid enum is rejected before the dispatcher can mutate session state", %{
    tmp_dir: dir
  } do
    {:ok, agent} =
      start_enum_agent(dir, %{
        "content" => "Must not be added",
        "status" => "blocked"
      })

    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "Track this task")

    assert_receive {:agent_end,
                    [_, _, %Message{role: :tool_result, is_error: true, content: content}, _]},
                   5_000

    assert [%{type: :text, text: error}] = content

    assert %{
             "error" => %{
               "class" => "validation",
               "details" => %{"errors" => [%{"rule" => "enum"}]}
             }
           } =
             Formata.JSON.decode!(error)

    refute_receive {:metrics, :tool_finished, _}
    assert Sigma.Agent.status(agent).phase == :completed

    assert :ets.lookup(:sys.get_state(agent).tool_state, :enum_fixture) == []
  end

  defp start_enum_agent(dir, arguments) do
    Sigma.Agent.start_link(
      backplane_runtime_path: Path.join(dir, "runtime"),
      model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
      provider: ToolProvider,
      tools: [EnumStateTool],
      options: [
        test_pid: self(),
        tool_call: %{
          type: :tool_call,
          id: "enum-1",
          name: "test_fixture_enum_state",
          arguments: arguments
        }
      ]
    )
  end

  defp one_of_schema(branches) do
    put_in(OneOfSchemaTool.schema(), ["properties", "item", "oneOf"], branches)
  end

  defp kind_schema(kind) do
    %{
      "type" => "object",
      "properties" => %{"kind" => %{"type" => "string", "enum" => [kind]}},
      "required" => ["kind"]
    }
  end

  @tag :tmp_dir
  test "a stored legacy tool result id cannot stall admission of the next request", %{
    tmp_dir: dir
  } do
    previous =
      Enum.flat_map(["one", "two"], fn value ->
        [
          Message.assistant("previous-call-" <> value, %{
            content: [%{type: :tool_call, name: "read", id: "same", arguments: %{}}]
          }),
          Message.tool_result("msg_tool_res_same", %{
            tool_name: "read",
            tool_call_id: "same",
            content: value,
            is_error: false
          })
        ]
      end)

    {:ok, agent} = start_blocking_agent(dir, messages: previous)
    :ok = Sigma.Agent.subscribe(agent)
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "continue")
    assert_receive {:backplane_provider_waiting, worker, "continue"}, 5_000
    assert_receive {:backplane_provider_messages, context}
    outputs = for %{role: :tool_result, content: [%{text: text}]} <- context, do: text
    assert outputs == ["one", "two"]
    send(worker, {:release_backplane_provider, "done"})
    assert_receive {:agent_end, messages}, 5_000
    assert Enum.drop(messages, -2) == previous
  end

  defp start_blocking_agent(dir, opts \\ []) do
    Sigma.Agent.start_link(
      Keyword.merge(
        [
          backplane_runtime_path: Path.join(dir, "runtime"),
          model: %{id: "mock-model", api: "mock-api", provider: "mock-provider"},
          provider: BlockingProvider,
          options: [test_pid: self()]
        ],
        opts
      )
    )
  end

  defp hook_spec(event, cmd) do
    %Sigma.Coding.Hooks.Spec{
      event: event,
      matcher: :any,
      handler: %Sigma.Coding.Hooks.Spec.Command{cmd: cmd, timeout_ms: 1_000},
      origin: {:user, "test"},
      dialect: :claude,
      trusted?: true
    }
  end
end
