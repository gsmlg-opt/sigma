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
      assert is_binary(sigma_meta["worktree_instance_id"])
      assert sigma_meta["worktree_instance_id"] != ""

      assert :ok ==
               GitWorktree.verify_instance_ownership(
                 sigma_meta["cwd"],
                 sigma_meta["worktree_instance_id"]
               )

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

  test "a new session never adopts a worktree placed at its destination after git add", %{
    conn: conn
  } do
    root = short_tmp_root!("wt-create-race")
    on_exit(fn -> File.rm_rf!(root) end)
    repo = Path.join(root, "repo")
    init_git_repo!(repo)
    git!(repo, ["branch", "topic"])
    final_path = Path.join([repo, ".trees", "chosen"])

    # Interleave another client's Git operation after the actual add command exits.
    # The wrapper delegates every Git command to the installed Git executable.
    wrapper = Path.join(root, "git")
    real_git = System.find_executable("git")

    File.write!(wrapper, """
    #!/bin/sh
    set -eu
    "$WT_REAL_GIT" "$@"
    for arg in "$@"; do
      if [ "$arg" = worktree ]; then break; fi
      shift
    done
    if [ "${1:-}" = worktree ] && [ "${2:-}" = add ]; then
      if [ -f "$WT_FINAL/.git" ]; then
        "$WT_REAL_GIT" -C "$WT_REPO" worktree move "$WT_FINAL" "$WT_REPO/../earlier"
      fi
      "$WT_REAL_GIT" -C "$WT_REPO" worktree add --detach "$WT_FINAL" HEAD
      echo 'in progress' > "$WT_FINAL/user.txt"
      if [ -f "$WT_REPO/../edit-staged-checkout" ]; then
        echo 'staged work' > "$3/keep.txt"
      fi
    fi
    """)

    File.chmod!(wrapper, 0o755)

    with_agent_dir(Path.join(root, "agent"), fn ->
      {:ok, _} = RepoManager.add_repo(repo, name: "Repo")
      encoded = Base.url_encode64(repo, padding: false)
      {:ok, view, _} = live(conn, "/repository/#{encoded}/sessions/new")
      render_async(view, 2_000)
      render_click(view, "set_mode", %{"mode" => "create_worktree"})
      render_change(view, "select_branch", %{"branch" => "topic"})
      render_change(view, "update_worktree_name", %{"worktree_name" => "chosen"})

      previous_path = System.fetch_env!("PATH")

      fixture_env = %{
        "WT_REAL_GIT" => real_git,
        "WT_REPO" => repo,
        "WT_FINAL" => final_path,
        "PATH" => root <> ":" <> previous_path
      }

      previous = Map.new(fixture_env, fn {key, _} -> {key, System.get_env(key)} end)
      System.put_env(fixture_env)

      try do
        response = render_click(view, "create_session")
        assert File.read!(Path.join(final_path, "user.txt")) == "in progress\n"
        assert is_binary(response)
        assert response =~ "Failed to create worktree"
        assert [] == Path.wildcard(Path.join(ConfigManager.sessions_dir(repo), "*.meta.json"))
        assert {:ok, [_, _]} = GitWorktree.list_worktrees(repo)

        assert {:error, :worktree_instance_unverified} =
                 GitWorktree.verify_instance_ownership(final_path, "unused")

        # Repeat with pending files in the staged checkout. Git must preserve both directories.
        git!(repo, ["worktree", "move", final_path, Path.join(root, "user-copy")])
        File.touch!(Path.join(root, "edit-staged-checkout"))
        response = render_click(view, "create_session")
        assert response =~ "Worktree files preserved at"
        assert {:ok, trees} = GitWorktree.list_worktrees(repo)
        staged = Enum.find(trees, &(&1.branch == "topic")).path
        assert response =~ staged
        assert File.read!(Path.join(staged, "keep.txt")) == "staged work\n"
        assert File.read!(Path.join(final_path, "user.txt")) == "in progress\n"
        assert [] == Path.wildcard(Path.join(ConfigManager.sessions_dir(repo), "*.meta.json"))
      after
        Enum.each(previous, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end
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

    {:ok, sigma_instance_id} = GitWorktree.record_instance_ownership(sigma_wt)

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
          worktree_instance_id: sigma_instance_id,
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
    {:ok, ui_instance_id} = GitWorktree.record_instance_ownership(sigma_wt)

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
            worktree_instance_id: ui_instance_id,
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

      File.rm!(dirty)

      assert :interrupted =
               catch_throw(
                 WorktreeLifecycle.cleanup_worktree(workdir, "ui-wt-session", sessions_dir,
                   git_runner: fn dir, args ->
                     case args do
                       ["worktree", "remove", _holding] -> throw(:interrupted)
                       _ -> run_git(dir, args)
                     end
                   end
                 )
               )

      refute File.dir?(sigma_wt)

      {:ok, reloaded, _html} = live(conn, "/repository/#{encoded}")
      render_async(reloaded, 2_000)
      reloaded |> element("#cleanup-worktree-ui-wt-session") |> render_click()
      html = reloaded |> element("#confirm-cleanup-worktree-btn") |> render_click()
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

  test "refuses cleanup when user deletes and manually recreates a clean merged worktree at the same path and branch" do
    root = short_tmp_root!("wt-recreated")
    on_exit(fn -> File.rm_rf!(root) end)
    workdir = Path.join(root, "repo")
    reused_wt = Path.join(root, "wt-reused")
    sessions_dir = Path.join(root, "sessions")
    File.mkdir_p!(sessions_dir)

    init_git_repo!(workdir)
    git!(workdir, ["branch", "feat-reused"])
    git!(workdir, ["worktree", "add", reused_wt, "feat-reused"])
    {:ok, original_instance_id} = GitWorktree.record_instance_ownership(reused_wt)

    :ok =
      SessionFiles.create(
        sessions_dir,
        "sess-reused",
        %{
          cwd: reused_wt,
          branch: "feat-reused",
          worktree: true,
          worktree_origin: "sigma_created",
          worktree_instance_id: original_instance_id,
          worktree_target_branch: "main"
        },
        reused_wt
      )

    # Originally eligible before user replaces the worktree
    assert {:ok, initial_status} = WorktreeLifecycle.status(workdir, "sess-reused", sessions_dir)
    assert initial_status.cleanup_eligible? == true
    assert initial_status.worktree_instance_verified? == true

    # User manually deletes the original worktree and recreates a clean, merged worktree
    # at the EXACT SAME path and with the EXACT SAME branch name!
    assert {:error, %{code: :worktree_instance_unverified}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-reused", sessions_dir,
               git_runner: fn repo, args ->
                 if match?(["worktree", "move", ^reused_wt, _], args) do
                   git!(workdir, ["worktree", "remove", reused_wt])
                   git!(workdir, ["worktree", "add", reused_wt, "feat-reused"])
                 end

                 run_git(repo, args)
               end
             )

    # Status must report ineligible and cleanup MUST refuse and preserve the user's directory
    assert {:ok, after_recreate} = WorktreeLifecycle.status(workdir, "sess-reused", sessions_dir)
    assert after_recreate.git_linked_worktree? == true
    assert after_recreate.clean == true
    assert after_recreate.head_contained_in_target? == true
    assert after_recreate.worktree_instance_verified? == false
    assert after_recreate.cleanup_eligible? == false
    assert Enum.any?(after_recreate.cleanup_blockers, &(&1.code == :worktree_instance_unverified))

    assert {:error, %{code: :worktree_instance_unverified}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-reused", sessions_dir)

    assert File.dir?(reused_wt)

    # Even if another Sigma-created worktree is later placed at the same path (different marker), refuse!
    {:ok, _other_instance_id} = GitWorktree.record_instance_ownership(reused_wt)

    assert {:error, %{code: :worktree_instance_mismatch}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-reused", sessions_dir)

    assert File.dir?(reused_wt)
  end

  test "removal targets the held instance when the original directory is reused during git remove" do
    {repo, cwd, sessions, _id} = owned_tree!()

    assert {:ok, %{removed: true}} =
             WorktreeLifecycle.cleanup_worktree(repo, "owner", sessions,
               git_runner: fn dir, args ->
                 case args do
                   ["worktree", "remove", held] ->
                     refute held == cwd
                     git!(repo, ["worktree", "add", "--detach", cwd, "HEAD"])
                     File.write!(Path.join(cwd, "user.txt"), "work in progress")

                   _ ->
                     :ok
                 end

                 run_git(dir, args)
               end
             )

    assert File.read!(Path.join(cwd, "user.txt")) == "work in progress"
    assert {:ok, _} = GitWorktree.verify_linked_worktree(repo, cwd)
  end

  test "an interrupted cleanup preserves both trees when the original path is occupied, then restores before retrying" do
    {repo, cwd, sessions, id} = owned_tree!()

    assert {:stop, held} =
             catch_throw(
               WorktreeLifecycle.cleanup_worktree(repo, "owner", sessions,
                 git_runner: fn dir, args ->
                   case args do
                     ["worktree", "remove", held] -> throw({:stop, held})
                     _ -> run_git(dir, args)
                   end
                 end
               )
             )

    assert read_meta!(sessions, "owner")["worktree_cleanup"]["status"] == "removing"
    assert :ok = GitWorktree.verify_instance_ownership(held, id)
    File.write!(Path.join(held, "kept.txt"), "held work")
    git!(repo, ["worktree", "add", "--detach", cwd, "HEAD"])
    File.write!(Path.join(cwd, "user.txt"), "new work")

    assert {:error, %{code: :recovery_required, message: message}} =
             WorktreeLifecycle.cleanup_worktree(repo, "owner", sessions)

    assert message =~ held
    assert File.read!(Path.join(held, "kept.txt")) == "held work"
    assert File.read!(Path.join(cwd, "user.txt")) == "new work"

    other = cwd <> "-user"
    git!(repo, ["worktree", "move", cwd, other])

    assert {:error, %{code: :dirty_worktree}} =
             WorktreeLifecycle.cleanup_worktree(repo, "owner", sessions)

    assert :ok = GitWorktree.verify_instance_ownership(cwd, id)
    assert File.read!(Path.join(cwd, "kept.txt")) == "held work"
    assert File.read!(Path.join(other, "user.txt")) == "new work"
  end

  test "an occupied holding destination leaves the original worktree and destination intact" do
    {repo, cwd, sessions, id} = owned_tree!()
    caller = self()

    assert {:error, %{code: :recovery_required}} =
             WorktreeLifecycle.cleanup_worktree(repo, "owner", sessions,
               git_runner: fn dir, args ->
                 case args do
                   ["worktree", "move", ^cwd, parent] ->
                     occupied = Path.join(parent, Path.basename(cwd))
                     File.mkdir!(occupied)
                     File.write!(Path.join(occupied, "keep.txt"), "existing")
                     send(caller, {:occupied, occupied})

                   _ ->
                     :ok
                 end

                 run_git(dir, args)
               end
             )

    assert_receive {:occupied, occupied}
    assert File.read!(Path.join(occupied, "keep.txt")) == "existing"
    assert :ok = GitWorktree.verify_instance_ownership(cwd, id)
  end

  test "adopt replacing cwd discards old sigma_created worktree ownership so cleanup is refused" do
    root = short_tmp_root!("wt-adopt")
    on_exit(fn -> File.rm_rf!(root) end)
    workdir = Path.join(root, "repo")
    orig_wt = Path.join(root, "wt-orig")
    replacement_wt = Path.join(root, "wt-replacement")
    sessions_dir = Path.join(root, "sessions")
    File.mkdir_p!(sessions_dir)

    init_git_repo!(workdir)
    git!(workdir, ["branch", "feat-orig"])
    git!(workdir, ["branch", "feat-replacement"])
    git!(workdir, ["worktree", "add", orig_wt, "feat-orig"])
    git!(workdir, ["worktree", "add", replacement_wt, "feat-replacement"])
    {:ok, orig_instance_id} = GitWorktree.record_instance_ownership(orig_wt)

    :ok =
      SessionFiles.create(
        sessions_dir,
        "sess-adopt",
        %{
          cwd: orig_wt,
          branch: "feat-orig",
          worktree: true,
          worktree_origin: "sigma_created",
          worktree_instance_id: orig_instance_id,
          worktree_target_branch: "main"
        },
        orig_wt
      )

    assert :ok = SessionFiles.adopt_inside(sessions_dir, sessions_dir, "sess-adopt", orig_wt)
    assert read_meta!(sessions_dir, "sess-adopt")["worktree_instance_id"] == orig_instance_id

    # Adopt replaces cwd with a clean, merged linked worktree
    assert :ok =
             SessionFiles.adopt_inside(sessions_dir, sessions_dir, "sess-adopt", replacement_wt)

    meta = read_meta!(sessions_dir, "sess-adopt")
    assert meta["cwd"] == replacement_wt
    refute Map.has_key?(meta, "worktree_origin")
    refute Map.has_key?(meta, "worktree_instance_id")

    assert {:ok, status} = WorktreeLifecycle.status(workdir, "sess-adopt", sessions_dir)
    assert status.origin == :unknown
    assert status.cleanup_eligible? == false

    assert {:error, %{code: :unknown_worktree_origin}} =
             WorktreeLifecycle.cleanup_worktree(workdir, "sess-adopt", sessions_dir)

    assert File.dir?(replacement_wt)
  end

  # --- Helpers ---

  defp run_git(cwd, args) do
    {out, code} =
      System.cmd("git", args, cd: cwd, env: [{"GIT_OPTIONAL_LOCKS", "0"}], stderr_to_stdout: true)

    {:ok, out, code}
  end

  defp owned_tree! do
    root = short_tmp_root!("wt-handoff")
    on_exit(fn -> File.rm_rf!(root) end)
    repo = Path.join(root, "repo")
    cwd = Path.join(root, "owned")
    sessions = Path.join(root, "sessions")
    init_git_repo!(repo)
    File.mkdir_p!(sessions)
    git!(repo, ["worktree", "add", "-b", "owned", cwd])
    {:ok, id} = GitWorktree.record_instance_ownership(cwd)

    :ok =
      SessionFiles.create(
        sessions,
        "owner",
        %{
          cwd: cwd,
          worktree: true,
          worktree_origin: "sigma_created",
          worktree_instance_id: id,
          worktree_target_branch: "main"
        },
        cwd
      )

    {repo, cwd, sessions, id}
  end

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
