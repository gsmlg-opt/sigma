defmodule Sigma.Web.SettingsLiveTest do
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest

  import Sigma.Web.DataGridCase

  test "context page edits AGENTS.md and shows readonly system prompt", %{conn: conn} do
    {:ok, view, html} = live(conn, "/settings/system_prompt")

    assert html =~ "Context"

    assert has_element?(view, ~s(#context-tabs [role="tab"][aria-selected="true"]), "AGENTS.md")

    assert has_element?(
             view,
             ~s(#context-tabs [role="tab"][aria-selected="false"]),
             "System Prompt"
           )

    assert has_element?(
             view,
             # system-prompt-editor[phx-update="ignore"])
             ~s([data-panel-name="agents-md"]:not([hidden])
           )

    assert has_element?(
             view,
             ~s([data-panel-name="system-prompt"][hidden] #system-prompt-preview el-dm-markdown)
           )

    refute has_element?(view, ~s([data-panel-name="system-prompt"] form))
    assert html =~ "You are Sigma, an Elixir-based AI coding agent."
    assert html =~ "{{inject_memory}}"
    assert html =~ "{{inject_git_context}}"
  end

  test "settings sidebar uses the Duskmoon icon rail and readable active colors", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/settings/mcp")

    tree = Floki.parse_document!(html)
    [nav] = Floki.find(tree, ~s(nav#settings-navigation[phx-hook="DuskmoonLeftMenu"]))

    assert [_] =
             Floki.find(nav, ~s(button[data-left-menu-toggle][aria-expanded="true"]))

    [active_link] = Floki.find(nav, ~s(a[href="/settings/mcp"][aria-current="page"]))
    [inactive_link] = Floki.find(nav, ~s(a[href="/settings/skills"]))

    assert [_] = Floki.find(active_link, "[data-left-menu-label]")

    assert [_] =
             Floki.find(active_link, ~s(svg[data-icon="ui:server-network"][aria-hidden="true"]))

    assert [_] = Floki.find(inactive_link, ~s(svg[data-icon="ui:sparkles"]))
    assert [] = Floki.find(tree, ~s([data-icon-missing], [data-icon-provider^="legacy-"]))

    assert class_values(active_link) =~ "bg-primary"
    assert class_values(active_link) =~ "text-primary-content"
    assert class_values(active_link) =~ "hover:!opacity-100"

    assert class_values(inactive_link) =~ "text-secondary-content"
    assert class_values(inactive_link) =~ "hover:bg-secondary-content/10"
    assert class_values(inactive_link) =~ "hover:text-secondary-content"
    refute class_values(inactive_link) =~ "text-primary-content"
  end

  test "general settings group the configuration pages under one sidebar entry", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/settings/appearance")

    assert has_element?(view, ~s(#settings-navigation a[aria-current="location"]), "General")

    pages = [
      {"/settings/providers", "Providers"},
      {"/settings/models", "Models"},
      {"/settings/credentials", "Credentials"},
      {"/settings/system_prompt", "Context"},
      {"/settings/session-titles", "Session Titles"},
      {"/settings/appearance", "Appearance"}
    ]

    for {path, label} <- pages do
      refute has_element?(view, "#settings-navigation a", label)
      view |> element(~s(#settings-general-navigation a[href="#{path}"])) |> render_click()
      assert_patch(view, path)
      render_async(view, 2000)

      assert has_element?(
               view,
               ~s(#settings-general-navigation a[href="#{path}"][aria-current="page"]),
               label
             )

      heading = if label == "Session Titles", do: "Automatic session titles", else: label
      assert has_element?(view, "#settings-general-panel h2", heading)
    end

    view |> element(~s(#settings-navigation a[href="/settings/hooks"])) |> render_click()
    assert_patch(view, "/settings/hooks")
    refute has_element?(view, "#settings-general-navigation")
  end

  @tag :tmp_dir
  test "appearance segments switch and persist the selected theme", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      {:ok, view, _html} = live(conn, "/settings/appearance")
      assert has_element?(view, "#appearance-theme-form.segment-control")
      view |> element("button[phx-value-theme='moonlight']") |> render_click()
      assert has_element?(view, "button[phx-value-theme='moonlight'][aria-pressed='true']")
      assert Sigma.Session.ConfigManager.get_theme() == "moonlight"

      {:ok, reopened, _html} = live(conn, "/settings/appearance")
      assert has_element?(reopened, "button[phx-value-theme='moonlight'][aria-pressed='true']")
    end)
  end

  @tag :tmp_dir
  test "hooks settings form has a recovery id", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      {:ok, _view, html} = live(conn, "/settings/hooks")

      assert html =~ "Hooks"
      assert html =~ ~s(id="settings-hooks-form")
    end)
  end

  @tag :tmp_dir
  test "provider cards identify Backplane by connection kind only", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      for {name, kind} <- [{"Gateway", "backplane"}, {"Backplane alias", "custom"}] do
        {:ok, _} =
          Sigma.Session.ConfigManager.add_provider(%{
            "name" => name,
            "api_type" => "openai",
            "kind" => kind
          })
      end

      {:ok, view, _} = live(conn, "/settings/providers")
      document = view |> render_async() |> Floki.parse_document!()
      titles = Floki.find(document, "#providers-list .card-title")
      assert length(titles) == 2

      assert [marked] =
               Enum.filter(titles, fn title ->
                 Floki.find(title, ~s(svg[data-icon="brand:backplane"][aria-hidden="true"])) != []
               end)

      assert marked |> Floki.text() |> String.trim() == "Gateway"
    end)
  end

  @tag :tmp_dir
  test "provider connections stay independent from models", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      {:ok, view, _} = live(conn, "/settings/providers")
      render_async(view)
      render_click(view, "add_provider")
      html = render(view)
      refute html =~ "Current Model"
      refute html =~ "provider[model]"
      refute html =~ "openai-completions"

      html =
        render_submit(view, "save_provider", %{
          "provider" => %{"name" => "Retired transport", "api_type" => "openai-completions"}
        })

      assert html =~ "Choose Anthropic or OpenAI Responses."
      assert Sigma.Session.ConfigManager.get_config()["providers"] == %{}

      render_submit(view, "save_provider", %{
        "provider" => %{
          "name" => "Backplane connection",
          "api_type" => "openai",
          "kind" => "backplane",
          "service_origin" => "https://services.example",
          "base_url" => "https://llm.example/v1"
        }
      })

      html = render_async(view, 500)
      assert html =~ "Backplane connection"
      assert html =~ "https://services.example"
      assert html =~ "https://llm.example/v1"
      refute html =~ "set_active_provider"
      [provider] = Map.values(Sigma.Session.ConfigManager.get_config()["providers"])
      assert provider["kind"] == "backplane"
      assert provider["service_origin"] == "https://services.example"
      assert Sigma.Session.Models.list() == []
    end)
  end

  @tag :tmp_dir
  test "editing a connection preserves models and credential authentication", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      {:ok, config} =
        Sigma.Session.ConfigManager.add_credential("Provider key", "secret-provider-key")

      [credential_id] = Map.keys(config["credentials"])

      {:ok, config} =
        Sigma.Session.ConfigManager.add_provider(%{
          "name" => "Editable connection",
          "api_type" => "openai",
          "credential_id" => credential_id
        })

      [provider_id] = Map.keys(config["providers"])

      {:ok, _} =
        Sigma.Session.Models.add(provider_id, [
          %{"id" => "kept-model", "defaultContextLimit" => 42000}
        ])

      {:ok, _} = Sigma.Session.Models.set_default(provider_id, "kept-model")
      {:ok, view, _} = live(conn, "/settings/providers")
      html = render_async(view, 1000)
      assert html =~ "Provider key"
      refute html =~ "kept-model"
      refute html =~ "secret-provider-key"
      render_click(view, "edit_provider", %{"id" => provider_id})

      html =
        render_change(view, "change_provider_form", %{
          "provider" => %{"auth_type" => "custom_header", "auth_header_name" => "X-Token"}
        })

      assert html =~ "provider[auth_header_name]"
      render_submit(view, "save_provider", %{"provider" => %{"name" => "Renamed connection"}})
      config = Sigma.Session.ConfigManager.get_config()
      assert config["providers"][provider_id]["auth_type"] == "custom_header"
      assert config["providers"][provider_id]["auth_header_name"] == "X-Token"
      assert config["providers"][provider_id]["credential_id"] == credential_id

      assert [%{model_id: "kept-model", default_context_limit: 42000}] =
               Sigma.Session.Models.list()

      assert config["default_model_id"] == "kept-model"
      render_async(view, 1000)
      render_click(view, "edit_provider", %{"id" => provider_id})

      render_change(view, "change_provider_form", %{
        "provider" => %{"api_type" => "anthropic", "auth_type" => "custom_header"}
      })

      render_submit(view, "save_provider", %{"provider" => %{"auth_type" => "x-api-key"}})

      assert Sigma.Session.ConfigManager.get_config()["providers"][provider_id]["auth_type"] ==
               "x-api-key"

      render_async(view, 1000)
      render_click(view, "confirm_delete_provider", %{"id" => provider_id})
      assert render(view) =~ "Delete Provider"
      assert Map.has_key?(Sigma.Session.ConfigManager.get_config()["providers"], provider_id)
      render_click(view, "delete_provider", %{"id" => provider_id})
      assert render(view) =~ "Remove these references before deleting"
      assert render(view) =~ "kept-model"
      assert Map.has_key?(Sigma.Session.ConfigManager.get_config()["providers"], provider_id)
      {:ok, _} = Sigma.Session.Models.remove(provider_id, "kept-model")
      render_async(view, 1000)
      render_click(view, "delete_provider", %{"id" => provider_id})
      render_async(view, 1000)
      refute Map.has_key?(Sigma.Session.ConfigManager.get_config()["providers"], provider_id)
    end)
  end

  @tag :tmp_dir
  test "manages credentials with modal forms and delete confirmation", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      {:ok, _} = Sigma.Session.ConfigManager.add_credential("GitHub Token", "secret-token")

      {:ok, view, html} = live(conn, "/settings/credentials")

      assert html =~ "Loading settings data"

      html = render_async(view, 500)

      assert html =~ ~s(id="credentials-table")
      assert html =~ "GitHub Token"
      assert html =~ "********oken"
      refute html =~ "secret-token"

      assert [%{"name" => "GitHub Token", "preview" => "********oken"}] =
               grid_rows(html, "credentials-table")

      request = grid_query(view, "credentials-table", %{"keyword" => "GITHUB"})

      assert_push_event(view, "data_grid.update", %{
        id: "credentials-table",
        requestId: ^request,
        props: %{rowCount: 1}
      })

      grid_query(view, "credentials-table", %{"keyword" => "********oken"})
      assert grid_rows(view, "credentials-table") == []

      grid_query(view, "credentials-table", %{
        "keyword" => "",
        "filters" => [%{"columnId" => "name", "operator" => "eq", "value" => "github token"}]
      })

      assert [%{"name" => "GitHub Token"}] = grid_rows(view, "credentials-table")

      request =
        grid_query(view, "credentials-table", %{
          "filters" => [%{"columnId" => "preview", "operator" => "contains", "value" => "oken"}]
        })

      assert_push_event(view, "data_grid.update", %{
        requestId: ^request,
        props: %{error: "Invalid search or page."}
      })

      assert [%{"name" => "GitHub Token"}] = grid_rows(view, "credentials-table")
      grid_query(view, "credentials-table", %{"filters" => []})

      assert %{
               "showTotal" => "range",
               "toolbarActions" => [%{"name" => "add_credential", "primary" => true}]
             } = grid_snapshot(view, "credentials-table")

      grid_toolbar_action(view, "credentials-table", "add_credential")

      new_credential_html = render(view)

      assert new_credential_html =~ "New Credential"
      assert new_credential_html =~ ~s(id="credential-settings-modal")
      assert new_credential_html =~ ~s(id="credential-settings-form")

      render_submit(view, "save_credential", %{
        "credential" => %{
          "mode" => "new",
          "id" => "",
          "name" => "OpenAI Token",
          "key" => "openai-secret"
        }
      })

      html = render_async(view, 500)

      assert html =~ "OpenAI Token"
      assert html =~ "********cret"

      config = Sigma.Session.ConfigManager.get_config()
      credential_id = credential_id_by_name(config["credentials"], "OpenAI Token")

      render_click(view, "edit_credential", %{"id" => credential_id})

      edit_credential_html = render(view)

      assert edit_credential_html =~ "Edit Credential"
      assert edit_credential_html =~ "OpenAI Token"
      assert edit_credential_html =~ "openai-secret"

      render_submit(view, "save_credential", %{
        "credential" => %{
          "mode" => "edit",
          "id" => credential_id,
          "name" => "Anthropic Token",
          "key" => "anthropic-secret"
        }
      })

      html = render_async(view, 500)

      assert html =~ "Anthropic Token"
      assert html =~ "********cret"
      refute html =~ "OpenAI Token"

      render_click(view, "confirm_delete_credential", %{"id" => credential_id})

      delete_credential_html = render(view)

      assert delete_credential_html =~ "Delete Credential"
      assert delete_credential_html =~ "Anthropic Token"

      view
      |> element("button[phx-click='delete_credential'][phx-value-id='#{credential_id}']")
      |> render_click()

      html = render_async(view, 500)

      refute html =~ "Anthropic Token"
      refute Map.has_key?(Sigma.Session.ConfigManager.get_config()["credentials"], credential_id)
    end)
  end

  @tag :tmp_dir
  test "source modal remembers the saved remote connection and its settings", %{
    conn: conn,
    tmp_dir: dir
  } do
    with_agent_dir(dir, fn ->
      {:ok, _} =
        Sigma.Session.ConfigManager.put_skill_source("remote-one", %{
          "baseUrl" => "https://skills.test",
          "offline" => true,
          "discovery" => true
        })

      {:ok, view, _} = live(conn, "/settings/skills")
      render_async(view, 2000)
      refute render(view) =~ "https://skills.test"
      view |> element("#configure-skills") |> render_click()
      assert has_element?(view, "#skill-source-form", "https://skills.test")
      view |> form("#skill-source-form", %{"source" => %{"mode" => "local"}}) |> render_submit()

      assert [%{enabled?: false}] = Sigma.Session.ConfigManager.skill_sources()
      {:ok, restored, _} = live(conn, "/settings/skills")
      restored |> element("#configure-skills") |> render_click()

      restored
      |> form("#skill-source-form", %{"source" => %{"mode" => "remote"}})
      |> render_change()

      assert has_element?(restored, "#skill-source-form", "https://skills.test")
      restored |> form("#skill-source-form") |> render_submit()

      assert [%{source_id: "remote-one", enabled?: true, offline?: true, discovery?: true}] =
               Sigma.Session.ConfigManager.skill_sources()
    end)
  end

  @tag :tmp_dir
  test "same-named skills have independent row selection", %{conn: conn, tmp_dir: tmp_dir} do
    global = Path.join(tmp_dir, "global")
    write_skill(Path.join(global, "first"), "shared", "First skill")
    write_skill(Path.join(global, "second"), "shared", "Second skill")

    previous = Application.fetch_env(:sigma_session, :global_skills_dir)
    Application.put_env(:sigma_session, :global_skills_dir, global)

    on_exit(fn ->
      case previous do
        {:ok, dir} -> Application.put_env(:sigma_session, :global_skills_dir, dir)
        :error -> Application.delete_env(:sigma_session, :global_skills_dir)
      end
    end)

    with_agent_dir(tmp_dir, fn ->
      {:ok, view, _html} = live(conn, "/settings/skills")
      [first, second] = render_async(view, 1000) |> grid_rows("skills-table")

      assert first["name"] == second["name"] && first["id"] != second["id"]

      render_click(view, "toggle_skill_selection", %{
        "source-id" => second["source_id"],
        "skill-id" => second["skill_id"],
        "selected" => "true"
      })

      assert [%{"selected" => false}, %{"selected" => true}] = grid_rows(view, "skills-table")

      selected_id = second["id"]
      grid_query(view, "skills-table", %{"pageSize" => 1, "pageIndex" => 1})
      assert [%{"id" => ^selected_id, "selected" => true}] = grid_rows(view, "skills-table")

      assert %{"checked" => false, "indeterminate" => true, "disabled" => false} =
               Enum.find_value(
                 grid_snapshot(view, "skills-table")["columns"],
                 & &1["selectionHeader"]
               )

      grid_query(view, "skills-table", %{"keyword" => second["description"], "pageIndex" => 0})
      assert [%{"id" => ^selected_id, "selected" => true}] = grid_rows(view, "skills-table")
    end)
  end

  @tag :tmp_dir
  test "shows globally discovered skills", %{conn: conn, tmp_dir: tmp_dir} do
    global_skills_dir = Path.join([tmp_dir, ".agents", "skills"])
    write_skill(global_skills_dir, "global-skill", "Global skill description")
    write_skill(global_skills_dir, "other-skill", "Another capability")

    previous = Application.get_env(:sigma_session, :global_skills_dir)
    Application.put_env(:sigma_session, :global_skills_dir, global_skills_dir)

    on_exit(fn ->
      if previous do
        Application.put_env(:sigma_session, :global_skills_dir, previous)
      else
        Application.delete_env(:sigma_session, :global_skills_dir)
      end
    end)

    with_agent_dir(tmp_dir, fn ->
      File.mkdir_p!(Path.join(tmp_dir, "agent"))

      File.write!(
        Path.join([tmp_dir, "agent", "settings.json"]),
        Formata.JSON.encode!(%{
          "skillSources" => %{
            "remote-one" => %{
              "kind" => "backplane",
              "name" => "Remote One",
              "enabled" => false,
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

      {:ok, view, html} = live(conn, "/settings/skills")

      refute html =~ "Loading settings data"

      html = render_async(view, 500)

      assert html =~ "Skills"
      assert html =~ ~s(id="skills-table")
      assert html =~ ~s(id="skills-clear-selection")
      assert html =~ ~s(id="skills-enable-selected")
      assert html =~ ~s(id="skills-disable-selected")
      assert html =~ "global-skill"
      assert html =~ "Global skill description"
      assert html =~ "other-skill"

      columns = grid_snapshot(html, "skills-table")["columns"]
      refute Enum.any?(columns, &(&1["id"] == "invocation"))
      assert Enum.any?(columns, &(&1["id"] == "disable_model_invocation"))

      assert Enum.map(grid_rows(html, "skills-table"), & &1["disable_model_invocation"]) ==
               ["false", "false"]

      assert Enum.all?(
               Sigma.Session.Skills.list_global().skills,
               &(!&1.disable_model_invocation?)
             )

      assert html =~ ~s(id="skill-source-settings")
      refute html =~ "Remote One"
      refute html =~ "skills.example.test"
      refute html =~ global_skills_dir
      assert html =~ "global"
      assert_skill_enabled(html, "global-skill", true)
      assert_skill_selected(html, "global-skill", false)
      assert_select_all_checked(html, false)

      assert %{"description" => "Global skill description"} =
               find_skill(html, "global-skill")

      write_skill(global_skills_dir, "new-on-disk", "Only visible after refreshing")

      render_click(view, "toggle_skill", %{
        "key" => find_skill(html, "global-skill")["id"],
        "enabled" => "false"
      })

      html = render_async(view, 500)

      assert Sigma.Session.ConfigManager.disabled_global_skills() == ["global-skill"]
      assert_skill_enabled(html, "global-skill", false)
      refute find_skill(view, "new-on-disk")

      {:ok, reopened, _} = live(conn, "/settings/skills")
      render_async(reopened, 2000)
      assert find_skill(reopened, "global-skill")
      refute find_skill(reopened, "new-on-disk")
      reopened |> element("#refresh-skills") |> render_click()
      assert render_async(reopened, 2000) =~ "new-on-disk"

      grid_query(view, "skills-table", %{
        "keyword" => "skill",
        "filters" => [%{"columnId" => "name", "operator" => "eq", "value" => "other-skill"}]
      })

      html = render(view)

      assert html =~ "other-skill"
      refute find_skill(view, "global-skill")
      assert_select_all_checked(html, false)

      render_click(view, "toggle_visible_skill_selection", %{"selected" => "true"})

      html = render(view)

      assert_skill_selected(html, "other-skill", true)
      assert_select_all_checked(html, true)

      view
      |> element("#skills-disable-selected-confirm")
      |> render_click()

      html = render_async(view, 500)

      assert Sigma.Session.ConfigManager.disabled_global_skills() == [
               "global-skill",
               "other-skill"
             ]

      assert html =~ "other-skill"
      refute find_skill(view, "global-skill")
      assert_skill_enabled(html, "other-skill", false)
      assert_skill_selected(html, "other-skill", false)
      assert_select_all_checked(html, false)

      render_click(view, "toggle_visible_skill_selection", %{"selected" => "true"})

      html = render(view)

      assert_skill_selected(html, "other-skill", true)
      assert_select_all_checked(html, true)

      view
      |> element("#skills-enable-selected-confirm")
      |> render_click()

      html = render_async(view, 500)

      assert Sigma.Session.ConfigManager.disabled_global_skills() == ["global-skill"]
      assert html =~ "other-skill"
      assert_skill_enabled(html, "other-skill", true)
    end)
  end

  @tag :tmp_dir
  test "configures global MCP servers in mcp.json", %{conn: conn, tmp_dir: tmp_dir} do
    with_agent_dir(tmp_dir, fn ->
      {:ok, _} = Sigma.Session.ConfigManager.add_credential("GitHub Token", "secret-token")
      [credential_id] = Sigma.Session.ConfigManager.get_config()["credentials"] |> Map.keys()

      {:ok, view, html} = live(conn, "/settings/mcp")

      assert html =~ "Loading settings data"

      html = render_async(view, 500)

      assert html =~ "MCP Servers"
      assert html =~ Sigma.Session.ConfigManager.mcp_file()

      assert %{
               "emptyMessage" => "No MCP servers configured",
               "rows" => [],
               "toolbarActions" => [%{"name" => "new_mcp_server", "primary" => true}]
             } = grid_snapshot(view, "mcp-servers-table")

      grid_toolbar_action(view, "mcp-servers-table", "new_mcp_server")

      new_server_html = render(view)

      assert new_server_html =~ "New MCP Server"
      assert new_server_html =~ "Args"
      assert new_server_html =~ "Env"
      refute new_server_html =~ "Headers"

      render_submit(view, "save_mcp_server", %{
        "mcp" => %{
          "mode" => "new",
          "original_id" => "",
          "id" => "github",
          "type" => "stdio",
          "command" => "npx",
          "args" => %{
            "key" => ["-y", "--token"],
            "value" => ["@modelcontextprotocol/server-github", ""],
            "credential_id" => ["", credential_id]
          },
          "env" => %{
            "key" => ["GITHUB_PERSONAL_ACCESS_TOKEN"],
            "value" => [""],
            "credential_id" => [credential_id]
          }
        }
      })

      saved = Sigma.Session.ConfigManager.mcp_file() |> File.read!() |> Formata.JSON.decode!()
      credential_ref = "{{credential:#{credential_id}}}"

      assert %{
               "mcpServers" => %{
                 "github" => %{
                   "type" => "stdio",
                   "command" => "npx",
                   "args" => [
                     "-y",
                     "@modelcontextprotocol/server-github",
                     "--token",
                     ^credential_ref
                   ],
                   "env" => %{
                     "GITHUB_PERSONAL_ACCESS_TOKEN" => ^credential_ref
                   }
                 }
               }
             } = saved

      refute Map.has_key?(saved["mcpServers"]["github"], "headers")

      html = render_async(view, 500)
      assert html =~ ~s(id="mcp-servers-table")
      grid_query(view, "mcp-servers-table", %{"keyword" => "server-github"})

      assert [%{"id" => "github", "linked_values" => "4 args · 1 env"}] =
               grid_rows(view, "mcp-servers-table")

      grid_query(view, "mcp-servers-table", %{"keyword" => ""})

      render_click(view, "edit_mcp_server", %{"id" => "github"})

      render_change(view, "change_mcp_form", %{
        "mcp" => %{
          "type" => "http",
          "headers" => %{
            "key" => ["Authorization"],
            "value" => [""],
            "credential_id" => [credential_id]
          }
        }
      })

      http_form_html = render(view)

      assert http_form_html =~ "Headers"
      assert http_form_html =~ "Auth Type"
      assert http_form_html =~ ~s(name="mcp[auth_type]")
      refute http_form_html =~ "Args"
      assert http_form_html =~ "Using credential"

      http_form_tree = Floki.parse_document!(http_form_html)

      hidden_values =
        http_form_tree
        |> Floki.find(~s(input[type="hidden"]))
        |> Enum.filter(&attr?(&1, "name", "mcp[headers][value][]"))

      assert Enum.any?(hidden_values, &attr?(&1, "value", ""))

      disabled_values =
        http_form_tree
        |> Floki.find("input")
        |> Enum.filter(&attr?(&1, "name", "mcp[headers][value][]"))

      assert Enum.any?(disabled_values, &disabled?/1)

      render_submit(view, "save_mcp_server", %{
        "mcp" => %{
          "mode" => "edit",
          "original_id" => "github",
          "id" => "github",
          "type" => "http",
          "url" => "https://api.githubcopilot.com/mcp",
          "auth_type" => "custom_header",
          "auth_header_name" => "X-API-Key",
          "auth_value" => "",
          "auth_credential_id" => credential_id,
          "headers" => %{
            "key" => ["X-Trace"],
            "value" => ["trace-id"],
            "credential_id" => [""]
          }
        }
      })

      saved = Sigma.Session.ConfigManager.mcp_file() |> File.read!() |> Formata.JSON.decode!()

      assert %{
               "mcpServers" => %{
                 "github" => %{
                   "type" => "http",
                   "url" => "https://api.githubcopilot.com/mcp",
                   "authType" => "custom_header",
                   "authHeaderName" => "X-API-Key",
                   "headers" => %{
                     "X-API-Key" => ^credential_ref,
                     "X-Trace" => "trace-id"
                   }
                 }
               }
             } = saved

      refute Map.has_key?(saved["mcpServers"]["github"], "command")
      refute Map.has_key?(saved["mcpServers"]["github"], "args")
      refute Map.has_key?(saved["mcpServers"]["github"], "env")

      assert render_async(view, 500) =~ "http: https://api.githubcopilot.com/mcp"

      render_click(view, "confirm_delete_mcp_server", %{"id" => "github"})

      delete_modal_html = render(view)

      assert delete_modal_html =~ "Delete MCP Server"
      assert delete_modal_html =~ "github"

      view
      |> element("button[phx-click='delete_mcp_server'][phx-value-id='github']")
      |> render_click()

      saved = Sigma.Session.ConfigManager.mcp_file() |> File.read!() |> Formata.JSON.decode!()
      assert saved["mcpServers"] == %{}
    end)
  end

  @tag :tmp_dir
  test "switching between settings tabs via live_patch does not crash", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    with_agent_dir(tmp_dir, fn ->
      {:ok, _} = Sigma.Session.ConfigManager.add_credential("Test Key", "secret-test-key")

      {:ok, view, _} = live(conn, "/settings/providers")
      render_async(view, 500)

      assert render_patch(view, ~p"/settings/credentials") =~ "Settings"
      html = render_async(view, 500)
      assert html =~ "Test Key"
      assert html =~ "API Credentials"

      assert render_patch(view, ~p"/settings/mcp") =~ "Settings"
      html = render_async(view, 500)
      assert html =~ "MCP Servers"

      assert render_patch(view, ~p"/settings/providers") =~ "Settings"
      html = render_async(view, 500)
      assert html =~ "AI Providers"
    end)
  end

  defp write_skill(global_skills_dir, name, description) do
    skill_dir = Path.join(global_skills_dir, name)
    File.mkdir_p!(skill_dir)

    File.write!(
      Path.join(skill_dir, "SKILL.md"),
      """
      ---
      name: #{name}
      description: #{description}
      ---
      Use this skill.
      """
    )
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

  defp attr?({_tag, attrs, _children}, name, value), do: {name, value} in attrs

  defp find_skill(view_or_html, name),
    do: Enum.find(grid_rows(view_or_html, "skills-table"), &(&1["name"] == name))

  defp assert_skill_enabled(html, name, expected) do
    assert find_skill(html, name)["enabled"] == if(expected, do: "Enabled", else: "Disabled")
  end

  defp assert_skill_selected(html, name, expected) do
    assert find_skill(html, name)["selected"] == expected
  end

  defp assert_select_all_checked(html, expected) do
    columns = grid_snapshot(html, "skills-table")["columns"]

    assert %{"id" => "skills-select-all", "checked" => ^expected} =
             Enum.find_value(columns, & &1["selectionHeader"])
  end

  defp class_values({_tag, attrs, _children}) do
    attrs
    |> List.keyfind("class", 0, {"class", ""})
    |> elem(1)
  end

  defp credential_id_by_name(credentials, name) do
    credentials
    |> Enum.find_value(fn
      {id, %{"name" => ^name}} -> id
      _ -> nil
    end)
  end

  defp disabled?({_tag, attrs, _children}) do
    Enum.any?(attrs, fn
      {"disabled", value} -> value in ["", "true", "disabled"]
      _ -> false
    end)
  end
end
