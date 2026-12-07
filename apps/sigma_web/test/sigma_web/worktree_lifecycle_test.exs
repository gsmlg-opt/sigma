defmodule Sigma.Web.WorktreeLifecycleTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Sigma.Agent.Terminals.{Identity, Limits, ResourceLedger}
  alias Sigma.Web.WorktreeLifecycle
  alias Sigma.Coding.GitWorktree
  alias Sigma.Session.{ConfigManager, Log, RepoManager, SessionFiles}

  test "records origin for Sigma-created vs user-attached worktrees and exposes upstream ahead/behind",
       %{conn: conn} do
    root = short_tmp_root!("wt-origin")
    on_exit(fn -> File.rm_rf!(root) end)
    remote = Path.join(root, "remote.git")
    workdir = Path.join(root, "repo")
    user_wt = Path.join(root, "user-worktree")
    init_git_repo_with_remote!(workdir, remote)

    # Create a feature branch and an existing user worktree ahead of its upstream
    git!(workdir, ["branch", "sigma-branch"])
    git!(workdir, ["branch", "user-branch"])
    git!(workdir, ["worktree", "add", user_wt, "user-branch"])
    git!(user_wt, ["push", "-u", "origin", "user-branch"])
    File.write!(Path.join(user_wt, "ahead.txt"), "local commit\n")
    git!(user_wt, ["add", "ahead.txt"])
    git!(user_wt, ["commit", "-m", "ahead commit"])

    with_agent_dir(Path.join(root, "agent"), fn ->
      {:ok, _} = RepoManager.add_repo(workdir, name: "Repo")
      encoded = Base.url_encode64(workdir, padding: false)

      # 1. Create a Sigma-managed worktree via NewSessionLive
      {:ok, view, _html} = live(conn, "/repository/#{encoded}/sessions/new")
      render_async(view, 2_000)
      render_click(view, "set_mode", %{"mode" => "create_worktree"})
      render_change(view, "select_branch", %{"branch" => "sigma-branch"})
      render_change(view, "update_worktree_name", %{"worktree_name" => "sigma-wt"})
      assert {:error, {:live_redirect, _}} = render_click(view, "create_session")

      sessions_dir = ConfigManager.sessions_dir(workdir)
      [sigma_meta_path] = Path.wildcard(Path.join(sessions_dir, "*.meta.json"))
      sigma_session_id = Path.basename(sigma_meta_path, ".meta.json")
      sigma_meta = sigma_meta_path |> File.read!() |> Formata.JSON.decode!()

      assert sigma_meta["worktree"] == true
      assert sigma_meta["worktree_origin"] == "sigma_created"
      assert sigma_meta["branch"] == "sigma-branch"

      # 2. Attach existing user worktree via NewSessionLive
      {:ok, view2, _html} = live(conn, "/repository/#{encoded}/sessions/new")
      render_async(view2, 2_000)
      render_click(view2, "set_mode", %{"mode" => "existing_worktree"})
      render_change(view2, "select_worktree", %{"worktree" => user_wt})
      assert {:error, {:live_redirect, _}} = render_click(view2, "create_session")

      user_meta_path =
        sessions_dir
        |> Path.join("*.meta.json")
        |> Path.wildcard()
        |> Enum.reject(&(&1 == sigma_meta_path))
        |> List.first()

      user_session_id = Path.basename(user_meta_path, ".meta.json")
      user_meta = user_meta_path |> File.read!() |> Formata.JSON.decode!()

      assert user_meta["worktree"] == true
      assert user_meta["worktree_origin"] == "user_attached"
      assert GitWorktree.canonical_path(user_meta["cwd"]) == GitWorktree.canonical_path(user_wt)

      # 3. Verify read-only status shows upstream ahead/behind and clean state
      assert {:ok, user_status} = WorktreeLifecycle.status(workdir, user_session_id, sessions_dir)
      assert user_status.origin == :user_attached
      assert user_status.branch == "user-branch"
      assert user_status.clean == true
      assert user_status.upstream == "origin/user-branch"
      assert user_status.ahead == 1
      assert user_status.behind == 0
      assert user_status.cleanup_eligible? == false

      # 4. RepositoryLive renders directory, branch, clean/dirty, upstream, and origin
      {:ok, repo_view, _html} = live(conn, "/repository/#{encoded}")
      html = render_async(repo_view, 2_000)

      assert html =~ ~s(id="session-worktree-status-#{sigma_session_id}")
      assert html =~ "Sigma created"
      assert html =~ "sigma-branch"
      assert html =~ ~s(id="session-worktree-status-#{user_session_id}")
      assert html =~ "User attached"
      assert html =~ "↑1 ↓0 · origin/user-branch"
    end)
  end

  test "enforces ownership, legacy unknown, fork sharing, terminal refs, untracked files, unmerged commits, post-check races, and retryable removal" do
    root = short_tmp_root!("wt-rules")
    on_exit(fn -> File.rm_rf!(root) end)
    workdir = Path.join(root, "repo")
    init_git_repo!(workdir)

    sessions_dir = Path.join(root, "sessions")
    File.mkdir_p!(sessions_dir)

    # Create linked worktrees for each scenario
    sigma_wt = Path.join(root, "wt-sigma")
    user_wt = Path.join(root, "wt-user")
    legacy_wt = Path.join(root, "wt-legacy")

    git!(workdir, ["branch", "feat-sigma"])
    git!(workdir, ["branch", "feat-user"])
    git!(workdir, ["branch", "feat-legacy"])

    git!(workdir, ["worktree", "add", sigma_wt, "feat-sigma"])
    git!(workdir, ["worktree", "add", user_wt, "feat-user"])
    git!(workdir, ["worktree", "add", legacy_wt, "feat-legacy"])

    # Session 1: Sigma-created worktree
    :ok =
      SessionFiles.create(
        sessions_dir,
        "sess-sigma",
        %{
          cwd: sigma_wt,
          branch: "feat-sigma",
          worktree: true,
          worktree_origin: "sigma_created",
          worktree_target_branch: "main"
        },
        sigma_wt
      )

    # Session 2: User-attached worktree
    :ok =
      SessionFiles.create(
        sessions_dir,
        "sess-user",
        %{
          cwd: user_wt,
          branch: "feat-user",
          worktree: true,
          worktree_origin: "user_attached"
        },
        user_wt
      )

    # Session 3: Legacy record (worktree: true, no worktree_origin -> :unknown)
    :ok =
      SessionFiles.create(
        sessions_dir,
        "sess-legacy",
        %{
          cwd: legacy_wt,
          branch: "feat-legacy",
          worktree: true
        },
        legacy_wt
      )

    # --- 1. User-attached worktree is refused ---
    assert {:error, %{code: :user_attached_worktree}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-user", sessions_dir)

    assert File.dir?(user_wt)

    # --- 2. Legacy worktree: true resolves to :unknown and is refused ---
    assert {:ok, legacy_status} = WorktreeLifecycle.status(workdir, "sess-legacy", sessions_dir)
    assert legacy_status.origin == :unknown
    assert legacy_status.cleanup_eligible? == false

    assert {:error, %{code: :unknown_worktree_origin}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-legacy", sessions_dir)

    assert File.dir?(legacy_wt)

    # --- 3. Fork shares directory, does NOT inherit sigma_created ownership, and blocks cleanup ---
    assert {:ok, _fork_header_id} =
             SessionFiles.fork_inside(sessions_dir, "sess-sigma", "sess-fork", :all)

    assert {:ok, fork_status} = WorktreeLifecycle.status(workdir, "sess-fork", sessions_dir)
    assert fork_status.origin == :inherited
    assert GitWorktree.canonical_path(fork_status.cwd) == GitWorktree.canonical_path(sigma_wt)

    # Archiving original session does NOT delete worktree and does NOT transfer ownership to fork
    assert {:ok, %{archived: true, archive_record: archive_rec}} =
             WorktreeLifecycle.archive_session(workdir, "sess-sigma", sessions_dir)

    assert archive_rec["status"] == "archived"
    assert File.dir?(sigma_wt)

    assert {:ok, fork_after_archive} =
             WorktreeLifecycle.status(workdir, "sess-fork", sessions_dir)

    assert fork_after_archive.origin == :inherited
    assert fork_after_archive.archived? == false

    # Both owner and fork refuse cleanup while shared
    assert {:error, %{code: :referenced_by_other_sessions}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-sigma", sessions_dir)

    assert {:error, %{code: :inherited_worktree}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-fork", sessions_dir)

    assert File.dir?(sigma_wt)

    # Remove fork so sess-sigma is the sole referencing session
    :ok = SessionFiles.delete_inside(sessions_dir, "sess-fork")

    # --- 4. Active terminal reference blocks cleanup ---
    ledger =
      start_supervised!(
        {ResourceLedger,
         name: nil, persistence_key: {__MODULE__, :ledger, System.unique_integer([:positive])}}
      )

    session_identity =
      Identity.session(Sigma.Agent.Runtime.normalize_repo_path(workdir), "sess-sigma", "inc1")

    terminal_identity = Identity.terminal(session_identity, "term-1")
    run_identity = Identity.run(terminal_identity, 1)
    :ok = ResourceLedger.reserve_new(ledger, run_identity, "op-1", Limits.new())
    :ok = ResourceLedger.mark_managed(ledger, run_identity)

    assert {:error, %{code: :active_terminals}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-sigma", sessions_dir,
               terminal_ledger: ledger
             )

    assert File.dir?(sigma_wt)

    # Release terminal
    :ok = ResourceLedger.mark_released(ledger, run_identity)
    :ok = ResourceLedger.remove(ledger, run_identity)

    # --- 5. Untracked file blocks cleanup ---
    untracked = Path.join(sigma_wt, "scratch.tmp")
    File.write!(untracked, "unsaved notes\n")

    assert {:error, %{code: :dirty_worktree}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-sigma", sessions_dir,
               terminal_ledger: ledger
             )

    assert File.dir?(sigma_wt)
    File.rm!(untracked)

    # --- 6. Unmerged commit blocks cleanup ---
    File.write!(Path.join(sigma_wt, "feature.txt"), "feature work\n")
    git!(sigma_wt, ["add", "feature.txt"])
    git!(sigma_wt, ["commit", "-m", "unmerged feature commit"])

    assert {:error, %{code: :unmerged_commits}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-sigma", sessions_dir,
               terminal_ledger: ledger
             )

    assert File.dir?(sigma_wt)

    # Merge feature branch into main so target branch contains worktree HEAD
    git!(workdir, ["merge", "--ff-only", "feat-sigma"])

    # Status now reports eligible
    assert {:ok, ready_status} =
             WorktreeLifecycle.status(workdir, "sess-sigma", sessions_dir,
               terminal_ledger: ledger
             )

    assert ready_status.cleanup_eligible? == true
    assert ready_status.head_contained_in_target? == true

    # --- 7. Post-check race: file created right before standard `git worktree remove` ---
    race_file = Path.join(sigma_wt, "race-created.txt")

    assert {:error, %{code: :remove_failed, retryable: true}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-sigma", sessions_dir,
               terminal_ledger: ledger,
               before_remove_hook: fn -> File.write!(race_file, "created after check\n") end
             )

    # Standard `git worktree remove` (without --force) refuses and keeps the directory
    assert File.dir?(sigma_wt)
    assert File.exists?(race_file)
    File.rm!(race_file)

    # --- 8. Transient removal failure recorded separately from archive, then retry succeeds ---
    assert {:error, %{code: :remove_failed, retryable: true}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-sigma", sessions_dir,
               terminal_ledger: ledger,
               git_runner: fn cwd, args ->
                 case args do
                   ["worktree", "remove" | _] ->
                     {:ok, "fatal: simulated lock contention", 128}

                   _ ->
                     {out, code} =
                       System.cmd("git", args,
                         cd: cwd,
                         env: [{"GIT_OPTIONAL_LOCKS", "0"}],
                         stderr_to_stdout: true
                       )

                     {:ok, out, code}
                 end
               end
             )

    assert File.dir?(sigma_wt)
    meta_after_fail = read_meta!(sessions_dir, "sess-sigma")
    assert meta_after_fail["archived"] == true
    assert meta_after_fail["archive_record"]["status"] == "archived"
    assert meta_after_fail["worktree_cleanup"]["status"] == "failed"
    assert meta_after_fail["worktree_cleanup"]["retryable"] == true

    # Retry succeeds and preserves independent archive record
    assert {:ok, %{removed: true, record: removed_record}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-sigma", sessions_dir,
               terminal_ledger: ledger
             )

    assert removed_record["status"] == "removed"
    refute File.dir?(sigma_wt)

    meta_after_retry = read_meta!(sessions_dir, "sess-sigma")
    assert meta_after_retry["archived"] == true
    assert meta_after_retry["archive_record"]["archived_at"] == archive_rec["archived_at"]
    assert meta_after_retry["worktree_cleanup"]["status"] == "removed"
  end

  test "RepositoryLive archives independently and runs explicit worktree cleanup modal", %{
    conn: conn
  } do
    root = short_tmp_root!("wt-ui")
    on_exit(fn -> File.rm_rf!(root) end)
    workdir = Path.join(root, "repo")
    sigma_wt = Path.join(root, "wt-ui")
    init_git_repo!(workdir)
    git!(workdir, ["branch", "ui-branch"])
    git!(workdir, ["worktree", "add", sigma_wt, "ui-branch"])

    with_agent_dir(Path.join(root, "agent"), fn ->
      {:ok, _} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.ensure_sessions_dir(workdir)

      :ok =
        SessionFiles.create(
          sessions_dir,
          "ui-wt-session",
          %{
            cwd: sigma_wt,
            branch: "ui-branch",
            worktree: true,
            worktree_origin: "sigma_created",
            worktree_target_branch: "main"
          },
          sigma_wt
        )

      encoded = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded}")
      html = render_async(view, 2_000)
      assert html =~ ~s(id="archive-session-ui-wt-session")
      assert html =~ ~s(id="cleanup-worktree-ui-wt-session")

      # Independent archive keeps directory
      html = render_click(view, "archive_session", %{"id" => "ui-wt-session"})
      assert html =~ "Session archived. Worktree directory was kept."
      assert File.dir?(sigma_wt)
      html = render_async(view, 2_000)
      assert html =~ ~s(id="archived-badge-ui-wt-session")

      # Open cleanup modal, then create a dirty file after opening -> server re-checks and refuses
      render_click(view, "open_cleanup_worktree", %{"id" => "ui-wt-session"})
      assert render(view) =~ ~s(id="cleanup-worktree-modal")

      dirty = Path.join(sigma_wt, "dirty-after-open.txt")
      File.write!(dirty, "late edit\n")

      html = render_click(view, "confirm_cleanup_worktree")
      assert html =~ ~s(id="cleanup-worktree-error")
      assert html =~ "uncommitted or untracked"
      assert File.dir?(sigma_wt)

      # Clean up dirty file and retry via confirm button
      File.rm!(dirty)
      html = render_click(view, "confirm_cleanup_worktree")
      assert html =~ "Worktree removed safely."
      refute File.dir?(sigma_wt)

      meta = read_meta!(sessions_dir, "ui-wt-session")
      assert meta["archive_record"]["status"] == "archived"
      assert meta["worktree_cleanup"]["status"] == "removed"

      # Verify Log.list_session_summaries reflects both records
      assert {:ok, [summary]} = Log.list_session_summaries(sessions_dir)
      assert summary.archived? == true
      assert summary.worktree_cleanup["status"] == "removed"
    end)
  end

  # --- Helpers ---

  defp short_tmp_root!(prefix) do
    {base, 0} = System.cmd("/bin/pwd", ["-P"], cd: System.tmp_dir!())
    dir = Path.join(String.trim(base), "#{prefix}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    dir
  end

  defp init_git_repo!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-b", "main"])
    git!(dir, ["config", "user.name", "Test User"])
    git!(dir, ["config", "user.email", "test@example.com"])
    File.write!(Path.join(dir, "README.md"), "hello\n")
    git!(dir, ["add", "README.md"])
    git!(dir, ["commit", "-m", "initial"])
  end

  defp init_git_repo_with_remote!(dir, remote_dir) do
    File.mkdir_p!(remote_dir)
    git!(remote_dir, ["init", "--bare"])
    init_git_repo!(dir)
    git!(dir, ["remote", "add", "origin", remote_dir])
    git!(dir, ["push", "-u", "origin", "main"])
  end

  defp git!(cwd, args) do
    {out, code} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    assert code == 0, "git #{Enum.join(args, " ")} failed: #{out}"
    out
  end

  defp read_meta!(sessions_dir, session_id) do
    {:ok, path} = SessionFiles.meta_path(sessions_dir, session_id)
    path |> File.read!() |> Formata.JSON.decode!()
  end

  defp with_agent_dir(dir, fun) do
    File.mkdir_p!(dir)
    previous = Application.get_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, dir)

    File.write!(
      Path.join(dir, "models.json"),
      Formata.JSON.encode!(%{
        "providers" => %{
          "test" => %{
            "api" => "openai-responses",
            "baseUrl" => "http://127.0.0.1:9999",
            "models" => [%{"id" => "mock-model", "name" => "Mock Model"}]
          }
        }
      })
    )

    File.write!(
      Path.join(dir, "settings.json"),
      Formata.JSON.encode!(%{
        "defaultProvider" => "test",
        "defaultModel" => "mock-model"
      })
    )

    try do
      fun.()
    after
      if previous,
        do: Application.put_env(:sigma_session, :agent_dir, previous),
        else: Application.delete_env(:sigma_session, :agent_dir)
    end
  end
end
