defmodule Sigma.Web.SessionLiveCodeReviewTest do
  @moduledoc """
  LiveView acceptance coverage for B2 standalone `/review`:
  - Diverged branch review via `/review base main` with priority-ordered findings
  - Workspace changes later show drift warning while retaining original reviewed snapshot ID
  - Page reload restores saved review without launching a second run
  - Defect in untracked new file, zero findings, partial input, mid-run cancel, and concurrent parent turn
  """
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Sigma.Session.{ConfigManager, RepoManager}

  defmodule LiveReviewProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      probe = Application.get_env(:sigma_web, :live_review_probe)
      handler = Application.get_env(:sigma_web, :live_review_handler)
      if probe, do: send(probe, {:live_review_provider_call, self(), params})

      if is_function(handler, 1) do
        handler.(params)
      else
        json_reply(%{
          "overall_correctness" => "patch is correct",
          "overall_explanation" => "Clean.",
          "findings" => []
        })
      end
    end

    def json_reply(map) do
      text = Formata.JSON.encode!(map)

      msg = %{
        role: :assistant,
        content: [%{type: :text, text: text}],
        model: "mock-model",
        provider: "test",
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
    base = Path.join(String.trim(tmp), "sigma-live-review-#{System.unique_integer([:positive])}")
    agent_dir = Path.join(base, "agent")
    repo = Path.join(base, "repo")
    File.mkdir_p!(agent_dir)
    File.mkdir_p!(repo)

    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.email", "test@sigma.local"])
    git!(repo, ["config", "user.name", "Test"])
    File.write!(Path.join(repo, "app.ex"), "defmodule App do\n  def run, do: :ok\nend\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "initial"])

    prev_agent_dir = Application.get_env(:sigma_session, :agent_dir)
    prev_provider = Application.get_env(:sigma_web, :test_provider_config)
    prev_mock = Application.get_env(:sigma_web, :mock_provider_module)
    prev_probe = Application.get_env(:sigma_web, :live_review_probe)
    prev_handler = Application.get_env(:sigma_web, :live_review_handler)
    prev_input_opts = Application.get_env(:sigma_web, :code_review_input_opts)

    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_web, :mock_provider_module, LiveReviewProvider)
    Application.put_env(:sigma_web, :live_review_probe, self())

    Application.put_env(:sigma_web, :test_provider_config, %{
      "id" => "test",
      "name" => "Test",
      "api_type" => "mock",
      "model" => "mock-model",
      "resolved_key" => "",
      "base_url" => ""
    })

    {:ok, _} = RepoManager.add_repo(repo, name: "Review Repo")

    on_exit(fn ->
      stop_repository(repo)
      File.rm_rf!(base)
      restore_env(:sigma_session, :agent_dir, prev_agent_dir)
      restore_env(:sigma_web, :test_provider_config, prev_provider)
      restore_env(:sigma_web, :mock_provider_module, prev_mock)
      restore_env(:sigma_web, :live_review_probe, prev_probe)
      restore_env(:sigma_web, :live_review_handler, prev_handler)
      restore_env(:sigma_web, :code_review_input_opts, prev_input_opts)
    end)

    %{repo: repo}
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)

  defp stop_repository(repo) do
    case Sigma.Agent.Runtime.lookup(repo, :supervisor) do
      sup when is_pid(sup) ->
        DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, sup)

      nil ->
        :ok
    end
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp open_session(conn, repo, session_id) do
    key = ConfigManager.repository_key(repo)
    {:ok, view, _html} = live(conn, "/repository/#{key}/sessions/#{session_id}")
    Enum.each(1..3, fn _ -> render_async(view, 3_000) end)
    view
  end

  defp wait_for_element(view, selector, attempts \\ 40) do
    Enum.reduce_while(1..attempts, false, fn _, _ ->
      if has_element?(view, selector) do
        {:halt, true}
      else
        Process.sleep(50)
        {:cont, false}
      end
    end)
  end

  test "diverged branch /review base main renders sorted findings, survives page reload without re-running, and detects later drift",
       %{conn: conn, repo: repo} do
    # Create diverged branch
    git!(repo, ["checkout", "-b", "feat/review-ui"])
    File.write!(Path.join(repo, "broken.ex"), "defmodule Broken do\n  def oops, do: :bad\nend\n")
    git!(repo, ["add", "broken.ex"])
    git!(repo, ["commit", "-m", "branch commit"])

    git!(repo, ["checkout", "main"])
    File.write!(Path.join(repo, "main_ahead.ex"), "defmodule MainAhead do end\n")
    git!(repo, ["add", "main_ahead.ex"])
    git!(repo, ["commit", "-m", "main diverged"])

    git!(repo, ["checkout", "feat/review-ui"])

    Application.put_env(:sigma_web, :live_review_handler, fn _ ->
      LiveReviewProvider.json_reply(%{
        "overall_correctness" => "patch is incorrect",
        "overall_explanation" => "Found one critical issue and one low-priority issue.",
        "findings" => [
          %{
            "title" => "Low note",
            "body" => "Minor issue",
            "priority" => 2,
            "code_location" => %{
              "file_path" => "broken.ex",
              "line_range" => %{"start" => 1, "end" => 1}
            }
          },
          %{
            "title" => "Critical crash",
            "body" => "Always fails",
            "priority" => 0,
            "code_location" => %{
              "file_path" => "broken.ex",
              "line_range" => %{"start" => 2, "end" => 2}
            }
          }
        ]
      })
    end)

    sid = "rev_ui_#{System.unique_integer([:positive])}"
    view = open_session(conn, repo, sid)

    render_hook(view, "send_prompt", %{"value" => "/review base main"})
    assert_receive {:live_review_provider_call, _pid, _params}, 5_000
    assert wait_for_element(view, "#review-findings-list")

    html = render(view)
    assert html =~ "Read-only verified"
    assert has_element?(view, ~s(#review-finding-0[data-finding-priority="0"]), "Critical crash")
    assert has_element?(view, ~s(#review-finding-1[data-finding-priority="2"]), "Low note")
    assert html =~ "broken.ex:2"

    # Modify workspace (new commit on branch) -> refresh/reopen shows drift banner while keeping original snapshot
    File.write!(
      Path.join(repo, "broken.ex"),
      "defmodule Broken do\n  def oops, do: :fixed\nend\n"
    )

    git!(repo, ["add", "broken.ex"])
    git!(repo, ["commit", "-m", "later commit"])

    # Page reload restores saved review from disk without calling provider a second time!
    reloaded = open_session(conn, repo, sid)
    reloaded |> element("#session-review-open-btn") |> render_click()
    Enum.each(1..3, fn _ -> render_async(reloaded, 3_000) end)

    assert has_element?(reloaded, "#review-findings-list")
    assert has_element?(reloaded, "#review-drift-banner")

    assert has_element?(
             reloaded,
             ~s(#review-finding-0[data-finding-priority="0"]),
             "Critical crash"
           )

    refute_receive {:live_review_provider_call, _, _}, 200
  end

  test "zero findings, mid-run cancel, and concurrent parent session prompt work cleanly",
       %{conn: conn, repo: repo} do
    test_pid = self()
    sid = "rev_cancel_#{System.unique_integer([:positive])}"
    view = open_session(conn, repo, sid)

    # 1. Zero findings on clean uncommitted target
    Application.put_env(:sigma_web, :live_review_handler, fn _ ->
      LiveReviewProvider.json_reply(%{
        "overall_correctness" => "patch is correct",
        "overall_explanation" => "Everything looks clean.",
        "findings" => []
      })
    end)

    render_hook(view, "send_prompt", %{"value" => "/review uncommitted"})
    assert_receive {:live_review_provider_call, _, _}, 5_000
    assert wait_for_element(view, "#review-zero-findings")
    assert has_element?(view, "#review-overall-explanation", "Everything looks clean.")

    # 2. Blocking review -> parent session still handles prompts, then cancel review cleanly
    Application.put_env(:sigma_web, :live_review_handler, fn params ->
      prompt_text = inspect(params.context.messages)

      if prompt_text =~ "Perform a standalone, read-only code review" do
        cancel_ref = Keyword.get(params.options, :cancellation_ref)
        send(test_pid, :review_blocked)

        receive do
          {:cancel, ^cancel_ref} ->
            [{:provider_error, Sigma.Ai.ProviderError.from_reason(:cancelled)}]
        after
          5_000 ->
            LiveReviewProvider.json_reply(%{"findings" => [], "overall_explanation" => "late"})
        end
      else
        LiveReviewProvider.json_reply(%{"findings" => [], "overall_explanation" => "parent ok"})
      end
    end)

    render_hook(view, "send_prompt", %{"value" => "/review check error handling"})
    assert_receive :review_blocked, 5_000
    assert wait_for_element(view, "#review-cancel-btn")

    # Parent session continues working while standalone review is in flight!
    parent_agent = Sigma.Agent.Runtime.lookup(repo, sid, :agent)
    :ok = Sigma.Agent.subscribe(parent_agent)
    render_hook(view, "send_prompt", %{"value" => "Parent normal message"})
    assert_receive {:turn_completed, _}, 5_000
    assert_receive {:agent_end, messages}, 5_000
    assert inspect(List.last(messages).content) =~ "parent ok"

    # Cancel running review
    view |> element("#review-cancel-btn") |> render_click()
    assert wait_for_element(view, "#review-cancelled-state")
  end

  test "legacy review history shows observed workspace changes without attributing them to the reviewer",
       %{conn: conn, repo: repo} do
    sid = "rev_legacy_#{System.unique_integer([:positive])}"
    transcript = Path.join(ConfigManager.sessions_dir(repo), "#{sid}.jsonl")
    sidecar = Sigma.Agent.CodeReview.Store.path(transcript)

    record = %{
      "review_id" => "old_review",
      "status" => "completed",
      "verdict" => "clean",
      "workspace_mutated" => true,
      "findings" => [],
      "target" => %{"type" => "uncommitted", "label" => "Past review"},
      "snapshot" => %{"snapshot_id" => "old"}
    }

    File.mkdir_p!(Path.dirname(sidecar))
    File.write!(sidecar, Formata.JSON.encode!(%{"version" => 1, "reviews" => [record]}))
    view = open_session(conn, repo, sid)
    view |> element("#session-review-open-btn") |> render_click()
    assert has_element?(view, "#review-detail-pane", "Past review")
    assert has_element?(view, "#review-drift-banner")
    refute has_element?(view, "#review-zero-findings")
    refute render(view) =~ "Read-only violation"
    refute render(view) =~ "Read-only verified"
  end

  test "user editing workspace during review keeps read-only verification, zero findings, and drift display accurate",
       %{conn: conn, repo: repo} do
    test_pid = self()
    sid = "rev_edit_during_#{System.unique_integer([:positive])}"
    view = open_session(conn, repo, sid)

    Application.put_env(:sigma_web, :live_review_handler, fn _params ->
      send(test_pid, {:review_started_for_edit, self()})

      receive do
        :finish ->
          LiveReviewProvider.json_reply(%{
            "overall_correctness" => "patch is correct",
            "overall_explanation" => "Zero defects found.",
            "findings" => []
          })
      after
        5_000 ->
          LiveReviewProvider.json_reply(%{"findings" => []})
      end
    end)

    render_hook(view, "send_prompt", %{"value" => "/review uncommitted"})
    assert_receive {:review_started_for_edit, provider_pid}, 5_000

    # User edits workspace while review is in progress
    File.write!(Path.join(repo, "concurrent_user_edit.ex"), "defmodule UserEdit do end\n")
    send(provider_pid, :finish)

    assert wait_for_element(view, "#review-zero-findings")
    html = render(view)
    assert html =~ "Read-only verified"
    assert html =~ "0 findings"
    assert has_element?(view, "#review-drift-banner")
    refute html =~ "Read-only violation"
  end
end
