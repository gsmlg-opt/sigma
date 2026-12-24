defmodule Sigma.Web.ProjectSkillsLiveTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Sigma.Web.DataGridCase

  alias Sigma.Session.{ConfigManager, RepoManager}
  alias Sigma.Session.Skills.Catalog

  @old_file_time {{2000, 1, 1}, {0, 0, 0}}

  @tag :tmp_dir
  test "rejects invalid repository route", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      assert {:error,
              {:redirect, %{to: "/", flash: %{"error" => "Repository is not registered."}}}} =
               live(conn, "/repository/not-base64!/skills")
    end)
  end

  @tag :tmp_dir
  test "rejects unregistered repository route", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      workdir = Path.join(tmp_dir, "unregistered")
      File.mkdir_p!(workdir)

      skill_dir = Path.join([workdir, ".agents", "skills", "unregistered-only"])
      File.mkdir_p!(skill_dir)
      skill_marker = "UNREGISTERED_SKILL_#{System.unique_integer([:positive])}"
      skill_file = Path.join(skill_dir, "SKILL.md")

      File.write!(
        skill_file,
        """
        ---
        name: unregistered-only
        description: #{skill_marker}
        ---
        Use this skill.
        """
      )

      set_old_file_times!(skill_file)
      old_skill_atime = File.stat!(skill_file).atime
      encoded_repository = Base.url_encode64(workdir, padding: false)
      result = live(conn, "/repository/#{encoded_repository}/skills")

      assert {:error,
              {:redirect, %{to: "/", flash: %{"error" => "Repository is not registered."}}}} =
               result

      refute inspect(result) =~ skill_marker
      assert File.stat!(skill_file).atime == old_skill_atime
    end)
  end

  @tag :tmp_dir
  test "shows project skills tab with repository skills", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      workdir = Path.join(tmp_dir, "registered")
      File.mkdir_p!(workdir)

      File.mkdir_p!(Path.join(tmp_dir, "agent"))

      File.write!(
        Path.join([tmp_dir, "agent", "settings.json"]),
        Formata.JSON.encode!(%{
          "skillSources" => %{
            "remote-one" => %{
              "kind" => "backplane",
              "name" => "Remote One",
              "baseUrl" => "https://skills.example.test",
              "credentialId" => "remote-token",
              "accessContextId" => "client:sigma"
            }
          }
        })
      )

      File.write!(
        Path.join([tmp_dir, "agent", "auth.json"]),
        Formata.JSON.encode!(%{"remote-token" => %{"type" => "api_key", "key" => "token"}})
      )

      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")

      skill_dir = Path.join([workdir, ".agents", "skills", "repo-only"])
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

      owner = self()
      previous = Application.get_env(:sigma_session, :remote_skill_source_options)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:sigma_session, :remote_skill_source_options, previous),
          else: Application.delete_env(:sigma_session, :remote_skill_source_options)
      end)

      Application.put_env(:sigma_session, :remote_skill_source_options,
        transport: fn request ->
          uri = URI.parse(request.url)
          cursor = URI.decode_query(uri.query || "")["cursor"]
          send(owner, {:remote_page, uri.path, cursor})
          name = if cursor, do: "second-skill", else: "first-skill"

          {:ok,
           %{
             status: 200,
             body:
               Formata.JSON.encode!(%{
                 "protocol_version" => "1",
                 "next_cursor" => if(is_nil(cursor), do: "next"),
                 "data" => [
                   %{
                     "skill_id" => name,
                     "name" => name,
                     "description" => "Remote description",
                     "revision" => "r1",
                     "artifact_digest" => "sha256:" <> String.duplicate("a", 64),
                     "publication_status" => "ready"
                   }
                 ]
               })
           }}
        end
      )

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}/skills")
      html = render_async(view, 2000)

      assert html =~ "Settings"
      assert html =~ "Skills"
      assert html =~ "Session List"
      refute html =~ "All Repositories"
      assert html =~ ~s(href="/repository/#{encoded_repository}/settings")
      assert html =~ ~s(href="/repository/#{encoded_repository}/sessions/new")
      assert html =~ ~s(href="/repository/#{encoded_repository}")

      assert html =~ "Project Skills"
      assert html =~ "repo-only"
      assert html =~ "Repository scoped skill"

      columns = grid_snapshot(html, "project-skills-table")["columns"]
      refute Enum.any?(columns, &(&1["id"] == "invocation"))
      assert Enum.any?(columns, &(&1["id"] == "disable_model_invocation"))

      assert [%{"name" => "repo-only", "disable_model_invocation" => "false"}] =
               grid_rows(html, "project-skills-table")

      grid_query(view, "project-skills-table", %{"keyword" => "repository scoped"})
      assert [%{"name" => "repo-only"}] = grid_rows(view, "project-skills-table")
      grid_query(view, "project-skills-table", %{"keyword" => "Manual"})
      assert grid_rows(view, "project-skills-table") == []

      [skill] = Sigma.Session.Skills.list_repository(workdir).skills
      refute skill.disable_model_invocation?

      assert html =~ ~s(id="remote-skill-sources")
      assert html =~ "Remote One"
      assert html =~ "configured"
      refute html =~ "skills.example.test"
      assert_receive {:remote_page, "/skill-protocol/v1/catalog", nil}
      assert has_element?(view, "#remote-skill-sources", "/skill remote-one:first-skill")
      view |> element("#remote-skill-sources button", "Load more") |> render_click()
      html = render_async(view, 2000)
      assert_receive {:remote_page, "/skill-protocol/v1/catalog", "next"}
      assert html =~ "/skill remote-one:first-skill"
      assert html =~ "/skill remote-one:second-skill"
      refute has_element?(view, "#remote-skill-sources button", "Load more")
      assert html =~ ~s(href="/repository/#{encoded_repository}/skills?tab=global")
    end)
  end

  @tag :tmp_dir
  test "global tab lists global skills and toggle persists to repos.jsonl", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      workdir = Path.join(tmp_dir, "registered")
      File.mkdir_p!(workdir)
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")

      global_dir = Path.join([tmp_dir, "global-skills", "global-only"])
      File.mkdir_p!(global_dir)

      File.write!(
        Path.join(global_dir, "SKILL.md"),
        """
        ---
        name: global-only
        description: Global scoped skill
        ---
        Use this skill.
        """
      )

      Application.put_env(:sigma_session, :global_skills_dir, Path.join(tmp_dir, "global-skills"))

      try do
        encoded_repository = Base.url_encode64(workdir, padding: false)
        {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}/skills?tab=global")

        html = render_async(view, 5_000)
        assert html =~ "Global Skills"
        assert html =~ "global-only"
        assert html =~ "Global scoped skill"

        assert RepoManager.disabled_skills(workdir) == []

        [row] = grid_rows(view, "project-skills-table")
        grid_confirm_status(view, "project-skills-table", row, false)

        assert RepoManager.disabled_skills(workdir) == ["global-only"]

        html = render_async(view, 5_000)
        assert html =~ "global-only disabled for this project"
        assert [%{"enabled" => "Disabled"}] = grid_rows(html, "project-skills-table")

        :ok = ConfigManager.set_global_skills_enabled(["global-only"], false)
        [row] = grid_rows(view, "project-skills-table")
        grid_confirm_status(view, "project-skills-table", row, true)
        render_async(view, 5_000)

        assert RepoManager.disabled_skills(workdir) == []
        assert [%{name: "global-only"}] = workdir |> Catalog.build() |> Catalog.automatic()

        assert [%{"enabled" => "Enabled", "overridden" => true} = row] =
                 grid_rows(view, "project-skills-table")

        assert has_element?(view, ~s(defs #settings-grid-icon-globe[data-icon="ui:globe"]))
        grid_confirm_status(view, "project-skills-table", row, :inherit)
        render_async(view, 5_000)

        assert [%{"enabled" => "Disabled", "overridden" => false}] =
                 grid_rows(view, "project-skills-table")

        assert [] = workdir |> Catalog.build() |> Catalog.automatic()
      after
        Application.delete_env(:sigma_session, :global_skills_dir)
      end
    end)
  end

  @tag :tmp_dir
  test "project tab toggle disables a repository skill", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      workdir = Path.join(tmp_dir, "registered")
      File.mkdir_p!(workdir)
      {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")

      skill_dir = Path.join([workdir, ".agents", "skills", "repo-only"])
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

      encoded_repository = Base.url_encode64(workdir, padding: false)
      {:ok, view, _html} = live(conn, "/repository/#{encoded_repository}/skills")

      assert RepoManager.disabled_skills(workdir) == []

      [row] = grid_rows(view, "project-skills-table")
      grid_confirm_status(view, "project-skills-table", row, false)

      assert RepoManager.disabled_skills(workdir) == ["repo-only"]

      html = render(view)
      assert html =~ "repo-only disabled for this project"
      assert [%{"enabled" => "Disabled"}] = grid_rows(html, "project-skills-table")
    end)
  end

  defp set_old_file_times!(path) do
    :ok = :file.change_time(String.to_charlist(path), @old_file_time, @old_file_time)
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
end
