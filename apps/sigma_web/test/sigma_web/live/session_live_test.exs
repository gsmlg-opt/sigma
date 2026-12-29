defmodule Sigma.Web.SessionLiveTest do
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog

  alias Sigma.Agent.Message
  alias Sigma.Session.{ConfigManager, Log, RepoManager}

  @workdir "/tmp/pi-test"
  @encoded_workdir Base.url_encode64(@workdir, padding: false)
  @png_data Base.encode64(<<137, 80, 78, 71, 13, 10, 26, 10>>)

  defmodule HighUsageProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(_params) do
      initial_msg = %{
        role: :assistant,
        content: [],
        model: "mock-model",
        provider: "mock-provider",
        api: "mock-api",
        usage: %{
          input: 90_000,
          output: 0,
          cache_read: 0,
          cache_write: 0,
          total_tokens: 90_000,
          cost: %{total: 0.0, input: 0.0, output: 0.0, cache_read: 0.0, cache_write: 0.0}
        },
        stop_reason: nil,
        timestamp: System.system_time(:millisecond)
      }

      delta_msg = %{initial_msg | content: [%{type: :text, text: "High usage response"}]}

      done_msg = %{
        delta_msg
        | stop_reason: :stop,
          usage: %{delta_msg.usage | output: 1, total_tokens: 90_001}
      }

      [
        {:start, initial_msg},
        {:text_delta, 0, "High usage response", delta_msg},
        {:done, :stop, done_msg}
      ]
    end
  end

  defmodule ManualCompactionProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(%{purpose: :compaction}) do
      message = %{
        role: :assistant,
        content: [%{type: :text, text: "Compact session summary"}],
        model: "mock-model",
        provider: "mock-provider",
        usage: %{input: 20, output: 3, total_tokens: 23},
        stop_reason: :stop,
        timestamp: System.system_time(:millisecond)
      }

      [{:start, %{message | content: []}}, {:done, :stop, message}]
    end

    def stream(%{purpose: :turn}) do
      message = %{
        role: :assistant,
        content: [%{type: :text, text: "Context measured"}],
        model: "mock-model",
        provider: "mock-provider",
        usage: %{input: 100_000, output: 1, total_tokens: 100_001},
        stop_reason: :stop,
        timestamp: System.system_time(:millisecond)
      }

      [{:start, %{message | content: []}}, {:done, :stop, message}]
    end
  end

  defmodule CaptureProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      send(Application.fetch_env!(:sigma_web, :capture_provider_pid), {:provider_params, params})
      Sigma.Web.MockProvider.stream(params)
    end
  end

  defmodule FailingTurnProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      send(Application.fetch_env!(:sigma_web, :capture_provider_pid), {:provider_params, params})
      latest = params.context.messages |> List.last() |> Map.fetch!(:content)

      fail? =
        Enum.any?(List.wrap(latest), fn
          %{type: :text, text: text} -> String.contains?(text, "fail upstream")
          text when is_binary(text) -> String.contains?(text, "fail upstream")
          _ -> false
        end)

      if fail? do
        error =
          Sigma.Ai.CreationRequest.http_error(
            500,
            "<!DOCTYPE html><html><head><title>CompileError</title></head></html>",
            nil
          )

        # This fixture exercises terminal failure and an explicit fresh Continue.
        [{:provider_error, %{error | retryable: false, retry_class: nil}}]
      else
        Sigma.Web.MockProvider.stream(params)
      end
    end
  end

  defmodule AsyncToolsProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      send(Application.fetch_env!(:sigma_web, :capture_provider_pid), {:provider_params, params})

      content =
        if Enum.any?(params.context.messages, &(&1.role == :tool_result)) do
          [%{type: :text, text: "Async work continued"}]
        else
          [
            %{
              type: :tool_call,
              id: "async-questions",
              name: "request_user_input_async",
              arguments: %{
                "questions" => [
                  %{"title" => "Choose a direction", "options" => ["Continue", "Wait"]},
                  %{"title" => "Add your instructions"}
                ]
              }
            },
            %{
              type: :tool_call,
              id: "async-notice",
              name: "send_message_to_user_async",
              arguments: %{"message" => "The agent can continue while you review"}
            }
          ]
        end

      reason = if Enum.any?(content, &(&1.type == :tool_call)), do: :tool_use, else: :stop

      message = %{
        role: :assistant,
        content: content,
        model: "mock-model",
        provider: "mock-provider",
        api: "openai-responses",
        usage: %{input: 1, output: 1, total_tokens: 2, cost: %{total: 0.0}},
        stop_reason: reason,
        timestamp: System.system_time(:millisecond)
      }

      [{:start, %{message | content: []}}, {:done, reason, message}]
    end
  end

  defmodule PermissionToolProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      last_message = List.last(params.context.messages)

      content =
        if last_message && last_message.role == :tool_result do
          [%{type: :text, text: "permission flow complete"}]
        else
          target = Application.fetch_env!(:sigma_web, :permission_test_path)

          [
            %{
              type: :tool_call,
              id: "permission_probe_call",
              name: "permission_probe",
              arguments: %{"path" => target}
            }
          ]
        end

      stop_reason =
        if last_message && last_message.role == :tool_result, do: :stop, else: :tool_use

      message = %{
        role: :assistant,
        content: content,
        model: "mock-model",
        provider: "mock-provider",
        api: "mock-api",
        usage: %{
          input: 1,
          output: 1,
          cache_read: 0,
          cache_write: 0,
          total_tokens: 2,
          cost: %{total: 0.0, input: 0.0, output: 0.0, cache_read: 0.0, cache_write: 0.0}
        },
        stop_reason: stop_reason,
        timestamp: System.system_time(:millisecond)
      }

      [{:start, message}, {:done, stop_reason, message}]
    end
  end

  defmodule ReloadMetricsProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      if Enum.any?(params.context.messages, &(&1.role == :tool_result)) do
        test_pid = Application.fetch_env!(:sigma_web, :capture_provider_pid)
        cancellation_ref = Keyword.fetch!(params.options, :cancellation_ref)
        send(test_pid, {:reload_provider_waiting, self()})

        receive do
          :release_reload_provider ->
            Sigma.Web.MockProvider.stream(params)

          {:cancel, ^cancellation_ref} ->
            [{:provider_error, Sigma.Ai.ProviderError.from_reason(:cancelled)}]
        end
      else
        AsyncToolsProvider.stream(params)
      end
    end
  end

  defmodule BlockingTurnProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      test_pid = Application.fetch_env!(:sigma_web, :blocking_provider_pid)
      cancellation_ref = Keyword.fetch!(params.options, :cancellation_ref)

      prompt =
        params.context.messages
        |> List.last()
        |> Map.fetch!(:content)
        |> List.wrap()
        |> Enum.reverse()
        |> Enum.find_value(fn
          %{type: :text, text: text} -> text
          text when is_binary(text) -> text
          _part -> nil
        end)

      send(test_pid, {:web_provider_waiting, self(), prompt})

      receive do
        :release_web_provider ->
          Sigma.Web.MockProvider.stream(params)

        {:cancel, ^cancellation_ref} ->
          [{:provider_error, Sigma.Ai.ProviderError.from_reason(:cancelled)}]
      end
    end
  end

  setup do
    previous_agent_dir = Application.get_env(:sigma_session, :agent_dir)

    agent_dir =
      Path.join(System.tmp_dir!(), "sigma-session-live-#{System.unique_integer([:positive])}")

    File.mkdir_p!(agent_dir)
    {agent_dir, 0} = System.cmd("/bin/pwd", ["-P"], cd: agent_dir)
    agent_dir = String.trim(agent_dir)

    Application.put_env(:sigma_session, :agent_dir, agent_dir)

    on_exit(fn ->
      stop_repository_supervisors(@workdir)
      File.rm_rf!(@workdir)
      File.rm_rf!(agent_dir)

      if previous_agent_dir do
        Application.put_env(:sigma_session, :agent_dir, previous_agent_dir)
      else
        Application.delete_env(:sigma_session, :agent_dir)
      end
    end)

    File.mkdir_p!(@workdir)

    sessions_dir = ConfigManager.sessions_dir(@workdir)

    File.rm_rf!(sessions_dir)
    {:ok, _repo} = RepoManager.add_repo(@workdir, name: "Repo")

    :ok
  end

  test "fixture cleanup stops the repository and its session writers", %{conn: conn} do
    session_id = unique_session_id("fixture-cleanup")
    {:ok, _view, _html} = live_loaded(conn, session_path(session_id))

    processes = [
      Sigma.Agent.Runtime.lookup(@workdir, :supervisor),
      Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent),
      Sigma.Agent.Runtime.lookup(@workdir, session_id, :writer)
    ]

    assert Enum.all?(processes, &is_pid/1)
    stop_repository_supervisors(@workdir)
    refute Enum.any?(processes, &Process.alive?/1)
  end

  @tag :tmp_dir
  test "new Web sessions advertise the native profile and collaboration and complete chat", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      with_mock_provider(CaptureProvider, fn ->
        with_capture_provider_pid(self(), fn ->
          write_selectable_provider_configs()
          session_id = unique_session_id("retired-tools")
          {:ok, view, _html} = live_loaded(conn, session_path(session_id))
          render_submit(view, "send_prompt", %{"value" => "hello", "images" => []})

          assert_receive {:provider_params, params}, 3_000
          advertised_names = Enum.map(params.context.tools, & &1.name)
          assert "apply_patch" in advertised_names

          expected_names =
            Sigma.Agent.Backplane.NativeTools.names() ++
              Sigma.Agent.Backplane.NativeTools.environment_names() ++
              Sigma.Agent.Backplane.NativeTools.async_names() ++
              Sigma.Agent.Backplane.NativeTools.plugin_names() ++
              Sigma.Agent.Backplane.NativeTools.skill_names() ++
              Sigma.Agent.Backplane.NativeTools.memory_names() ++
              Sigma.Agent.Backplane.NativeTools.archive_names() ++
              Sigma.Agent.Backplane.NativeTools.goal_names() ++
              Sigma.Agent.Backplane.NativeTools.board_names() ++
              Sigma.Agent.Subagents.collaboration_tools()

          assert Enum.sort(advertised_names) == Enum.sort(expected_names)
          assert length(params.context.tools) == length(expected_names)

          assert_eventually(fn ->
            snapshot = chat_snapshot(view)

            not snapshot.runtime.active and
              Enum.any?(snapshot.messages, &(&1.content == "I am a mock response."))
          end)
        end)
      end)
    end)
  end

  @tag skip:
         "Blocked by gsmlg-opt/backplane#104/#105; restore after a fixed package is adopted and raw patch safety is verified"
  test "native questions and raw patch approvals pass through LiveView and survive reload", %{
    conn: conn
  } do
    path = Path.join(@workdir, "native-ui.txt")
    Application.put_env(:sigma_web, :native_tools_test, %{test: self(), path: path})
    on_exit(fn -> Application.delete_env(:sigma_web, :native_tools_test) end)

    assert {:ok, _} =
             ConfigManager.update_permissions(%{
               "default" => "allow",
               "rules" => %{"apply_patch" => "ask"}
             })

    with_mock_provider(Sigma.Web.NativeToolsProvider, fn ->
      session_id = unique_session_id("native-ui")
      {:ok, view, _} = live_loaded(conn, session_path(session_id))
      render_submit(view, "send_prompt", %{"value" => "native flow", "images" => []})
      assert_eventually(fn -> render(view) =~ "Continue with the native patch?" end)
      refute File.exists?(path)

      {:ok, refreshed, html} = live_loaded(conn, session_path(session_id))
      assert html =~ "Continue with the native patch?"

      assert [%{id: "native-question", name: "request_user_input", status: "running"}] =
               refreshed |> chat_snapshot() |> Map.fetch!(:messages) |> Enum.flat_map(& &1.tools)

      assert {:ok, pending_snapshot} = Log.snapshot(session_storage_path(session_id))

      refute Enum.any?(pending_snapshot.messages, fn message ->
               Enum.any?(List.wrap(message.content), &match?(%{type: :tool_call}, &1))
             end)

      refreshed
      |> form("#ask-user-questions form", %{"selected_answer" => "Proceed", "answer" => ""})
      |> render_submit()

      assert_eventually(fn -> render(refreshed) =~ "Allow apply_patch for this tool call?" end)
      refute File.exists?(path)

      refreshed
      |> form("#ask-user-questions form", %{"selected_answer" => "allow_once"})
      |> render_submit()

      assert_eventually(fn -> File.read(path) == {:ok, "native client verified\n"} end)
      assert_eventually(fn -> not chat_snapshot(refreshed).runtime.active end)

      messages = chat_snapshot(refreshed).messages
      tools = Enum.flat_map(messages, & &1.tools)
      assert Enum.count(tools, &(&1.id == "native-question" and &1.status == "success")) == 1
      assert Enum.count(tools, &(&1.id == "native-patch" and &1.status == "success")) == 1
      refute Enum.any?(messages, &(&1.role == :tool_result))
      assert {:ok, snapshot} = Log.snapshot(session_storage_path(session_id))

      assert Enum.any?(
               snapshot.messages,
               &(&1.role == :assistant and
                   Enum.any?(List.wrap(&1.content), fn
                     %{type: :tool_call, name: "apply_patch", input_kind: :custom, arguments: raw} ->
                       is_binary(raw) and String.contains?(raw, "native client verified")

                     _ ->
                       false
                   end))
             )

      assert Enum.any?(
               snapshot.messages,
               &(&1.role == :tool_result and &1.tool_name == "request_user_input")
             )

      {:ok, reloaded, _} = live_loaded(conn, session_path(session_id))
      refute has_element?(reloaded, "#ask-user-questions")
      assert File.read!(path) == "native client verified\n"
    end)
  end

  test "native questions and plan approvals pass through LiveView and survive pending reload", %{
    conn: conn
  } do
    Application.put_env(:sigma_web, :native_tools_test, %{test: self(), mode: :plan})
    on_exit(fn -> Application.delete_env(:sigma_web, :native_tools_test) end)

    assert {:ok, _} =
             ConfigManager.update_permissions(%{
               "default" => "allow",
               "rules" => %{"update_plan" => "ask"}
             })

    with_mock_provider(Sigma.Web.NativeToolsProvider, fn ->
      session_id = unique_session_id("native-plan-ui")
      {:ok, view, _} = live_loaded(conn, session_path(session_id))
      render_submit(view, "send_prompt", %{"value" => "native plan flow", "images" => []})
      assert_eventually(fn -> render(view) =~ "Continue with the native plan?" end)
      refute has_element?(view, "#session-plan")
      agent = Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent)
      [%{id: question_id}] = Sigma.Agent.pending_user_questions(agent)

      {:ok, refreshed, html} = live_loaded(conn, session_path(session_id))
      assert html =~ "Continue with the native plan?"

      assert [%{id: "native-question", name: "request_user_input", status: "running"}] =
               refreshed |> chat_snapshot() |> Map.fetch!(:messages) |> Enum.flat_map(& &1.tools)

      assert {:ok, pending_snapshot} = Log.snapshot(session_storage_path(session_id))

      refute Enum.any?(pending_snapshot.messages, fn message ->
               Enum.any?(List.wrap(message.content), &match?(%{type: :tool_call}, &1))
             end)

      refreshed
      |> form("#ask-user-questions form", %{"selected_answer" => "Proceed", "answer" => ""})
      |> render_submit()

      assert_eventually(fn -> render(refreshed) =~ "Allow update_plan for this tool call?" end)
      refute has_element?(refreshed, "#session-plan")
      assert {:ok, before_approval} = Log.snapshot(session_storage_path(session_id))
      assert Sigma.Agent.Backplane.PlanProjection.latest(before_approval.messages) == nil

      {:ok, approval_view, approval_html} = live_loaded(conn, session_path(session_id))
      assert approval_html =~ "Allow update_plan for this tool call?"
      refute has_element?(approval_view, "#session-plan")

      approval_view
      |> form("#ask-user-questions form", %{"selected_answer" => "allow_once"})
      |> render_submit()

      assert_eventually(fn ->
        has_element?(approval_view, "#session-plan", "Native client verified")
      end)

      assert_eventually(fn -> not chat_snapshot(approval_view).runtime.active end)
      messages = chat_snapshot(approval_view).messages
      tools = Enum.flat_map(messages, & &1.tools)
      assert Enum.count(tools, &(&1.id == "native-question" and &1.status == "success")) == 1
      assert Enum.count(tools, &(&1.id == "native-plan" and &1.status == "success")) == 1
      refute Enum.any?(messages, &(&1.role == :tool_result))
      assert {:ok, snapshot} = Log.snapshot(session_storage_path(session_id))

      assert %{
               "revision" => 2,
               "plan" => [%{"step" => "Native client verified", "status" => "completed"}]
             } =
               Sigma.Agent.Backplane.PlanProjection.latest(snapshot.messages)

      before_late_reply = File.read!(session_storage_path(session_id))

      html =
        render_hook(approval_view, "answer_user_question", %{
          "question_id" => question_id,
          "answer" => "late answer",
          "selected_answer" => ""
        })

      assert html =~ "Could not answer question"
      assert File.read!(session_storage_path(session_id)) == before_late_reply

      {:ok, reloaded, _} = live_loaded(conn, session_path(session_id))
      refute has_element?(reloaded, "#ask-user-questions")
      assert has_element?(reloaded, "#session-plan", "Native client verified")
      assert chat_snapshot(reloaded).messages == messages
      assert {:ok, restored} = Log.snapshot(session_storage_path(session_id))
      assert restored.messages == snapshot.messages
    end)
  end

  test "async cards survive reload, require complete replies and deliver once", %{conn: conn} do
    with_mock_provider(AsyncToolsProvider, fn ->
      with_capture_provider_pid(self(), fn ->
        session_id = unique_session_id("async-ui")
        {:ok, view, _} = live_loaded(conn, session_path(session_id))
        render_submit(view, "send_prompt", %{"value" => "Ask asynchronously", "images" => []})

        assert_eventually(fn ->
          has_element?(view, "#async-interactions details", "Agent questions")
        end)

        assert_eventually(fn -> not chat_snapshot(view).runtime.active end)
        assert_receive {:provider_params, _}, 3_000
        assert_receive {:provider_params, _}, 3_000

        agent = Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent)
        assert {:ok, %{items: items}} = Sigma.Agent.async_interaction_snapshot(agent)
        question = Enum.find(items, & &1["questions"])
        notice = Enum.find(items, & &1["message"])
        assert question["can_reply"] and notice["can_reply"]
        before_messages = Sigma.Agent.messages(agent)
        {:ok, refreshed, html} = live_loaded(conn, session_path(session_id))
        assert html =~ "Choose a direction"
        assert html =~ "The agent can continue while you review"
        refute has_element?(refreshed, "[aria-label='Alternative executions']")
        assert Sigma.Agent.messages(agent) == before_messages
        refute_receive {:provider_params, _}, 50

        refreshed
        |> form("#async-reply-#{question["item_id"]}", %{
          "answers" => %{"0" => %{"selected" => "Continue", "text" => ""}}
        })
        |> render_submit()

        assert render(refreshed) =~ "Could not confirm reply delivery"
        assert Sigma.Agent.messages(agent) == before_messages

        refreshed
        |> form("#async-reply-#{question["item_id"]}", %{
          "answers" => %{
            "0" => %{"selected" => "Continue", "text" => ""},
            "1" => %{"text" => "  preserve my answer\n"}
          }
        })
        |> render_submit()

        assert_receive {:provider_params, params}, 5_000

        replies =
          Enum.filter(params.context.messages, fn message ->
            message.role == :user and is_map(message[:metadata]) and
              Map.has_key?(message.metadata, "async_interaction")
          end)

        assert [reply] = replies
        assert reply.content =~ "  preserve my answer\n"

        assert_eventually(fn -> not chat_snapshot(refreshed).runtime.active end)
        assert {:ok, %{items: delivered_items}} = Sigma.Agent.async_interaction_snapshot(agent)
        delivered_question = Enum.find(delivered_items, &(&1["item_id"] == question["item_id"]))

        assert delivered_question["status"] == "consumed",
               inspect(delivered_question, limit: :infinity, printable_limit: :infinity)

        assert_eventually(fn ->
          has_element?(
            refreshed,
            "#async-interaction-#{question["item_id"]}[data-status=consumed]"
          )
        end)

        refreshed |> element("#async-dismiss-#{notice["item_id"]}") |> render_click()

        assert has_element?(
                 refreshed,
                 "#async-interaction-#{notice["item_id"]}[data-status=dismissed]"
               )

        before_messages = Sigma.Agent.messages(agent)
        {:ok, reloaded, _} = live_loaded(conn, session_path(session_id))

        assert has_element?(
                 reloaded,
                 "#async-interaction-#{question["item_id"]}[data-status=consumed]"
               )

        refute has_element?(reloaded, "#async-reply-#{question["item_id"]}")
        refute has_element?(reloaded, "[aria-label='Alternative executions']")
        assert Sigma.Agent.messages(agent) == before_messages
        refute_receive {:provider_params, _}, 50
      end)
    end)
  end

  test "rejected prompt displays the assembled estimate in the context sidebar", %{conn: conn} do
    session_id = unique_session_id("overflow-estimate")
    {:ok, view, _} = live_loaded(conn, session_path(session_id))

    view
    |> element("#custom-context-limit-form")
    |> render_submit(%{"context_limit" => "1024"})

    render_submit(view, "send_prompt", %{
      "value" => String.duplicate("large prompt ", 800),
      "images" => []
    })

    assert_eventually(fn ->
      agent = Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent)
      status = Sigma.Agent.status(agent)
      estimate = status.context_snapshot.next_request_estimated_input_tokens

      status.phase == :failed and estimate > 1024 and
        has_element?(view, "#session-context-details progress[value='#{estimate}']") and
        not has_element?(view, "#session-context-details", "estimate stale")
    end)
  end

  test "context limit defaults, synchronizes between views and survives runtime restart", %{
    conn: conn
  } do
    session_id = unique_session_id("context-limit")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))
    assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})
    path = session_path(session_id)
    {:ok, first, html} = live_loaded(conn, path)
    assert has_element?(first, "#context-limit-select option[value='256000'][selected]", "256k")

    assert html
           |> Floki.parse_document!()
           |> Floki.find("#context-limit-select option")
           |> length() == 5

    {:ok, second, _} = live_loaded(conn, path)
    {:ok, {agent, _}} = Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)
    assert Sigma.Agent.status(agent).context_policy.context_window == 256_000

    for limit <- [384_000, 500_000, 768_000, 1_000_000, 256_000] do
      first
      |> element("#context-limit-form")
      |> render_change(%{"context_limit" => to_string(limit)})

      assert Sigma.Agent.status(agent).context_policy.context_limit == limit

      assert_eventually(fn ->
        has_element?(second, "#context-limit-select option[value='#{limit}'][selected]")
      end)

      metadata =
        ConfigManager.sessions_dir(@workdir)
        |> Path.join(session_id <> ".meta.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      assert metadata["context_limit"] == limit
    end

    render_change(first, "select_context_limit", %{"context_limit" => "131072"})
    assert Sigma.Agent.status(agent).context_policy.context_limit == 131_072
    assert has_element?(first, "#context-limit-select option[value='131072'][selected]")
    render_change(first, "select_context_limit", %{"context_limit" => "0"})
    assert Sigma.Agent.status(agent).context_policy.context_limit == 131_072
    render_change(first, "select_context_limit", %{"context_limit" => "768000"})
    stop_repository_supervisors(@workdir)
    {:ok, reopened, _} = live_loaded(conn, path)
    assert has_element?(reopened, "#context-limit-select option[value='768000'][selected]")
    {:ok, {restarted, _}} = Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)
    assert Sigma.Agent.status(restarted).context_policy.context_limit == 768_000
    assert Sigma.Agent.status(restarted).context_policy.threshold == 691_200
  end

  for active? <- [false, true] do
    @context_limit_active active?
    test "adopts the context default for an existing runtime with active=#{active?}", %{
      conn: conn
    } do
      session_id = unique_session_id("context-limit-existing")
      storage_path = session_storage_path(session_id)
      File.mkdir_p!(Path.dirname(storage_path))
      assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})
      Application.put_env(:sigma_web, :blocking_provider_pid, self())
      on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

      {:ok, %{agent: agent}} =
        Sigma.Agent.Runtime.get_session(@workdir, session_id,
          model: %{id: "mock-model", provider: "mock-provider", api: "mock-api"},
          provider: BlockingTurnProvider,
          transcript_path: storage_path,
          cwd: @workdir
        )

      assert is_nil(Sigma.Agent.status(agent).context_policy.context_limit)
      :ok = Sigma.Agent.subscribe(agent)

      provider =
        if @context_limit_active do
          Sigma.Agent.prompt(agent, "working")
          assert_receive {:web_provider_waiting, provider, "working"}, 2_000
          provider
        end

      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      if @context_limit_active do
        assert is_nil(Sigma.Agent.status(agent).context_policy.context_limit)
        assert render(view) =~ "Context limit applies after the current turn finishes."
        assert has_element?(view, "#context-limit-select[disabled]")
        send(provider, :release_web_provider)
        assert_receive {:turn_completed, _}, 2_000
      end

      assert_eventually(fn ->
        Sigma.Agent.status(agent).context_policy.context_limit == 256_000 and
          has_element?(view, "#session-context-details", "Context window: 256K tokens")
      end)

      refute render(view) =~ "Context limit applies after the current turn finishes."
    end
  end

  test "rejects unregistered repository route", %{conn: conn} do
    path = System.tmp_dir!()
    encoded = Base.url_encode64(path, padding: false)

    assert {:error, {:redirect, %{to: "/", flash: %{"error" => "Repository is not registered."}}}} =
             live(conn, "/repository/#{encoded}/sessions/#{unique_session_id("unregistered")}")
  end

  test "rejects invalid repository route", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/", flash: %{"error" => "Repository is not registered."}}}} =
             live(conn, "/repository/not-base64!/sessions/#{unique_session_id("invalid")}")
  end

  test "React chat sync restores canonical messages and admission state", %{conn: conn} do
    session_id = unique_session_id("react-sync")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    render_hook(view, "chat.sync", %{"id" => "messages", "conversation_id" => session_id})
    assert_reply(view, %{status: "ok"})

    assert_push_event(view, "chat:event", %{
      type: "chat.snapshot",
      conversation_id: ^session_id,
      messages: [],
      admission: %{allowWhileStreaming: true, canSubmit: true}
    })

    assert has_element?(view, "#messages[phx-hook='SigmaReactChat'][phx-update='ignore']")
  end

  test "React chat steers the displayed turn and queues an explicit follow-up", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("react-follow-up")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))
      params = %{"id" => "messages", "conversation_id" => session_id, "text" => "first"}
      render_hook(view, "chat.send", Map.put(params, "request_id", "react-first"))
      assert_reply(view, %{status: "ok", admission: "accepted"})
      assert_receive {:web_provider_waiting, first, "first"}, 5_000

      assert_push_event(
        view,
        "chat:event",
        %{
          type: "chat.message",
          message: %{id: first_id, role: :user, content: "first"}
        },
        1000
      )

      assert [%{id: ^first_id}] = chat_snapshot(view).messages
      %{runtime: %{active: true, turnId: turn_id}} = chat_snapshot(view)
      assert is_binary(turn_id)

      for text <- ["late submit", "/init"] do
        render_hook(view, "chat.send", Map.merge(params, %{"text" => text, "intent" => "send"}))
        assert_reply(view, %{status: "error", message: "A turn is already running." <> _})
      end

      correction = Map.merge(params, %{"text" => "correct course", "intent" => "steer"})
      render_hook(view, "chat.send", correction)
      assert_reply(view, %{status: "error"})
      render_hook(view, "chat.send", Map.put(correction, "target_turn_id", "stale-turn"))
      assert_reply(view, %{status: "error", message: "That turn is no longer active." <> _})
      render_hook(view, "chat.send", Map.put(correction, "target_turn_id", turn_id))
      assert_reply(view, %{status: "ok", admission: "queued_as_steering"})

      render_hook(
        view,
        "chat.send",
        Map.merge(params, %{
          "text" => "second",
          "intent" => "follow_up",
          "request_id" => "react-second"
        })
      )

      assert_reply(view, %{status: "ok", admission: "queued_as_follow_up"})
      assert %{steeringCount: 1, followUpCount: 1} = chat_snapshot(view).runtime
      {:ok, observer, _} = live_loaded(conn, session_path(session_id))

      assert %{turnId: ^turn_id, steeringCount: 1, followUpCount: 1} =
               chat_snapshot(observer).runtime

      send(first, :release_web_provider)
      assert_receive {:prompt_consumed, :steering, %{turn_id: ^turn_id}}, 5_000
      assert_receive {:web_provider_waiting, steered, "correct course"}, 5_000
      assert %{steeringCount: 0, followUpCount: 1} = chat_snapshot(observer).runtime
      send(steered, :release_web_provider)
      assert_receive {:turn_completed, ^turn_id}, 5_000
      assert_receive {:web_provider_waiting, second, "second"}, 5_000
      next_turn_id = chat_snapshot(view).runtime.turnId
      assert is_binary(next_turn_id) and next_turn_id != turn_id
      assert %{steeringCount: 0, followUpCount: 0} = chat_snapshot(observer).runtime
      refute has_element?(view, "#flash-info", "Prompt queued as follow-up.")

      for terminal <- [{:turn_completed, turn_id}, {:turn_failed, turn_id}, {:agent_end, []}] do
        send(view.pid, terminal)
        assert %{active: true, turnId: ^next_turn_id} = chat_snapshot(view).runtime
      end

      render_hook(view, "chat.stop", Map.put(params, "target_turn_id", turn_id))
      assert_reply(view, %{status: "error"})
      assert %{active: true, turnId: ^next_turn_id} = chat_snapshot(view).runtime

      send(second, :release_web_provider)
      assert_receive {:turn_completed, ^next_turn_id}, 5_000
    end)
  end

  test "only the sender gets a warning when Stop expires undelivered steering", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("react-expired-steering")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _} = live_loaded(conn, session_path(session_id))
      {:ok, observer, _} = live_loaded(conn, session_path(session_id))
      params = %{"id" => "messages", "conversation_id" => session_id, "text" => "first"}
      render_hook(view, "chat.send", params)
      assert_reply(view, %{status: "ok", admission: "accepted"})
      assert_receive {:web_provider_waiting, _first, "first"}, 5_000
      turn = chat_snapshot(view).runtime.turnId
      target = Map.put(params, "target_turn_id", turn)

      render_hook(
        view,
        "chat.send",
        Map.merge(target, %{"text" => "new instruction", "intent" => "steer"})
      )

      assert_reply(view, %{status: "ok", admission: "queued_as_steering"})
      render_hook(view, "chat.stop", target)
      assert_reply(view, %{status: "ok"})
      assert_receive {:turn_cancelled}, 5_000
      assert_eventually(fn -> render(view) =~ "Your steering message was not delivered" end)
      refute has_element?(view, "#flash-info", "Prompt queued as steering input.")
      send(view.pid, {:upstream_cancel_status, %{target: "Turn"}, %{outcome: :unknown}})
      assert has_element?(view, "#flash-info", "upstream stop is unconfirmed")
      refute has_element?(view, "#flash-info", "Success!")
      refute render(observer) =~ "Your steering message was not delivered"
      assert %{active: false, steeringCount: 0} = chat_snapshot(view).runtime
      refute Enum.any?(chat_snapshot(view).messages, &(&1.content == "new instruction"))
    end)
  end

  describe "live follow-up queue" do
    setup %{conn: conn} do
      write_selectable_provider_configs()
      id = unique_session_id("queue-controls")
      Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, id))
      previous = Application.get_env(:sigma_web, :mock_provider_module)
      Application.put_env(:sigma_web, :blocking_provider_pid, self())
      Application.put_env(:sigma_web, :mock_provider_module, BlockingTurnProvider)

      on_exit(fn ->
        Application.delete_env(:sigma_web, :blocking_provider_pid)
        Application.put_env(:sigma_web, :mock_provider_module, previous)
      end)

      {:ok, view, _} = live_loaded(conn, session_path(id))
      params = %{"id" => "messages", "conversation_id" => id}
      render_hook(view, "chat.send", Map.merge(params, %{"text" => "first", "intent" => "send"}))
      assert_reply(view, %{status: "ok", admission: "accepted"})
      assert_receive {:web_provider_waiting, provider, "first"}, 5_000

      for text <- ["A", "B"] do
        render_hook(
          view,
          "chat.send",
          Map.merge(params, %{"text" => text, "intent" => "follow_up"})
        )

        assert_reply(view, %{status: "ok", admission: "queued_as_follow_up"})
      end

      assert_eventually(fn -> has_element?(view, "#session-prompt-queue", "Queued · 2") end)
      agent = Sigma.Agent.Runtime.lookup(@workdir, id, :agent)
      assert {:ok, %{items: [a, b]}} = Sigma.Agent.prompt_queue(agent)
      {:ok, observer, _} = live_loaded(conn, session_path(id))
      %{id: id, view: view, observer: observer, a: a, b: b, provider: provider, agent: agent}
    end

    test "pause, reload, withdraw and resume synchronize across windows without sending A", ctx do
      assert has_element?(ctx.observer, "#queued-#{ctx.a.message_id}", "A")
      assert has_element?(ctx.observer, "#queued-#{ctx.b.message_id}", "B")
      ctx.observer |> element("#stop-and-pause-queue") |> render_click()
      assert_receive {:turn_cancelled}, 5_000
      assert_eventually(fn -> has_element?(ctx.view, "#resume-queue:not([disabled])") end)

      {:ok, reloaded, _} = live_loaded(ctx.conn, session_path(ctx.id))
      assert has_element?(reloaded, "#session-prompt-queue", "Queue paused · 2")
      refute_receive {:web_provider_waiting, _, _}, 100
      reloaded |> element("#queue-remove-#{ctx.a.message_id}") |> render_click()

      assert_eventually(fn ->
        has_element?(ctx.view, "#session-prompt-queue", "Queue paused · 1")
      end)

      refute has_element?(ctx.view, "#queued-#{ctx.a.message_id}")
      assert {:ok, %{revision: revision}} = Sigma.Agent.prompt_queue(ctx.agent)
      ctx.view |> element("#resume-queue") |> render_click()
      assert_receive {:web_provider_waiting, second, "B"}, 5_000
      refute has_element?(ctx.observer, "#session-prompt-queue")

      render_click(ctx.observer, "queue.remove", %{
        "message" => ctx.b.message_id,
        "revision" => revision
      })

      assert has_element?(ctx.observer, "#flash-error", "The queue changed")
      refute has_element?(ctx.view, "#flash-error", "The queue changed")
      send(second, :release_web_provider)
      assert_receive {:turn_completed, turn} when turn == ctx.b.turn_id, 5_000
      refute_receive {:web_provider_waiting, _, _}, 100
      assert {:ok, %{items: [], paused: false}} = Sigma.Agent.prompt_queue(ctx.agent)
    end

    test "a stale editor can compare its draft and explicitly save against a newer revision",
         ctx do
      edit = "#queue-edit-#{ctx.b.message_id}"
      ctx.view |> element(edit) |> render_click()
      ctx.observer |> element(edit) |> render_click()

      ctx.observer |> form("#queue-edit-form", text: "revised B") |> render_submit()
      ctx.view |> form("#queue-edit-form", text: "my B") |> render_submit()
      assert has_element?(ctx.view, "#session-prompt-queue [role=alert]", "The queue changed")
      assert has_element?(ctx.view, "#queue-edit-form", "Currently queued · revised B")
      assert has_element?(ctx.view, "#queue-edit-text", "my B")
      assert {:ok, %{items: [_, %{text: "revised B"}]}} = Sigma.Agent.prompt_queue(ctx.agent)
      ctx.view |> form("#queue-edit-form") |> render_submit()
      ctx.view |> element("#queue-up-#{ctx.b.message_id}") |> render_click()

      assert_eventually(fn ->
        has_element?(ctx.observer, "#session-prompt-queue li:first-child", "my B")
      end)

      send(ctx.provider, :release_web_provider)
      assert_receive {:web_provider_waiting, second, "my B"}, 5_000
      send(second, :release_web_provider)
      assert_receive {:web_provider_waiting, third, "A"}, 5_000
      send(third, :release_web_provider)
      assert_receive {:turn_completed, turn} when turn == ctx.a.turn_id, 5_000
    end

    test "an update in another window keeps the current page and its editor visible", ctx do
      ctx.view |> element("#stop-and-pause-queue") |> render_click()
      assert_receive {:turn_cancelled}, 5_000

      for i <- 3..9 do
        assert {:queued_as_follow_up, _} = Sigma.Agent.follow_up(ctx.agent, "Follow-up #{i}")
      end

      assert_eventually(fn ->
        has_element?(ctx.view, "#session-prompt-queue", "Queue paused · 9")
      end)

      ctx.view |> element("#session-prompt-queue button", "Next") |> render_click()
      assert {:ok, %{items: [ninth]}} = Sigma.Agent.prompt_queue(ctx.agent, 8)
      ctx.view |> element("#queue-edit-#{ninth.message_id}") |> render_click()
      ctx.observer |> element("#queue-down-#{ctx.a.message_id}") |> render_click()

      assert_eventually(fn ->
        has_element?(ctx.observer, "#session-prompt-queue li:first-child", "B")
      end)

      assert has_element?(ctx.view, "#queue-edit-text", "Follow-up 9")

      ctx.view |> form("#queue-edit-form", text: "last draft") |> render_submit()
      assert has_element?(ctx.view, "#queue-edit-form", "Currently queued · Follow-up 9")
      assert has_element?(ctx.view, "#queue-edit-text", "last draft")
      ctx.view |> element("#queue-edit-form button", "Cancel") |> render_click()
      ctx.observer |> element("#queue-remove-#{ctx.a.message_id}") |> render_click()

      assert_eventually(fn ->
        has_element?(ctx.view, "#queued-#{ninth.message_id}", "Follow-up 9")
      end)

      assert has_element?(ctx.view, "#queued-#{ctx.b.message_id}")
      refute has_element?(ctx.view, "#session-prompt-queue button", "Previous")
      refute_receive {:web_provider_waiting, _, _}, 100
    end
  end

  test "React chat batches message replacements and recovers their sequence", %{conn: conn} do
    session_id = unique_session_id("react-sequence")
    {:ok, view, html} = live_loaded(conn, session_path(session_id))
    initial = chat_config(html)
    message = Message.assistant("react-stream", %{content: "first"})

    send(view.pid, {:agent_start, @workdir})
    send(view.pid, {:message_start, message})
    send(view.pid, {:message_update, %{message | content: "latest"}, :text_delta})
    send(view.pid, :flush_chat)
    render(view)

    assert_push_event(view, "chat:event", %{
      type: "chat.message",
      message_id: "react-stream",
      sequence: 1,
      message: %{content: "latest", status: "streaming"},
      runtime: %{active: true}
    })

    send(view.pid, {:message_end, %{message | content: "finished"}})
    send(view.pid, :flush_chat)
    render(view)

    assert_push_event(view, "chat:event", %{
      type: "chat.message",
      sequence: 2,
      message: %{content: "finished", status: "complete"},
      runtime: %{active: true}
    })

    snapshot = chat_snapshot(view)
    assert snapshot.sequences["react-stream"] == 2
    assert [%{content: "finished"}] = snapshot.messages
    assert chat_config(render(view)) == initial
  end

  @tag :automatic_recovery_ui
  test "automatic recovery replaces failed status until admission or another terminal event", %{
    conn: conn
  } do
    session_id = unique_session_id("automatic-recovery-status")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    send(view.pid, {:turn_failed, "failed-source"})
    assert %{active: false, phase: :failed} = chat_snapshot(view).runtime

    for terminal <- [{:turn_cancelled}, {:turn_error, "Recovery closure is unconfirmed"}] do
      send(view.pid, {:recovery_started, %{source_run_id: "failed-source"}})

      assert %{active: true, phase: :session_operation, label: "Preparing recovery…"} =
               chat_snapshot(view).runtime

      send(view.pid, terminal)
      assert %{active: false} = chat_snapshot(view).runtime
    end

    send(view.pid, {:recovery_started, %{source_run_id: "failed-source"}})
    send(view.pid, {:agent_start, @workdir})

    assert %{active: true, phase: :streaming_provider} = chat_snapshot(view).runtime
    assert chat_snapshot(view).messages == []
  end

  @tag :automatic_recovery_ui
  test "an eligibility probe status cannot revive a failed turn before recovery starts" do
    source = "failed-recovery-source"

    socket =
      recovery_socket(
        agent: nil,
        runtime_status: :failed,
        turn_id: source,
        turn_in_flight: false
      )

    status = %{
      phase: :session_operation,
      turn_id: source,
      context_policy: %{context_limit: 256_000}
    }

    assert {:noreply, observed} =
             Sigma.Web.SessionLive.handle_async(:agent_status, {:ok, status}, socket)

    assert observed.assigns.runtime_status == :failed
    refute observed.assigns.turn_in_flight

    assert {:noreply, recovering} =
             Sigma.Web.SessionLive.handle_info(
               {:recovery_started, %{source_run_id: source, turn_id: "queued-follow-up"}},
               observed
             )

    assert recovering.assigns.turn_id == "queued-follow-up"
    assert recovering.assigns.runtime_status == :session_operation
    assert recovering.assigns.turn_in_flight
  end

  test "a late status from a previous turn cannot retarget the running composer" do
    socket =
      recovery_socket(
        agent: nil,
        turn_id: "current",
        turn_in_flight: true,
        runtime_status: :running_tools
      )

    for phase <- [:completed, :streaming_provider] do
      status = %{phase: phase, turn_id: "previous", context_policy: %{context_limit: 256_000}}

      assert {:noreply, updated} =
               Sigma.Web.SessionLive.handle_async(:agent_status, {:ok, status}, socket)

      assert %{active: true, turnId: "current", phase: :running_tools} =
               recovery_chat_snapshot(updated).runtime
    end
  end

  test "a previous active status cannot revive the composer after a newer turn settles" do
    socket =
      recovery_socket(
        agent: nil,
        turn_id: "current",
        turn_in_flight: false,
        runtime_status: :completed
      )

    status = %{
      phase: :streaming_provider,
      turn_id: "previous",
      context_policy: %{context_limit: 256_000}
    }

    assert {:noreply, updated} =
             Sigma.Web.SessionLive.handle_async(:agent_status, {:ok, status}, socket)

    assert updated.assigns.turn_id == "current"

    assert %{active: false, turnId: nil, phase: :completed} =
             recovery_chat_snapshot(updated).runtime
  end

  @tag :automatic_recovery_ui
  test "React Stop remains usable while recovery preparation is displayed", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("automatic-recovery-stop")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      render_hook(view, "chat.send", %{
        "id" => "messages",
        "conversation_id" => session_id,
        "text" => "Controlled turn"
      })

      assert_reply(view, %{status: "ok", admission: "accepted"})
      assert_receive {:web_provider_waiting, _provider, _}, 3_000
      turn_id = chat_snapshot(view).runtime.turnId
      send(view.pid, {:recovery_started, %{source_run_id: "failed-source", turn_id: turn_id}})

      assert %{active: true, phase: :session_operation, turnId: ^turn_id} =
               chat_snapshot(view).runtime

      stop = %{"id" => "messages", "conversation_id" => session_id}
      render_hook(view, "chat.stop", stop)
      assert_reply(view, %{status: "error"})
      render_hook(view, "chat.stop", Map.put(stop, "target_turn_id", turn_id))
      assert_reply(view, %{status: "ok"})
      assert_receive {:turn_cancelled}, 5_000

      assert_eventually(fn ->
        match?(%{active: false, phase: :cancelled}, chat_snapshot(view).runtime)
      end)
    end)
  end

  test "React chat rejects another conversation before admitting a prompt", %{conn: conn} do
    session_id = unique_session_id("react-scope")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    render_hook(view, "chat.send", %{
      "id" => "messages",
      "conversation_id" => "other",
      "text" => "wrong session"
    })

    assert_reply(view, %{status: "error"})
  end

  test "renders session page", %{conn: conn} do
    {:ok, _view, html} = live_loaded(conn, session_path(unique_session_id("render")))
    assert html =~ ~s(phx-hook="SigmaReactChat")
    refute html =~ "Enter sends"
    refute html =~ "Ctrl+Enter to send"
    assert html =~ ~s(id="prompt-input")
    assert chat_config(html)["metadata"]["remoteSkillsUrl"] =~ "/api/v1/skills?repositoryId="
    assert is_list(chat_config(html)["metadata"]["remoteSources"])
    assert html =~ ~s(phx-hook="SigmaReactChat")
    assert html =~ "/init"
    assert html =~ ~s(phx-update="ignore")
    assert html =~ "Session List"
    assert html =~ "Settings"
    assert html =~ "Skills"
    assert html =~ "New Session"
    assert html =~ "Terminal"
    assert html =~ ~s(id="session-terminal-open-btn")
    assert html =~ ~s(id="session-observability-open-btn")
    assert html =~ ~s(href="/repository/#{@encoded_workdir}/skills")
    assert_session_sidebar_order(html)

    document = Floki.parse_document!(html)

    for icon <- ~w(copy edit git-branch refresh play folder laptop shield-alert) do
      assert [svg] = Floki.find(document, "defs #message-icon-#{icon}")
      assert Floki.attribute(svg, "data-icon") == ["ui:#{icon}"]
    end

    assert [] = Floki.find(document, ~s([data-icon-missing], [data-icon-provider^="legacy-"]))

    assert html =~ ~s(id="session-panels")
    assert html =~ ~s(phx-hook="SessionPanels")
    assert html =~ ~s(data-session-panel="navigation")
    assert html =~ ~s(data-session-panel="details")
    assert html =~ ~s(data-session-panel-toggle="details")
    assert html =~ ~s(data-session-panel-backdrop)
    assert html =~ ~s(aria-label="Close session details")
  end

  test "the debug icon follows the log drawer state", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("log-icon")))
    button = ~s(button[aria-label="Debug Logs"])
    icon = button <> ~s( svg[data-icon="ui:bug"])

    assert has_element?(view, ~s(#{icon}[data-icon-variant="outline"]))
    view |> element(button) |> render_click()
    assert has_element?(view, ~s(#{icon}[data-icon-variant="solid"]))
    view |> element(button) |> render_click()
    assert has_element?(view, ~s(#{icon}[data-icon-variant="outline"]))
  end

  @tag :tmp_dir
  test "renders while runtime session startup is busy", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{"openai" => ["smart"]})
      session_id = unique_session_id("slow-start")
      path = session_storage_path(session_id)
      File.mkdir_p!(Path.dirname(path))
      :ok = Log.persist_event(path, {:agent_start, @workdir})
      {:ok, _} = Log.append_model_change(path, "openai", "smart")

      :ok =
        Log.persist_event(
          path,
          {:message_end,
           Message.user(
             "saved-user",
             "Saved before loading\n" <> String.duplicate("long saved content ", 5000)
           )}
        )

      {:ok, %{repository: repository}} = Sigma.Agent.Runtime.ensure_repository(@workdir)
      :ok = :sys.suspend(repository)

      view =
        try do
          initial_html = conn |> get(session_path(session_id)) |> html_response(200)
          assert chat_config(initial_html)["messages"] == []
          assert initial_html =~ ~s(id="session-history-preview")
          assert initial_html =~ "Saved before loading"
          assert byte_size(initial_html) < 60_000

          {:ok, view, _html} = live(conn, session_path(session_id))
          html = render(view)

          assert html =~ ~s(phx-hook="SigmaReactChat")
          assert html =~ "Loading session..."
          assert inspect(chat_snapshot(view).messages) =~ "Saved before loading"
          refute chat_snapshot(view).admission.canSubmit
          refute html =~ "Could not load session"
          refute html =~ "pending_user_questions"

          :ok =
            Log.persist_event(
              path,
              {:message_end, Message.user("during-load", "Committed while loading")}
            )

          view
        after
          :sys.resume(repository)
        end

      loaded_html = render_async(view, 4_000)
      assert loaded_html =~ ~s(phx-hook="SigmaReactChat")
      refute loaded_html =~ "Could not load session"
      assert chat_snapshot(view).admission.canSubmit
      assert inspect(chat_snapshot(view).messages) =~ "Saved before loading"
      assert inspect(chat_snapshot(view).messages) =~ "Committed while loading"
    end)
  end

  test "historical unconfirmed tool calls remain visible during a fresh turn", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("unconfirmed-history")
    path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(path))
    :ok = Log.persist_event(path, {:agent_start, @workdir})
    :ok = Log.persist_event(path, {:message_end, Message.user("saved-user", "Inspect files")})

    unfinished =
      Message.assistant("saved-call", %{
        content: [%{type: :tool_call, id: "saved-tool", name: "skills::list", arguments: %{}}],
        metadata: %{turn_id: "old-turn"}
      })

    :ok = Log.persist_event(path, {:message_end, unfinished})

    result =
      Message.tool_result("saved-orphan-result", %{
        tool_call_id: "missing-call",
        tool_name: "read_file",
        content: "Saved tool output",
        timestamp: System.system_time(:millisecond)
      })

    :ok = Log.persist_event(path, {:message_end, result})
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      assert [%{status: "pending", statusLabel: "result unconfirmed", result: nil}] =
               Enum.find(chat_snapshot(view).messages, &(&1.id == unfinished.id)).tools

      assert %{role: :tool_result, author: "Tool result", content: "Saved tool output"} =
               Enum.find(chat_snapshot(view).messages, &(&1.id == result.id))

      render_hook(view, "send_prompt", %{"value" => "Continue with a fresh turn", "images" => []})
      assert_reply(view, %{status: "accepted"})
      assert_receive {:web_provider_waiting, provider, "Continue with a fresh turn"}, 1_000

      try do
        {:ok, reloaded, _html} = live_loaded(conn, session_path(session_id))
        assert chat_snapshot(reloaded).runtime.active

        assert [%{status: "pending", statusLabel: "result unconfirmed", result: nil}] =
                 Enum.find(chat_snapshot(reloaded).messages, &(&1.id == unfinished.id)).tools

        assert %{role: :tool_result, content: "Saved tool output"} =
                 Enum.find(chat_snapshot(reloaded).messages, &(&1.id == result.id))
      after
        send(provider, :release_web_provider)
      end

      assert_eventually(fn -> not chat_snapshot(view).runtime.active end)
    end)
  end

  test "runtime load errors retain readable partial history with failed admission" do
    session_id = unique_session_id("load-failed-history")
    path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(path))
    :ok = Log.persist_event(path, {:agent_start, @workdir})
    {:ok, _} = Log.append_model_change(path, "openai", "smart")
    :ok = Log.persist_event(path, {:message_end, Message.user("retained-user", "Continue work")})

    partial_json = ~s({"cmd":"printf never-execute |)

    partial =
      Message.assistant("retained-partial", %{
        content: [
          %{type: :text, text: "Saved partial response"},
          %{type: :tool_call, id: "unfinished", name: "exec_command", partial_json: partial_json}
        ],
        stop_reason: :error,
        metadata: %{provider_failure: %{kind: :malformed_stream, code: "invalid_tool_arguments"}}
      })

    :ok = Log.persist_event(path, {:message_end, partial})
    File.write!(Path.rootname(path) <> ".meta.json", ~s({"title":"Retained session"}))
    original = File.read!(path)
    assert {:ok, snapshot} = Log.snapshot(path)
    reason = {:invalid_plan_journal, {:invalid_content_field, :tool_call, :arguments}}

    interrupted =
      Backplane.AgentRuntime.Error.new(
        :resource_conflict,
        "The previous tool result is unconfirmed.",
        details: %{reason: :interrupted_tool_intent}
      )

    for {result, label} <- [
          {{:ok, {:error, reason}}, "invalid_plan_journal"},
          {{:exit, {:noproc, {:load, session_id}}}, "noproc"},
          {{:ok, {:error, {:shutdown, {:failed_to_start_child, :agent, interrupted}}}},
           interrupted.message}
        ] do
      socket =
        recovery_socket(
          session_id: session_id,
          sessions_dir: Path.dirname(path),
          storage_path: path,
          session_ready: false,
          runtime_status: :loading,
          effort_setting: nil,
          renaming_session: nil,
          agent: nil,
          agent_ref: nil
        )

      assert {:noreply, failed} =
               Sigma.Web.SessionLive.handle_async(:session_load, result, socket)

      assert failed.assigns.runtime_status == :failed
      refute failed.assigns.session_ready
      assert failed.assigns.agent == nil
      assert failed.assigns.current_model == "smart"
      assert failed.assigns.active_provider_id == "openai"

      assert failed.assigns.display_messages[partial.id].content ==
               List.last(snapshot.display_messages).content

      assert failed.assigns.session_metrics ==
               Sigma.Session.Metrics.snapshot(%{snapshot.metrics | session_id: session_id})

      refute failed.assigns.chat_initial.admission.canSubmit
      assert failed.assigns.chat_initial.runtime.phase == :failed
      assert failed.assigns.chat_initial.messages != []
      assert failed.assigns.display_messages["retained-user"].content == "Continue work"
      assert inspect(failed.assigns.chat_initial.messages) =~ "Saved partial response"

      assert [%{status: "pending", statusLabel: "result unconfirmed", result: nil}] =
               List.last(failed.assigns.chat_initial.messages).tools

      assert failed.assigns.flash["error"] =~ "Could not load session"

      html = render_session(failed.assigns)
      assert html =~ "Retained session"
      assert html =~ "Failed"
      assert html =~ "session-load-error"
      assert html =~ label
      refute html =~ "Loading session..."

      assert {:noreply, blocked} =
               Sigma.Web.SessionLive.handle_event(
                 "continue_session",
                 %{"msg-id" => partial.id},
                 failed
               )

      assert blocked.assigns.flash["error"] ==
               String.replace_prefix(
                 failed.assigns.flash["error"],
                 "Could not load session: ",
                 "Could not continue session: "
               )

      refute blocked.assigns.flash["info"] == "Session is still loading."
      refute blocked.assigns.session_ready
      refute recovery_chat_snapshot(blocked).admission.canSubmit
      assert blocked.assigns.agent == nil
      refute blocked.assigns[:pending_continue]

      assert {:reply, %{status: "ok"}, action_blocked} =
               Sigma.Web.SessionLive.handle_event(
                 "chat.action",
                 %{
                   "id" => "messages",
                   "conversation_id" => session_id,
                   "message_id" => partial.id,
                   "action" => "continue_session"
                 },
                 failed
               )

      assert action_blocked.assigns.flash["error"] == blocked.assigns.flash["error"]
      refute recovery_chat_snapshot(action_blocked).admission.canSubmit
      assert action_blocked.assigns.agent == nil
      refute action_blocked.assigns[:pending_continue]

      assert {:reply, %{status: "error"}, _} =
               Sigma.Web.SessionLive.handle_event(
                 "chat.send",
                 %{"id" => "messages", "conversation_id" => session_id, "text" => "run"},
                 failed
               )

      assert File.read!(path) == original
      assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent) == nil
      assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :writer) == nil
    end
  end

  test "exposes runtime context warnings outside the collapsible details panel" do
    for policy <- [
          %{overflow: :hard_overflow},
          %{tokens_remaining: 0, estimate_stale: false}
        ] do
      html = session_render_assigns(context_policy: policy) |> render_session()
      document = Floki.parse_document!(html)

      assert [_] =
               Floki.find(
                 document,
                 "#session-context-warning[data-session-context-open][data-session-panel-toggle=details]"
               )

      assert Floki.find(document, "#session-details #session-context-warning") == []
      assert [_] = Floki.find(document, "#session-context-details[tabindex='-1']")
    end

    html = session_render_assigns(context_policy: %{}) |> render_session()
    assert Floki.find(Floki.parse_document!(html), "#session-context-warning") == []
  end

  test "places fork lineage in metadata and keeps inherited usage in session usage" do
    html =
      session_render_assigns(
        parent_session_id: "parent-session",
        session_metrics: %{inherited_usage: %{total_tokens: 3000, request_count: 2}}
      )
      |> render_session()

    document = Floki.parse_document!(html)

    [link] =
      Floki.find(
        document,
        "[aria-label='Connections and metadata'] a[href='#{session_path("parent-session")}']"
      )

    assert Floki.text(link) =~ "forked from: parent-session"
    overview = Floki.find(document, ".sigma-session-overview")
    assert Floki.text(overview) =~ "inherited: 3K tokens (2 requests)"
    refute Floki.text(overview) =~ "Lineage"
    refute Floki.text(overview) =~ "forked from:"
  end

  test "does not render the ignored prompt input disabled while loading" do
    html =
      session_render_assigns(session_ready: false, turn_in_flight: false)
      |> render_session()

    [prompt_input] =
      html
      |> Floki.parse_document!()
      |> Floki.find("#prompt-input")

    refute has_attr?(prompt_input, "disabled")

    [compact_button] =
      html
      |> Floki.parse_document!()
      |> Floki.find("#compact-session-btn")

    assert has_attr?(compact_button, "disabled")
  end

  test "renders session menu anchors with selector-safe session ids", %{conn: conn} do
    session_id = unique_session_id("selector-safe")
    listed_session_id = "PR#5"
    sessions_dir = Sigma.Session.ConfigManager.sessions_dir(@workdir)
    File.mkdir_p!(sessions_dir)
    File.write!(Path.join(sessions_dir, "#{listed_session_id}.jsonl"), "")

    {:ok, _view, html} = live_loaded(conn, session_path(session_id))

    assert html =~ ~s(id="session-menu-btn-UFIjNQ")
    assert html =~ ~s(popovertarget="session-menu-UFIjNQ")
    assert html =~ ~s(data-anchor="#session-menu-btn-UFIjNQ")
    refute html =~ ~s(data-anchor="#session-menu-btn-PR#5")

    assert html
           |> Floki.parse_document!()
           |> Floki.find("#session-menu-UFIjNQ [data-menu-icon]")
           |> Floki.attribute("data-icon") == ~w(ui:edit ui:git-branch ui:archive ui:trash)
  end

  test "renders basename session id with hash", %{conn: conn} do
    session_id = "PR#5"
    sessions_dir = Sigma.Session.ConfigManager.sessions_dir(@workdir)
    File.mkdir_p!(sessions_dir)
    File.write!(Path.join(sessions_dir, "#{session_id}.jsonl"), "")

    {:ok, _view, html} = live_loaded(conn, session_path(session_id))

    assert html =~ ~s(phx-hook="SigmaReactChat")
    assert html =~ ~s(id="session-menu-btn-UFIjNQ")
  end

  test "rejects traversal session id route without touching escaped paths", %{conn: conn} do
    sessions_dir = Sigma.Session.ConfigManager.sessions_dir(@workdir)
    outside_path = Path.expand("../escape.jsonl", sessions_dir)

    File.mkdir_p!(sessions_dir)
    File.write!(outside_path, "outside\n")

    assert {:error,
            {:redirect,
             %{
               to: "/repository/#{@encoded_workdir}",
               flash: %{"error" => "Invalid session id."}
             }}} =
             live(conn, session_path("../escape"))

    assert File.read!(outside_path) == "outside\n"
  end

  test "rejects slash-containing session id route", %{conn: conn} do
    assert {:error,
            {:redirect,
             %{
               to: "/repository/#{@encoded_workdir}",
               flash: %{"error" => "Invalid session id."}
             }}} =
             live(conn, session_path("a/b"))
  end

  @tag :session_delete_lifecycle
  test "delete cancels an active turn and removes the session after retirement", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("delete-after-stop")
    storage_path = session_storage_path(session_id)
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      render_hook(view, "chat.send", %{
        "id" => "messages",
        "conversation_id" => session_id,
        "text" => "Controlled deletion lifecycle"
      })

      assert_reply(view, %{status: "ok", admission: "accepted"})
      assert_receive {:web_provider_waiting, _provider, _}, 3_000
      assert chat_snapshot(view).runtime.active

      render_click(view, "session_menu_action", %{"value" => "delete", "session" => session_id})
      assert_receive {:turn_cancelled}, 5_000
      assert_redirect(view, "/repository/#{@encoded_workdir}")
      refute File.exists?(storage_path)
      assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent) == nil
    end)
  end

  test "delete menu action rejects traversal session ids", %{conn: conn} do
    session_id = unique_session_id("delete-safe")
    sessions_dir = Sigma.Session.ConfigManager.sessions_dir(@workdir)
    outside_path = Path.expand("../escape.jsonl", sessions_dir)

    File.mkdir_p!(sessions_dir)
    File.write!(outside_path, "outside\n")

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    assert render_hook(view, "session_menu_action", %{
             "value" => "delete",
             "session" => "../escape"
           }) =~ "This session identifier is invalid. No files were changed."

    assert File.read!(outside_path) == "outside\n"
  end

  test "sidebar rename updates the title while preserving the active session identity", %{
    conn: conn
  } do
    session_id = unique_session_id("rename-active")
    sessions_dir = ConfigManager.sessions_dir(@workdir)
    source_path = session_storage_path(session_id)
    File.mkdir_p!(sessions_dir)
    :ok = Log.persist_event(source_path, {:agent_start, @workdir})
    :ok = Log.persist_event(source_path, {:message_end, Message.user("m1", "hello")})
    metadata = %{"title" => "Original title", "parent_session_id" => "parent", "cwd" => @workdir}
    :ok = Sigma.Session.SessionFiles.update_metadata(sessions_dir, session_id, metadata)
    original_log = File.read!(source_path)

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    owner = Sigma.Agent.Runtime.lookup(@workdir, session_id, :session)
    agent = Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent)

    view
    |> element(~s(button[role="menuitem"][value="rename"][phx-value-session="#{session_id}"]))
    |> render_click()

    assert has_element?(
             view,
             ~s(form[phx-submit="rename_session"] input[name="new_name"][value="Original title"])
           )

    html =
      view
      |> form(~s(form[phx-submit="rename_session"]), %{
        "new_name" => "  Renamed session  "
      })
      |> render_submit()

    assert html =~ "Renamed session"
    assert has_element?(view, ~s(a[aria-current="page"][href="#{session_path(session_id)}"]))
    assert File.read!(source_path) == original_log

    decoded =
      Formata.JSON.decode!(File.read!(Path.join(sessions_dir, "#{session_id}.meta.json")))

    assert decoded["title"] == "Renamed session"
    assert decoded["cwd"] == @workdir
    assert decoded["parent_session_id"] == "parent"
    assert decoded["title_state"]["source"] == "manual"

    refute File.exists?(Path.join(sessions_dir, "Renamed session.jsonl"))
    assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :session) == owner
    assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent) == agent
    assert Process.alive?(agent)

    {:ok, reloaded, html} = live_loaded(conn, session_path(session_id))
    assert html =~ "Renamed session"
    assert html =~ "hello"

    reloaded
    |> element(~s(button[role="menuitem"][value="rename"][phx-value-session="#{session_id}"]))
    |> render_click()

    assert has_element?(
             reloaded,
             ~s(form[phx-submit="rename_session"] input[name="new_name"][value="Renamed session"])
           )
  end

  test "sidebar rename of another session preserves both sessions and their files", %{conn: conn} do
    session_id = unique_session_id("rename-current")
    other_id = unique_session_id("rename-other")
    sessions_dir = ConfigManager.sessions_dir(@workdir)
    File.mkdir_p!(sessions_dir)
    :ok = Log.persist_event(session_storage_path(session_id), {:agent_start, @workdir})
    :ok = Log.persist_event(session_storage_path(other_id), {:agent_start, @workdir})
    original_log = File.read!(session_storage_path(other_id))
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    html =
      render_submit(view, "rename_session", %{"old_id" => other_id, "new_name" => session_id})

    assert html =~ session_id
    assert has_element?(view, ~s(a[aria-current="page"][href="#{session_path(session_id)}"]))
    assert File.read!(session_storage_path(other_id)) == original_log
    assert File.exists?(session_storage_path(session_id))

    assert Formata.JSON.decode!(File.read!(Path.join(sessions_dir, "#{other_id}.meta.json")))[
             "title"
           ] ==
             session_id

    {:ok, _other_view, html} = live_loaded(conn, session_path(other_id))
    assert html =~ session_id
  end

  test "sidebar rename allows titles with path separators without moving files", %{conn: conn} do
    session_id = unique_session_id("rename-safe")
    sessions_dir = Sigma.Session.ConfigManager.sessions_dir(@workdir)
    source_path = Path.join(sessions_dir, "#{session_id}.jsonl")
    outside_path = Path.expand("../escape.jsonl", sessions_dir)

    File.mkdir_p!(sessions_dir)
    :ok = Log.persist_event(source_path, {:agent_start, @workdir})
    original_log = File.read!(source_path)

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    assert render_submit(view, "rename_session", %{
             "old_id" => session_id,
             "new_name" => "../escape"
           }) =~ "../escape"

    assert File.read!(source_path) == original_log
    refute File.exists?(outside_path)
  end

  test "sidebar rename rejects traversal source ids", %{conn: conn} do
    session_id = unique_session_id("rename-source-safe")
    sessions_dir = ConfigManager.sessions_dir(@workdir)
    File.mkdir_p!(sessions_dir)
    outside_path = Path.expand("../escape.jsonl", sessions_dir)
    File.write!(outside_path, "outside\n")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    assert render_submit(view, "rename_session", %{
             "old_id" => "../escape",
             "new_name" => "New title"
           }) =~ "Invalid session id"

    assert File.read!(outside_path) == "outside\n"
    refute File.exists?(Path.expand("../escape.meta.json", sessions_dir))
  end

  test "fork retries colliding generated ids before navigating", %{conn: conn} do
    session_id = unique_session_id("fork-source")
    sessions_dir = Sigma.Session.ConfigManager.sessions_dir(@workdir)
    File.mkdir_p!(sessions_dir)

    source_path = Path.join(sessions_dir, "#{session_id}.jsonl")
    :ok = Sigma.Session.Log.persist_event(source_path, {:agent_start, @workdir})

    :ok =
      Sigma.Session.Log.persist_event(source_path, {:message_end, Message.user("m1", "hello")})

    :ok =
      Sigma.Session.Log.persist_event(
        source_path,
        {:message_end, Message.assistant("m2", %{content: "done"})}
      )

    File.write!(Path.join(sessions_dir, "fork_collision_1.jsonl"), "existing 1\n")
    File.write!(Path.join(sessions_dir, "fork_collision_2.jsonl"), "existing 2\n")

    with_fork_id_generator(~w(fork_collision_1 fork_collision_2 fork_success), fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      html =
        render_hook(view, "session_menu_action", %{
          "value" => "fork",
          "session" => session_id
        })

      assert html =~ ~s(id="fork-session-modal")

      assert {:error,
              {:live_redirect, %{to: "/repository/#{@encoded_workdir}/sessions/fork_success"}}} =
               render_submit(view, "confirm_fork", %{
                 "title" => "Fork after collisions",
                 "switch" => "true"
               })
    end)

    assert File.read!(Path.join(sessions_dir, "fork_collision_1.jsonl")) == "existing 1\n"
    assert File.read!(Path.join(sessions_dir, "fork_collision_2.jsonl")) == "existing 2\n"
    assert File.regular?(Path.join(sessions_dir, "fork_success.jsonl"))
  end

  test "same raw session id in different repositories does not receive each other's events", %{
    conn: conn
  } do
    session_id = unique_session_id("shared")
    other_workdir = unique_workdir("session-live-shared")
    register_repo!(other_workdir, "Other Repo")

    on_exit(fn ->
      stop_repository_supervisors(other_workdir)
      File.rm_rf!(other_workdir)
    end)

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    {:ok, other_view, _html} = live_loaded(conn, session_path(other_workdir, session_id))

    render_submit(view, "send_prompt", %{"value" => "from repo one"})

    assert_eventually(fn ->
      Enum.any?(chat_snapshot(view).messages, &(&1.content == "from repo one"))
    end)

    refute_eventually(fn -> render(other_view) =~ "from repo one" end)
  end

  test "opens one session-owned terminal and closes it explicitly", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("terminal")))

    html =
      view
      |> element("#session-terminal-open-btn")
      |> render_click()

    assert html =~ ~s(id="session-terminal-panel")
    assert html =~ ~s(phx-hook="SessionTerminals")

    assert_eventually(fn -> render(view) =~ "1 retained terminals" end)
    html = render(view)

    [terminal_id] =
      html
      |> Floki.parse_document!()
      |> Floki.find("[role=tab]")
      |> Floki.attribute("data-terminal-id")

    render_hook(view, "terminal_close", %{"terminal_id" => terminal_id})
    assert_eventually(fn -> render(view) =~ "No retained terminals." end)
  end

  test "retained exited terminal reattaches read-only with its exit status", %{conn: conn} do
    session_id = unique_session_id("terminal-history")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    render_hook(view, "terminal_open", %{})
    assert_eventually(fn -> terminal_ids(render(view)) |> length() == 1 end)
    [terminal_id] = terminal_ids(render(view))
    manager = Sigma.Agent.Runtime.lookup(@workdir, session_id, :terminal_manager)

    assert_eventually(fn ->
      match?({:ok, %{entries: [%{state: :running}]}}, Sigma.Agent.Terminals.Manager.list(manager))
    end)

    assert_eventually(fn -> terminal_fence(render(view), terminal_id)["attachment_id"] != nil end)
    original_fence = terminal_fence(render(view), terminal_id)

    assert {:ok, :stopping} = Sigma.Agent.Terminals.Manager.shell_exited(manager, terminal_id, 7)

    assert {:ok, %{state: :exited, exit_status: 7}} =
             Sigma.Agent.Terminals.Manager.await_cleanup(manager, terminal_id, 1)

    assert_eventually(fn ->
      html = render(view)
      html =~ "exit 7" and terminal_fence(html, terminal_id)["controller"] != true
    end)

    html =
      render_hook(
        view,
        "terminal_resize",
        Map.merge(original_fence, %{"cols" => 81, "rows" => 25})
      )

    refute html =~ "Terminal request failed"

    render_hook(view, "terminal_select", %{
      "terminal_id" => terminal_id,
      "generation" => terminal_fence(render(view), terminal_id)["generation"],
      "rendered_sequence" => 0
    })

    assert_eventually(fn -> terminal_fence(render(view), terminal_id)["attachment_id"] != nil end)
    refute terminal_fence(render(view), terminal_id)["controller"]
  end

  test "terminal docks after the composer inside the central workspace", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("terminal-layout")))

    render_hook(view, "terminal_open", %{})

    assert has_element?(
             view,
             ".sigma-session-main > .sigma-session-composer + #session-terminal-panel"
           )

    refute has_element?(view, ".sigma-session-shell > #session-terminal-panel")
    assert has_element?(view, ".sigma-session-shell > aside")
    assert has_element?(view, ".sigma-session-shell > .sigma-session-rail")

    render_hook(view, "terminal_collapse", %{})
    refute has_element?(view, "#session-terminal-panel")
    assert has_element?(view, ".sigma-session-main > .sigma-session-transcript")
    assert has_element?(view, ".sigma-session-main > .sigma-session-composer")
  end

  test "restores a retained terminal as an observer and explicitly reacquires vacant control", %{
    conn: conn
  } do
    path = session_path(unique_session_id("terminal-restore"))
    {:ok, first, _} = live_loaded(conn, path)
    render_hook(first, "terminal_open", %{})
    assert_eventually(fn -> render(first) =~ "You control input" end)
    [id] = terminal_ids(render(first))
    fence = terminal_fence(render(first), id)
    render_hook(first, "terminal_collapse", %{})

    {:ok, second, _} = live_loaded(conn, path)
    restore = %{"terminal_id" => id, "incarnation_id" => fence["incarnation_id"]}

    assert terminal_ids(
             render_hook(second, "terminal_restore", %{restore | "incarnation_id" => "old"})
           ) == []

    assert terminal_ids(render_hook(second, "terminal_restore", restore)) == [id]
    assert render(second) =~ "Read only"

    render_hook(second, "terminal_select", %{
      "terminal_id" => id,
      "generation" => fence["generation"],
      "rendered_sequence" => 0,
      "acquire_control" => true
    })

    assert render(second) =~ "You control input"
    assert terminal_fence(render(second), id)["generation"] == fence["generation"]
    render_hook(first, "terminal_open", %{"terminal_id" => id})
    assert render(first) =~ "Read only"
    assert render(second) =~ "You control input"
    render_hook(second, "terminal_close", %{"terminal_id" => id})
  end

  test "two windows share the catalog while keeping terminal selection local", %{conn: conn} do
    session_id = unique_session_id("terminal-windows")
    path = session_path(session_id)
    {:ok, first, _html} = live_loaded(conn, path)
    {:ok, second, _html} = live_loaded(conn, path)

    render_hook(first, "terminal_open", %{})
    render_hook(second, "terminal_open", %{})

    assert_eventually(fn -> terminal_ids(render(first)) |> length() == 1 end)
    assert_eventually(fn -> terminal_ids(render(second)) == terminal_ids(render(first)) end)

    render_hook(first, "terminal_create", %{})
    assert_eventually(fn -> terminal_ids(render(first)) |> length() == 2 end)
    assert_eventually(fn -> terminal_ids(render(second)) == terminal_ids(render(first)) end)
    [first_id, second_id] = terminal_ids(render(first))

    render_hook(first, "terminal_select", %{
      "terminal_id" => first_id,
      "generation" => terminal_fence(render(first), first_id)["generation"],
      "rendered_sequence" => 0
    })

    render_hook(second, "terminal_select", %{
      "terminal_id" => second_id,
      "generation" => terminal_fence(render(second), second_id)["generation"],
      "rendered_sequence" => 0
    })

    assert selected_terminal_id(render(first)) == first_id
    assert selected_terminal_id(render(second)) == second_id

    stale_generation =
      terminal_fence(render(first), first_id)["generation"] |> String.to_integer() |> Kernel.+(1)

    render_hook(first, "terminal_select", %{
      "terminal_id" => second_id,
      "generation" => stale_generation,
      "rendered_sequence" => 0
    })

    assert selected_terminal_id(render(first)) == first_id

    render_hook(first, "terminal_rename_submit", %{
      "terminal_id" => first_id,
      "label" => "Shared terminal"
    })

    assert_eventually(fn -> render(second) =~ "Shared terminal" end)

    Enum.each([first_id, second_id], fn terminal_id ->
      render_hook(first, "terminal_close", %{"terminal_id" => terminal_id})
    end)

    assert_eventually(fn -> terminal_ids(render(first)) == [] end)
    assert_eventually(fn -> terminal_ids(render(second)) == [] end)
  end

  test "disabled terminal gate is explicit and never creates a fallback shell", %{conn: conn} do
    previous = Application.get_env(:sigma_web, :session_terminals_enabled)
    Application.put_env(:sigma_web, :session_terminals_enabled, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:sigma_web, :session_terminals_enabled),
        else: Application.put_env(:sigma_web, :session_terminals_enabled, previous)
    end)

    {:ok, view, html} = live_loaded(conn, session_path(unique_session_id("terminal-disabled")))
    assert html =~ "Terminals disabled"

    html = render_hook(view, "terminal_open", %{})
    assert html =~ "Terminals are disabled by the deployment configuration."
    assert html =~ "Terminal is unavailable: disabled"
    refute html =~ ~s(data-terminal-host="true")
  end

  test "takeover fences the old window and forged browser scope is rejected", %{conn: conn} do
    session_id = unique_session_id("terminal-fence")
    path = session_path(session_id)
    {:ok, first, _html} = live_loaded(conn, path)
    {:ok, second, _html} = live_loaded(conn, path)

    render_hook(first, "terminal_open", %{})
    assert_eventually(fn -> terminal_ids(render(first)) |> length() == 1 end)
    [terminal_id] = terminal_ids(render(first))

    render_hook(second, "terminal_open", %{})
    assert_eventually(fn -> render(second) =~ "sigma-terminal-state is-running" end)

    render_hook(second, "terminal_select", %{
      "terminal_id" => terminal_id,
      "generation" => terminal_fence(render(second), terminal_id)["generation"],
      "rendered_sequence" => 0
    })

    assert_eventually(fn ->
      terminal_fence(render(second), terminal_id)["attachment_id"] != nil
    end)

    render_hook(second, "terminal_take_control", %{"terminal_id" => terminal_id})
    assert render(second) =~ "You control input"

    old_fence = terminal_fence(render(first), terminal_id)
    render_hook(first, "terminal_heartbeat", old_fence)
    assert render(first) =~ "Read only"

    forged = Map.put(terminal_fence(render(second), terminal_id), "repository_id", "forged")
    html = render_hook(second, "terminal_input", Map.put(forged, "data_base64", "QQ=="))
    assert html =~ "Terminal request failed: session_scope_mismatch"

    current_fence = terminal_fence(render(second), terminal_id)
    stale_recovery = Map.put(current_fence, "recovery_id", "stale-recovery")

    for {event, extra} <- [
          {"terminal_heartbeat", %{}},
          {"terminal_input", %{"data_base64" => "QQ=="}},
          {"terminal_resize", %{"cols" => 81, "rows" => 25}},
          {"terminal_rendered", %{"sequence" => 999}},
          {"terminal_resync_request", %{"rendered_sequence" => 0}}
        ] do
      html = render_hook(second, event, Map.merge(stale_recovery, extra))
      assert terminal_fence(html, terminal_id) == current_fence
    end

    send(
      second.pid,
      {:terminal_stream, current_fence["attachment_id"],
       {:resync_required, "stale-recovery", :slow_observer}}
    )

    _ = render(second)
    Process.sleep(20)
    assert terminal_fence(render(second), terminal_id) == current_fence

    stale_run =
      current_fence["repository_id"]
      |> Sigma.Agent.Terminals.Identity.session(
        current_fence["session_id"],
        current_fence["incarnation_id"]
      )
      |> Sigma.Agent.Terminals.Identity.terminal(terminal_id)
      |> Sigma.Agent.Terminals.Identity.run(String.to_integer(current_fence["generation"]))

    send(
      second.pid,
      {:terminal_stream, current_fence["attachment_id"],
       {:event,
        %{
          attachment_id: current_fence["attachment_id"],
          recovery_id: current_fence["recovery_id"],
          run: stale_run,
          sequence: 998,
          resize: {81, 25}
        }}}
    )

    assert_push_event(second, "terminal_resize", %{columns: 81, rows: 25})
    assert render(second) =~ ~s(data-terminal-columns="81")
    assert render(second) =~ ~s(data-terminal-rows="25")

    send(
      second.pid,
      {:terminal_stream, current_fence["attachment_id"],
       {:event,
        %{
          attachment_id: current_fence["attachment_id"],
          recovery_id: "stale-recovery",
          run: stale_run,
          sequence: 999,
          bytes: "stale"
        }}}
    )

    refute_push_event(second, "terminal_output", %{sequence: 999}, 50)
    assert Process.alive?(second.pid)

    old_incarnation_run =
      current_fence["repository_id"]
      |> Sigma.Agent.Terminals.Identity.session(
        current_fence["session_id"],
        "old-incarnation"
      )
      |> Sigma.Agent.Terminals.Identity.terminal(terminal_id)
      |> Sigma.Agent.Terminals.Identity.run(String.to_integer(current_fence["generation"]))

    send(
      second.pid,
      {:terminal_stream, current_fence["attachment_id"],
       {:event,
        %{
          attachment_id: current_fence["attachment_id"],
          recovery_id: current_fence["recovery_id"],
          run: old_incarnation_run,
          sequence: 1000,
          bytes: "old incarnation"
        }}}
    )

    refute_push_event(second, "terminal_output", %{sequence: 1000}, 50)
    assert Process.alive?(second.pid)

    render_hook(second, "terminal_close", %{"terminal_id" => terminal_id})
    assert_eventually(fn -> terminal_ids(render(second)) == [] end)
  end

  test "terminal bytes stay out of the session journal and default logs", %{conn: conn} do
    session_id = unique_session_id("terminal-content")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    render_hook(view, "terminal_open", %{})
    assert_eventually(fn -> render(view) =~ "sigma-terminal-state is-running" end)
    [terminal_id] = terminal_ids(render(view))

    assert_eventually(fn -> terminal_fence(render(view), terminal_id)["attachment_id"] != nil end)
    fence = terminal_fence(render(view), terminal_id)
    sentinel = "terminal-secret-#{System.unique_integer([:positive])}"

    logs =
      capture_log(fn ->
        render_hook(
          view,
          "terminal_input",
          Map.put(fence, "data_base64", Base.encode64("printf '#{sentinel}\\n'\n"))
        )
      end)

    refute logs =~ sentinel
    storage_path = session_storage_path(session_id)
    refute File.exists?(storage_path) and File.read!(storage_path) =~ sentinel

    render_hook(view, "terminal_close", %{"terminal_id" => terminal_id})
    assert_eventually(fn -> terminal_ids(render(view)) == [] end)
  end

  @tag :tmp_dir
  test "model selector persists the selected model without rewriting legacy metadata", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{
        "openai" => ["fast", "smart"],
        "anthropic" => ["claude", "opus"]
      })

      session_id = unique_session_id("models")
      sessions_dir = ConfigManager.sessions_dir(@workdir)
      meta_path = Path.join(sessions_dir, "#{session_id}.meta.json")
      storage_path = Path.join(sessions_dir, "#{session_id}.jsonl")
      File.mkdir_p!(sessions_dir)

      meta_bytes =
        Formata.JSON.encode!(%{
          "cwd" => @workdir,
          "branch" => "main",
          "provider_id" => "openai",
          "model_id" => "smart"
        })

      File.write!(meta_path, meta_bytes)
      assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})

      {:ok, view, html} = live_loaded(conn, session_path(session_id))

      setting = composer_model(view)

      assert chat_config(html)["actions"]["setting"] == "chat.setting"

      assert Enum.map(setting.choices, &{&1.description, &1.label}) == [
               {"openai", "fast"},
               {"openai", "smart"},
               {"anthropic", "claude"},
               {"anthropic", "opus"}
             ]

      assert {:ok, %{"provider_id" => "openai", "model_id" => "smart"}} =
               Formata.JSON.decode(setting.value)

      anthropic_value =
        Enum.find(setting.choices, &(&1.description == "anthropic" and &1.label == "opus")).value

      request_composer_setting(view, "model", anthropic_value)
      assert_reply(view, %{status: "ok", value: ^anthropic_value, revision: 1})
      assert composer_model(view).value == anthropic_value

      settings =
        Sigma.Session.ConfigManager.agent_dir()
        |> Path.join("settings.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      assert settings["defaultProvider"] == "openai"
      assert settings["defaultModel"] == "smart"

      assert {:ok, snapshot} = Log.snapshot(storage_path)
      assert %{provider_id: "anthropic", model_id: "opus"} = snapshot
      assert File.read!(meta_path) == meta_bytes
    end)
  end

  @tag :tmp_dir
  test "forged and removed models cannot enter session choices or receive subsequent prompts", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{"openai" => ["smart", "fast"]})
      session_id = unique_session_id("configured-only")
      {:ok, view, _} = live_loaded(conn, session_path(session_id))
      storage_path = session_storage_path(session_id)
      before_config = File.read!(Path.join(ConfigManager.agent_dir(), "models.json"))
      before_log = if File.exists?(storage_path), do: File.read!(storage_path)

      value = Formata.JSON.encode!(%{"provider_id" => "openai", "model_id" => "unadded"})
      request_composer_setting(view, "model", value)
      assert_reply(view, %{status: "error", message: "Unknown model selection."})
      assert File.read!(Path.join(ConfigManager.agent_dir(), "models.json")) == before_config
      assert if(File.exists?(storage_path), do: File.read!(storage_path)) == before_log

      assert {:ok, _} = Sigma.Session.Models.remove("openai", "smart")

      assert_eventually(fn ->
        Enum.all?(composer_model(view).choices, &(&1.label != "smart"))
      end)

      assert render(view) =~ "Model unavailable"

      html = render_hook(view, "send_prompt", %{"value" => "Do not run", "images" => []})
      assert html =~ "Choose a configured model"
      assert if(File.exists?(storage_path), do: File.read!(storage_path)) == before_log

      selected = Formata.JSON.encode!(%{"provider_id" => "openai", "model_id" => "fast"})
      request_composer_setting(view, "model", selected)
      assert_reply(view, %{status: "ok", value: ^selected})
      refute render(view) =~ "Model unavailable"
    end)
  end

  @tag :tmp_dir
  test "a removed historical model keeps history readable and allows explicit replacement", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      with_mock_provider(CaptureProvider, fn ->
        with_capture_provider_pid(self(), fn ->
          write_provider_configs("openai", "smart", %{
            "openai" => ["smart"],
            "old-provider" => [],
            "replacement" => ["shared-model"]
          })

          session_id = unique_session_id("removed-history")
          path = session_storage_path(session_id)
          File.mkdir_p!(Path.dirname(path))
          assert :ok = Log.persist_event(path, {:agent_start, @workdir})
          assert {:ok, _} = Log.append_model_change(path, "old-provider", "shared-model")

          assert :ok =
                   Log.persist_event(
                     path,
                     {:message_end,
                      Message.assistant("historical-answer", %{
                        content: [%{type: :text, text: "Preserved earlier work"}]
                      })}
                   )

          before_log = File.read!(path)
          {:ok, view, html} = live_loaded(conn, session_path(session_id))
          {:ok, observer, _html} = live_loaded(conn, session_path(session_id))
          assert html =~ "Model unavailable"

          render_change(view, "select_context_limit", %{"_target" => ["context_limit"]})

          assert Enum.any?(
                   chat_snapshot(view).messages,
                   &(&1.id == "historical-answer" and &1.content == "Preserved earlier work")
                 )

          setting = composer_model(view)
          assert setting.value in [nil, ""]
          assert Enum.any?(setting.choices, &(&1.description == "openai" and &1.label == "smart"))

          selected =
            Enum.find(
              setting.choices,
              &(&1.description == "replacement" and &1.label == "shared-model")
            ).value

          refute chat_snapshot(view).admission.canSubmit
          assert File.read!(path) == before_log
          refute_received {:provider_params, _}

          assert {:ok, _} = Sigma.Session.Models.add("old-provider", ["shared-model"])

          assert_eventually(fn ->
            Enum.any?(composer_model(view).choices, &(&1.description == "old-provider"))
          end)

          assert composer_model(view).value in [nil, ""]
          refute chat_snapshot(view).admission.canSubmit
          refute is_pid(Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent))

          assert render_hook(view, "send_prompt", %{"value" => "/reload-tools", "images" => []}) =~
                   "Choose a configured model"

          assert_reply(view, %{status: "rejected"})
          assert File.read!(path) == before_log

          request_composer_setting(view, "model", selected)
          assert_reply(view, %{status: "ok", value: ^selected, revision: 2})
          assert composer_model(view).value == selected
          refute render(view) =~ "Model unavailable"
          assert chat_snapshot(view).admission.canSubmit
          assert String.starts_with?(File.read!(path), before_log)
          assert {:ok, snapshot} = Log.snapshot(path)
          assert %{provider_id: "replacement", model_id: "shared-model"} = snapshot

          assert_eventually(fn ->
            composer_model(observer).value == selected and
              chat_snapshot(observer).admission.canSubmit
          end)

          refute_received {:provider_params, _}
        end)
      end)
    end)
  end

  @tag :tmp_dir
  test "model selector leaves state unchanged when the journal append fails", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{
        "openai" => ["smart"],
        "anthropic" => ["opus"]
      })

      session_id = unique_session_id("model-write-failure")
      sessions_dir = ConfigManager.sessions_dir(@workdir)
      meta_path = Path.join(sessions_dir, "#{session_id}.meta.json")
      storage_path = Path.join(sessions_dir, "#{session_id}.jsonl")
      File.mkdir_p!(sessions_dir)

      meta_bytes = Formata.JSON.encode!(%{"cwd" => @workdir})
      File.write!(meta_path, meta_bytes)
      assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})

      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      setting = composer_model(view)

      anthropic_value =
        Enum.find(setting.choices, &(&1.description == "anthropic" and &1.label == "opus")).value

      File.write!(storage_path, "{torn", [:append])
      request_composer_setting(view, "model", anthropic_value)
      assert_reply(view, %{status: "error", message: "Could not persist model selection."})
      assert composer_model(view).value == setting.value
      assert chat_snapshot(view).metadata.settings_revision == 0

      assert File.read!(meta_path) == meta_bytes

      settings =
        Sigma.Session.ConfigManager.agent_dir()
        |> Path.join("settings.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      assert settings["defaultProvider"] == "openai"
      assert settings["defaultModel"] == "smart"

      agent = Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent)
      assert %{model: %{id: "smart"}} = :sys.get_state(agent)
    end)
  end

  @tag :tmp_dir
  test "restores a legacy sidecar model and migrates its next change", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{
        "openai" => ["smart"],
        "anthropic" => ["opus"]
      })

      session_id = unique_session_id("session-model")
      sessions_dir = ConfigManager.sessions_dir(@workdir)
      meta_path = Path.join(sessions_dir, "#{session_id}.meta.json")
      File.mkdir_p!(sessions_dir)

      meta_bytes =
        Formata.JSON.encode!(%{
          "cwd" => @workdir,
          "provider_id" => "anthropic",
          "model_id" => "opus"
        })

      File.write!(meta_path, meta_bytes)

      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      setting = composer_model(view)

      assert %{"provider_id" => "anthropic", "model_id" => "opus"} =
               Formata.JSON.decode!(setting.value)

      assert File.read!(meta_path) == meta_bytes

      openai_value =
        Enum.find(setting.choices, &(&1.description == "openai" and &1.label == "smart")).value

      request_composer_setting(view, "model", openai_value)
      assert_reply(view, %{status: "ok", value: ^openai_value})

      log_path = Path.join(sessions_dir, "#{session_id}.jsonl")
      assert {:ok, snapshot} = Log.snapshot(log_path)

      assert %{
               header: %{"cwd" => @workdir},
               provider_id: "openai",
               model_id: "smart"
             } = snapshot

      assert File.read!(meta_path) == meta_bytes
    end)
  end

  @tag :tmp_dir
  test "restores journal model before legacy session metadata", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{
        "openai" => ["smart"],
        "anthropic" => ["opus"]
      })

      session_id = unique_session_id("journal-model")
      sessions_dir = ConfigManager.sessions_dir(@workdir)
      meta_path = Path.join(sessions_dir, "#{session_id}.meta.json")
      log_path = Path.join(sessions_dir, "#{session_id}.jsonl")
      File.mkdir_p!(sessions_dir)

      meta_bytes =
        Formata.JSON.encode!(%{
          "cwd" => @workdir,
          "provider_id" => "openai",
          "model_id" => "smart"
        })

      File.write!(meta_path, meta_bytes)

      assert :ok = Log.persist_event(log_path, {:agent_start, @workdir})
      assert {:ok, _entry_id} = Log.append_model_change(log_path, "anthropic", "opus")
      log_bytes = File.read!(log_path)

      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      assert %{"provider_id" => "anthropic", "model_id" => "opus"} =
               Formata.JSON.decode!(composer_model(view).value)

      assert File.read!(meta_path) == meta_bytes
      assert File.read!(log_path) == log_bytes

      settings =
        Sigma.Session.ConfigManager.agent_dir()
        |> Path.join("settings.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      assert settings["defaultProvider"] == "openai"
      assert settings["defaultModel"] == "smart"
    end)
  end

  @tag :tmp_dir
  test "does not restore legacy model metadata over an invalid journal model change", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{
        "openai" => ["smart"],
        "anthropic" => ["opus"]
      })

      session_id = unique_session_id("invalid-journal-model")
      sessions_dir = ConfigManager.sessions_dir(@workdir)
      meta_path = Path.join(sessions_dir, "#{session_id}.meta.json")
      log_path = Path.join(sessions_dir, "#{session_id}.jsonl")
      File.mkdir_p!(sessions_dir)

      File.write!(
        meta_path,
        Formata.JSON.encode!(%{
          "cwd" => @workdir,
          "provider_id" => "anthropic",
          "model_id" => "opus"
        })
      )

      assert :ok = Log.persist_event(log_path, {:agent_start, @workdir})

      assert :ok =
               Sigma.Session.Storage.JsonlFile.append(log_path, %{
                 "type" => "model_change",
                 "id" => "invalid-model",
                 "parentId" => nil,
                 "timestamp" => "2026-08-11T00:00:00Z",
                 "model" => "invalid"
               })

      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      assert %{"provider_id" => "openai", "model_id" => "smart"} =
               Formata.JSON.decode!(composer_model(view).value)
    end)
  end

  @tag :tmp_dir
  test "model selector passes selected provider credential to the agent", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      with_mock_provider(CaptureProvider, fn ->
        with_capture_provider_pid(self(), fn ->
          write_selectable_provider_configs()

          session_id = unique_session_id("model-credential")
          sessions_dir = ConfigManager.sessions_dir(@workdir)
          storage_path = Path.join(sessions_dir, "#{session_id}.jsonl")
          File.mkdir_p!(sessions_dir)
          assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})

          {:ok, view, _html} = live_loaded(conn, session_path(session_id))

          minimax_value =
            Enum.find(
              composer_model(view).choices,
              &(&1.description == "MiniMax" and &1.label == "MiniMax-M3")
            ).value

          request_composer_setting(view, "model", minimax_value)
          assert_reply(view, %{status: "ok", value: ^minimax_value})
          render_submit(view, "send_prompt", %{"value" => "hello"})

          assert_receive {:provider_params, %{model: %{id: "MiniMax-M3"}, options: options}},
                         3000

          assert Keyword.get(options, :api_key) == "secret-key"
          assert Keyword.get(options, :auth_type) == "x-api-key"
        end)
      end)
    end)
  end

  @tag :tmp_dir
  test "does not compact when usage fits configured model context window", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      with_mock_provider(HighUsageProvider, fn ->
        write_provider_configs("openai", "smart", %{
          "openai" => [%{"id" => "smart", "contextWindow" => 1_000_000}]
        })

        session_id = unique_session_id("large-context")
        storage_path = preload_compactable_history(session_id)
        Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))

        {:ok, view, _html} = live_loaded(conn, session_path(session_id))

        render_submit(view, "send_prompt", %{"value" => "hello"})

        assert_receive {:agent_end, _messages}, 3000
        refute_receive {:compact, %Message{role: :compaction_summary}, _first_kept_id}, 200

        assert_eventually(fn ->
          html = chat_footer_html(view)

          html |> Floki.parse_document!() |> Floki.text() =~ "input: 90K" and html =~ "output: 1" and
            html =~ "Turn summary"
        end)

        assert {:ok, messages} = Sigma.Session.Log.replay(storage_path)
        refute Enum.any?(messages, &(&1.role == :compaction_summary))
      end)
    end)
  end

  @tag :tmp_dir
  test "manual compaction lowers live context while durable usage survives restart", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      with_mock_provider(ManualCompactionProvider, fn ->
        write_provider_configs("openai", "smart", %{
          "openai" => [%{"id" => "smart", "contextWindow" => 1_000_000}]
        })

        session_id = unique_session_id("manual-context")
        storage_path = preload_compactable_history(session_id)

        Enum.each(12..23, fn index ->
          content = String.duplicate("long context #{index} ", 500)

          assert :ok =
                   Log.persist_event(
                     storage_path,
                     {:message_end, Message.user("u#{index}", content)}
                   )

          assert :ok =
                   Log.persist_event(
                     storage_path,
                     {:message_end,
                      Message.assistant("a#{index}", %{content: "processed #{index} #{content}"})}
                   )
        end)

        assert :ok =
                 Log.persist_event(
                   storage_path,
                   {:metrics, :request_finished,
                    %{
                      request_id: "historical-request",
                      session_id: session_id,
                      revision: 1,
                      status: :completed,
                      input_tokens_total: 106_976,
                      output_tokens_total: 0,
                      elapsed_ms: 1_000
                    }}
                 )

        Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
        {:ok, view, _html} = live_loaded(conn, session_path(session_id))

        {:ok, {agent, _policy}} =
          Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)

        render_submit(view, "send_prompt", %{"value" => "measure before compaction"})
        assert_receive {:agent_end, _messages}, 3_000

        before_context =
          Sigma.Agent.status(agent).context_snapshot.next_request_estimated_input_tokens

        assert is_integer(before_context)
        render_click(view, "compact_session")

        html = render_async(view, 2_000)
        assert html =~ "Successful compactions: 1"
        assert Floki.text(Floki.parse_document!(html)) =~ "known total: 207K"

        after_context =
          Sigma.Agent.status(agent).context_snapshot.next_request_estimated_input_tokens

        assert after_context < before_context

        stop_repository_supervisors(@workdir)
        {:ok, _reloaded_view, reloaded_html} = live_loaded(conn, session_path(session_id))
        assert reloaded_html =~ "Successful compactions: 1"
        assert Floki.text(Floki.parse_document!(reloaded_html)) =~ "known total: 207K"
      end)
    end)
  end

  test "submits prompt", %{conn: conn} do
    session_id = unique_session_id("submit")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    render_submit(view, "send_prompt", %{"value" => "hello"})

    assert_receive {:agent_start, _}, 2000
    assert_receive {:turn_start}, 2000
    assert_receive {:message_start, %{role: :user, content: "hello"}}, 2000
    assert_receive {:message_end, %{role: :assistant}}, 2000
  end

  test "accepts text and valid PNG from the send hook once", %{conn: conn} do
    session_id = unique_session_id("hook-image")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    render_hook(view, "send_prompt", %{
      "value" => "describe this",
      "images" => [%{"mime_type" => "image/png", "data" => @png_data}]
    })

    assert_reply(view, %{status: "accepted"})
    assert_receive {:message_start, %{role: :user, content: content}}, 2000

    assert [%{type: :text, text: "describe this"}, %{type: :image, mime_type: "image/png"}] =
             content

    refute_receive {:message_start, %{role: :user}}, 200
  end

  test "accepts image-only prompts from the send hook", %{conn: conn} do
    session_id = unique_session_id("hook-image-only")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    render_hook(view, "send_prompt", %{
      "value" => "",
      "images" => [%{"mime_type" => "image/png", "data" => @png_data}]
    })

    assert_reply(view, %{status: "accepted"})

    assert_receive {:message_start,
                    %{role: :user, content: [%{type: :image, mime_type: "image/png"}]}},
                   2000

    refute_receive {:message_start, %{role: :user}}, 200
  end

  test "rejects invalid image data with a trusted flash and no agent", %{conn: conn} do
    session_id = unique_session_id("hook-invalid-image")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    html =
      render_hook(view, "send_prompt", %{
        "value" => "describe this",
        "images" => [%{"mime_type" => "image/png", "data" => "not-base64"}]
      })

    assert_reply(view, %{status: "rejected"})
    assert html =~ "attached images is invalid"
    refute_receive {:agent_start, _}, 200
  end

  test "rejects signature mismatches and slash commands with images", %{conn: conn} do
    session_id = unique_session_id("hook-rejects")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    html =
      render_hook(view, "send_prompt", %{
        "value" => "describe this",
        "images" => [%{"mime_type" => "image/jpeg", "data" => @png_data}]
      })

    assert_reply(view, %{status: "rejected"})
    assert html =~ "attached images is invalid"

    html =
      render_hook(view, "send_prompt", %{
        "value" => "/init",
        "images" => [%{"mime_type" => "image/png", "data" => @png_data}]
      })

    assert_reply(view, %{status: "rejected"})
    assert html =~ "cannot be combined with slash commands"
    refute_receive {:agent_start, _}, 200
  end

  test "maps only bounded attachment errors to trusted flashes", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("hook-errors")))

    for {code, message} <- [
          {"unsupported_type", "Attach PNG"},
          {"too_many", "no more than four"},
          {"too_large", "at most 5 MiB"},
          {"read_failed", "could not read"},
          {"slash_command", "cannot be combined"}
        ] do
      assert render_hook(view, "attachment_error", %{"code" => code}) =~ message
    end

    html = render_hook(view, "attachment_error", %{"code" => "<script>alert(1)</script>"})
    refute html =~ "<script>"
    refute html =~ "alert(1)"
  end

  test "accepts an empty prompt without starting an agent", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("hook-empty")))

    render_hook(view, "send_prompt", %{"value" => "   ", "images" => []})
    assert_reply(view, %{status: "accepted"})
    refute_receive {:agent_start, _}, 200
  end

  test "queues prompts while an agent turn is in flight", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("hook-active-turn")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))
      render_hook(view, "send_prompt", %{"value" => "first", "images" => []})
      assert_reply(view, %{status: "accepted"})
      assert_receive {:web_provider_waiting, first_provider, "first"}, 1_000

      html = render_hook(view, "send_prompt", %{"value" => "second", "images" => []})
      assert_reply(view, %{status: "queued_as_follow_up"})
      assert html =~ "Prompt queued as follow-up"

      send(first_provider, :release_web_provider)
      assert_receive {:prompt_consumed, :follow_up, %{turn_id: next}}, 5_000
      assert_receive {:web_provider_waiting, second_provider, "second"}, 5_000
      send(second_provider, :release_web_provider)
      assert_receive {:turn_completed, ^next}, 5_000
    end)
  end

  test "queues a prompt while a retry is in flight", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("hook-retry-race")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))

    :ok =
      Sigma.Session.Log.persist_event(
        storage_path,
        {:message_end, Message.user("u_retry_race", "retry me")}
      )

    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))

    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      chat_action(view, "u_retry_race", "retry_message")

      assert_receive {:web_provider_waiting, retry_provider, "retry me"}, 1_000
      html = render_hook(view, "send_prompt", %{"value" => "second", "images" => []})
      assert_reply(view, %{status: "queued_as_follow_up"})
      assert html =~ "Prompt queued as follow-up"
      send(retry_provider, :release_web_provider)
      assert_receive {:prompt_consumed, :follow_up, %{turn_id: next}}, 5_000
      assert_receive {:web_provider_waiting, second_provider, "second"}, 5_000
      send(second_provider, :release_web_provider)
      assert_receive {:turn_completed, ^next}, 5_000
    end)
  end

  test "rejects forking an active session without publishing a fork", %{
    conn: conn
  } do
    write_selectable_provider_configs()
    session_id = unique_session_id("busy-session-operation")
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_fork_id_generator(["busy_fork_target"], fn ->
      with_mock_provider(BlockingTurnProvider, fn ->
        {:ok, view, _html} = live_loaded(conn, session_path(session_id))
        render_hook(view, "send_prompt", %{"value" => "working", "images" => []})
        assert_reply(view, %{status: "accepted"})
        assert_receive {:web_provider_waiting, provider, "working"}, 1_000

        html = render_hook(view, "fork_session", %{})
        assert html =~ "Wait for the active turn to finish before forking."
        refute File.exists?(session_storage_path("busy_fork_target"))

        send(provider, :release_web_provider)
      end)
    end)
  end

  test "switches away from and back to an active Backplane session", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("active-switch")
    target_id = unique_session_id("background-switch-target")
    storage_path = session_storage_path(session_id)
    target_path = session_storage_path(target_id)
    File.mkdir_p!(Path.dirname(target_path))
    :ok = Log.persist_event(target_path, {:agent_start, @workdir})
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))

    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, first, _html} = live_loaded(conn, session_path(session_id))
      agent = Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent)
      render_hook(first, "send_prompt", %{"value" => "working in background", "images" => []})
      assert_reply(first, %{status: "accepted"})
      assert_receive {:web_provider_waiting, provider, "working in background"}, 1_000
      turn_id = Sigma.Agent.status(agent).turn_id
      assert is_binary(turn_id)

      {:ok, second, _html} =
        first
        |> element("#switch-session-#{Base.url_encode64(target_id, padding: false)}")
        |> render_click()
        |> follow_redirect(conn, session_path(target_id))

      render_async(second, 3_000)
      assert Process.alive?(agent)
      assert Process.alive?(provider)
      assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent) == agent
      refute Enum.any?(chat_snapshot(second).messages, &(&1.content == "working in background"))

      {:ok, returned, _html} =
        second
        |> element("#switch-session-#{Base.url_encode64(session_id, padding: false)}")
        |> render_click()
        |> follow_redirect(conn, session_path(session_id))

      render_async(returned, 3_000)
      assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent) == agent
      assert Sigma.Agent.status(agent).turn_id == turn_id
      assert chat_snapshot(returned).runtime.active
      assert Process.alive?(provider)

      {:ok, background, _html} =
        returned
        |> element("#switch-session-#{Base.url_encode64(target_id, padding: false)}")
        |> render_click()
        |> follow_redirect(conn, session_path(target_id))

      render_async(background, 3_000)
      send(provider, :release_web_provider)
      assert_receive {:turn_completed, _}, 2_000

      refute Enum.any?(
               chat_snapshot(background).messages,
               &(&1.content == "I am a mock response.")
             )

      assert_eventually(fn ->
        {:ok, persisted} = Log.replay(storage_path)

        Enum.any?(persisted, fn message ->
          message.role == :assistant and
            message.content == [%{type: :text, text: "I am a mock response."}]
        end)
      end)

      {:ok, completed, _html} =
        background
        |> element("#switch-session-#{Base.url_encode64(session_id, padding: false)}")
        |> render_click()
        |> follow_redirect(conn, session_path(session_id))

      render_async(completed, 3_000)
      assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent) == agent

      assert Enum.any?(
               chat_snapshot(completed).messages,
               &(&1.content == "I am a mock response.")
             )

      refute chat_snapshot(completed).runtime.active
    end)
  end

  test "switches an idle session through the sidebar link", %{conn: conn} do
    session_id = unique_session_id("idle-session-operation")
    target_id = unique_session_id("idle-switch-target")
    target_path = session_storage_path(target_id)
    File.mkdir_p!(Path.dirname(target_path))
    :ok = Sigma.Session.Log.persist_event(target_path, {:agent_start, @workdir})

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    expected_path = "/repository/#{@encoded_workdir}/sessions/#{target_id}"

    assert {:error, {:live_redirect, %{to: ^expected_path}}} =
             view
             |> element("#switch-session-#{Base.url_encode64(target_id, padding: false)}")
             |> render_click()
  end

  @tag :tmp_dir
  test "rejects send while the session is still loading", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{"openai" => ["smart"]})
      {:ok, %{repository: repository}} = Sigma.Agent.Runtime.ensure_repository(@workdir)
      :ok = :sys.suspend(repository)

      view =
        try do
          {:ok, view, _html} = live(conn, session_path(unique_session_id("not-ready")))

          assert render_click(view, "continue_session", %{"msg-id" => "stale-answer"}) =~
                   "Session is still loading"

          html = render_hook(view, "send_prompt", %{"value" => "hello", "images" => []})
          assert_reply(view, %{status: "rejected"})
          assert html =~ "Session is still loading"
          refute_receive {:agent_start, _}, 200
          view
        after
          :sys.resume(repository)
        end

      loaded_html = render_async(view, 4_000)
      refute loaded_html =~ "Could not load session"
      assert chat_snapshot(view).admission.canSubmit
    end)
  end

  test "renders session model selection alongside the chat input", %{conn: conn} do
    {:ok, view, html} = live_loaded(conn, session_path(unique_session_id("chat-input")))

    assert has_element?(view, ".sigma-session-composer #chat-input-area[phx-update=ignore]")
    assert chat_config(html)["actions"]["setting"] == "chat.setting"
    assert chat_snapshot(view).metadata.cwd == @workdir
    assert is_binary(chat_snapshot(view).metadata.host)
    assert composer_model(view).id == "model"
    refute has_element?(view, "#model-select-form")
    refute html =~ ~s(clear-on-send="true")
    refute html =~ "duskmoon-send-send"
  end

  test "shows unresolved subagent recovery and rejects submissions without changing the draft" do
    for reason <- [:recovery_required, :cleanup_unconfirmed] do
      socket =
        recovery_socket(
          subagents_recovery_error: reason,
          pending_edit: %{text: "keep this draft", images: [], checkpoint: nil},
          pending_retry: %{message_id: "keep-this-checkpoint"}
        )

      assert render_session(socket.assigns) =~ "Subagent recovery is incomplete"
      assert render_session(socket.assigns) =~ ~s(id="fork-recovery-session")
      assert render_session(socket.assigns) =~ "Fork to continue"
      refute recovery_chat_snapshot(socket).admission.canSubmit

      assert {:reply, %{status: "rejected"}, rejected} =
               Sigma.Web.SessionLive.handle_event(
                 "send_prompt",
                 %{"value" => "new prompt"},
                 socket
               )

      assert rejected.assigns.flash["error"] =~ "Subagent recovery is incomplete"

      assert {:reply, %{status: "error", message: message}, _rejected} =
               Sigma.Web.SessionLive.handle_event(
                 "chat.send",
                 %{
                   "id" => "messages",
                   "conversation_id" => socket.assigns.session_id,
                   "text" => "keep this composer draft"
                 },
                 socket
               )

      assert message =~ "Subagent recovery is incomplete"

      for event <-
            ~w(continue_session retry_message prepare_retry confirm_retry submit_edit compact_session) do
        assert {:noreply, rejected} =
                 Sigma.Web.SessionLive.handle_event(event, %{"msg-id" => "answer"}, socket)

        assert rejected.assigns.flash["error"] =~ "Subagent recovery is incomplete"
        assert rejected.assigns.pending_edit == socket.assigns.pending_edit
        assert rejected.assigns.pending_retry == socket.assigns.pending_retry
      end
    end
  end

  @tag :recovery_fork_ui
  test "recovery Fork confirmation preserves unfinished calls without starting a model request",
       %{
         conn: conn
       } do
    {agent_dir, 0} = System.cmd("pwd", ["-P"], cd: ConfigManager.agent_dir())
    Application.put_env(:sigma_session, :agent_dir, String.trim(agent_dir))
    session_id = unique_session_id("recovery-fork-source")
    target_id = unique_session_id("recovery-fork-target")
    sessions_dir = ConfigManager.sessions_dir(@workdir)
    source_path = session_storage_path(session_id)
    File.mkdir_p!(sessions_dir)

    unfinished =
      Message.assistant("unfinished-call", %{
        content: [
          %{type: :text, text: "Inspect the workspace"},
          %{type: :tool_call, id: "unsettled-call", name: "exec_command", arguments: %{}}
        ]
      })

    assert :ok = Log.persist_event(source_path, {:agent_start, @workdir})
    assert :ok = Log.persist_event(source_path, {:message_end, Message.user("prompt", "inspect")})
    assert :ok = Log.persist_event(source_path, {:message_end, unfinished})

    assert {:ok, source} = Log.snapshot(source_path)
    source_bytes = File.read!(source_path)

    socket =
      recovery_socket(
        session_id: session_id,
        storage_path: source_path,
        sessions_dir: sessions_dir,
        subagents_recovery_error: :cleanup_unconfirmed
      )

    with_capture_provider_pid(self(), fn ->
      with_mock_provider(CaptureProvider, fn ->
        with_fork_id_generator([target_id], fn ->
          assert {:noreply, prepared} =
                   Sigma.Web.SessionLive.handle_event("fork_session", %{}, socket)

          assert {:noreply, confirmed} =
                   Sigma.Web.SessionLive.handle_event(
                     "confirm_fork",
                     %{"title" => "Independent recovery", "switch" => "false"},
                     prepared
                   )

          assert confirmed.assigns.flash["info"] ==
                   "Fork created without starting a model request."

          assert prepared.assigns.pending_fork.recovery
          assert is_nil(confirmed.assigns.pending_fork)
          assert File.read!(source_path) == source_bytes

          target_path = session_storage_path(target_id)
          assert {:ok, raw} = Sigma.Session.Storage.JsonlFile.read(target_path)

          assert Enum.any?(raw, fn entry ->
                   entry
                   |> get_in(["message", "content"])
                   |> List.wrap()
                   |> Enum.any?(fn
                     %{"type" => "tool_call", "id" => "unsettled-call"} -> true
                     _ -> false
                   end)
                 end)

          assert {:ok, snapshot} = Log.snapshot(target_path)
          refute snapshot.header["id"] == source.header["id"]
          assert snapshot.parent_session_id == source.header["id"]

          refute Enum.any?(snapshot.context_messages, fn message ->
                   message.role == :tool_result or
                     Enum.any?(List.wrap(message.content), &match?(%{type: :tool_call}, &1))
                 end)

          refute File.exists?(target_path <> ".runtime")
          refute File.exists?(target_path <> ".subagents/lifetime-recovery.etf")
          assert Sigma.Agent.Runtime.lookup(@workdir, target_id, :agent) == nil

          {:ok, target, _html} = live_loaded(conn, session_path(target_id))
          assert chat_snapshot(target).admission.canSubmit
          refute chat_snapshot(target).runtime.active

          refute has_element?(target, "#subagent-recovery")
          refute_receive {:provider_params, _}, 0
        end)
      end)
    end)
  end

  test "clears recovery admission after an authoritative snapshot no longer reports a blocker" do
    session_id = unique_session_id("recovery-cleared")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))
    message = Message.assistant("retained-answer", %{content: "retained conversation"})
    :ok = Log.persist_event(storage_path, {:message_end, message})

    socket =
      recovery_socket(
        session_id: session_id,
        storage_path: storage_path,
        subagents_recovery_error: :cleanup_unconfirmed,
        display_messages: %{message.id => message},
        chat_order: [message.id],
        last_assistant_message_id: message.id
      )

    {:noreply, recovered} = Sigma.Web.SessionLive.handle_info({:subagent, %{}}, socket)

    assert recovered.assigns.subagents_recovery_error == nil
    assert recovered.assigns.display_messages == socket.assigns.display_messages
    assert recovered.assigns.chat_order == socket.assigns.chat_order
    refute render_session(recovered.assigns) =~ "Subagent recovery is incomplete"
    assert recovery_chat_snapshot(recovered).admission.canSubmit
    assert_receive :flush_chat, 500
  end

  test "failed providers and unavailable subagents do not imply a recovery blocker" do
    for overrides <- [
          [runtime_status: :failed],
          [subagents_available: false],
          [subagents_recovery_error: :temporarily_unavailable]
        ] do
      socket = recovery_socket(overrides)
      assert recovery_chat_snapshot(socket).admission.canSubmit
      refute render_session(socket.assigns) =~ "Subagent recovery is incomplete"
    end
  end

  test "retries a persisted user message", %{conn: conn} do
    session_id = unique_session_id("retry")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))

    :ok =
      Sigma.Session.Log.persist_event(
        storage_path,
        {:message_end, Message.user("u_retry", "try again")}
      )

    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    chat_action(view, "u_retry", "retry_message")

    assert_receive {:agent_start, _}, 2000
    assert_receive {:turn_start}, 2000
    assert_receive {:message_start, %{role: :user, content: "try again"}}, 2000
  end

  @tag :automatic_recovery_ui
  test "continues the same session after an actual provider failure without retrying it", %{
    conn: conn
  } do
    with_capture_provider_pid(self(), fn ->
      with_mock_provider(FailingTurnProvider, fn ->
        session_id = unique_session_id("continue-provider-error")
        Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
        {:ok, view, _html} = live_loaded(conn, session_path(session_id))
        render_submit(view, "send_prompt", %{"value" => "start", "images" => []})
        assert_receive {:provider_params, _}, 3_000
        assert_receive {:turn_completed, _}, 3_000
        assistant = Enum.find(chat_snapshot(view).messages, &(&1.role == :assistant))

        render_submit(view, "send_prompt", %{"value" => "fail upstream", "images" => []})
        assert_receive {:provider_params, failed}, 3_000
        assert_receive {:turn_failed, _}, 3_000

        assert_eventually(fn ->
          render(view) =~ "Upstream compilation failed (CompileError)." and
            not chat_snapshot(view).runtime.active
        end)

        assert {:ok, {agent, _policy}} =
                 Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)

        assert_eventually(fn ->
          status = Sigma.Agent.status(agent)

          status.phase == :failed and status.turn_id == failed.turn_id and
            is_nil(:sys.get_state(agent).pending_host_prompt)
        end)

        render_async(view, 3_000)
        assert %{active: false, phase: :failed} = chat_snapshot(view).runtime
        refute_receive {:recovery_started, _}, 0
        refute_receive {:provider_params, _}, 100
        journal = File.read!(session_storage_path(session_id))
        chat_action(view, assistant.id, "continue_session")
        assert_receive {:provider_params, fresh}, 3_000
        assert_receive {:turn_completed, _}, 3_000

        assert fresh.session_id == failed.session_id
        assert fresh.turn_id != failed.turn_id

        assert List.last(fresh.context.messages).content =~ "Continue"

        assert String.starts_with?(File.read!(session_storage_path(session_id)), journal)
        assert_eventually(fn -> not chat_snapshot(view).runtime.active end)
        refute_receive {:provider_params, _}, 100
      end)
    end)
  end

  for terminal_event <- [{:turn_failed, "failed-turn"}, {:turn_cancelled}] do
    @terminal_event terminal_event
    test "continues the current history after #{inspect(terminal_event)}", %{conn: conn} do
      session_id = unique_session_id("continue")
      storage_path = session_storage_path(session_id)
      File.mkdir_p!(Path.dirname(storage_path))

      messages = [
        Message.user("continue-user", "finish the task"),
        Message.assistant("continue-old", %{content: "earlier answer"}),
        Message.assistant("continue-last", %{
          content: [
            %{type: :text, text: "unfinished answer"},
            %{
              type: :tool_call,
              id: "unfinished-call",
              name: "bash",
              arguments: %{"command" => "pwd"}
            }
          ]
        })
      ]

      for message <- messages, do: :ok = Log.persist_event(storage_path, {:message_end, message})
      Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))

      with_capture_provider_pid(self(), fn ->
        with_mock_provider(CaptureProvider, fn ->
          {:ok, view, _html} = live_loaded(conn, session_path(session_id))
          send(view.pid, @terminal_event)
          render(view)

          assert chat_has_action?(view, "continue-last", "continue_session")
          refute chat_has_action?(view, "continue-old", "continue_session")
          assert chat_has_action?(view, "continue-last", "fork_at")

          html = render_click(view, "continue_session", %{"msg-id" => "continue-old"})
          assert html =~ "Continue from the latest assistant message."
          refute_receive {:provider_params, _}, 100

          chat_action(view, "continue-last", "continue_session")

          assert_receive {:provider_params, params}, 2_000
          context = params.context.messages
          assert %{role: :user, content: first_content} = hd(context)
          assert List.last(first_content) == %{type: :text, text: "finish the task"}
          assert Enum.at(context, 1).content == [%{type: :text, text: "earlier answer"}]

          assert Enum.at(context, 2).content == [%{type: :text, text: "unfinished answer"}]

          assert List.last(context).role == :user
          assert List.last(context).content =~ "Continue"
          assert_receive {:turn_completed, _}, 2_000

          {:ok, persisted} = Log.replay(storage_path)
          assert Enum.take(Enum.map(persisted, & &1.id), 3) == Enum.map(messages, & &1.id)
          assert Enum.count(persisted, &(&1.role == :user)) == 2
          assert render(view) =~ "unfinished answer"
        end)
      end)
    end
  end

  test "disables continuation during a turn and rejects duplicate clicks", %{conn: conn} do
    write_selectable_provider_configs()
    session_id = unique_session_id("continue-busy")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))

    :ok =
      Log.persist_event(
        storage_path,
        {:message_end, Message.assistant("busy-answer", %{content: "unfinished"})}
      )

    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      {:ok, {agent, _policy}} =
        Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)

      :ok = :sys.suspend(agent)

      try do
        chat_action(view, "busy-answer", "continue_session")
        assert_reply(view, %{status: "ok"})
        refute chat_snapshot(view).admission.canSubmit

        assert render_click(view, "continue_session", %{"msg-id" => "busy-answer"}) =~
                 "Agent is still working."
      after
        :ok = :sys.resume(agent)
      end

      assert_receive {:web_provider_waiting, provider, _}, 2_000
      assert_receive {:message_start, %{role: :user}}, 2_000
      assert chat_snapshot(view).runtime.active

      assert render_click(view, "continue_session", %{"msg-id" => "busy-answer"}) =~
               "Agent is still working."

      refute_receive {:message_start, %{role: :user}}, 100
      send(provider, :release_web_provider)
      assert_receive {:turn_completed, _}, 2_000
      render(view)
      refute chat_has_action?(view, "busy-answer", "continue_session")
      assert not chat_snapshot(view).runtime.active

      assert Enum.any?(chat_snapshot(view).messages, fn message ->
               Enum.any?(message.actions, &(&1.id == "continue_session"))
             end)
    end)
  end

  for broadcast? <- [false, true] do
    @broadcast_events broadcast?
    test "continues a pre-existing runtime with broadcast=#{broadcast?}", %{conn: conn} do
      session_id = unique_session_id("continue-existing")
      storage_path = session_storage_path(session_id)
      File.mkdir_p!(Path.dirname(storage_path))
      messages = [Message.assistant("existing-answer", %{content: "unfinished"})]
      for message <- messages, do: :ok = Log.persist_event(storage_path, {:message_end, message})

      on_event =
        if @broadcast_events do
          fn event ->
            Phoenix.PubSub.broadcast(Sigma.Web.PubSub, session_topic(@workdir, session_id), event)
          end
        end

      Application.put_env(:sigma_web, :blocking_provider_pid, self())
      on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

      {:ok, %{agent: agent}} =
        Sigma.Agent.Runtime.get_session(@workdir, session_id,
          model: %{id: "mock-model", provider: "test", api: "mock"},
          provider: BlockingTurnProvider,
          messages: messages,
          transcript_path: storage_path,
          cwd: @workdir,
          on_event: on_event
        )

      :ok = Sigma.Agent.subscribe(agent)
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))
      chat_action(view, "existing-answer", "continue_session")
      assert_receive {:web_provider_waiting, provider, prompt}, 2_000
      assert Enum.any?(chat_snapshot(view).messages, &(&1.content == prompt))

      send(provider, :release_web_provider)
      assert_receive {:turn_completed, _}, 2_000
      render(view)
      assert Enum.any?(chat_snapshot(view).messages, &(&1.content == "I am a mock response."))
      refute chat_has_action?(view, "existing-answer", "continue_session")
      assert not chat_snapshot(view).runtime.active

      assert Enum.any?(chat_snapshot(view).messages, fn message ->
               Enum.any?(message.actions, &(&1.id == "continue_session"))
             end)

      messages = chat_snapshot(view).messages
      assert Enum.count(messages, &(&1.role == :user)) == 1
      assert Enum.count(messages, &(&1.role == :assistant)) == 2

      GenServer.stop(view.pid, :normal)
      refute view.pid in :sys.get_state(agent).subscribers
    end
  end

  test "expands init slash command before submitting to the agent", %{conn: conn} do
    session_id = unique_session_id("init")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    render_submit(view, "send_prompt", %{"value" => "/init"})

    assert_receive {:message_start, %{role: :user, content: content}}, 2000
    assert content =~ "Set up a minimal AGENTS.md"
    assert content =~ "Project AGENTS.md gives Sigma Agent persistent, team-shared instructions"
    refute content =~ "Claude Code"
  end

  test "rejects unknown slash commands", %{conn: conn} do
    session_id = unique_session_id("unknown")
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    assert render_submit(view, "send_prompt", %{"value" => "/unknown_cmd"}) =~
             "Unknown slash command: /unknown_cmd"

    refute_receive {:agent_start, _}, 200
  end

  test "renders streaming tool call before arguments are finalized", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("tool_call")))

    message = %Sigma.Agent.Message{
      id: "msg_assistant_tool_call",
      role: :assistant,
      content: [
        %{type: :thinking, thinking: "I need to read a file."},
        %{
          type: :tool_call,
          id: "call_function_read_1",
          name: "read",
          partial_json: ""
        }
      ],
      timestamp: 1_779_379_527_686
    }

    send(view.pid, {:message_update, message, {:toolcall_start, 1, %{}}})

    assert render(view) =~ "read"
  end

  test "tool result lifecycle updates its assistant tool without creating a message row", %{
    conn: conn
  } do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("tool-result-row")))

    assistant = %Message{
      id: "native-assistant",
      role: :assistant,
      content: [
        %{type: :tool_call, id: "native-call", name: "update_plan", arguments: %{"plan" => []}}
      ]
    }

    result = %Message{
      id: "native-result",
      role: :tool_result,
      tool_call_id: "native-call",
      tool_name: "update_plan",
      content: [%{type: :text, text: "Plan updated"}],
      is_error: false
    }

    send(view.pid, {:message_end, assistant})
    send(view.pid, {:message_start, result})
    send(view.pid, {:message_update, result, :tool_result})
    assert [%{id: "native-assistant"}] = chat_snapshot(view).messages

    send(view.pid, {:message_end, result})

    assert [%{id: "native-assistant", tools: [tool]}] = chat_snapshot(view).messages
    assert %{id: "native-call", result: "Plan updated", status: "success"} = tool
  end

  @tag :cancelled_tool_projection
  test "cancelled turns stop showing unfinished tools as running across turns and reload", %{
    conn: conn
  } do
    session_id = unique_session_id("cancelled-tool-projection")
    path = session_storage_path(session_id)
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    File.mkdir_p!(Path.dirname(path))
    writer = Sigma.Agent.Runtime.lookup(@workdir, session_id, :writer)

    emit = fn event ->
      assert {:ok, _} = Sigma.Session.Writer.append(writer, event)
      send(view.pid, event)
    end

    emit.({:metrics, :turn_started, %{session_id: session_id, turn_id: "cancelled-turn"}})

    for {message_id, calls} <- [
          {"first-cancelled-tools", ["unfinished-first", "settled-success", "settled-error"]},
          {"last-cancelled-tools", ["unfinished-last"]}
        ] do
      emit.(
        {:message_end,
         %Message{
           id: message_id,
           role: :assistant,
           metadata: %{turn_id: "cancelled-turn"},
           content:
             Enum.map(calls, fn id ->
               %{
                 type: :tool_call,
                 id: id,
                 name: "exec",
                 arguments: "return 1;",
                 input_kind: :custom
               }
             end)
         }}
      )
    end

    for {id, is_error} <- [{"settled-success", false}, {"settled-error", true}] do
      emit.(
        {:message_end,
         %Message{
           id: id <> "-result",
           role: :tool_result,
           tool_call_id: id,
           tool_name: "exec",
           content: [%{type: :text, text: id}],
           is_error: is_error
         }}
      )
    end

    assert [first] = chat_snapshot(view).messages
    assert first.messageIds == ["first-cancelled-tools", "last-cancelled-tools"]

    assert [%{status: "running"}, %{status: "success"}, %{status: "error"}, %{status: "running"}] =
             first.tools

    emit.(
      {:metrics, :turn_finished,
       %{session_id: session_id, turn_id: "cancelled-turn", revision: 1, status: :cancelled}}
    )

    # Both saved assistant frames refresh in their grouped item without a resync.
    assert_push_event(view, "chat:event", %{
      type: "chat.message",
      message_id: "first-cancelled-tools",
      message: %{
        messageIds: ["first-cancelled-tools", "last-cancelled-tools"],
        tools: [
          %{status: "pending", statusLabel: "turn cancelled"},
          %{status: "success"},
          %{status: "error"},
          %{status: "pending", statusLabel: "turn cancelled"}
        ]
      }
    })

    assert [cancelled_first] = chat_snapshot(view).messages

    assert Enum.filter(cancelled_first.blocks, &(&1.type == "tool")) ==
             Enum.map(cancelled_first.tools, &Map.put(&1, :type, "tool"))

    assert [
             %{result: nil, images: []},
             %{status: "success"},
             %{status: "error"},
             %{result: nil, images: []}
           ] =
             cancelled_first.tools

    assert Enum.slice(cancelled_first.tools, 1, 2) == Enum.slice(first.tools, 1, 2)
    assert {:ok, %{active_leaf_id: cancelled_leaf}} = Sigma.Session.Writer.flush(writer)

    emit.({:metrics, :turn_started, %{session_id: session_id, turn_id: "next-turn"}})

    emit.(
      {:message_end,
       %Message{
         id: "next-tools",
         role: :assistant,
         metadata: %{turn_id: "next-turn"},
         content: [
           %{
             type: :tool_call,
             id: "next-call",
             name: "exec",
             arguments: "return 2;",
             input_kind: :custom
           }
         ]
       }}
    )

    assert [first_after, %{tools: [%{status: "running"}]}] =
             chat_snapshot(view).messages

    assert first_after.tools == cancelled_first.tools

    before_reload = File.read!(path)
    GenServer.stop(view.pid)
    {:ok, reloaded, _html} = live_loaded(conn, session_path(session_id))

    assert [first_reloaded, _] = chat_snapshot(reloaded).messages
    assert first_reloaded.tools == cancelled_first.tools
    assert File.read!(path) == before_reload

    assert {:ok, replayed} = Log.snapshot(path)

    refute Enum.any?(replayed.context_messages, fn message ->
             Enum.any?(List.wrap(message.content), fn
               %{type: :tool_call, id: id} -> id in ["unfinished-first", "unfinished-last"]
               _ -> false
             end)
           end)

    assert {:ok, _} =
             Sigma.Session.Writer.append(
               writer,
               {:metrics, :turn_finished,
                %{session_id: session_id, turn_id: "next-turn", revision: 1, status: :cancelled}}
             )

    assert {:ok, %{active_leaf_id: next_leaf}} = Sigma.Session.Writer.flush(writer)
    assert :ok = Sigma.Session.Writer.checkout(writer, cancelled_leaf, next_leaf)
    before_branch_reload = File.read!(path)
    GenServer.stop(reloaded.pid)
    {:ok, selected, _html} = live_loaded(conn, session_path(session_id))

    assert [
             first_selected,
             %{
               tools: [
                 %{id: "next-call", status: "pending", statusLabel: "turn cancelled", result: nil}
               ]
             }
           ] = chat_snapshot(selected).messages

    assert first_selected.tools == cancelled_first.tools
    assert File.read!(path) == before_branch_reload
  end

  test "native image results stay attached to their tool during updates and reload", %{conn: conn} do
    session_id = unique_session_id("native-image-result")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    assistant = %Message{
      id: "image-assistant",
      role: :assistant,
      content: [
        %{
          type: :tool_call,
          id: "image-call",
          name: "view_image",
          arguments: %{"path" => "image.png"}
        }
      ]
    }

    result = %Message{
      id: "image-result",
      role: :tool_result,
      tool_call_id: "image-call",
      tool_name: "view_image",
      content: [
        %{type: :image, mime_type: "image/png", data: @png_data}
      ],
      is_error: false
    }

    send(view.pid, {:message_end, assistant})
    send(view.pid, {:message_end, result})
    url = "data:image/png;base64,#{@png_data}"
    assert [%{id: "image-assistant", tools: [tool]} = message] = chat_snapshot(view).messages
    assert %{result: "", images: [^url], status: "success"} = tool
    assert message.blocks == [Map.put(tool, :type, "tool")]

    path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(path))
    :ok = Log.persist_event(path, {:message_end, assistant})
    :ok = Log.persist_event(path, {:message_end, result})
    before_reload = File.read!(path)
    {:ok, reloaded, _html} = live_loaded(conn, session_path(session_id))

    assert [%{id: "image-assistant", tools: [^tool]} = restored] =
             chat_snapshot(reloaded).messages

    assert restored.blocks == message.blocks
    assert File.read!(path) == before_reload
  end

  test "malformed tool image results retain error text without exposing an unsafe URL", %{
    conn: conn
  } do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("unsafe-tool-image")))

    assistant = %Message{
      id: "unsafe-image-assistant",
      role: :assistant,
      content: [%{type: :tool_call, id: "unsafe-image-call", name: "view_image", arguments: %{}}]
    }

    result = %Message{
      id: "unsafe-image-result",
      role: :tool_result,
      tool_call_id: "unsafe-image-call",
      tool_name: "view_image",
      content: [
        %{type: :text, text: "Invalid image"},
        %{
          type: :image,
          mime_type: "image/svg+xml",
          data: Base.encode64("<svg onload='alert(1)'/>")
        }
      ],
      is_error: true
    }

    send(view.pid, {:message_end, assistant})
    send(view.pid, {:message_end, result})
    assert [%{tools: [tool]}] = chat_snapshot(view).messages
    assert %{result: "Invalid image", images: [], status: "error"} = tool
    refute render(view) =~ "data:image/svg"
  end

  test "confirmed plan metadata updates the details rail and failed updates retain it", %{
    conn: conn
  } do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("confirmed-plan")))
    refute has_element?(view, "#session-plan")

    invocation = %{
      tool_name: "update_plan",
      run_id: "plan-run",
      incarnation: 1,
      tool_call_id: "plan-call",
      arguments: %{"plan" => [%{"step" => "Approved UI plan", "status" => "in_progress"}]}
    }

    assert {:ok, snapshot} =
             Sigma.Agent.Backplane.PlanProjection.capture(invocation, %{
               revision: 2,
               status: :updated
             })

    result = %Message{
      id: "plan-result",
      role: :tool_result,
      tool_call_id: "plan-call",
      tool_name: "update_plan",
      content: [],
      is_error: false,
      metadata: %{
        native_plan: snapshot,
        structured_result: %{"revision" => 2, "status" => "updated"}
      }
    }

    send(view.pid, {:message_end, result})
    assert has_element?(view, "#session-plan", "Approved UI plan")
    assert has_element?(view, "#session-plan [aria-current=step]")

    failed = %{
      result
      | id: "failed-plan",
        is_error: true,
        metadata: %{native_plan: %{snapshot | "plan" => []}}
    }

    send(view.pid, {:message_end, failed})
    assert has_element?(view, "#session-plan", "Approved UI plan")
  end

  test "reload displays a persisted plan archived before compaction and reset", %{conn: conn} do
    session_id = unique_session_id("archived-plan")
    path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(path))

    invocation = %{
      tool_name: "update_plan",
      run_id: "persisted-plan-run",
      incarnation: 1,
      tool_call_id: "persisted-plan-call",
      arguments: %{"plan" => [%{"step" => "Archived approved plan", "status" => "completed"}]}
    }

    assert {:ok, snapshot} =
             Sigma.Agent.Backplane.PlanProjection.capture(invocation, %{
               revision: 2,
               status: :updated
             })

    result = %Message{
      id: "persisted-plan-result",
      role: :tool_result,
      tool_call_id: "persisted-plan-call",
      tool_name: "update_plan",
      content: [],
      is_error: false,
      metadata: %{
        native_plan: snapshot,
        structured_result: %{"revision" => 2, "status" => "updated"}
      }
    }

    assert :ok = Log.persist_event(path, {:agent_start, @workdir})
    assert :ok = Log.persist_event(path, {:message_end, result})
    assert :ok = Log.persist_event(path, {:message_end, Message.user("kept-plan-user", "Keep")})
    assert :ok = Log.persist_event(path, {:compact, %{content: "Summary"}, "kept-plan-user"})

    assert :ok =
             Log.persist_event(
               path,
               {:context_window_started, %{run_id: "reset", incarnation: 1, window: 2}}
             )

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    assert has_element?(view, "#session-plan", "Archived approved plan")
    assert has_element?(view, "#session-plan", "1 of 1 completed")
  end

  test "publishes edit, fork and retry for a user message without a checkpoint", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("user_left")))

    message = %Sigma.Agent.Message{
      id: "msg_user_left",
      role: :user,
      content: "hello",
      timestamp: 1_779_379_527_686
    }

    send(view.pid, {:message_start, message})

    message = Enum.find(chat_snapshot(view).messages, &(&1.id == "msg_user_left"))
    assert message.role == :user
    assert message.content == "hello"

    assert Enum.map(message.actions, &{&1.id, &1.label}) ==
             [{"edit_message", "Edit"}, {"fork_at", "Fork"}, {"retry_message", "Retry"}]
  end

  test "renders persisted text and image content safely", %{conn: conn} do
    session_id = unique_session_id("persisted-image")
    storage_path = session_storage_path(session_id)
    image = %{type: :image, mime_type: "image/png", data: @png_data}
    content = [%{type: :text, text: "describe this"}, image]
    File.mkdir_p!(Path.dirname(storage_path))
    :ok = Log.persist_event(storage_path, {:message_end, Message.user("u_image", content)})

    {:ok, _view, html} = live_loaded(conn, session_path(session_id))

    assert html =~ "describe this"

    assert Enum.any?(
             chat_config(html)["messages"],
             &("data:image/png;base64,#{@png_data}" in &1["metadata"]["images"])
           )

    {:ok, _reloaded_view, reloaded_html} = live_loaded(conn, session_path(session_id))

    assert Enum.any?(
             chat_config(reloaded_html)["messages"],
             &("data:image/png;base64,#{@png_data}" in &1["metadata"]["images"])
           )
  end

  test "renders image-only persisted messages without a text artifact", %{conn: conn} do
    session_id = unique_session_id("image-only-replay")
    storage_path = session_storage_path(session_id)
    content = [%{type: :image, mime_type: "image/png", data: @png_data}]
    File.mkdir_p!(Path.dirname(storage_path))
    :ok = Log.persist_event(storage_path, {:message_end, Message.user("u_image_only", content)})

    {:ok, _view, html} = live_loaded(conn, session_path(session_id))

    assert Enum.any?(
             chat_config(html)["messages"],
             &("data:image/png;base64,#{@png_data}" in &1["metadata"]["images"])
           )

    refute html =~ ~s(content="")
  end

  test "does not render unsafe replayed image blocks", %{conn: conn} do
    session_id = unique_session_id("unsafe-image-replay")
    storage_path = session_storage_path(session_id)
    content = [%{type: :image, mime_type: "image/png", data: "not-base64"}]
    File.mkdir_p!(Path.dirname(storage_path))
    :ok = Log.persist_event(storage_path, {:message_end, Message.user("u_unsafe_image", content)})

    {:ok, _view, html} = live_loaded(conn, session_path(session_id))

    refute html =~ "data:image/png"
    refute html =~ "Attached image"
  end

  test "skips a replayed message with too many images", %{conn: conn} do
    session_id = unique_session_id("too-many-replay-images")
    storage_path = session_storage_path(session_id)
    image = %{type: :image, mime_type: "image/png", data: @png_data}
    content = [%{type: :text, text: "many"} | List.duplicate(image, 5)]
    File.mkdir_p!(Path.dirname(storage_path))
    :ok = Log.persist_event(storage_path, {:message_end, Message.user("u_many_images", content)})

    {:ok, view, html} = live_loaded(conn, session_path(session_id))
    refute html =~ "data:image/png"

    html = chat_action(view, "u_many_images", "retry_message")
    assert html =~ "Only text or image messages can be retried"
    refute_receive {:agent_start, _}, 200
  end

  test "skips a replayed message whose images exceed the aggregate limit", %{conn: conn} do
    session_id = unique_session_id("large-replay-images")
    storage_path = session_storage_path(session_id)
    bytes = <<137, 80, 78, 71, 13, 10, 26, 10>> <> :binary.copy(<<0>>, 3_000_000 - 8)
    data = Base.encode64(bytes)
    large_image = %{type: :image, mime_type: "image/png", data: data}
    large_images = List.duplicate(large_image, 4)
    File.mkdir_p!(Path.dirname(storage_path))

    :ok =
      Log.persist_event(
        storage_path,
        {:message_end, Message.user("u_large_images", large_images)}
      )

    assert {:ok, messages} = Log.replay(storage_path)
    assert Enum.any?(messages, &(&1.id == "u_large_images" and &1.content == large_images))

    {:ok, view, html} = live_loaded(conn, session_path(session_id))
    refute html =~ "data:image/png"

    html = chat_action(view, "u_large_images", "retry_message")
    assert html =~ "Only text or image messages can be retried"
    refute_receive {:agent_start, _}, 200
    refute_receive {:message_start, %{role: :user}}, 200
  end

  test "retries persisted text and image content in canonical order", %{conn: conn} do
    session_id = unique_session_id("retry-image")
    storage_path = session_storage_path(session_id)

    content = [
      %{type: :text, text: "retry this"},
      %{type: :image, mime_type: "image/png", data: @png_data}
    ]

    File.mkdir_p!(Path.dirname(storage_path))
    :ok = Log.persist_event(storage_path, {:message_end, Message.user("u_retry_image", content)})
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    chat_action(view, "u_retry_image", "retry_message")

    assert_receive {:message_start, %{role: :user, content: ^content}}, 2000
  end

  test "does not retry a whitespace-only persisted text message", %{conn: conn} do
    session_id = unique_session_id("retry-blank")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))
    :ok = Log.persist_event(storage_path, {:message_end, Message.user("u_retry_blank", "   ")})
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    html = chat_action(view, "u_retry_blank", "retry_message")

    assert html =~ "Only text or image messages can be retried"
    refute_receive {:agent_start, _}, 200
  end

  test "retries an image when persisted text is only whitespace", %{conn: conn} do
    session_id = unique_session_id("retry-blank-image")
    storage_path = session_storage_path(session_id)

    content = [
      %{type: :text, text: "   "},
      %{type: :image, mime_type: "image/png", data: @png_data}
    ]

    File.mkdir_p!(Path.dirname(storage_path))

    :ok =
      Log.persist_event(
        storage_path,
        {:message_end, Message.user("u_retry_blank_image", content)}
      )

    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    chat_action(view, "u_retry_blank_image", "retry_message")

    assert_receive {:message_start,
                    %{
                      role: :user,
                      content: [%{type: :image, mime_type: "image/png", data: @png_data}]
                    }},
                   2000
  end

  test "publishes message timestamps for browser-local rendering", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("local_time")))

    message = %Sigma.Agent.Message{
      id: "msg_user_time",
      role: :user,
      content: "hello",
      timestamp: 1_779_379_527_686
    }

    send(view.pid, {:message_start, message})

    render(view)

    assert Enum.find(chat_snapshot(view).messages, &(&1.id == "msg_user_time")).metadata.timestamp ==
             1_779_379_527_686
  end

  test "does not infer context size from an assistant message", %{conn: conn} do
    session_id = unique_session_id("context_size")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    estimate = assert_runtime_context(view, session_id)
    refute estimate == 12_345

    message = %Sigma.Agent.Message{
      id: "msg_context_size",
      role: :assistant,
      content: [%{type: :text, text: "done"}],
      timestamp: 1_779_379_527_686,
      usage: %{
        input: 12_345,
        output: 67,
        cache_read: 0,
        cache_write: 0,
        total_tokens: 12_412,
        cost: %{input: 0.0, output: 0.0, cache_read: 0.0, cache_write: 0.0, total: 0.0}
      }
    }

    send(view.pid, {:message_end, message})

    assert assert_runtime_context(view, session_id) == estimate
  end

  test "does not let replayed message usage replace runtime context", %{conn: conn} do
    session_id = unique_session_id("context_runtime_owned")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    estimate = assert_runtime_context(view, session_id)
    refute estimate in [12_345, 105]

    send(view.pid, {:message_end, assistant_usage_message("large", 12_345)})
    send(view.pid, {:message_end, assistant_usage_message("small", 105)})
    assert assert_runtime_context(view, session_id) == estimate
  end

  test "uses runtime context rather than maximum input usage after legacy journal replay", %{
    conn: conn
  } do
    session_id = unique_session_id("context_replay")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))

    :ok =
      Sigma.Session.Log.persist_event(
        storage_path,
        {:message_end, assistant_usage_message("large", 12_345)}
      )

    :ok =
      Sigma.Session.Log.persist_event(
        storage_path,
        {:message_end, assistant_usage_message("small", 105)}
      )

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    estimate = assert_runtime_context(view, session_id)
    refute estimate in [12_345, 105]
  end

  test "projects durable metric facts into the live session rail", %{conn: conn} do
    session_id = unique_session_id("live_metrics")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))

    send(view.pid, {
      :metrics,
      :request_started,
      %{
        request_id: "req_live",
        session_id: session_id,
        revision: 0,
        turn_id: "turn_live"
      }
    })

    send(view.pid, {
      :metrics,
      :request_finished,
      %{
        request_id: "req_live",
        session_id: session_id,
        revision: 1,
        turn_id: "turn_live",
        status: :completed,
        input_tokens_total: 120,
        output_tokens_total: 30,
        elapsed_ms: 1_000
      }
    })

    assert_eventually(fn ->
      html = render(view)
      html =~ "Session usage" and html =~ "150" and html =~ "coverage: 1/1"
    end)
  end

  test "reload keeps a running native tool turn active until its actual terminal event", %{
    conn: conn
  } do
    write_selectable_provider_configs()
    session_id = unique_session_id("reload-native-metrics")
    Application.put_env(:sigma_web, :capture_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :capture_provider_pid) end)
    Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))

    with_mock_provider(ReloadMetricsProvider, fn ->
      {:ok, first, _html} = live_loaded(conn, session_path(session_id))
      render_hook(first, "send_prompt", %{"value" => "native work before reload", "images" => []})
      assert_reply(first, %{status: "accepted"})
      assert_receive {:reload_provider_waiting, provider}, 2_000
      assert_eventually(fn -> chat_footer_html(first) =~ "running" end)
      original = File.read!(session_storage_path(session_id))
      agent = Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent)
      %{turn_id: turn_id, current_request_id: request_id} = Sigma.Agent.status(agent)
      assert is_binary(turn_id) and is_binary(request_id)

      GenServer.stop(first.pid)
      {:ok, reloaded, _html} = live_loaded(conn, session_path(session_id))
      assert Sigma.Agent.Runtime.lookup(@workdir, session_id, :agent) == agent
      assert Process.alive?(provider)
      summary = chat_footer_html(reloaded)
      assert summary =~ "running"
      refute summary =~ "interrupted"
      assert chat_snapshot(reloaded).runtime.active

      assert {:ok, live} =
               Sigma.Agent.Runtime.session_snapshot(
                 @workdir,
                 session_id,
                 session_storage_path(session_id)
               )

      assert live.metrics.requests[request_id].status == :running
      assert live.metrics.turns[turn_id].status == :running
      assert File.read!(session_storage_path(session_id)) == original
      refute_receive {:reload_provider_waiting, _}, 20

      send(provider, :release_reload_provider)
      assert_receive {:turn_completed, _}, 2_000
      assert_eventually(fn -> chat_footer_html(reloaded) =~ "completed" end)
      completed = File.read!(session_storage_path(session_id))
      GenServer.stop(reloaded.pid)
      {:ok, finished, _html} = live_loaded(conn, session_path(session_id))
      assert chat_footer_html(finished) =~ "completed"
      refute chat_snapshot(finished).runtime.active
      assert File.read!(session_storage_path(session_id)) == completed
    end)
  end

  test "refreshes a streamed turn summary after terminal metrics and late usage", %{conn: conn} do
    session_id = unique_session_id("streamed_turn_metrics")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    turn_id = "turn_streamed"
    request_id = "request_streamed"
    message_id = "answer_streamed"

    send(
      view.pid,
      {:metrics, :turn_started, %{turn_id: turn_id, session_id: session_id, revision: 0}}
    )

    send(view.pid, {
      :metrics,
      :request_finished,
      %{
        request_id: request_id,
        message_id: message_id,
        turn_id: turn_id,
        session_id: session_id,
        revision: 1,
        status: :completed,
        input_tokens_total: 10,
        output_tokens_total: 5
      }
    })

    message = %Message{
      id: message_id,
      role: :assistant,
      content: [%{type: :text, text: "answer"}],
      metadata: %{turn_id: turn_id},
      timestamp: System.system_time(:millisecond)
    }

    send(view.pid, {:message_end, message})

    assert_eventually(fn ->
      chat_footer_html(view) =~ "running"
    end)

    send(view.pid, {
      :metrics,
      :turn_finished,
      %{
        turn_id: turn_id,
        session_id: session_id,
        revision: 1,
        status: :completed,
        wall_time_ms: 1_200
      }
    })

    assert_eventually(fn ->
      summary = chat_footer_html(view)
      summary =~ "completed" and summary =~ "wall: 1.2s"
    end)

    send(view.pid, {
      :metrics,
      :request_usage,
      %{
        request_id: request_id,
        message_id: message_id,
        turn_id: turn_id,
        session_id: session_id,
        revision: 2,
        input_tokens_total: 12,
        output_tokens_total: 7
      }
    })

    assert_eventually(fn ->
      summary = chat_footer_html(view)
      summary =~ "completed" and summary =~ "input: 12" and summary =~ "output: 7"
    end)
  end

  test "keeps one summary at the last assistant message across multiple requests", %{conn: conn} do
    session_id = unique_session_id("multi_request_summary")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    turn_id = "multi_request_turn"
    send(view.pid, {:metrics, :turn_started, %{turn_id: turn_id, session_id: session_id}})

    for {message_id, input, output} <- [{"first_answer", 10, 5}, {"last_answer", 20, 7}] do
      send(
        view.pid,
        {:metrics, :request_finished,
         %{
           request_id: "request_#{message_id}",
           message_id: message_id,
           turn_id: turn_id,
           session_id: session_id,
           revision: 1,
           status: :completed,
           input_tokens_total: input,
           output_tokens_total: output
         }}
      )

      send(
        view.pid,
        {:message_end,
         %Message{
           id: message_id,
           role: :assistant,
           content: [%{type: :text, text: message_id}],
           metadata: %{turn_id: turn_id}
         }}
      )

      assert chat_footer_html(view, message_id) =~ "running"
    end

    # One turn's model messages render as one chat item.
    assert [%{id: "first_answer", messageIds: ["first_answer", "last_answer"]}] =
             Enum.filter(chat_snapshot(view).messages, &(&1.role == :assistant))

    send(
      view.pid,
      {:metrics, :turn_finished,
       %{
         turn_id: turn_id,
         session_id: session_id,
         revision: 1,
         status: :completed,
         wall_time_ms: 1500
       }}
    )

    summary = chat_footer_html(view)
    assert summary =~ "completed"
    assert summary =~ "requests: 2"
    assert summary =~ "input: 30"
    assert summary =~ "output: 12"
    footer = chat_footer_html(view, "last_answer")
    assert length(String.split(footer, "sigma-turn-summary")) == 2
    assert footer =~ "2 requests"
    assert footer =~ "sigma-message-metrics"
    refute footer =~ "open="
  end

  test "shows provider retry failures while keeping the turn active", %{conn: conn} do
    session_id = unique_session_id("provider-retry")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    turn_id = "retry-turn"
    send(view.pid, {:metrics, :turn_started, %{turn_id: turn_id, session_id: session_id}})
    send(view.pid, {:turn_start})

    retry = %{
      turn_id: turn_id,
      retry_class: :stream,
      retry_count: 1,
      delay_ms: 5_000,
      error: "AI provider HTTP 504: Gateway Timeout",
      status: :waiting
    }

    send(view.pid, {:provider_retry_scheduled, retry})
    banner = view |> element("#session-provider-retry") |> render()
    assert banner =~ "Gateway Timeout"
    assert banner =~ "Retry 1"
    assert banner =~ "5 s"
    assert has_element?(view, "#session-runtime-phase", "Retrying model request…")
    assert %{active: true, label: "Retrying model request…"} = chat_snapshot(view).runtime
    refute render(view) =~ "Turn failed:"

    send(view.pid, {:turn_start})
    assert has_element?(view, "#session-provider-retry", "Gateway Timeout")
    assert has_element?(view, "#session-runtime-phase", "Retrying model request…")

    send(
      view.pid,
      {:provider_retry_scheduled,
       %{retry | turn_id: "older-turn", error: "stale failure", retry_count: 9}}
    )

    assert has_element?(view, "#session-provider-retry", "Retry 1")
    refute render(view) =~ "stale failure"
  end

  test "clears provider retry feedback on progress and settled or new turns", %{conn: conn} do
    for ending <- [:progress, :completed, :failed, :cancelled, :new_turn] do
      session_id = unique_session_id("provider-retry-#{ending}")
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))
      turn_id = "retry-turn"
      send(view.pid, {:metrics, :turn_started, %{turn_id: turn_id, session_id: session_id}})
      send(view.pid, {:turn_start})

      retry = %{
        turn_id: turn_id,
        retry_class: :stream,
        retry_count: 1,
        delay_ms: 5_000,
        error: "AI provider HTTP 504: Gateway Timeout",
        status: :waiting
      }

      send(view.pid, {:provider_retry_scheduled, retry})

      assert has_element?(view, "#session-provider-retry", "Gateway Timeout")

      case ending do
        :progress ->
          message =
            Message.assistant("retry-answer", %{
              content: [],
              metadata: %{turn_id: turn_id}
            })

          send(view.pid, {:message_start, message})
          assert has_element?(view, "#session-provider-retry", "Gateway Timeout")
          updated = %{message | content: [%{type: :text, text: "Recovered"}]}

          send(
            view.pid,
            {:message_update, %{updated | metadata: %{turn_id: "older-turn"}},
             {:text_delta, 0, "Old output", updated}}
          )

          assert has_element?(view, "#session-provider-retry", "Gateway Timeout")
          send(view.pid, {:message_update, updated, {:text_delta, 0, "Recovered", updated}})

        :completed ->
          send(view.pid, {:turn_completed, turn_id})

        :failed ->
          send(view.pid, {:turn_error, "AI provider HTTP 504: Gateway Timeout"})
          send(view.pid, {:turn_failed, turn_id})

        :cancelled ->
          send(view.pid, {:turn_cancelled})

        :new_turn ->
          send(
            view.pid,
            {:metrics, :turn_started, %{turn_id: "next-turn", session_id: session_id}}
          )

          send(view.pid, {:turn_start})
      end

      refute has_element?(view, "#session-provider-retry"), "retry feedback survived #{ending}"

      if ending == :failed do
        assert has_element?(view, "#flash-error .toast-message", "Gateway Timeout")
        assert has_element?(view, "#session-runtime-phase", "Failed")
      end

      if ending in [:completed, :failed, :cancelled, :new_turn] do
        send(view.pid, {:provider_retry_scheduled, retry})
        refute has_element?(view, "#session-provider-retry"), "stale retry revived #{ending}"
      end
    end
  end

  test "shows an upstream compilation failure in the live flash and restored turn details", %{
    conn: conn
  } do
    session_id = unique_session_id("provider-html")
    path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(path))
    user = %{Message.user("prompt", "hello") | metadata: %{turn_id: "failed-turn"}}

    reason =
      "AI provider HTTP 500: <!DOCTYPE html><html><head><title>CompileError</title><style>body-css"

    for event <- [
          {:agent_start, @workdir},
          {:message_end, user},
          {:metrics, :request_finished,
           %{
             request_id: "failed-request",
             turn_id: "failed-turn",
             session_id: session_id,
             provider: "original-provider",
             status: :failed,
             revision: 1
           }},
          {:metrics, :turn_finished,
           %{
             turn_id: "failed-turn",
             session_id: session_id,
             reason: reason,
             status: :failed,
             revision: 1
           }}
        ] do
      :ok = Log.persist_event(path, event)
    end

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    footer = chat_footer_html(view, user.id)

    assert footer =~
             "AI provider original-provider returned HTTP 500. Upstream compilation failed (CompileError)."

    refute footer =~ "body-css"

    send(view.pid, {:turn_error, reason})
    flash = view |> element("#flash-error .toast-message") |> render()
    assert flash =~ "Upstream compilation failed (CompileError)."
    refute flash =~ "body-css"
    assert File.read!(path) =~ "body-css"
  end

  test "retains a tool-only summary on failure and cancellation without final answer text", %{
    conn: conn
  } do
    for status <- [:failed, :cancelled] do
      session_id = unique_session_id("tool_only_#{status}")
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))
      turn_id = "tool_turn"
      send(view.pid, {:metrics, :turn_started, %{turn_id: turn_id, session_id: session_id}})

      send(
        view.pid,
        {:message_end,
         %Message{
           id: "tool_answer",
           role: :assistant,
           content: [
             %{type: :tool_call, id: "tool_call", name: "read", arguments: %{path: "missing"}}
           ],
           metadata: %{turn_id: turn_id}
         }}
      )

      send(
        view.pid,
        {:message_end,
         %Message{
           id: "tool_result",
           role: :tool_result,
           tool_call_id: "tool_call",
           content: "File unavailable",
           is_error: true,
           metadata: %{turn_id: turn_id}
         }}
      )

      send(
        view.pid,
        {:metrics, :tool_finished,
         %{
           tool_id: "tool_call",
           turn_id: turn_id,
           status: :failed,
           revision: 1
         }}
      )

      send(
        view.pid,
        {:metrics, :turn_finished,
         %{
           turn_id: turn_id,
           session_id: session_id,
           revision: 1,
           status: status,
           terminal_reason: "Tool execution stopped",
           wall_time_ms: 200
         }}
      )

      summary = chat_footer_html(view)
      assert summary =~ Atom.to_string(status)
      assert summary =~ "tools: 1"
      assert summary =~ "input: unknown"
      assert summary =~ "Tool execution stopped"
      assert chat_footer_html(view, "tool_answer") =~ "sigma-turn-summary"

      assert Enum.find(chat_snapshot(view).messages, &(&1.id == "tool_answer")).tools
             |> Enum.any?(&(&1.result == "File unavailable"))
    end
  end

  test "explains a runtime commit timeout and marks an unsettled tool result unconfirmed", %{
    conn: conn
  } do
    session_id = unique_session_id("commit-timeout")
    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    turn = "failed-commit"
    error = Backplane.AgentRuntime.Error.new(:timeout, "commit acknowledgement timed out")

    message =
      Message.assistant("incomplete", %{
        content: [%{type: :tool_call, id: "call", name: "exec_command", arguments: %{}}]
      })

    send(view.pid, {:message_start, %{message | metadata: %{turn_id: turn}}})
    send(view.pid, {:turn_error, error})

    send(
      view.pid,
      {:metrics, :turn_finished,
       %{turn_id: turn, revision: 1, status: :failed, terminal_reason: inspect(error)}}
    )

    assert render(view) =~ "Sigma timed out waiting for the session state to be saved."

    assert chat_footer_html(view, "incomplete") =~
             "Check the last tool results before continuing."

    assert [%{tools: [%{status: "pending", statusLabel: "result unconfirmed"}]}] =
             chat_snapshot(view).messages
  end

  for phase <- [:failed, :cancelled, :completed] do
    @terminal_phase phase
    test "a status observation cannot revive a #{@terminal_phase} turn during worker finalization",
         %{
           conn: conn
         } do
      write_selectable_provider_configs()
      session_id = unique_session_id("terminal-status")
      Phoenix.PubSub.subscribe(Sigma.Web.PubSub, session_topic(@workdir, session_id))
      Application.put_env(:sigma_web, :blocking_provider_pid, self())
      on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

      with_mock_provider(BlockingTurnProvider, fn ->
        {:ok, view, _} = live_loaded(conn, session_path(session_id))

        render_hook(view, "chat.send", %{
          "id" => "messages",
          "conversation_id" => session_id,
          "text" => "Controlled turn"
        })

        assert_reply(view, %{status: "ok", admission: "accepted"})
        assert_receive {:web_provider_waiting, provider, _}, 3_000
        turn = chat_snapshot(view).runtime.turnId

        try do
          terminal_event =
            case @terminal_phase do
              :failed -> {:turn_error, "timeout: commit acknowledgement timed out"}
              :cancelled -> {:turn_cancelled}
              :completed -> {:turn_completed, turn}
            end

          send(view.pid, terminal_event)

          send(
            view.pid,
            {:metrics, :turn_finished,
             %{turn_id: turn, session_id: session_id, revision: 1, status: @terminal_phase}}
          )

          render_async(view, 3_000)
          assert %{active: false, phase: @terminal_phase} = chat_snapshot(view).runtime

          send(view.pid, {:turn_start})
          assert %{active: true, phase: :streaming_provider} = chat_snapshot(view).runtime
        after
          send(provider, :release_web_provider)
          assert_receive {:turn_completed, ^turn}, 5_000
        end
      end)
    end
  end

  test "restores persisted usage as owned by the logical route session", %{conn: conn} do
    session_id = unique_session_id("persisted_metrics")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))

    assert :ok = Sigma.Session.Log.persist_event(storage_path, {:agent_start, @workdir})

    assert :ok =
             Sigma.Session.Log.persist_event(
               storage_path,
               {:metrics, :request_finished,
                %{
                  request_id: "persisted-request",
                  session_id: session_id,
                  revision: 1,
                  status: :completed,
                  input_tokens_total: 75,
                  output_tokens_total: 25,
                  elapsed_ms: 1_000
                }}
             )

    {:ok, _view, html} = live_loaded(conn, session_path(session_id))
    assert html =~ "known total: 100"
    refute html =~ "inherited: 100 tokens"
  end

  test "uses checkpoint Retry when available and requires confirmation", %{conn: conn} do
    session_id = unique_session_id("retry_confirmation")
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))
    user = %{Message.user("retry-user", "try again") | metadata: %{turn_id: "original-turn"}}

    assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})
    assert :ok = Log.persist_event(storage_path, {:message_end, user})

    assert :ok =
             Log.persist_event(
               storage_path,
               {:message_end, Message.assistant("retry-answer", %{content: "old answer"})}
             )

    {:ok, view, _html} = live_loaded(conn, session_path(session_id))
    assert chat_has_action?(view, "retry-user", "prepare_retry")
    refute chat_has_action?(view, "retry-user", "retry_message")

    modal_html = render_click(view, "prepare_retry", %{"msg-id" => "retry-user"})
    assert modal_html =~ ~s(id="retry-turn-modal")
    assert modal_html =~ "Retry once"
    assert modal_html =~ "do not roll back files"

    closed_html = render_click(view, "cancel_retry")
    refute closed_html =~ ~s(id="retry-turn-modal")
  end

  test "Fork requires confirmation and can create without switching", %{conn: conn} do
    session_id = unique_session_id("fork_confirmation")
    target_id = unique_session_id("fork_target")

    with_fork_id_generator([target_id], fn ->
      {:ok, view, _html} = live_loaded(conn, session_path(session_id))

      modal_html = render_click(view, "fork_session")
      assert modal_html =~ ~s(id="fork-session-modal")
      assert modal_html =~ "latest completed turn"
      assert modal_html =~ "Target title"
      assert modal_html =~ "shared workspaces remain shared"

      html =
        render_submit(view, "confirm_fork", %{
          "title" => "Alternative investigation",
          "switch" => "false"
        })

      refute html =~ ~s(id="fork-session-modal")
      assert html =~ "Fork created without starting a model request."

      assert {:ok, meta_path} =
               Sigma.Session.SessionFiles.meta_path(
                 Sigma.Session.ConfigManager.sessions_dir(@workdir),
                 target_id
               )

      assert Formata.JSON.decode!(File.read!(meta_path))["title"] == "Alternative investigation"
    end)
  end

  test "a published fork stays visible when its per-turn diff copy fails", %{conn: conn} do
    source = unique_session_id("broken_diff")
    target = unique_session_id("published_fork")

    with_fork_id_generator([target], fn ->
      {:ok, view, _} = live_loaded(conn, session_path(source))
      file = Sigma.Agent.Backplane.TurnDiffStore.path(session_storage_path(source))
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "truncated")
      render_click(view, "fork_session")

      html =
        render_submit(view, "confirm_fork", %{"title" => "Recovered copy", "switch" => "true"})

      assert html =~ "Fork #{target} was created"
      assert html =~ ~s(phx-value-session="#{target}")
      assert File.exists?(session_storage_path(target))
      assert File.read!(file) == "truncated"
    end)
  end

  test "the user message Fork ends the new session at the selected prompt", %{conn: conn} do
    session_id = unique_session_id("fork-prompt")
    target = unique_session_id("forked-prompt")
    path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(path))
    :ok = Log.persist_event(path, {:agent_start, @workdir})
    :ok = Log.persist_event(path, {:message_end, Message.user("prompt", "original")})

    :ok =
      Log.persist_event(path, {:message_end, Message.assistant("later", %{content: "answer"})})

    with_fork_id_generator([target], fn ->
      {:ok, view, _} = live_loaded(conn, session_path(session_id))
      chat_action(view, "prompt", "fork_at")
      assert has_element?(view, "#fork-session-form")
      render_submit(view, "confirm_fork", %{"title" => "Prompt fork", "switch" => "false"})
      assert {:ok, snapshot} = Log.snapshot(session_storage_path(target))
      assert Enum.map(snapshot.messages, & &1.id) == ["prompt"]
    end)
  end

  test "editing a checkpoint sends the revised text and original image on a new branch", %{
    conn: conn
  } do
    session_id = unique_session_id("edit-prompt")
    path = session_storage_path(session_id)
    image = %{type: :image, mime_type: "image/png", data: @png_data}
    original = Message.user("prompt", [%{type: :text, text: "original"}, image])
    File.mkdir_p!(Path.dirname(path))
    :ok = Log.persist_event(path, {:agent_start, @workdir})
    :ok = Log.persist_event(path, {:message_end, %{original | metadata: %{turn_id: "turn-1"}}})

    :ok =
      Log.persist_event(
        path,
        {:message_end, Message.assistant("answer", %{content: "first answer"})}
      )

    {:ok, view, _} = live_loaded(conn, session_path(session_id))
    chat_action(view, "prompt", "edit_message")
    assert has_element?(view, "#edit-message-form textarea", "original")
    assert has_element?(view, "#edit-message-form img")
    view |> element("#edit-message-form button", "Cancel") |> render_click()
    refute has_element?(view, "#edit-message-form")
    chat_action(view, "prompt", "edit_message")
    view |> form("#edit-message-form", text: "revised") |> render_submit()

    assert [%{role: :user, content: "revised", metadata: %{images: [_]}} | _] =
             chat_snapshot(view).messages

    assert_eventually(fn ->
      {:ok, snapshot} = Log.snapshot(path)
      users = Enum.filter(snapshot.messages, &(&1.role == :user))
      match?([%{content: [%{type: :text, text: "revised"}, ^image]}], users)
    end)

    assert {:ok, entries} = Sigma.Session.Storage.JsonlFile.read(path)
    assert Enum.any?(entries, &(get_in(&1, ["message", "id"]) == "answer"))
    assert_eventually(fn -> not chat_snapshot(view).runtime.active end)
  end

  for action <- [:retry, :edit] do
    @tag :tmp_dir
    @tag action: action
    test "#{action} uses the selected replacement model for an older checkpoint", %{
      conn: conn,
      tmp_dir: tmp_dir,
      action: action
    } do
      with_agent_config(tmp_dir, fn ->
        with_mock_provider(CaptureProvider, fn ->
          with_capture_provider_pid(self(), fn ->
            write_selectable_provider_configs()
            id = unique_session_id("switch-before-retry")
            path = session_storage_path(id)
            File.mkdir_p!(Path.dirname(path))

            prompt = %{
              Message.user("old-prompt", "investigate")
              | metadata: %{turn_id: "old-turn"}
            }

            :ok = Log.persist_event(path, {:agent_start, @workdir})
            {:ok, _} = Log.append_model_change(path, "openai", "smart")
            :ok = Log.persist_event(path, {:message_end, prompt})
            {:ok, view, _} = live_loaded(conn, session_path(id))
            value = Enum.find(composer_model(view).choices, &(&1.label == "MiniMax-M3")).value
            request_composer_setting(view, "model", value)
            assert_reply(view, %{status: "ok", value: ^value})

            case action do
              :retry ->
                render_click(view, "prepare_retry", %{"msg-id" => prompt.id})
                assert has_element?(view, "#retry-turn-modal", "minimax/MiniMax-M3")
                view |> element("#confirm-retry-turn-btn") |> render_click()

              :edit ->
                render_click(view, "edit_message", %{"msg-id" => prompt.id})
                assert has_element?(view, "#edit-message-form", "minimax/MiniMax-M3")
                view |> form("#edit-message-form", text: "updated prompt") |> render_submit()
            end

            assert_receive {:provider_params, %{model: %{provider: "minimax", id: "MiniMax-M3"}}},
                           5_000

            assert_eventually(fn -> not chat_snapshot(view).runtime.active end)
            assert {:ok, %{model_id: "MiniMax-M3", provider_id: "minimax"}} = Log.snapshot(path)
            refute_receive {:provider_params, _}, 100
          end)
        end)
      end)
    end
  end

  test "retry keeps the replacement prompt visible while the provider is waiting", %{conn: conn} do
    Application.put_env(:sigma_web, :blocking_provider_pid, self())
    on_exit(fn -> Application.delete_env(:sigma_web, :blocking_provider_pid) end)

    with_mock_provider(BlockingTurnProvider, fn ->
      session_id = unique_session_id("retry_branch_reload")
      path = session_path(session_id)
      storage_path = session_storage_path(session_id)
      File.mkdir_p!(Path.dirname(storage_path))

      first = %{Message.user("retry-first", "first prompt") | metadata: %{turn_id: "turn-first"}}

      second = %{
        Message.user("retry-second", "second prompt")
        | metadata: %{turn_id: "turn-second"}
      }

      assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})
      prefix = Message.user("kept", "Earlier conversation")
      assert :ok = Log.persist_event(storage_path, {:message_end, prefix})
      assert :ok = Log.persist_event(storage_path, {:message_end, first})

      assert :ok =
               Log.persist_event(
                 storage_path,
                 {:message_end, Message.assistant("first-answer", %{content: "first answer"})}
               )

      assert :ok = Log.persist_event(storage_path, {:message_end, second})

      assert :ok =
               Log.persist_event(
                 storage_path,
                 {:message_end, Message.assistant("second-answer", %{content: "second answer"})}
               )

      {:ok, view, _html} = live_loaded(conn, path)
      {:ok, observer, _html} = live_loaded(conn, path)
      assert Enum.any?(chat_snapshot(observer).messages, &(&1.id == first.id))
      assert render_click(view, "prepare_retry", %{"msg-id" => "retry-first"}) =~ "Retry once"
      render_click(view, "confirm_retry")

      assert_push_event(view, "chat:event", %{
        type: "chat.snapshot",
        messages: [%{id: "kept"}, %{id: replacement_id, role: :user, content: "first prompt"}]
      })

      refute replacement_id == first.id

      assert_push_event(
        observer,
        "chat:event",
        %{
          type: "chat.snapshot",
          messages: [%{id: "kept"}, %{id: ^replacement_id, role: :user, content: "first prompt"}]
        },
        1000
      )

      assert_receive {:web_provider_waiting, provider, "first prompt"}, 5000
      {:ok, reconnected, _} = live_loaded(conn, path)
      assert [%{id: "kept"}, %{id: ^replacement_id}] = chat_snapshot(reconnected).messages
      {:ok, {agent, _}} = Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)
      assert [%{id: "kept"}, %{id: ^replacement_id}] = Sigma.Agent.messages(agent)
      send(provider, :release_web_provider)

      assert_eventually(fn ->
        case Log.snapshot(storage_path) do
          {:ok, snapshot} ->
            Enum.any?(snapshot.messages, fn message ->
              message.role == :user and
                (message.metadata[:retry_of_turn_id] || message.metadata["retry_of_turn_id"]) ==
                  "turn-first"
            end)

          _ ->
            false
        end
      end)

      assert_eventually(fn ->
        case Log.branch_summaries(storage_path) do
          {:ok, [active, original]} ->
            active.active? and active.retry_of_turn_id == "turn-first" and
              get_in(active, [:last_assistant, :text]) == "I am a mock response." and
              not original.active? and
              get_in(original, [:last_assistant, :text]) == "second answer"

          _other ->
            false
        end
      end)

      assert_eventually(fn ->
        match?(
          [%{id: "kept"}, %{id: ^replacement_id}, %{role: :assistant}],
          chat_snapshot(view).messages
        )
      end)

      {:ok, _reloaded_view, reloaded_html} = live_loaded(conn, path)
      assert reloaded_html =~ "first prompt"

      transcript_text =
        reloaded_html
        |> Floki.parse_document!()
        |> Floki.find("#messages")
        |> Floki.text()

      refute transcript_text =~ "second prompt"
      assert reloaded_html =~ "Alternative executions"
      assert reloaded_html =~ "Original execution"
      assert reloaded_html =~ "second answer"
      assert reloaded_html =~ "I am a mock response."
      assert reloaded_html =~ "turn-first"

      assert {:ok, entries} = Sigma.Session.Storage.JsonlFile.read(storage_path)
      assert Enum.any?(entries, &(get_in(&1, ["message", "id"]) == "second-answer"))

      assert Enum.count(entries, fn entry ->
               get_in(entry, ["message", "metadata", "retry_of_turn_id"]) == "turn-first"
             end) == 1
    end)
  end

  @tag :tmp_dir
  test "removing the current model after preparing Retry leaves the checkpoint unchanged", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      write_provider_configs("openai", "smart", %{"openai" => ["smart"]})
      session_id = unique_session_id("removed-retry")
      storage_path = session_storage_path(session_id)
      File.mkdir_p!(Path.dirname(storage_path))

      user = %{
        Message.user("removed-retry-user", "try again")
        | metadata: %{turn_id: "turn-retry"}
      }

      assert :ok = Log.persist_event(storage_path, {:agent_start, @workdir})
      assert {:ok, _} = Log.append_model_change(storage_path, "openai", "smart")
      assert :ok = Log.persist_event(storage_path, {:message_end, user})
      {:ok, view, _} = live_loaded(conn, session_path(session_id))
      assert render_click(view, "prepare_retry", %{"msg-id" => user.id}) =~ "Retry once"
      before_log = File.read!(storage_path)

      assert {:ok, _} = Sigma.Session.Models.remove("openai", "smart")
      html = render_click(view, "confirm_retry")
      assert html =~ "Choose a configured model before retrying."
      assert File.read!(storage_path) == before_log
      refute has_element?(view, "#retry-turn-modal")
    end)
  end

  @tag :tmp_dir
  test "manual compaction rejects a removed model before issuing a request", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_config(tmp_dir, fn ->
      with_mock_provider(CaptureProvider, fn ->
        with_capture_provider_pid(self(), fn ->
          write_provider_configs("openai", "smart", %{"openai" => ["smart"]})
          session_id = unique_session_id("removed-compact")
          storage_path = preload_compactable_history(session_id)
          {:ok, view, _} = live_loaded(conn, session_path(session_id))
          before_log = File.read!(storage_path)
          assert {:ok, _} = Sigma.Session.Models.remove("openai", "smart")

          html = render_click(view, "compact_session")
          assert html =~ "Choose a configured model before compacting."
          refute_receive {:provider_params, _}, 100
          assert File.read!(storage_path) == before_log
        end)
      end)
    end)
  end

  test "a prompt hook rejection clears only the sender's tracked steering message" do
    socket = recovery_socket(sent_steering: MapSet.new(["mine", "next"]), turn_in_flight: true)
    event = {:prompt_rejected, "mine", "hook output"}
    assert {:noreply, result} = Sigma.Web.SessionLive.handle_info(event, socket)
    assert result.assigns.sent_steering == MapSet.new(["next"])
    assert result.assigns.turn_in_flight
    assert Phoenix.Flash.get(result.assigns.flash, :error) =~ "prompt hook"
    assert {:noreply, ^result} = Sigma.Web.SessionLive.handle_info(event, result)
    observer = recovery_socket(sent_steering: MapSet.new())
    assert {:noreply, ^observer} = Sigma.Web.SessionLive.handle_info(event, observer)
  end

  test "renders and answers an AskUserQuestion request", %{conn: conn} do
    session_id = "ask_#{System.unique_integer([:positive])}"
    path = "/repository/#{@encoded_workdir}/sessions/#{session_id}"
    {:ok, view, _html} = live_loaded(conn, path)
    {:ok, {agent, _policy}} = Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)

    task =
      Task.async(fn ->
        Sigma.Agent.ask_user_question(
          agent,
          %{
            question: "Which setup path should I use?",
            options: [
              %{label: "Project", value: "project", description: "Repository instructions"},
              %{label: "User", value: "user", description: nil}
            ],
            allow_freeform: true,
            placeholder: "Type another answer"
          },
          timeout: 1_000
        )
      end)

    Process.sleep(20)
    html = render(view)
    assert html =~ "Which setup path should I use?"
    assert html =~ "Project"
    assert html =~ "Type another answer"
    assert html =~ ~s(id="ask-user-question-option-)

    action_buttons =
      html
      |> Floki.parse_document!()
      |> Floki.find(~s(#ask-user-questions button.btn))

    assert [cancel_button, submit_button] = action_buttons
    assert has_attr?(cancel_button, "id") and has_attr?(submit_button, "id")
    assert has_attr?(cancel_button, "phx-click")
    assert Floki.attribute(submit_button, "type") == ["submit"]

    view
    |> form("#ask-user-questions form", %{
      "selected_answer" => "project",
      "answer" => ""
    })
    |> render_submit()

    assert {:ok, "project"} = Task.await(task)
    refute render(view) =~ "Which setup path should I use?"
  end

  @tag :tmp_dir
  test "guarded permission resolves exactly one LiveView approval for allow and deny", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    write_selectable_provider_configs()

    assert {:ok, _permissions} =
             ConfigManager.update_permissions(%{
               "default" => "allow",
               "rules" => %{"permission_probe" => "ask"}
             })

    with_mock_provider(PermissionToolProvider, fn ->
      allow_target = Path.join(tmp_dir, "allowed")
      Application.put_env(:sigma_web, :permission_test_path, allow_target)
      on_exit(fn -> Application.delete_env(:sigma_web, :permission_test_path) end)

      allow_session_id = unique_session_id("permission-allow")
      start_permission_session(allow_session_id)
      {:ok, allow_view, _html} = live_loaded(conn, session_path(allow_session_id))
      render_submit(allow_view, "send_prompt", %{"value" => "run", "images" => []})

      assert_permission_question(allow_view)

      allow_view
      |> form("#ask-user-questions form", %{
        "selected_answer" => "allow_once"
      })
      |> render_submit()

      assert_eventually(fn -> File.read(allow_target) == {:ok, "permitted"} end)
      refute render(allow_view) =~ "Allow permission_probe for this tool call?"

      deny_target = Path.join(tmp_dir, "denied")
      Application.put_env(:sigma_web, :permission_test_path, deny_target)
      deny_session_id = unique_session_id("permission-deny")
      start_permission_session(deny_session_id)
      {:ok, deny_view, _html} = live_loaded(conn, session_path(deny_session_id))
      render_submit(deny_view, "send_prompt", %{"value" => "run", "images" => []})

      assert_permission_question(deny_view)

      deny_view
      |> form("#ask-user-questions form", %{
        "selected_answer" => "deny_once"
      })
      |> render_submit()

      Process.sleep(50)
      refute File.exists?(deny_target)
      refute render(deny_view) =~ "Allow permission_probe for this tool call?"
    end)
  end

  test "reopens a pending AskUserQuestion after refresh", %{conn: conn} do
    session_id = "ask_refresh_#{System.unique_integer([:positive])}"
    path = "/repository/#{@encoded_workdir}/sessions/#{session_id}"
    {:ok, _view, _html} = live_loaded(conn, path)
    {:ok, {agent, _policy}} = Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)

    task =
      Task.async(fn ->
        Sigma.Agent.ask_user_question(
          agent,
          %{
            question: "Which mode should I use?",
            options: ["Fast", "Accurate"],
            allow_freeform: true
          },
          timeout: 5_000
        )
      end)

    Process.sleep(20)
    {:ok, refreshed_view, refreshed_html} = live_loaded(conn, path)

    assert refreshed_html =~ "Which mode should I use?"
    assert refreshed_html =~ "Fast"
    assert refreshed_html =~ "Accurate"

    refreshed_view
    |> form("#ask-user-questions form", %{
      "selected_answer" => "Fast",
      "answer" => ""
    })
    |> render_submit()

    assert {:ok, "Fast"} = Task.await(task)
    refute render(refreshed_view) =~ "Which mode should I use?"
  end

  test "renders placeholder examples as selectable answers before freeform input", %{conn: conn} do
    {:ok, view, _html} = live_loaded(conn, session_path(unique_session_id("examples")))

    send(
      view.pid,
      {:ask_user_question, "ask_examples",
       %{
         question: "How should the faster proxy be selected?",
         options: [],
         allow_freeform: true,
         placeholder: "e.g., geo-based, latency-based, load-balanced"
       }}
    )

    html = render(view)
    assert html =~ ~s(id="ask-user-question-option-ask_examples-1")
    assert html =~ ~s(id="ask-user-question-custom-ask_examples")
    assert html =~ ~s(id="ask-user-question-input-ask_examples")

    assert :binary.match(html, ~s(id="ask-user-question-option-ask_examples-1")) <
             :binary.match(html, ~s(id="ask-user-question-input-ask_examples"))

    assert html =~ "geo-based"
    assert html =~ "latency-based"
    assert html =~ "load-balanced"
    refute html =~ "e.g., geo-based, latency-based, load-balanced"
  end

  defp assert_session_sidebar_order(html) do
    assert :binary.match(html, "session-sidebar-settings") <
             :binary.match(html, "session-sidebar-skills")

    assert :binary.match(html, "session-sidebar-skills") <
             :binary.match(html, "session-sidebar-new-session")

    assert :binary.match(html, "session-sidebar-new-session") <
             :binary.match(html, "session-sidebar-session-list")
  end

  defp unique_session_id(prefix) do
    "#{prefix}_#{System.unique_integer([:positive, :monotonic])}"
  end

  defp unique_workdir(prefix) do
    Path.join(System.tmp_dir!(), "#{prefix}-#{System.unique_integer([:positive, :monotonic])}")
  end

  defp with_fork_id_generator(ids, fun) do
    previous = Application.get_env(:sigma_web, :session_live_fork_id_generator)
    {:ok, agent} = Agent.start_link(fn -> ids end)

    Application.put_env(:sigma_web, :session_live_fork_id_generator, fn ->
      Agent.get_and_update(agent, fn
        [id | rest] -> {id, rest}
        [] -> {"fork_exhausted", []}
      end)
    end)

    try do
      fun.()
    after
      Agent.stop(agent)

      if previous do
        Application.put_env(:sigma_web, :session_live_fork_id_generator, previous)
      else
        Application.delete_env(:sigma_web, :session_live_fork_id_generator)
      end
    end
  end

  defp register_repo!(workdir, name) do
    File.mkdir_p!(workdir)
    {:ok, _repo} = RepoManager.add_repo(workdir, name: name)
  end

  defp session_path(session_id) do
    session_path(@workdir, session_id)
  end

  defp session_path(workdir, session_id) do
    encoded_workdir = ConfigManager.repository_key(workdir)
    "/repository/#{encoded_workdir}/sessions/#{URI.encode(session_id, &URI.char_unreserved?/1)}"
  end

  defp chat_config(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("#messages")
    |> Floki.attribute("data-chat")
    |> hd()
    |> Formata.JSON.decode!()
  end

  defp chat_snapshot(view) do
    %{proxy: {ref, _topic, _}} = view
    drain_chat_snapshots(ref)

    [conversation_id] =
      render(view)
      |> Floki.parse_document!()
      |> Floki.find("#messages")
      |> Floki.attribute("data-chat")

    conversation_id = Formata.JSON.decode!(conversation_id)["conversationId"]
    render_hook(view, "chat.sync", %{"id" => "messages", "conversation_id" => conversation_id})
    assert_push_event(view, "chat:event", %{type: "chat.snapshot"} = snapshot)
    snapshot
  end

  defp composer_model(view) do
    view
    |> chat_snapshot()
    |> Map.fetch!(:metadata)
    |> Map.fetch!(:settings)
    |> Enum.find(&(&1.id == "model"))
  end

  defp request_composer_setting(view, setting_id, value) do
    snapshot = chat_snapshot(view)

    render_hook(view, "chat.setting", %{
      "id" => "messages",
      "conversation_id" => snapshot.conversation_id,
      "settingId" => setting_id,
      "value" => value,
      "expectedRevision" => snapshot.metadata.settings_revision
    })
  end

  defp drain_chat_snapshots(ref) do
    receive do
      {^ref, {:push_event, "chat:event", %{type: "chat.snapshot"}}} -> drain_chat_snapshots(ref)
    after
      0 -> :ok
    end
  end

  defp chat_action(view, id, action) do
    render_hook(view, "chat.action", %{
      "id" => "messages",
      "conversation_id" => chat_snapshot(view).conversation_id,
      "message_id" => id,
      "action" => action
    })
  end

  defp chat_has_action?(view, id, action) do
    case Enum.find(chat_snapshot(view).messages, &(id in &1.messageIds)) do
      nil -> false
      message -> Enum.any?(message.actions, &(&1.id == action))
    end
  end

  defp chat_footer_html(view, id \\ nil) do
    chat_snapshot(view).messages
    |> Enum.filter(&(is_nil(id) or id in &1.messageIds))
    |> Enum.map_join(& &1.metadata.footerHtml)
  end

  defp render_session(assigns) do
    assigns
    |> Map.put(:__changed__, %{})
    |> Sigma.Web.SessionLive.render()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp recovery_socket(overrides) do
    assigns =
      session_render_assigns(
        [
          __changed__: %{},
          flash: %{},
          display_messages: %{},
          chat_order: [],
          chat_sequences: %{},
          chat_pending: MapSet.new(),
          chat_flush_timer: nil,
          session_metrics:
            Sigma.Session.Metrics.snapshot(Sigma.Session.Metrics.new("render_session")),
          subagents_recovery_error: nil
        ] ++ overrides
      )

    %Phoenix.LiveView.Socket{assigns: assigns, private: %{live_temp: %{}}}
  end

  defp recovery_chat_snapshot(socket) do
    {:reply, %{status: "ok"}, socket} =
      Sigma.Web.SessionLive.handle_event(
        "chat.sync",
        %{"id" => "messages", "conversation_id" => socket.assigns.session_id},
        socket
      )

    [["chat:event", snapshot] | _] = socket.private.live_temp.push_events
    snapshot
  end

  defp assert_runtime_context(view, session_id) do
    {:ok, {agent, _policy}} =
      Sigma.Web.SessionManager.get_agent(session_id, repo_path: @workdir)

    estimate = Sigma.Agent.status(agent).context_snapshot.next_request_estimated_input_tokens
    assert is_integer(estimate)

    assert has_element?(
             view,
             "#session-context-details",
             "Next request estimate:"
           )

    if estimate >= 1_000 do
      exact =
        estimate |> Integer.to_string() |> then(&Regex.replace(~r/\B(?=(\d{3})+(?!\d))/, &1, ","))

      assert has_element?(view, "#session-context-details span[title='#{exact} tokens']")
    else
      assert has_element?(
               view,
               "#session-context-details",
               "Next request estimate: #{estimate} tokens"
             )
    end

    assert has_element?(view, "#session-context-details", "Context window: 256K tokens")
    assert has_element?(view, "#session-context-details progress")
    assert has_element?(view, "#session-context-details [data-compaction-marker]")

    estimate
  end

  defp session_render_assigns(overrides) do
    Map.merge(
      %{
        active_provider_id: nil,
        chat_initial: %{
          messages: [],
          metadata: %{},
          runtime: %{active: false},
          admission: %{canSubmit: false}
        },
        context_diagnostics: [],
        context_trace: [],
        context_token_count: 0,
        context_window: nil,
        context_limit: 256_000,
        context_policy: %{context_limit: 256_000},
        current_model: nil,
        current_model_value: nil,
        diff_drawer_open: false,
        diff_mode: "workspace",
        diff_scope: "all",
        diff_summary: nil,
        diff_summary_loading: false,
        diff_selected_file: nil,
        diff_patch: nil,
        diff_patch_loading: false,
        diff_request_seq: 0,
        turn_diffs: [],
        selected_turn_diff_id: nil,
        review_drawer_open: false,
        reviews: [],
        selected_review_id: nil,
        review_branches: [],
        review_form: %{
          "target_type" => "uncommitted",
          "branch" => "main",
          "sha" => "HEAD",
          "custom_scope" => "uncommitted",
          "instructions" => ""
        },
        status_drawer_open: false,
        status_plugin_count: 0,
        worktree_lifecycle: nil,
        ps_drawer_open: false,
        model_picker_open: false,
        effort_picker_open: false,
        effort_setting: nil,
        effective_cwd: @workdir,
        encoded_repository: @encoded_workdir,
        log_entries: [],
        log_filter: nil,
        log_search: "",
        mcp_server_ids: [],
        memory_mode: "inherit",
        model_options: [],
        model_unavailable: false,
        plugin_slash_skills: [],
        native_plan: nil,
        branch_summaries: [],
        pending_mcp_elicitations: [],
        pending_compaction: false,
        pending_fork: nil,
        pending_retry: nil,
        pending_edit: nil,
        subagents: Sigma.Session.Subagents.snapshot(Sigma.Session.Subagents.new()),
        subagents_available: false,
        subagent_filter: "all",
        pending_user_questions: [],
        async_interactions: %{items: [], leaf_id: nil},
        parent_session_id: nil,
        runtime_status: :idle,
        provider_retry: nil,
        session_id: "render_session",
        session_load: Phoenix.LiveView.AsyncResult.loading(),
        session_ready: true,
        sessions: [],
        show_logs: false,
        show_observability: false,
        terminal_attachments: %{},
        terminal_capability: %{status: :available, reason: nil, details: %{}},
        terminal_catalog: %{
          status: :available,
          entries: [],
          retained_count: 0,
          state_counts: %{},
          revision: 0,
          selected_id: nil
        },
        terminal_panel_open: false,
        terminal_pending_creators: MapSet.new(),
        terminal_selected_id: nil,
        terminal_session:
          Sigma.Agent.Terminals.Identity.session(@workdir, "render_session", "test"),
        storage_path: session_storage_path("render_session"),
        streaming_message_id: nil,
        last_assistant_message_id: nil,
        streams: %{messages: []},
        turn_last_message_ids: %{},
        tool_results: %{},
        turn_in_flight: false,
        workdir: @workdir
      },
      Map.new(overrides)
    )
  end

  defp live_loaded(conn, path) do
    {:ok, view, _html} = live(conn, path)
    {:ok, view, render_async(view, 3_000)}
  end

  defp session_topic(workdir, session_id) do
    repo_key = ConfigManager.repository_key(workdir)
    "session:#{repo_key}:#{session_id}"
  end

  defp assert_permission_question(view) do
    assert_eventually(fn -> render(view) =~ "Allow permission_probe for this tool call?" end)
    html = render(view)
    assert html =~ "Allow once"
    assert html =~ "Deny once"
    assert [_one_form] = html |> Floki.parse_document!() |> Floki.find("#ask-user-questions form")
  end

  defp start_permission_session(session_id) do
    {:ok, _} =
      Sigma.Agent.Runtime.get_session(@workdir, session_id,
        model: %{id: "smart", provider: "openai", api: "openai"},
        provider: PermissionToolProvider,
        tools: [Sigma.Web.PermissionProbe],
        permission_config: ConfigManager.get_permissions(),
        transcript_path: session_storage_path(session_id),
        cwd: @workdir
      )
  end

  defp assert_eventually(fun),
    do: assert_eventually(fun, System.monotonic_time(:millisecond) + 2_000)

  defp assert_eventually(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("condition was not met before timeout")
      end

      Process.sleep(20)
      assert_eventually(fun, deadline)
    end
  end

  defp refute_eventually(fun),
    do: refute_eventually(fun, System.monotonic_time(:millisecond) + 300)

  defp refute_eventually(fun, deadline) do
    if fun.() do
      flunk("condition unexpectedly became true")
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(20)
        refute_eventually(fun, deadline)
      end
    end
  end

  defp stop_repository_supervisors(repo) do
    repo = Sigma.Agent.Runtime.normalize_repo_path(repo)

    for {_id, pid, _type, [Sigma.Agent.RepositorySupervisor]} <-
          DynamicSupervisor.which_children(Sigma.Agent.DynamicSupervisor),
        Process.alive?(pid),
        repo_supervisor_for?(pid, repo) do
      ref = Process.monitor(pid)
      DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        500 -> :ok
      end
    end
  end

  defp repo_supervisor_for?(supervisor, repo) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.find_value(false, fn
      {Sigma.Agent.RepositoryProcess, pid, :worker, [Sigma.Agent.RepositoryProcess]}
      when is_pid(pid) ->
        %{repo_path: repo_path} = Sigma.Agent.RepositoryProcess.status(pid)
        repo_path == repo

      _ ->
        false
    end)
  end

  defp has_attr?({_tag, attrs, _children}, name) do
    Enum.any?(attrs, fn
      {^name, _value} -> true
      _ -> false
    end)
  end

  defp with_agent_config(tmp_dir, fun) do
    previous_agent_dir = Application.get_env(:sigma_session, :agent_dir)
    previous_provider_config = Application.get_env(:sigma_web, :test_provider_config)

    Application.put_env(:sigma_session, :agent_dir, Path.join(tmp_dir, "agent"))
    Application.delete_env(:sigma_web, :test_provider_config)

    try do
      {:ok, _repo} = RepoManager.add_repo(@workdir, name: "Repo")
      fun.()
    after
      if previous_agent_dir do
        Application.put_env(:sigma_session, :agent_dir, previous_agent_dir)
      else
        Application.delete_env(:sigma_session, :agent_dir)
      end

      if previous_provider_config do
        Application.put_env(:sigma_web, :test_provider_config, previous_provider_config)
      else
        Application.delete_env(:sigma_web, :test_provider_config)
      end
    end
  end

  defp with_mock_provider(provider_module, fun) do
    previous = Application.get_env(:sigma_web, :mock_provider_module)
    Application.put_env(:sigma_web, :mock_provider_module, provider_module)

    try do
      fun.()
    after
      if previous do
        Application.put_env(:sigma_web, :mock_provider_module, previous)
      else
        Application.delete_env(:sigma_web, :mock_provider_module)
      end
    end
  end

  defp with_capture_provider_pid(pid, fun) do
    previous = Application.get_env(:sigma_web, :capture_provider_pid)
    Application.put_env(:sigma_web, :capture_provider_pid, pid)

    try do
      fun.()
    after
      if previous do
        Application.put_env(:sigma_web, :capture_provider_pid, previous)
      else
        Application.delete_env(:sigma_web, :capture_provider_pid)
      end
    end
  end

  defp write_selectable_provider_configs do
    agent_dir = Sigma.Session.ConfigManager.agent_dir()
    File.mkdir_p!(agent_dir)

    File.write!(
      Path.join(agent_dir, "settings.json"),
      Formata.JSON.encode!(%{"defaultProvider" => "openai", "defaultModel" => "smart"})
    )

    File.write!(
      Path.join(agent_dir, "auth.json"),
      Formata.JSON.encode!(%{
        "minimax-cred" => %{"type" => "api_key", "key" => "secret-key", "name" => "MiniMax"}
      })
    )

    File.write!(
      Path.join(agent_dir, "models.json"),
      Formata.JSON.encode!(%{
        "providers" => %{
          "openai" => %{
            "name" => "openai",
            "api" => "mock",
            "models" => [%{"id" => "smart"}]
          },
          "minimax" => %{
            "name" => "MiniMax",
            "api" => "mock",
            "credential_id" => "minimax-cred",
            "authType" => "x-api-key",
            "models" => [%{"id" => "MiniMax-M3"}]
          }
        }
      })
    )
  end

  defp write_provider_configs(default_provider_id, default_model, providers) do
    agent_dir = Sigma.Session.ConfigManager.agent_dir()
    File.mkdir_p!(agent_dir)

    File.write!(
      Path.join(agent_dir, "settings.json"),
      Formata.JSON.encode!(%{
        "defaultProvider" => default_provider_id,
        "defaultModel" => default_model
      })
    )

    File.write!(
      Path.join(agent_dir, "models.json"),
      Formata.JSON.encode!(%{
        "providers" =>
          Enum.into(providers, %{}, fn {provider_id, models} ->
            {provider_id,
             %{
               "name" => provider_id,
               "api" => "mock",
               "models" => Enum.map(models, &test_model_config/1)
             }}
          end)
      })
    )
  end

  defp test_model_config(model) when is_map(model), do: model
  defp test_model_config(model), do: %{"id" => model}

  defp assistant_usage_message(id, input_tokens) do
    %Sigma.Agent.Message{
      id: "msg_context_#{id}",
      role: :assistant,
      content: [%{type: :text, text: "done"}],
      timestamp: 1_779_379_527_686,
      usage: %{
        input: input_tokens,
        output: 0,
        cache_read: 0,
        cache_write: 0,
        total_tokens: input_tokens,
        cost: %{input: 0.0, output: 0.0, cache_read: 0.0, cache_write: 0.0, total: 0.0}
      }
    }
  end

  defp preload_compactable_history(session_id) do
    storage_path = session_storage_path(session_id)
    File.mkdir_p!(Path.dirname(storage_path))

    :ok = Sigma.Session.Log.persist_event(storage_path, {:agent_start, @workdir})

    Enum.each(1..11, fn i ->
      :ok =
        Sigma.Session.Log.persist_event(
          storage_path,
          {:message_end, Message.user("u#{i}", "msg #{i}")}
        )

      :ok = Sigma.Session.Log.persist_event(storage_path, {:message_end, assistant_message(i)})
    end)

    storage_path
  end

  defp session_storage_path(session_id) do
    @workdir
    |> Sigma.Session.ConfigManager.sessions_dir()
    |> Path.join("#{session_id}.jsonl")
  end

  defp assistant_message(i) do
    %Message{
      id: "a#{i}",
      role: :assistant,
      content: [%{type: :text, text: "r#{i}"}],
      timestamp: i
    }
  end

  defp terminal_ids(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("[role=tab][data-terminal-id]")
    |> Floki.attribute("data-terminal-id")
  end

  defp selected_terminal_id(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find(~s([role=tab][aria-selected="true"]))
    |> Floki.attribute("data-terminal-id")
    |> List.first()
  end

  defp terminal_fence(html, terminal_id) do
    document = Floki.parse_document!(html)
    [root] = Floki.find(document, "#session-terminal-panel")
    [panel] = Floki.find(document, ~s([role=tabpanel][data-terminal-id="#{terminal_id}"]))

    %{
      "repository_id" => attr(root, "data-terminal-repository"),
      "session_id" => attr(root, "data-terminal-session"),
      "incarnation_id" => attr(root, "data-terminal-incarnation"),
      "terminal_id" => terminal_id,
      "generation" => attr(panel, "data-terminal-generation"),
      "catalog_revision" => attr(root, "data-terminal-catalog-revision"),
      "attachment_id" => attr(panel, "data-terminal-attachment"),
      "control_epoch" => attr(panel, "data-terminal-control-epoch"),
      "recovery_id" => attr(panel, "data-terminal-recovery")
    }
  end

  defp attr(node, name), do: node |> Floki.attribute(name) |> List.first()
end
