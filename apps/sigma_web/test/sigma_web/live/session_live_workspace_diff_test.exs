defmodule Sigma.Web.SessionLiveWorkspaceDiffTest do
  @moduledoc """
  Acceptance coverage for B1 Workspace Diff:
  - Bound session cwd (main repo, two sessions sharing a dir, and independent worktree)
  - Staged, unstaged (same file in both), untracked, renamed, binary, large, truncated, empty, non-git, empty repo
  - Header button and /diff open the same drawer without creating model requests, user messages, or turns
  - Refresh reflects live workspace modifications
  - apply_patch card preview distinguishes requested content from confirmed tool results
  """
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Sigma.Agent.Message
  alias Sigma.Agent.Backplane.TurnDiffStore
  alias Sigma.Coding.TurnDiff
  alias Sigma.Session.{ConfigManager, RepoManager, SessionFiles}

  defmodule CountingProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(_opts) do
      if pid = Application.get_env(:sigma_web, :diff_test_provider_probe) do
        send(pid, :provider_called)
      end

      []
    end
  end

  setup do
    previous_agent_dir = Application.get_env(:sigma_session, :agent_dir)
    previous_provider = Application.get_env(:sigma_web, :test_provider_config)
    previous_mock = Application.get_env(:sigma_web, :mock_provider_module)
    previous_probe = Application.get_env(:sigma_web, :diff_test_provider_probe)
    previous_patch_opts = Application.get_env(:sigma_web, :git_workspace_patch_opts)

    base =
      canonical_dir!(
        Path.join(System.tmp_dir!(), "sigma-diff-live-#{System.unique_integer([:positive])}")
      )

    agent_dir = Path.join(base, "agent")
    File.mkdir_p!(agent_dir)

    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_web, :diff_test_provider_probe, self())
    Application.put_env(:sigma_web, :mock_provider_module, CountingProvider)

    Application.put_env(:sigma_web, :test_provider_config, %{
      "id" => "test",
      "name" => "Test",
      "api_type" => "mock",
      "model" => "mock-model",
      "resolved_key" => "",
      "base_url" => ""
    })

    on_exit(fn ->
      File.rm_rf!(base)

      restore_env(:sigma_session, :agent_dir, previous_agent_dir)
      restore_env(:sigma_web, :test_provider_config, previous_provider)
      restore_env(:sigma_web, :mock_provider_module, previous_mock)
      restore_env(:sigma_web, :diff_test_provider_probe, previous_probe)
      restore_env(:sigma_web, :git_workspace_patch_opts, previous_patch_opts)
    end)

    %{base: base}
  end

  defp canonical_dir!(path) do
    File.mkdir_p!(path)
    {real, 0} = System.cmd("sh", ["-c", ~s(cd "$1" && pwd -P), "_", path])
    String.trim(real)
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)

  defp init_repo!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-b", "main"])
    git!(dir, ["config", "user.email", "test@sigma.local"])
    git!(dir, ["config", "user.name", "Sigma Test"])
    dir
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp open_session(conn, workdir, opts \\ []) do
    {:ok, _repo} = RepoManager.add_repo(workdir, name: Path.basename(workdir))

    session_id =
      Keyword.get_lazy(opts, :session_id, fn ->
        "diff_#{System.unique_integer([:positive, :monotonic])}"
      end)

    sessions_dir = ConfigManager.sessions_dir(workdir)
    File.mkdir_p!(sessions_dir)

    if meta = Keyword.get(opts, :meta) do
      {:ok, meta_path} = SessionFiles.meta_path(sessions_dir, session_id)
      File.write!(meta_path, Formata.JSON.encode!(meta))
    end

    key = ConfigManager.repository_key(workdir)
    {:ok, view, _html} = live(conn, "/repository/#{key}/sessions/#{session_id}")
    settle_async(view)
    {view, session_id}
  end

  defp settle_async(view, rounds \\ 3) do
    Enum.reduce(1..rounds, "", fn _, _ -> render_async(view, 3_000) end)
  end

  defp drain_snapshots(ref) do
    receive do
      {^ref, {:push_event, "chat:event", %{type: "chat.snapshot"}}} -> drain_snapshots(ref)
    after
      0 -> :ok
    end
  end

  defp chat_snapshot(view, session_id) do
    %{proxy: {ref, _topic, _}} = view
    send(view.pid, :flush_chat)
    render(view)
    drain_snapshots(ref)
    render_hook(view, "chat.sync", %{"id" => "messages", "conversation_id" => session_id})
    assert_push_event(view, "chat:event", %{type: "chat.snapshot"} = snapshot)
    snapshot
  end

  test "pre-modified repo, two shared sessions, staged+unstaged same file, rename, untracked, truncated diff, and refresh",
       %{conn: conn, base: base} do
    Application.put_env(:sigma_web, :git_workspace_patch_opts, max_bytes: 400, max_lines: 12)

    repo = init_repo!(Path.join(base, "shared_repo"))
    File.write!(Path.join(repo, "dual.ex"), "alpha\nbeta\n")
    File.write!(Path.join(repo, "old.ex"), "rename_me\n")
    File.write!(Path.join(repo, "large_diff.txt"), "seed\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "initial"])

    # Pre-existing user modifications before opening sessions
    File.write!(Path.join(repo, "dual.ex"), "alpha\nstaged_line\n")
    git!(repo, ["add", "dual.ex"])
    File.write!(Path.join(repo, "dual.ex"), "alpha\nstaged_line\nunstaged_line\n")
    git!(repo, ["mv", "old.ex", "renamed.ex"])
    File.write!(Path.join(repo, "untracked_new.txt"), "brand new file\n")

    File.write!(
      Path.join(repo, "large_diff.txt"),
      Enum.map_join(1..80, "\n", &"row #{&1} #{String.duplicate("z", 20)}") <> "\n"
    )

    # Two independent sessions sharing the same repository directory
    {view1, sid1} = open_session(conn, repo)
    {view2, sid2} = open_session(conn, repo)

    # Session 1 opens drawer via header button
    refute has_element?(view1, "#session-load-error")
    refute has_element?(view2, "#session-load-error")
    view1 |> element("#session-diff-open-btn") |> render_click()
    html1 = settle_async(view1)

    assert html1 =~ "Workspace diff"
    assert has_element?(view1, "#session-diff-drawer")
    assert has_element?(view1, "#diff-branch-label", "main")
    assert has_element?(view1, ~s(#diff-group-staged button[data-diff-path="dual.ex"]))
    assert has_element?(view1, ~s(#diff-group-unstaged button[data-diff-path="dual.ex"]))

    assert has_element?(
             view1,
             ~s(#diff-group-staged button[data-diff-path="renamed.ex"][data-diff-old-path="old.ex"])
           )

    assert has_element?(
             view1,
             ~s(#diff-group-untracked button[data-diff-path="untracked_new.txt"])
           )

    # Opening staged vs unstaged patch for the same file returns distinct diffs lazily
    view1 |> element(~s(#diff-group-staged button[data-diff-path="dual.ex"])) |> render_click()
    staged_html = settle_async(view1)
    assert staged_html =~ "+staged_line"
    refute staged_html =~ "+unstaged_line"

    view1 |> element(~s(#diff-group-unstaged button[data-diff-path="dual.ex"])) |> render_click()
    unstaged_html = settle_async(view1)
    assert unstaged_html =~ "+unstaged_line"

    # Untracked file patch loads on demand
    view1
    |> element(~s(#diff-group-untracked button[data-diff-path="untracked_new.txt"]))
    |> render_click()

    untracked_html = settle_async(view1)
    assert untracked_html =~ "+brand new file"

    # Large diff shows recognizable truncated status
    view1
    |> element(~s(#diff-group-unstaged button[data-diff-path="large_diff.txt"]))
    |> render_click()

    trunc_html = settle_async(view1)
    assert has_element?(view1, ~s(#diff-patch-notice[data-patch-status="truncated"]))
    assert trunc_html =~ "Diff truncated"

    # Session 2 opens the EXACT SAME drawer via /diff slash command (no model call, no user msg, no turn)
    render_hook(view2, "send_prompt", %{"value" => "/diff"})
    html2 = settle_async(view2)
    assert has_element?(view2, "#session-diff-drawer")
    assert html2 =~ "dual.ex"

    # Live filesystem change reflected upon clicking Refresh in Session 2
    File.write!(Path.join(repo, "fresh_after_open.txt"), "appeared later\n")
    view2 |> element("#diff-refresh-btn") |> render_click()
    refreshed_html = settle_async(view2)

    assert has_element?(
             view2,
             ~s(#diff-group-untracked button[data-diff-path="fresh_after_open.txt"])
           )

    assert refreshed_html =~ "fresh_after_open.txt"

    # Assert zero provider requests and zero user messages/turns created by /diff or button clicks
    refute_receive :provider_called, 100
    assert chat_snapshot(view1, sid1).messages == []
    assert chat_snapshot(view2, sid2).messages == []
  end

  test "independent worktree session inspects only its own worktree branch and changes", %{
    conn: conn,
    base: base
  } do
    repo = init_repo!(Path.join(base, "wt_main"))
    File.write!(Path.join(repo, "base.ex"), "v1\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "base"])

    wt = Path.join(base, "wt_isolated")
    git!(repo, ["worktree", "add", "-b", "feat/worktree-diff", wt])

    File.write!(Path.join(repo, "main_dirty.txt"), "main only\n")
    File.write!(Path.join(wt, "worktree_dirty.txt"), "worktree only\n")

    {view, _sid} =
      open_session(conn, repo,
        meta: %{"cwd" => wt, "branch" => "feat/worktree-diff", "worktree" => true}
      )

    render_hook(view, "send_prompt", %{"value" => "/diff"})
    html = settle_async(view)

    assert has_element?(view, "#diff-branch-label", "feat/worktree-diff")
    assert has_element?(view, "#diff-worktree-badge", "Worktree")

    assert has_element?(
             view,
             ~s(#diff-group-untracked button[data-diff-path="worktree_dirty.txt"])
           )

    refute html =~ "main_dirty.txt"
  end

  test "shows recognizable states for clean diff, empty git repo, non-git dir, and works without a configured model",
       %{conn: conn, base: base} do
    # 1. Clean repo
    clean_repo = init_repo!(Path.join(base, "clean_repo"))
    File.write!(Path.join(clean_repo, "README.md"), "ok\n")
    git!(clean_repo, ["add", "."])
    git!(clean_repo, ["commit", "-m", "init"])

    {view_clean, _} = open_session(conn, clean_repo)
    render_hook(view_clean, "send_prompt", %{"value" => "/diff"})
    settle_async(view_clean)
    assert has_element?(view_clean, "#diff-clean-state", "Working tree is clean")

    # 2. Empty git repo (no commits yet)
    empty_repo = init_repo!(Path.join(base, "empty_repo"))
    {view_empty, _} = open_session(conn, empty_repo)
    render_hook(view_empty, "send_prompt", %{"value" => "/diff"})
    settle_async(view_empty)
    assert has_element?(view_empty, "#diff-empty-repo-banner")
    assert has_element?(view_empty, "#diff-clean-state")

    # 3. Non-git dir AND unavailable model -> /diff still opens cleanly without model
    Application.delete_env(:sigma_web, :test_provider_config)
    non_git = Path.join(base, "non_git_dir")
    File.mkdir_p!(non_git)

    {view_non_git, _} =
      open_session(conn, non_git,
        meta: %{"provider_id" => "missing-provider", "model_id" => "missing-model"}
      )

    assert has_element?(view_non_git, "#session-model-unavailable")
    render_hook(view_non_git, "send_prompt", %{"value" => "/diff"})
    settle_async(view_non_git)
    assert has_element?(view_non_git, "#session-diff-drawer")
    assert has_element?(view_non_git, "#diff-not-git-repo", "Not a Git repository")
  end

  test "an open turn diff follows refresh, explicit selection and a retried branch", %{
    conn: conn,
    base: base
  } do
    repo = init_repo!(Path.join(base, "turn_diffs"))
    {view, sid} = open_session(conn, repo)
    {:ok, path} = SessionFiles.jsonl_path(ConfigManager.sessions_dir(repo), sid)
    render_hook(view, "send_prompt", %{"value" => "/diff"})
    view |> element(".sigma-session-drawer-overlay #diff-mode-turns") |> render_click()
    assert has_element?(view, "#diff-mode-turns[aria-pressed=true]")
    assert has_element?(view, "#diff-turns-empty")

    for turn <- ["first", "next", "last"] do
      msg =
        Message.assistant("msg-" <> turn, %{
          metadata: %{turn_id: turn},
          content: [%{type: :tool_call, id: turn, name: "apply_patch", arguments: "patch"}]
        })

      send(view.pid, {:message_end, msg})

      snapshot =
        TurnDiff.new(turn, repo)
        |> TurnDiff.record_confirmed(turn, [
          %{
            kind: :add,
            path: turn <> ".ex",
            destination: nil,
            before_bytes: :absent,
            after_bytes: "changed\n"
          }
        ])
        |> TurnDiff.snapshot()

      :ok = TurnDiffStore.put_turn(path, snapshot)
      render_click(view, "refresh_diff")
      selected = if turn == "last", do: "first", else: turn
      assert has_element?(view, "#diff-turn-detail", selected <> ".ex")
      if turn == "next", do: view |> element("#diff-turn-btn-first") |> render_click()
    end

    before = File.read!(TurnDiffStore.path(path))
    send(view.pid, {:retry_committed, "retry", [Message.user("replacement", "retry")]})
    assert has_element?(view, "#diff-turns-empty")
    refute has_element?(view, "#diff-turn-list")
    view |> element("#diff-close-btn") |> render_click()
    refute has_element?(view, "#session-diff-drawer")
    assert File.read!(TurnDiffStore.path(path)) == before
    refute_received :provider_called
  end

  test "invalid patch evidence stays unconfirmed in both views", %{conn: conn, base: base} do
    repo = init_repo!(Path.join(base, "unknown_patch"))
    {view, sid} = open_session(conn, repo)

    msg =
      Message.assistant("patch", %{
        metadata: %{turn_id: "t"},
        content: [%{type: :tool_call, id: "c", name: "apply_patch", arguments: "patch"}]
      })

    result =
      Message.tool_result("r", %{
        tool_call_id: "c",
        tool_name: "apply_patch",
        is_error: false,
        content: [%{type: :text, text: ~s({"status":"applied","files":[{"path":{}}]})}]
      })

    for item <- [msg, result], do: send(view.pid, {:message_end, item})

    assert [
             %{
               tools: [
                 %{
                   title: "Patch unconfirmed",
                   status: "pending",
                   patchPreview: %{confirmation: "unconfirmed"}
                 }
               ]
             }
           ] =
             chat_snapshot(view, sid).messages

    render_hook(view, "send_prompt", %{"value" => "/diff"})
    render_click(view, "select_diff_mode", %{"mode" => "turns"})
    assert has_element?(view, "#diff-turn-unknown-notice")
    refute has_element?(view, "#diff-turn-net-zero")
    refute_received :provider_called
  end

  test "patch errors show the reported reason and preserve unknown outcomes", %{
    conn: conn,
    base: base
  } do
    {view, sid} = open_session(conn, init_repo!(Path.join(base, "patch_error")))

    for {id, class, reason} <- [
          {"unknown", "unknown_outcome", "Write interrupted"},
          {"bad", "validation", "Missing context"}
        ] do
      call =
        Message.assistant("call-" <> id, %{
          metadata: %{turn_id: "t"},
          content: [%{type: :tool_call, id: id, name: "apply_patch", arguments: "patch"}]
        })

      result =
        Message.tool_result("result-" <> id, %{
          tool_call_id: id,
          tool_name: "apply_patch",
          is_error: true,
          content: [
            %{type: :text, text: Formata.JSON.encode!(%{error: %{class: class, message: reason}})}
          ]
        })

      for item <- [call, result], do: send(view.pid, {:message_end, item})
    end

    [unknown, failed] = Enum.flat_map(chat_snapshot(view, sid).messages, & &1.tools)

    assert %{
             title: "Patch unconfirmed",
             status: "pending",
             patchPreview: %{confirmation: "unconfirmed", confirmedMessage: "Write interrupted"}
           } = unknown

    assert %{
             title: "Patch failed",
             status: "error",
             patchPreview: %{confirmation: "failed", confirmedMessage: "Missing context"}
           } = failed

    render_hook(view, "send_prompt", %{"value" => "/diff"})
    render_click(view, "select_diff_mode", %{"mode" => "turns"})
    assert has_element?(view, "#diff-turn-unknown-notice", "1")
    assert has_element?(view, "#diff-turn-failed-notice", "1")
    refute has_element?(view, "#diff-turn-net-zero")
  end

  test "apply_patch tool card projection distinguishes requested patch from confirmed, failed, and unconfirmed results",
       %{conn: conn, base: base} do
    repo = init_repo!(Path.join(base, "patch_card_repo"))
    File.write!(Path.join(repo, "demo.ex"), "a\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "init"])

    {view, sid} = open_session(conn, repo)

    patch_text = """
    *** Begin Patch
    *** Update File: demo.ex
    @@ -1,1 +1,1 @@
    -a
    +b
    *** End Patch
    """

    assistant_msg = %Message{
      id: "a-patch",
      role: :assistant,
      content: [
        %{
          type: :tool_call,
          id: "call-ok",
          name: "apply_patch",
          arguments: %{"patch" => patch_text}
        },
        %{
          type: :tool_call,
          id: "call-err",
          name: "apply_patch",
          arguments: %{"patch" => patch_text}
        },
        %{
          type: :tool_call,
          id: "call-pending",
          name: "apply_patch",
          arguments: %{"patch" => patch_text}
        }
      ],
      timestamp: 1_000
    }

    ok_res = %Message{
      id: "r-ok",
      role: :tool_result,
      tool_call_id: "call-ok",
      tool_name: "apply_patch",
      content: [
        %{
          type: :text,
          text:
            Formata.JSON.encode!(%{
              "status" => "applied",
              "files" => [%{"kind" => "update", "path" => "demo.ex"}]
            })
        }
      ],
      is_error: false,
      timestamp: 2_000
    }

    err_res = %Message{
      id: "r-err",
      role: :tool_result,
      tool_call_id: "call-err",
      tool_name: "apply_patch",
      content: [%{type: :text, text: "patch failed: context mismatch"}],
      is_error: true,
      timestamp: 2_001
    }

    send(view.pid, {:message_start, assistant_msg})
    send(view.pid, {:message_end, assistant_msg})
    send(view.pid, {:message_start, ok_res})
    send(view.pid, {:message_end, ok_res})
    send(view.pid, {:message_start, err_res})
    send(view.pid, {:message_end, err_res})

    snap = chat_snapshot(view, sid)
    [msg] = snap.messages
    by_id = Map.new(msg.tools, &{&1.id, &1})

    # Confirmed applied
    assert by_id["call-ok"].title == "Edited"
    assert by_id["call-ok"].patchPreview.confirmation == "confirmed"

    assert [%{path: "demo.ex", additions: 1, deletions: 1}] =
             by_id["call-ok"].patchPreview.requested

    assert [%{kind: "update", path: "demo.ex"}] = by_id["call-ok"].patchPreview.confirmedFiles

    # Failed patch keeps requested diff separate from confirmed error
    assert by_id["call-err"].title == "Patch failed"
    assert by_id["call-err"].patchPreview.confirmation == "failed"
    assert by_id["call-err"].patchPreview.confirmedFiles == []
    assert by_id["call-err"].patchPreview.confirmedMessage =~ "context mismatch"
    assert length(by_id["call-err"].patchPreview.requested) == 1

    # Pending / unconfirmed call never claims confirmed applied
    assert by_id["call-pending"].title == "Patch unconfirmed"
    assert by_id["call-pending"].patchPreview.confirmation == "unconfirmed"
    assert by_id["call-pending"].patchPreview.confirmedFiles == []
    assert by_id["call-pending"].patchPreview.confirmedMessage =~ "not confirmed as applied"
  end
end
