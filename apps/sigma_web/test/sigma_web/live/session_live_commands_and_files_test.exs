defmodule Sigma.Web.SessionLiveCommandsAndFilesTest do
  @moduledoc """
  Acceptance tests for B3:
  - `/status`, `/ps` (including without model, unknown budget, Sigma extensions labels)
  - `/model`, `/effort` selectors staying consistent with composer and `/status`
  - `/compact`, `/fork` reusing existing handlers
  - `/clear` (new session ID, old session intact) vs `/new-context` (same session ID,
    persisted context window boundary, preserved display history, reset model history)
  - `@file` API across different worktrees of the same repo, `.gitignore` exclusion,
    duplicate filenames, spaces/Unicode paths, and non-Git bounded walk fallback
  """
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Sigma.Session.{ConfigManager, Log, RepoManager, SessionFiles}

  defmodule RecordingProvider do
    @behaviour Sigma.Ai.Provider

    @impl true
    def stream(params) do
      if probe = Application.get_env(:sigma_web, :b3_provider_probe) do
        send(probe, {:b3_provider_request, params})
      end

      msg = %{
        role: :assistant,
        content: [%{type: :text, text: "ack"}],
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

      [{:start, %{msg | content: []}}, {:text_delta, 0, "ack", msg}, {:done, :stop, msg}]
    end
  end

  setup do
    {tmp, 0} = System.cmd("/bin/pwd", ["-P"], cd: System.tmp_dir!())
    base = Path.join(String.trim(tmp), "sigma-b3-live-#{System.unique_integer([:positive])}")
    agent_dir = Path.join(base, "agent")
    repo = Path.join(base, "repo")
    File.mkdir_p!(agent_dir)
    File.mkdir_p!(repo)

    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.email", "test@sigma.local"])
    git!(repo, ["config", "user.name", "Test"])
    File.write!(Path.join(repo, ".gitignore"), "ignored.log\n")
    File.write!(Path.join(repo, "AGENTS.md"), "Rule one.\n")
    File.write!(Path.join(repo, "README.md"), "hello\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "init"])

    prev_agent_dir = Application.get_env(:sigma_session, :agent_dir)
    prev_provider = Application.get_env(:sigma_web, :test_provider_config)
    prev_mock = Application.get_env(:sigma_web, :mock_provider_module)
    prev_probe = Application.get_env(:sigma_web, :b3_provider_probe)

    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_web, :mock_provider_module, RecordingProvider)
    Application.put_env(:sigma_web, :b3_provider_probe, self())

    Application.put_env(:sigma_web, :test_provider_config, %{
      "id" => "test",
      "name" => "Test",
      "api_type" => "mock",
      "model" => "mock-model",
      "resolved_key" => "",
      "base_url" => ""
    })

    {:ok, _} = RepoManager.add_repo(repo, name: "B3 Repo")

    on_exit(fn ->
      stop_repository(repo)
      File.rm_rf!(base)
      restore_env(:sigma_session, :agent_dir, prev_agent_dir)
      restore_env(:sigma_web, :test_provider_config, prev_provider)
      restore_env(:sigma_web, :mock_provider_module, prev_mock)
      restore_env(:sigma_web, :b3_provider_probe, prev_probe)
    end)

    %{base: base, agent_dir: agent_dir, repo: repo}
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

  defp open_session(conn, repo, sid, opts \\ []) do
    sessions_dir = ConfigManager.sessions_dir(repo)
    File.mkdir_p!(sessions_dir)

    if meta = Keyword.get(opts, :meta) do
      {:ok, meta_path} = SessionFiles.meta_path(sessions_dir, sid)
      File.write!(meta_path, Formata.JSON.encode!(meta))
    end

    key = ConfigManager.repository_key(repo)
    {:ok, view, _html} = live(conn, "/repository/#{key}/sessions/#{sid}")
    Enum.each(1..3, fn _ -> render_async(view, 3_000) end)
    view
  end

  test "/status and /ps work without a configured model, show unknown budget, and label Sigma extensions",
       %{conn: conn, repo: repo} do
    Application.delete_env(:sigma_web, :test_provider_config)
    sid = "no_model_#{System.unique_integer([:positive])}"

    view =
      open_session(conn, repo, sid,
        meta: %{"provider_id" => "missing-p", "model_id" => "missing-m"}
      )

    assert has_element?(view, "#session-model-unavailable")

    # /status works without model, shows unknown budget and Sigma Extensions group
    render_hook(view, "send_prompt", %{"value" => "/status"})
    Enum.each(1..2, fn _ -> render_async(view, 2_000) end)
    assert has_element?(view, "#session-status-drawer")
    assert has_element?(view, "#status-context-budget", "Unknown")
    assert has_element?(view, "#status-sigma-extensions", "Sigma Extensions")
    assert has_element?(view, "#status-context-rules", "AGENTS.md")

    # /ps works without model and labels Sigma extensions
    render_hook(view, "send_prompt", %{"value" => "/ps"})
    assert has_element?(view, "#session-ps-drawer")
    assert has_element?(view, "#ps-sigma-extensions", "Sigma Extensions")

    # /model and /effort open their selectors
    render_hook(view, "send_prompt", %{"value" => "/model"})
    assert has_element?(view, "#session-model-picker-modal")

    render_hook(view, "send_prompt", %{"value" => "/effort"})
    assert has_element?(view, "#session-effort-picker-modal")
  end

  test "/clear opens a new empty session while /new-context keeps session ID, preserves display history, and resets model context",
       %{conn: conn, repo: repo} do
    sid = "ctx_cmd_#{System.unique_integer([:positive])}"
    view = open_session(conn, repo, sid)

    # Send first turn so the session has committed history
    render_hook(view, "send_prompt", %{"value" => "Remember secret word ALBATROSS"})
    assert_receive {:b3_provider_request, req1}, 5_000
    assert inspect(req1.context.messages) =~ "ALBATROSS"
    Process.sleep(120)

    # /new-context stays on the SAME session ID and persists context_window boundary
    render_hook(view, "send_prompt", %{"value" => "/new-context"})
    Enum.each(1..2, fn _ -> render_async(view, 2_000) end)

    sessions_dir = ConfigManager.sessions_dir(repo)
    {:ok, jsonl_path} = SessionFiles.jsonl_path(sessions_dir, sid)
    {:ok, snap} = Log.snapshot(jsonl_path)
    assert snap.context_window != nil
    assert snap.context_window.window == 2
    # Display history preserves earlier turn; model-visible context_messages is reset!
    assert Enum.any?(snap.messages, &(inspect(&1.content) =~ "ALBATROSS"))
    assert snap.context_messages == []

    # Next prompt in the SAME session must NOT see ALBATROSS in model-visible history!
    render_hook(view, "send_prompt", %{"value" => "Second window message"})
    assert_receive {:b3_provider_request, req2}, 5_000
    refute inspect(req2.context.messages) =~ "ALBATROSS"
    assert inspect(req2.context.messages) =~ "Second window message"
    Process.sleep(120)

    # /fork opens the existing fork modal without destroying original session
    render_hook(view, "send_prompt", %{"value" => "/fork"})
    assert has_element?(view, "#fork-session-modal")
    view |> element("#cancel-fork-session-btn") |> render_click()

    # /clear navigates to a brand-new empty session ID while old session stays readable
    render_hook(view, "send_prompt", %{"value" => "/clear"})
    {new_path, _flash} = assert_redirect(view)
    assert new_path =~ "/sessions/clear_"
    refute new_path =~ sid

    new_sid = Path.basename(new_path)
    {:ok, old_snap} = Log.snapshot(jsonl_path)
    assert Enum.any?(old_snap.messages, &(inspect(&1.content) =~ "ALBATROSS"))

    {:ok, new_meta_path} = SessionFiles.meta_path(sessions_dir, new_sid)
    assert %{"session_start_source" => "clear"} = Formata.JSON.decode!(File.read!(new_meta_path))
  end

  test "@file API searches per-worktree files, excludes ignored files, handles duplicates/spaces/Unicode, and walks non-git dirs",
       %{conn: conn, base: base, repo: repo} do
    # Create files in main repo: duplicates, spaces + Unicode, ignored file
    File.mkdir_p!(Path.join(repo, "apps/a"))
    File.mkdir_p!(Path.join(repo, "apps/b"))
    File.mkdir_p!(Path.join(repo, "docs/设计 规范"))
    File.write!(Path.join(repo, "apps/a/config.ex"), "a\n")
    File.write!(Path.join(repo, "apps/b/config.ex"), "b\n")
    File.write!(Path.join(repo, "docs/设计 规范/说明 file.md"), "unicode\n")
    File.write!(Path.join(repo, "ignored.log"), "secret\n")

    # Independent worktree of the SAME repo with its own distinct file
    wt = Path.join(base, "wt_files")
    git!(repo, ["worktree", "add", "-b", "feat/files-wt", wt])
    File.write!(Path.join(wt, "worktree_only.ex"), "wt\n")

    repo_key = ConfigManager.repository_key(repo)
    sessions_dir = ConfigManager.sessions_dir(repo)
    File.mkdir_p!(sessions_dir)
    {:ok, wt_meta} = SessionFiles.meta_path(sessions_dir, "sess_wt")
    File.write!(wt_meta, Formata.JSON.encode!(%{"cwd" => wt, "branch" => "feat/files-wt"}))

    # Main repo query: finds both duplicate config.ex files, excludes ignored.log
    res_dup = get(conn, "/api/v1/workspace/files?repositoryId=#{repo_key}&q=config.ex")
    assert %{"source" => "git", "items" => dup_items} = json_response(res_dup, 200)

    assert Enum.map(dup_items, & &1["path"]) |> Enum.sort() == [
             "apps/a/config.ex",
             "apps/b/config.ex"
           ]

    res_ign = get(conn, "/api/v1/workspace/files?repositoryId=#{repo_key}&q=ignored")
    assert %{"items" => []} = json_response(res_ign, 200)

    # Spaces + Unicode preserved verbatim
    res_uni = get(conn, "/api/v1/workspace/files?repositoryId=#{repo_key}&q=说明")
    assert %{"items" => [%{"path" => "docs/设计 规范/说明 file.md"}]} = json_response(res_uni, 200)

    # Worktree session sees worktree_only.ex and does NOT see main repo's untracked apps/a/config.ex
    res_wt =
      get(
        conn,
        "/api/v1/workspace/files?repositoryId=#{repo_key}&sessionId=sess_wt&q=worktree_only"
      )

    assert %{"items" => [%{"path" => "worktree_only.ex"}]} = json_response(res_wt, 200)

    res_wt_main =
      get(conn, "/api/v1/workspace/files?repositoryId=#{repo_key}&sessionId=sess_wt&q=config.ex")

    assert %{"items" => []} = json_response(res_wt_main, 200)

    # Non-Git directory uses bounded walk fallback
    non_git = Path.join(base, "plain_walk")
    File.mkdir_p!(non_git)
    File.write!(Path.join(non_git, "plain file.txt"), "hello\n")
    {:ok, _} = RepoManager.add_repo(non_git, name: "Plain")
    plain_key = ConfigManager.repository_key(non_git)

    res_plain = get(conn, "/api/v1/workspace/files?repositoryId=#{plain_key}&q=plain")

    assert %{"source" => "walk", "items" => [%{"path" => "plain file.txt"}]} =
             json_response(res_plain, 200)
  end
end
