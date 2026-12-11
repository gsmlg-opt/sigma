defmodule Sigma.Agent.CodeReviewTest do
  use ExUnit.Case, async: false

  alias Sigma.Agent
  alias Sigma.Agent.CodeReview
  alias Sigma.Agent.CodeReview.Store
  alias Sigma.Coding.GitWorkspace

  defmodule ReviewTestProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      test_pid = Application.get_env(:sigma_agent, :review_test_pid)
      handler = Application.get_env(:sigma_agent, :review_test_handler)
      if test_pid, do: send(test_pid, {:provider_request, self(), params})

      if is_function(handler, 1) do
        handler.(params)
      else
        default_json_response(%{
          "overall_correctness" => "patch is correct",
          "overall_explanation" => "No issues found.",
          "overall_confidence_score" => 0.95,
          "findings" => []
        })
      end
    end

    def default_json_response(map) do
      text = Formata.JSON.encode!(map)

      msg = %{
        role: :assistant,
        content: [%{type: :text, text: text}],
        model: "review-model",
        provider: "review-provider",
        api: "mock-api",
        usage: %{
          input: 10,
          output: 10,
          cache_read: 0,
          cache_write: 0,
          total_tokens: 20,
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
    base = Path.join(String.trim(tmp), "sigma-code-review-#{System.unique_integer([:positive])}")
    repo = Path.join(base, "repo")
    transcript = Path.join(base, "parent.jsonl")
    File.mkdir_p!(repo)
    File.write!(transcript, "")

    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.email", "rev@sigma.local"])
    git!(repo, ["config", "user.name", "Review Test"])
    File.write!(Path.join(repo, "AGENTS.md"), "Project rule: never swallow errors.\n")
    File.write!(Path.join(repo, "app.ex"), "defmodule App do\n  def ok, do: :ok\nend\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "base"])

    prev_pid = Application.get_env(:sigma_agent, :review_test_pid)
    prev_handler = Application.get_env(:sigma_agent, :review_test_handler)
    Application.put_env(:sigma_agent, :review_test_pid, self())

    on_exit(fn ->
      restore_env(:sigma_agent, :review_test_pid, prev_pid)
      restore_env(:sigma_agent, :review_test_handler, prev_handler)
      File.rm_rf!(base)
    end)

    %{base: base, repo: repo, transcript: transcript}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp await_terminal(review_id, timeout \\ 5_000) do
    receive do
      {:review_update, %{"review_id" => ^review_id, "status" => status} = rec}
      when status != "running" ->
        rec
    after
      timeout -> flunk("Timed out waiting for review #{review_id} terminal update")
    end
  end

  test "reviews diverged branch via merge-base, isolates context from parent chatter, and verifies read-only",
       %{repo: repo, transcript: transcript} do
    # Diverge feature branch from main, then advance main separately
    git!(repo, ["checkout", "-b", "feat/work"])
    File.write!(Path.join(repo, "feature.ex"), "defmodule Feat do\n  def bug, do: 1 / 0\nend\n")
    git!(repo, ["add", "feature.ex"])
    git!(repo, ["commit", "-m", "add feature"])

    git!(repo, ["checkout", "main"])
    File.write!(Path.join(repo, "main_unrelated.ex"), "defmodule MainOnly do end\n")
    git!(repo, ["add", "main_unrelated.ex"])
    git!(repo, ["commit", "-m", "advance main"])

    git!(repo, ["checkout", "feat/work"])

    Application.put_env(:sigma_agent, :review_test_handler, fn _params ->
      ReviewTestProvider.default_json_response(%{
        "overall_correctness" => "patch is incorrect",
        "overall_explanation" => "Division by zero introduced in feature.ex.",
        "overall_confidence_score" => 0.92,
        "findings" => [
          %{
            "title" => "Minor doc note",
            "body" => "Missing moduledoc",
            "priority" => 3,
            "code_location" => %{
              "file_path" => "feature.ex",
              "line_range" => %{"start" => 1, "end" => 1}
            }
          },
          %{
            "title" => "Division by zero",
            "body" => "1 / 0 raises ArithmeticError at runtime.",
            "priority" => 0,
            "code_location" => %{
              "file_path" => "feature.ex",
              "line_range" => %{"start" => 2, "end" => 2}
            }
          }
        ]
      })
    end)

    parent = self()
    {:ok, before_snap} = GitWorkspace.mutation_snapshot(repo)

    assert {:ok, initial} =
             CodeReview.start(
               parent_session_id: "parent-1",
               transcript_path: transcript,
               cwd: repo,
               target: %{"type" => "base_branch", "branch" => "main"},
               provider: ReviewTestProvider,
               model: %{id: "review-model", api: "mock", provider: "mock"},
               provider_options: [],
               agents_context: ["Project rule: never swallow errors."],
               on_update: &send(parent, {:review_update, &1})
             )

    assert initial["parent_session_id"] == "parent-1"
    assert is_binary(initial["execution_id"])
    assert initial["target"]["type"] == "base_branch"
    assert is_binary(initial["target"]["merge_base_sha"])

    assert_receive {:provider_request, _pid, req_params}, 5_000

    # Isolated context: only the 1 review user message, includes AGENTS.md + feature.ex, NOT main_unrelated.ex
    assert length(req_params.context.messages) == 1
    user_text = inspect(hd(req_params.context.messages).content)
    assert user_text =~ "never swallow errors"
    assert user_text =~ "feature.ex"
    refute user_text =~ "main_unrelated.ex"
    # Tool profile excludes apply_patch
    tool_names = Enum.map(req_params.context.tools || [], & &1.name)
    refute "apply_patch" in tool_names

    final = await_terminal(initial["review_id"])
    assert final["status"] == "completed"
    assert final["verdict"] == "findings"
    assert final["workspace_mutated"] == false
    assert final["overall_explanation"] =~ "Division by zero"
    # Findings sorted by priority (P0 before P3)
    assert [
             %{
               "priority" => 0,
               "title" => "Division by zero",
               "file" => "feature.ex",
               "line_start" => 2,
               "line_end" => 2
             },
             %{
               "priority" => 3,
               "title" => "Minor doc note",
               "file" => "feature.ex",
               "line_start" => 1,
               "line_end" => 1
             }
           ] = final["findings"]

    # Workspace untouched
    assert {:ok, ^before_snap} = GitWorkspace.mutation_snapshot(repo)

    # Workspace changes later -> saved review still records original reviewed snapshot_id
    File.write!(Path.join(repo, "later.txt"), "changed later\n")
    [saved] = CodeReview.list(transcript)
    assert saved["review_id"] == initial["review_id"]
    assert saved["snapshot"]["snapshot_id"] == initial["snapshot"]["snapshot_id"]
    assert saved["status"] == "completed"
  end

  test "detects defect in untracked new file, zero findings, partial input, commit SHA, and custom instructions",
       %{repo: repo, transcript: transcript} do
    parent = self()

    # 1. Untracked new file with defect
    File.write!(
      Path.join(repo, "brand_new.ex"),
      "defmodule NewBug do\n  def crash, do: raise \"boom\"\nend\n"
    )

    Application.put_env(:sigma_agent, :review_test_handler, fn params ->
      prompt_str = inspect(params.context.messages)
      assert prompt_str =~ "brand_new.ex"
      assert prompt_str =~ "raise \\\"boom\\\""

      ReviewTestProvider.default_json_response(%{
        "overall_correctness" => "patch is incorrect",
        "overall_explanation" => "Untracked file raises unconditionally.",
        "findings" => [
          %{
            "title" => "Unconditional raise",
            "body" => "crash/0 always raises.",
            "priority" => 1,
            "code_location" => %{
              "file_path" => "brand_new.ex",
              "line_range" => %{"start" => 2, "end" => 2}
            }
          }
        ]
      })
    end)

    {:ok, r1} =
      CodeReview.start(
        parent_session_id: "parent-2",
        transcript_path: transcript,
        cwd: repo,
        target: %{"type" => "uncommitted"},
        provider: ReviewTestProvider,
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider_options: [],
        on_update: &send(parent, {:review_update, &1})
      )

    f1 = await_terminal(r1["review_id"])
    assert f1["status"] == "completed"
    assert f1["verdict"] == "findings"
    assert [%{"file" => "brand_new.ex", "priority" => 1}] = f1["findings"]

    # 2. Partial input (truncated untracked file -> status == "partial_input")
    File.write!(Path.join(repo, "huge_untracked.txt"), String.duplicate("abcdefghij\n", 4000))

    Application.put_env(:sigma_agent, :review_test_handler, fn _ ->
      ReviewTestProvider.default_json_response(%{
        "overall_correctness" => "patch is correct",
        "overall_explanation" => "Reviewed available portion.",
        "findings" => []
      })
    end)

    {:ok, r_partial} =
      CodeReview.start(
        parent_session_id: "parent-2",
        transcript_path: transcript,
        cwd: repo,
        target: %{"type" => "uncommitted"},
        review_input_opts: [max_bytes: 1_024],
        provider: ReviewTestProvider,
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider_options: [],
        on_update: &send(parent, {:review_update, &1})
      )

    f_partial = await_terminal(r_partial["review_id"])
    assert f_partial["status"] == "partial_input"
    assert f_partial["snapshot"]["input_complete"] == false
    assert f_partial["snapshot"]["omitted_reasons"] != []

    # Clean up untracked files for commit & custom + zero-findings checks
    File.rm!(Path.join(repo, "brand_new.ex"))
    File.rm!(Path.join(repo, "huge_untracked.txt"))

    # 3. Specific commit resolved to full SHA + zero findings
    head_sha = String.trim(git!(repo, ["rev-parse", "HEAD"]))

    {:ok, r_commit} =
      CodeReview.start(
        parent_session_id: "parent-2",
        transcript_path: transcript,
        cwd: repo,
        target: %{"type" => "commit", "sha" => "HEAD"},
        provider: ReviewTestProvider,
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider_options: [],
        on_update: &send(parent, {:review_update, &1})
      )

    f_commit = await_terminal(r_commit["review_id"])
    assert f_commit["status"] == "completed"
    assert f_commit["verdict"] == "clean"
    assert f_commit["findings"] == []
    assert f_commit["target"]["resolved_sha"] == head_sha

    # 4. Custom instructions preserve user focus and chosen scope
    {:ok, r_custom} =
      CodeReview.start(
        parent_session_id: "parent-2",
        transcript_path: transcript,
        cwd: repo,
        target: %{
          "type" => "custom",
          "instructions" => "Check concurrency and OTP supervision only",
          "scope" => %{"type" => "commit", "sha" => "HEAD"}
        },
        provider: ReviewTestProvider,
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider_options: [],
        on_update: &send(parent, {:review_update, &1})
      )

    f_custom = await_terminal(r_custom["review_id"])
    assert f_custom["target"]["type"] == "custom"
    assert f_custom["target"]["instructions"] == "Check concurrency and OTP supervision only"
    assert f_custom["target"]["scope"]["resolved_sha"] == head_sha
    assert f_custom["status"] == "completed"
  end

  test "supports mid-run cancel, failure, unknown orphan recovery, and concurrent parent session work",
       %{repo: repo, transcript: transcript} do
    parent = self()

    # Start a parent session agent to prove parent keeps working while review runs
    {:ok, parent_agent} =
      Agent.start_link(
        session_id: "parent-concurrent",
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider: ReviewTestProvider,
        options: [],
        tools: [],
        native_tools: false,
        native_plugins: nil,
        mcp_servers: %{},
        backplane_runtime_path: transcript <> ".parent_runtime",
        cwd: repo
      )

    on_exit(fn ->
      try do
        if Process.alive?(parent_agent), do: GenServer.stop(parent_agent, :normal)
      catch
        :exit, _ -> :ok
      end
    end)

    Application.put_env(:sigma_agent, :review_test_handler, fn params ->
      prompt_text = inspect(params.context.messages)

      if prompt_text =~ "Perform a standalone, read-only code review" do
        cancel_ref = Keyword.get(params.options, :cancellation_ref)
        send(parent, {:review_provider_blocked, self()})

        receive do
          {:cancel, ^cancel_ref} ->
            [{:provider_error, Sigma.Ai.ProviderError.from_reason(:cancelled)}]
        after
          5_000 ->
            ReviewTestProvider.default_json_response(%{
              "findings" => [],
              "overall_explanation" => "late"
            })
        end
      else
        ReviewTestProvider.default_json_response(%{"parent" => "ok", "findings" => []})
      end
    end)

    {:ok, rev} =
      CodeReview.start(
        parent_session_id: "parent-concurrent",
        transcript_path: transcript,
        cwd: repo,
        target: %{"type" => "uncommitted"},
        provider: ReviewTestProvider,
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider_options: [],
        on_update: &send(parent, {:review_update, &1})
      )

    assert_receive {:review_provider_blocked, _rev_pid}, 5_000
    assert CodeReview.running?(rev["review_id"])

    # Parent session continues working independently while review is blocked!
    :ok = Agent.subscribe(parent_agent)
    assert {:accepted, _} = Agent.prompt(parent_agent, "Parent keeps working")
    assert_receive {:turn_completed, _}, 5_000

    # Cancel running review
    assert :ok = CodeReview.cancel(rev["review_id"])
    cancelled = await_terminal(rev["review_id"])
    assert cancelled["status"] == "cancelled"

    # Provider error persists terminal "failed" status
    Application.put_env(:sigma_agent, :review_test_handler, fn _ ->
      [
        {:provider_error,
         Sigma.Ai.ProviderError.from_reason({:http_error, 500, "upstream failure"})}
      ]
    end)

    {:ok, rev_fail} =
      CodeReview.start(
        parent_session_id: "parent-concurrent",
        transcript_path: transcript,
        cwd: repo,
        target: %{"type" => "uncommitted"},
        provider: ReviewTestProvider,
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider_options: [],
        on_update: &send(parent, {:review_update, &1})
      )

    failed = await_terminal(rev_fail["review_id"])
    assert failed["status"] == "failed"
    assert is_binary(failed["error"])

    # Orphaned running record on disk (e.g. after crash/restart) reconciles as "unknown"
    orphan = %{
      "review_id" => "rev_orphan_123",
      "parent_session_id" => "parent-concurrent",
      "execution_id" => "run_orphan",
      "cwd" => repo,
      "target" => %{"type" => "uncommitted", "label" => "Uncommitted changes"},
      "snapshot" => %{"snapshot_id" => "main@abc"},
      "status" => "running",
      "findings" => []
    }

    assert :ok = Store.upsert(transcript, orphan)
    loaded = CodeReview.list(transcript)
    reconciled = Enum.find(loaded, &(&1["review_id"] == "rev_orphan_123"))
    assert reconciled["status"] == "unknown"
  end

  test "excludes shell tools, exercises read-only inspection tools, tolerates concurrent user edits, and protects symlink boundaries",
       %{base: base, repo: repo, transcript: transcript} do
    parent = self()

    # External file outside repo + untracked symlink + broken symlink + normal file
    outside = Path.join(base, "external_secret.txt")
    File.write!(outside, "OUTSIDE_REPO_SECRET_DO_NOT_LEAK\n")
    File.ln_s!(outside, Path.join(repo, "ext_link.txt"))
    File.ln_s!("/no/such/target", Path.join(repo, "dangling.txt"))
    File.write!(Path.join(repo, "added.ex"), "defmodule Added do\n  def val, do: 42\nend\n")

    step_counter = start_supervised!({Elixir.Agent, fn -> 0 end})

    Application.put_env(:sigma_agent, :review_test_handler, fn params ->
      step = Elixir.Agent.get_and_update(step_counter, fn n -> {n + 1, n + 1} end)

      if step == 1 do
        declared = Enum.map(params.context.tools || [], & &1.name)
        inspection = ~w(review_read_file review_list_files review_search_files review_git_inspect)
        assert inspection -- declared == []
        assert declared -- (inspection ++ ~w(clock::curr_time get_context_remaining)) == []

        # Verify model prompt does not contain external symlink target contents
        prompt_text = inspect(params.context.messages)
        refute prompt_text =~ "OUTSIDE_REPO_SECRET_DO_NOT_LEAK"
        assert prompt_text =~ "ext_link.txt"
        assert prompt_text =~ "dangling.txt"
        assert prompt_text =~ "defmodule Added"

        # Simulate user continuing to edit the workspace WHILE review is running
        File.write!(Path.join(repo, "user_edit_during_review.txt"), "user work in progress\n")

        # Exercise all 4 read-only inspection tools (including attempting to read the symlink!)
        calls = [
          %{
            type: :tool_call,
            id: "tc_read_regular",
            name: "review_read_file",
            arguments: %{"path" => "app.ex"}
          },
          %{
            type: :tool_call,
            id: "tc_read_symlink",
            name: "review_read_file",
            arguments: %{"path" => "ext_link.txt"}
          },
          %{
            type: :tool_call,
            id: "tc_list",
            name: "review_list_files",
            arguments: %{}
          },
          %{
            type: :tool_call,
            id: "tc_search",
            name: "review_search_files",
            arguments: %{"query" => "def ok"}
          },
          %{
            type: :tool_call,
            id: "tc_git",
            name: "review_git_inspect",
            arguments: %{"operation" => "log", "limit" => 5}
          }
        ]

        msg = %{
          role: :assistant,
          content: calls,
          model: "review-model",
          provider: "review-provider",
          api: "mock-api",
          usage: %{
            input: 10,
            output: 10,
            cache_read: 0,
            cache_write: 0,
            total_tokens: 20,
            cost: %{total: 0.0}
          },
          stop_reason: :tool_use,
          timestamp: System.system_time(:millisecond)
        }

        [{:start, %{msg | content: []}}, {:done, :tool_use, msg}]
      else
        results =
          for %{role: :tool_result} = message <- params.context.messages, into: %{} do
            refute message.is_error
            {message.tool_call_id, Enum.map_join(message.content, & &1.text)}
          end

        assert results["tc_read_regular"] =~ "defmodule App"
        assert results["tc_read_symlink"] =~ "Symlink ext_link.txt"
        refute results["tc_read_symlink"] =~ "OUTSIDE_REPO_SECRET_DO_NOT_LEAK"
        assert results["tc_list"] =~ "added.ex"
        assert results["tc_search"] =~ "app.ex:2"
        assert results["tc_git"] =~ " base"

        ReviewTestProvider.default_json_response(%{
          "overall_correctness" => "patch is correct",
          "overall_explanation" => "Verified with read-only tools; zero defects found.",
          "overall_confidence_score" => 0.98,
          "findings" => []
        })
      end
    end)

    assert {:ok, initial} =
             CodeReview.start(
               parent_session_id: "parent-ro",
               transcript_path: transcript,
               cwd: repo,
               target: %{"type" => "uncommitted"},
               provider: ReviewTestProvider,
               model: %{id: "review-model", api: "mock", provider: "mock"},
               provider_options: [],
               on_update: &send(parent, {:review_update, &1})
             )

    final = await_terminal(initial["review_id"])
    assert final["status"] == "completed"
    assert final["verdict"] == "clean"
    assert final["findings"] == []
    # Reviewer did not mutate workspace; user edit is tracked separately as workspace drift
    assert final["workspace_mutated"] == false
    assert final["workspace_changed_during_review"] == true
    assert File.read!(Path.join(repo, "user_edit_during_review.txt")) == "user work in progress\n"
  end

  test "concurrent reviews persist independently without clobbering and write failures never publish completion",
       %{repo: repo, transcript: transcript} do
    parent = self()

    Application.put_env(:sigma_agent, :review_test_handler, fn _params ->
      send(parent, {:review_ready, self()})

      receive do
        :finish_parallel_review -> :ok
      after
        5_000 -> flunk("Parallel review did not finish")
      end

      ReviewTestProvider.default_json_response(%{
        "overall_correctness" => "patch is correct",
        "overall_explanation" => "Parallel review clean.",
        "findings" => []
      })
    end)

    # Launch 4 parallel reviews against the same parent session
    started =
      for i <- 1..4 do
        {:ok, rec} =
          CodeReview.start(
            parent_session_id: "parent-parallel",
            transcript_path: transcript,
            cwd: repo,
            target: %{
              "type" => "custom",
              "instructions" => "Parallel focus #{i}",
              "scope" => %{"type" => "uncommitted"}
            },
            provider: ReviewTestProvider,
            model: %{id: "review-model", api: "mock", provider: "mock"},
            provider_options: [],
            on_update: &send(parent, {:review_update, &1})
          )

        rec["review_id"]
      end

    providers =
      for _id <- started do
        assert_receive {:review_ready, pid}, 5_000
        pid
      end

    Enum.each(providers, &send(&1, :finish_parallel_review))
    finals = Enum.map(started, &await_terminal/1)
    assert Enum.all?(finals, &(&1["status"] == "completed"))

    saved_ids = CodeReview.list(transcript) |> Enum.map(& &1["review_id"]) |> MapSet.new()
    assert MapSet.subset?(MapSet.new(started), saved_ids)

    # Simulate terminal write failure: block review file replacement by turning its path into a directory
    Application.put_env(:sigma_agent, :review_test_handler, fn _params ->
      send(parent, {:write_fail_provider_started, self()})

      receive do
        :proceed ->
          ReviewTestProvider.default_json_response(%{
            "overall_correctness" => "patch is correct",
            "overall_explanation" => "Should not publish when persistence fails.",
            "findings" => []
          })
      after
        5_000 ->
          ReviewTestProvider.default_json_response(%{"findings" => []})
      end
    end)

    {:ok, wf_rec} =
      CodeReview.start(
        parent_session_id: "parent-writefail",
        transcript_path: transcript,
        cwd: repo,
        target: %{"type" => "uncommitted"},
        provider: ReviewTestProvider,
        model: %{id: "review-model", api: "mock", provider: "mock"},
        provider_options: [],
        on_update: &send(parent, {:review_update, &1})
      )

    wf_id = wf_rec["review_id"]
    assert_receive {:write_fail_provider_started, provider_pid}, 5_000

    # Replace the target review file with a non-empty directory so File.rename fails with :eisdir
    review_file = Store.review_path(transcript, wf_id)
    File.rm!(review_file)
    File.mkdir_p!(Path.join(review_file, "blocker"))
    File.write!(Path.join([review_file, "blocker", "keep"]), "block")

    [{runner, _}] = Registry.lookup(Sigma.Agent.CodeReview.Registry, {:review, wf_id})
    ref = Process.monitor(runner)
    send(provider_pid, :proceed)
    assert_receive {:DOWN, ^ref, :process, ^runner, :normal}, 5_000

    # Terminal completion update MUST NOT be published when persistence fails
    refute_receive {:review_update, %{"review_id" => ^wf_id, "status" => "completed"}}, 0
    File.rm_rf!(review_file)
  end
end
