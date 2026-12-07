defmodule Sigma.Web.RepositoryLiveTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Sigma.Agent.Terminals.{FakeBackend, ResourceLedger}
  alias Sigma.Session.{ConfigManager, RepoManager}
  alias Sigma.Web.OperationError

  @tag :tmp_dir
  test "manual title updates reach other windows and same-text confirmation establishes manual ownership",
       %{conn: conn, tmp_dir: tmp_dir} do
    workdir = tmp_workdir!("repository-titles-multi-window")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      directory = ConfigManager.sessions_dir(workdir)
      write_session_files!(directory, "shared")
      encoded = Base.url_encode64(workdir, padding: false)
      {:ok, first, _} = live(conn, "/repository/#{encoded}")
      {:ok, second, _} = live(conn, "/repository/#{encoded}")
      render_async(first)
      render_async(second)
      render_click(first, "start_rename_title", %{"id" => "shared"})

      render_submit(first, "save_rename_title", %{
        "id" => "shared",
        "title" => "Shared manual title"
      })

      assert render(second) =~ "Shared manual title"
      {:ok, before} = Sigma.Session.Titles.read(directory, "shared")
      render_click(second, "start_rename_title", %{"id" => "shared"})

      render_submit(second, "save_rename_title", %{
        "id" => "shared",
        "title" => "Shared manual title"
      })

      {:ok, after_confirm} = Sigma.Session.Titles.read(directory, "shared")
      assert after_confirm["title_state"]["source"] == "manual"
      assert after_confirm["title_state"]["revision"] == before["title_state"]["revision"] + 1
    end)
  end

  @tag :tmp_dir
  test "renders the project shell before loading session summaries", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(tmp_dir, name: "Repo")
      write_session_files!(ConfigManager.sessions_dir(tmp_dir), "async-session")
      encoded = Base.url_encode64(tmp_dir, padding: false)
      route = "/repository/#{encoded}"

      initial = conn |> get(route) |> html_response(200)
      assert initial =~ "Sessions"
      assert initial =~ ~s(id="repository-sessions-loading")
      refute initial =~ "async-session"
      refute initial =~ "No sessions yet"

      {:ok, view, _html} = live(conn, route)
      loaded = render_async(view)
      assert loaded =~ "async-session"
      refute loaded =~ ~s(id="repository-sessions-loading")
    end)
  end

  @tag :tmp_dir
  test "renders sessions without embedding repository skills", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(tmp_dir, name: "Repo")

      skill_dir = Path.join([tmp_dir, ".agents", "skills", "repo-only"])
      File.mkdir_p!(skill_dir)

      File.write!(
        Path.join(skill_dir, "SKILL.md"),
        """
        ---
        name: repo-only
        description: Repository scoped skill
        ---
        Use this skill.
        """
      )

      encoded_repository = Base.url_encode64(tmp_dir, padding: false)

      on_exit(fn ->
        File.rm_rf(ConfigManager.sessions_dir(tmp_dir))
      end)

      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      html = render_async(view)

      assert html =~ "Settings"
      assert html =~ "Skills"
      assert html =~ "New Session"
      assert html =~ "Session List"
      refute html =~ "All Repositories"
      assert_sidebar_order(html)
      assert html =~ ~s(href="/repository/#{encoded_repository}/settings")
      assert html =~ ~s(href="/repository/#{encoded_repository}/skills")
      assert html =~ ~s(href="/repository/#{encoded_repository}/sessions/new")

      assert html =~ "Sessions"
      refute html =~ "Repository Skills"
      refute html =~ "repo-only"
      refute html =~ "Repository scoped skill"
    end)
  end

  @tag :tmp_dir
  test "rejects unregistered repository route", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      path = System.tmp_dir!()
      encoded = Base.url_encode64(path, padding: false)

      assert {:error,
              {:redirect, %{to: "/", flash: %{"error" => "Repository is not registered."}}}} =
               live(conn, "/repository/#{encoded}")
    end)
  end

  @tag :tmp_dir
  test "rejects invalid repository route", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      assert {:error,
              {:redirect, %{to: "/", flash: %{"error" => "Repository is not registered."}}}} =
               live(conn, "/repository/not-base64!")
    end)
  end

  @tag :tmp_dir
  test "constrains long session titles without displacing the delete button", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-long-session-title")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")

      session_id = "session_abcdefghijklmnopqrstuvwxyz0123456789"
      write_session_files!(ConfigManager.sessions_dir(workdir), session_id)

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      html = render_async(view)
      document = LazyHTML.from_document(html)

      assert document
             |> LazyHTML.query("[id='delete-session-#{session_id}']")
             |> Enum.any?()

      assert document
             |> LazyHTML.query("span[title='#{session_id}'].min-w-0.truncate")
             |> Enum.any?()

      assert document
             |> LazyHTML.query(".w-full.min-w-0.max-w-full")
             |> Enum.any?()

      assert document
             |> LazyHTML.query(".card-title.min-w-0.flex-1.overflow-hidden")
             |> Enum.any?()
    end)
  end

  @tag :tmp_dir
  test "deleting a session removes its log and metadata and refreshes the list", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-delete")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")

      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "delete-me")
      write_session_files!(sessions_dir, "keep-me")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      html = render_async(view)

      assert html =~ "delete-me"
      assert html =~ "keep-me"

      render_click(view, "delete_session", %{"id" => "delete-me"})
      assert render(view) =~ ~s(id="delete-session-modal")

      html = render_click(view, "confirm_delete")

      assert html =~ "Session deleted successfully."
      refute File.exists?(Path.join(sessions_dir, "delete-me.jsonl"))
      refute File.exists?(Path.join(sessions_dir, "delete-me.meta.json"))
      assert File.exists?(Path.join(sessions_dir, "keep-me.jsonl"))
      assert File.exists?(Path.join(sessions_dir, "keep-me.meta.json"))

      html = render_async(view)
      refute html =~ "delete-me"
      refute html =~ ~s(id="delete-session-modal")
      assert html =~ "keep-me"
    end)
  end

  @tag :tmp_dir
  test "keeps an orphaned session visible and explicitly adopts it into the repository", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-adopt")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      File.mkdir_p!(sessions_dir)

      :ok =
        Sigma.Session.Log.persist_event(
          Path.join(sessions_dir, "orphan.jsonl"),
          {:agent_start, "/missing/repository"}
        )

      File.write!(
        Path.join(sessions_dir, "orphan.meta.json"),
        Formata.JSON.encode!(%{"cwd" => "/missing/repository", "branch" => "main"})
      )

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      html = render_async(view)

      assert html =~ "orphan"
      assert html =~ "Recorded working directory is missing"
      assert html =~ ~s(id="adopt-session-orphan")

      html = render_click(view, "adopt_session", %{"id" => "orphan"})
      assert html =~ "Session adopted into this repository."
      refute render_async(view) =~ "Recorded working directory is missing"

      metadata =
        sessions_dir
        |> Path.join("orphan.meta.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      assert metadata == %{"cwd" => Path.expand(workdir), "branch" => "main"}
    end)
  end

  @tag :tmp_dir
  test "forged traversal delete id does not remove outside files and clears modal", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-forged-delete")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")

      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "safe-session")

      outside_path = Path.join(Path.dirname(sessions_dir), "outside.jsonl")
      File.write!(outside_path, "outside\n")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      render_click(view, "delete_session", %{"id" => "../outside"})
      refute render(view) =~ ~s(id="delete-session-modal")

      html = render(view)

      assert html =~ "This session identifier is invalid. No files were changed."
      assert File.exists?(outside_path)
      assert File.exists?(Path.join(sessions_dir, "safe-session.jsonl"))
      assert File.exists?(Path.join(sessions_dir, "safe-session.meta.json"))

      html = render(view)
      refute html =~ ~s(id="delete-session-modal")
      assert html =~ "safe-session"
    end)
  end

  @tag :tmp_dir
  test "direct malformed repository events keep the LiveView and session files intact", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-malformed-operation-events")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "safe-session")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      html = render_click(view, "confirm_delete")
      assert html =~ "This session identifier is invalid. No files were changed."
      refute html =~ ~s(id="delete-session-modal")

      html = render_click(view, "delete_session", %{})
      assert html =~ "This session identifier is invalid. No files were changed."

      html = render_click(view, "adopt_session", %{"id" => ["not-a-session-id"]})
      assert html =~ "This session identifier is invalid. No files were changed."

      html = render_click(view, "adopt_session", %{})
      assert html =~ "This session identifier is invalid. No files were changed."
      assert File.exists?(Path.join(sessions_dir, "safe-session.jsonl"))
      assert File.exists?(Path.join(sessions_dir, "safe-session.meta.json"))
      assert render(view) =~ "safe-session"
    end)
  end

  @tag :tmp_dir
  test "cleanup uncertainty keeps the session files and clears the delete modal", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-delete-cleanup-uncertain")
    session_id = "cleanup-uncertain"
    ledger_key = {__MODULE__, session_id, make_ref()}
    {:ok, ledger} = ResourceLedger.start_link(name: nil, persistence_key: ledger_key)

    on_exit(fn ->
      stop_repository(workdir)
      if Process.alive?(ledger), do: GenServer.stop(ledger)
      :persistent_term.erase(ledger_key)
      File.rm_rf!(workdir)
    end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      session_path = Path.join(sessions_dir, "#{session_id}.jsonl")
      File.mkdir_p!(sessions_dir)
      :ok = Sigma.Session.Log.persist_event(session_path, {:agent_start, workdir})

      assert {:ok, _handle} =
               Sigma.Agent.Runtime.get_session(workdir, session_id,
                 cwd: workdir,
                 transcript_path: session_path,
                 model: %{id: "mock", api: "mock", provider: "mock"},
                 provider: EmptyProvider,
                 idle_timeout_ms: 30_000,
                 terminal_backend: {FakeBackend, cleanup: :unconfirmed},
                 terminal_resource_ledger: ledger
               )

      operation = Sigma.Agent.Terminals.issue_operation(workdir, session_id, "create", :create)
      assert {:ok, _terminal} = Sigma.Agent.Terminals.create(workdir, session_id, operation)

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")

      render_click(view, "delete_session", %{"id" => session_id})
      html = render_click(view, "confirm_delete")

      assert html =~
               "Terminal cleanup could not be confirmed. The session was not changed; retry cleanup before trying again."

      assert File.exists?(session_path)
      refute render(view) =~ ~s(id="delete-session-modal")
      assert render(view) =~ session_id
    end)
  end

  @tag :tmp_dir
  test "untrusted and unavailable ledgers reject deletion without changing files", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-delete-ledger-guard")
    untrusted_id = "ledger-untrusted"
    unavailable_id = "ledger-unavailable"
    untrusted_key = {__MODULE__, untrusted_id, make_ref()}
    unavailable_key = {__MODULE__, unavailable_id, make_ref()}
    {:ok, untrusted_ledger} = ResourceLedger.start_link(name: nil, persistence_key: untrusted_key)

    {:ok, unavailable_ledger} =
      ResourceLedger.start_link(name: nil, persistence_key: unavailable_key)

    on_exit(fn ->
      stop_repository(workdir)
      if Process.alive?(untrusted_ledger), do: GenServer.stop(untrusted_ledger)
      if Process.alive?(unavailable_ledger), do: GenServer.stop(unavailable_ledger)
      :persistent_term.erase(untrusted_key)
      :persistent_term.erase(unavailable_key)
      File.rm_rf!(workdir)
    end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)

      untrusted_path =
        start_runtime_session!(workdir, untrusted_id, sessions_dir, untrusted_ledger)

      unavailable_path =
        start_runtime_session!(workdir, unavailable_id, sessions_dir, unavailable_ledger)

      assert :ok = ResourceLedger.mark_untrustworthy(untrusted_ledger)
      GenServer.stop(unavailable_ledger)

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")

      for {session_id, message, path} <- [
            {untrusted_id,
             "Terminal cleanup could not be confirmed. The session was not changed; retry cleanup before trying again.",
             untrusted_path},
            {unavailable_id,
             "Terminal resource status is unavailable. The session was not changed; try again after it recovers.",
             unavailable_path}
          ] do
        render_click(view, "delete_session", %{"id" => session_id})
        html = render_click(view, "confirm_delete")

        assert html =~ message
        assert File.exists?(path)
        refute render(view) =~ ~s(id="delete-session-modal")
      end
    end)
  end

  @tag :tmp_dir
  test "adoption rejects active terminal resources without changing orphaned session files", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-adopt-active-terminal")
    session_id = "active-terminal"
    ledger_key = {__MODULE__, session_id, make_ref()}
    {:ok, ledger} = ResourceLedger.start_link(name: nil, persistence_key: ledger_key)

    on_exit(fn ->
      stop_repository(workdir)
      if Process.alive?(ledger), do: GenServer.stop(ledger)
      :persistent_term.erase(ledger_key)
      File.rm_rf!(workdir)
    end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)

      session_path =
        start_runtime_session!(workdir, session_id, sessions_dir, ledger,
          recorded_cwd: "/missing/repository"
        )

      metadata_path = Path.join(sessions_dir, "#{session_id}.meta.json")

      File.write!(
        metadata_path,
        Formata.JSON.encode!(%{"cwd" => "/missing/repository", "branch" => "main"})
      )

      operation = Sigma.Agent.Terminals.issue_operation(workdir, session_id, "create", :create)
      assert {:ok, _terminal} = Sigma.Agent.Terminals.create(workdir, session_id, operation)

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      html = render_click(view, "adopt_session", %{"id" => session_id})

      assert html =~
               "Terminal resources are still active. Close or clean up terminals before changing this session."

      assert File.exists?(session_path)

      assert Formata.JSON.decode!(File.read!(metadata_path)) == %{
               "cwd" => "/missing/repository",
               "branch" => "main"
             }

      assert render(view) =~ session_id
    end)
  end

  @tag :session_operation_errors
  test "maps terminal operation rejections to safe actionable messages" do
    assert OperationError.message(Sigma.Agent.Terminals.Error.new(:cleanup_unconfirmed)) ==
             "Terminal cleanup could not be confirmed. The session was not changed; retry cleanup before trying again."

    assert OperationError.message(
             Sigma.Agent.Terminals.Error.new(:session_unavailable, %{reason: :ledger_untrusted})
           ) ==
             "Terminal resource status is unavailable. The session was not changed; try again after it recovers."

    assert OperationError.message(Sigma.Agent.Terminals.Error.new(:session_draining)) ==
             "Terminal resources are still active. Close or clean up terminals before changing this session."

    assert OperationError.message(:session_busy) ==
             "Wait for the active turn to finish before changing this session."

    assert OperationError.message(:invalid_session_id) ==
             "This session identifier is invalid. No files were changed."

    assert OperationError.message({:internal, %{secret: "do not expose"}}) ==
             "This session operation could not be completed. Refresh the session state before trying again."
  end

  @tag :session_operation_errors
  test "host retirement failures identify only unconfirmed lifecycle components" do
    error =
      Backplane.AgentRuntime.Error.new(:unknown_outcome, "root retirement failed",
        cause: %{
          native: {:ok, %{status: :confirmed}},
          async_hooks: {:error, :unavailable},
          session_end: {:error, :unavailable}
        }
      )

    assert OperationError.message(error) ==
             "Session cleanup could not be confirmed for async hooks, SessionEnd. Check the session state and retry the operation."

    assert OperationError.message(:host_retirement_unconfirmed) ==
             "Session cleanup could not be confirmed. Check the last tool results and retry after cleanup recovers."

    assert OperationError.message(Backplane.AgentRuntime.Error.new(:unknown_outcome, "lost")) ==
             "The session operation outcome is unconfirmed. Check the session state before retrying."

    assert OperationError.message(Backplane.AgentRuntime.Error.new(:timeout, "timed out")) ==
             "Sigma timed out waiting for session state or cleanup. Check the session state before retrying."

    assert OperationError.message({:session_unavailable, :noproc}) ==
             "The session runtime is unavailable. Reload the session before trying again."
  end

  @tag :session_operation_errors
  test "operation acknowledgement failures retain successful file effects" do
    saved = {:ok, %{session_id: "deleted", deleted: true}}
    persistence = {:operation_result_persistence_failed, saved, :unavailable}

    assert OperationError.message(persistence) ==
             "The session was deleted, but Sigma could not save the operation result. Refresh the session list."

    assert OperationError.message(
             {:operation_result_persistence_failed, {:ok, %{renamed: true}}, :unavailable}
           ) ==
             "The session operation was applied, but Sigma could not save its result. Refresh the session state before retrying."

    assert OperationError.message(
             {:session_operation_release_failed, {:error, persistence}, :unavailable}
           ) ==
             "Sigma could not release the session operation state. The session was deleted, but Sigma could not save the operation result. Refresh the session list."

    assert OperationError.message(
             {:operation_result_persistence_failed, {:error, :host_retirement_unconfirmed},
              :unavailable}
           ) ==
             "Sigma could not save the failed operation result. Session cleanup could not be confirmed. Check the last tool results and retry after cleanup recovers."
  end

  @tag :tmp_dir
  test "clicking rename button opens inline rename form prefilled with current title", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-rename-start")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "session-to-rename")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      html = render_async(view)

      assert html =~ ~s(id="rename-session-session-to-rename")

      render_click(view, "start_rename_title", %{"id" => "session-to-rename"})
      html = render(view)

      assert html =~ ~s(id="rename-form-session-to-rename")
      assert html =~ ~s(id="rename-input-session-to-rename")
      assert html =~ ~s(value="session-to-rename")
    end)
  end

  @tag :tmp_dir
  test "submitting rename form updates session title in metadata and list", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-rename-save")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "rename-me")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      render_click(view, "start_rename_title", %{"id" => "rename-me"})

      html =
        render_submit(view, "save_rename_title", %{
          "id" => "rename-me",
          "title" => "Updated Session Title"
        })

      assert html =~ "Session title updated."
      assert html =~ "Updated Session Title"
      refute html =~ ~s(id="rename-form-rename-me")

      meta =
        sessions_dir
        |> Path.join("rename-me.meta.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      assert meta["title"] == "Updated Session Title"
    end)
  end

  @tag :tmp_dir
  test "cancelling rename form restores original display without persisting", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-rename-cancel")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "cancel-me")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      render_click(view, "start_rename_title", %{"id" => "cancel-me"})
      assert render(view) =~ ~s(id="rename-form-cancel-me")

      html = render_click(view, "cancel_rename_title")
      refute html =~ ~s(id="rename-form-cancel-me")
      assert html =~ "cancel-me"

      # Also test Escape key via rename_keydown
      render_click(view, "start_rename_title", %{"id" => "cancel-me"})
      assert render(view) =~ ~s(id="rename-form-cancel-me")

      html = render_hook(view, "rename_keydown", %{"key" => "Escape"})
      refute html =~ ~s(id="rename-form-cancel-me")
    end)
  end

  @tag :tmp_dir
  test "submitting empty title reverts without changes or errors", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-rename-empty")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "empty-me")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      render_click(view, "start_rename_title", %{"id" => "empty-me"})

      html =
        render_submit(view, "save_rename_title", %{
          "id" => "empty-me",
          "title" => "   "
        })

      refute html =~ ~s(id="rename-form-empty-me")
      refute html =~ "Session title updated."
      assert html =~ "empty-me"
    end)
  end

  @tag :tmp_dir
  test "blur event after cancel or when not renaming does not persist changes", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-rename-blur-race")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "blur-race")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      render_click(view, "start_rename_title", %{"id" => "blur-race"})
      render_click(view, "cancel_rename_title")

      # Stale blur event arrives after cancellation
      html =
        render_submit(view, "save_rename_title", %{
          "id" => "blur-race",
          "title" => "Should Not Be Saved"
        })

      refute html =~ "Session title updated."
      refute html =~ "Should Not Be Saved"
      assert html =~ "blur-race"

      meta =
        sessions_dir
        |> Path.join("blur-race.meta.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      refute meta["title"] == "Should Not Be Saved"
    end)
  end

  @tag :tmp_dir
  test "submitting title trims whitespace and truncates exceeding 120 characters", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-rename-length")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "length-test")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      render_click(view, "start_rename_title", %{"id" => "length-test"})

      long_title = "   " <> String.duplicate("a", 150) <> "   "
      expected_title = String.duplicate("a", 120)

      html =
        render_submit(view, "save_rename_title", %{
          "id" => "length-test",
          "title" => long_title
        })

      assert html =~ "Session title updated."
      assert html =~ expected_title

      meta =
        sessions_dir
        |> Path.join("length-test.meta.json")
        |> File.read!()
        |> Formata.JSON.decode!()

      assert meta["title"] == expected_title
      assert byte_size(meta["title"]) == 120
    end)
  end

  @tag :tmp_dir
  test "displays error flash when update_metadata fails", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    workdir = tmp_workdir!("repository-rename-error")
    on_exit(fn -> File.rm_rf!(workdir) end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
      sessions_dir = ConfigManager.sessions_dir(workdir)
      write_session_files!(sessions_dir, "error-test")

      # Break metadata file to cause update_metadata failure
      File.write!(Path.join(sessions_dir, "error-test.meta.json"), "invalid json {")

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}")
      render_async(view)

      render_click(view, "start_rename_title", %{"id" => "error-test"})

      html =
        render_submit(view, "save_rename_title", %{
          "id" => "error-test",
          "title" => "New Title"
        })

      assert html =~ "This session operation could not be completed."
      refute html =~ ~s(id="rename-form-error-test")
    end)
  end

  defp assert_sidebar_order(html) do
    assert :binary.match(html, "project-sidebar-settings") <
             :binary.match(html, "project-sidebar-skills")

    assert :binary.match(html, "project-sidebar-skills") <
             :binary.match(html, "project-sidebar-new-session")

    assert :binary.match(html, "project-sidebar-new-session") <
             :binary.match(html, "project-sidebar-session-list")
  end

  defp with_agent_dir(tmp_dir, fun) do
    previous = Application.get_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, Path.join(tmp_dir, "agent"))

    try do
      fun.()
    after
      if previous do
        Application.put_env(:sigma_session, :agent_dir, previous)
      else
        Application.delete_env(:sigma_session, :agent_dir)
      end
    end
  end

  defp write_session_files!(sessions_dir, id) do
    File.mkdir_p!(sessions_dir)
    File.write!(Path.join(sessions_dir, "#{id}.jsonl"), "{}\n")

    File.write!(
      Path.join(sessions_dir, "#{id}.meta.json"),
      Formata.JSON.encode!(%{"cwd" => "/tmp/repo"})
    )
  end

  defp tmp_workdir!(prefix) do
    path = Path.join(System.tmp_dir!(), "#{prefix}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    path
  end

  defp stop_repository(repo) do
    case Sigma.Agent.Runtime.lookup(repo, :supervisor) do
      pid when is_pid(pid) ->
        DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)

      nil ->
        :ok
    end
  end

  defp start_runtime_session!(workdir, session_id, sessions_dir, ledger, opts \\ []) do
    session_path = Path.join(sessions_dir, "#{session_id}.jsonl")
    recorded_cwd = Keyword.get(opts, :recorded_cwd, workdir)
    File.mkdir_p!(sessions_dir)
    :ok = Sigma.Session.Log.persist_event(session_path, {:agent_start, recorded_cwd})

    assert {:ok, _handle} =
             Sigma.Agent.Runtime.get_session(workdir, session_id,
               cwd: workdir,
               transcript_path: session_path,
               model: %{id: "mock", api: "mock", provider: "mock"},
               provider: EmptyProvider,
               idle_timeout_ms: 30_000,
               terminal_backend: Keyword.get(opts, :terminal_backend, FakeBackend),
               terminal_resource_ledger: ledger
             )

    session_path
  end

  defmodule EmptyProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(_params), do: []
  end
end
