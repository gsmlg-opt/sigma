defmodule Sigma.Web.SettingsLiveTest do
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest

  @app_css Path.expand("../../../assets/css/app.css", __DIR__)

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

    assert class_values(active_link) =~ "bg-primary"
    assert class_values(active_link) =~ "text-primary-content"
    assert class_values(active_link) =~ "hover:!opacity-100"

    assert class_values(inactive_link) =~ "text-secondary-content"
    assert class_values(inactive_link) =~ "hover:bg-secondary-content/10"
    assert class_values(inactive_link) =~ "hover:text-secondary-content"
    refute class_values(inactive_link) =~ "text-primary-content"
  end

  test "general settings group the five configuration pages under one sidebar entry", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/settings/appearance")

    assert has_element?(view, ~s(#settings-navigation a[aria-current="location"]), "General")

    pages = [
      {"/settings/providers", "Providers"},
      {"/settings/models", "Models"},
      {"/settings/credentials", "Credentials"},
      {"/settings/system_prompt", "Context"},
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

      assert has_element?(view, "#settings-general-panel h2", label)
    end

    view |> element(~s(#settings-navigation a[href="/settings/hooks"])) |> render_click()
    assert_patch(view, "/settings/hooks")
    refute has_element?(view, "#settings-general-navigation")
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
      [credential_id] = Sigma.Session.ConfigManager.get_config()["credentials"] |> Map.keys()
      assert_settings_table(html, "credentials-table")
      assert_icon_tooltip_action(html, "credential-edit-#{credential_id}", "Edit")
      assert_icon_tooltip_action(html, "credential-delete-#{credential_id}", "Delete")

      render_click(view, "add_credential")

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

      view
      |> element("button[phx-click='edit_credential'][phx-value-id='#{credential_id}']")
      |> render_click()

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

      view
      |> element("button[phx-click='confirm_delete_credential'][phx-value-id='#{credential_id}']")
      |> render_click()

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
  test "remote source editor persists explicit model discovery", %{conn: conn, tmp_dir: dir} do
    with_agent_dir(dir, fn ->
      File.mkdir_p!(Path.join(dir, "agent"))

      File.write!(
        Path.join([dir, "agent", "auth.json"]),
        Formata.JSON.encode!(%{"fixture" => %{"type" => "api_key", "key" => "test-only"}})
      )

      {:ok, _} =
        Sigma.Session.ConfigManager.put_skill_source("remote-one", %{
          "baseUrl" => "https://skills.test",
          "credentialId" => "fixture"
        })

      refute hd(Sigma.Session.ConfigManager.skill_sources()).discovery?
      {:ok, view, _} = live(conn, "/settings/skills")
      render_async(view)

      view
      |> element("button[phx-click='edit_remote_source'][phx-value-id='remote-one']")
      |> render_click()

      view
      |> form("#remote-source-form", %{"source" => %{"discovery" => "true"}})
      |> render_submit()

      assert hd(Sigma.Session.ConfigManager.skill_sources()).discovery?
      {:ok, restored, _} = live(conn, "/settings/skills")
      render_async(restored)

      restored
      |> element("button[phx-click='edit_remote_source'][phx-value-id='remote-one']")
      |> render_click()

      assert has_element?(
               restored,
               "select[name='source[discovery]'] option[value='true'][selected]"
             )
    end)
  end

  @tag :tmp_dir
  test "global directory switch persists and hides newly added global skills", %{
    conn: conn,
    tmp_dir: dir
  } do
    previous = Application.get_env(:sigma_session, :global_skills_dir)
    global = Path.join(dir, "global")
    Application.put_env(:sigma_session, :global_skills_dir, global)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sigma_session, :global_skills_dir, previous),
        else: Application.delete_env(:sigma_session, :global_skills_dir)
    end)

    write_skill(global, "visible-marker", "Initially visible")

    with_agent_dir(dir, fn ->
      {:ok, view, _} = live(conn, "/settings/skills")
      assert render_async(view) =~ "visible-marker"
      view |> element("#load-global-skills") |> render_click()
      refute Sigma.Session.ConfigManager.load_global_skills?()
      write_skill(global, "later-marker", "Added while disabled")
      html = render_async(view)
      refute html =~ "visible-marker"
      refute html =~ "later-marker"
      {:ok, restored, _} = live(conn, "/settings/skills")
      refute render_async(restored) =~ "later-marker"
      restored |> element("#load-global-skills") |> render_click()
      assert render_async(restored) =~ "later-marker"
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
      selector = "input[aria-label='Select shared']"

      [first_id, second_id] =
        view
        |> render_async()
        |> Floki.parse_document!()
        |> Floki.attribute(selector, "id")

      refute first_id == second_id
      html = view |> element("##{second_id}") |> render_click()
      [first, second] = html |> Floki.parse_document!() |> Floki.find(selector)
      refute checked?(first)
      assert checked?(second)

      view
      |> form("#skills-filter-form", %{"skills" => %{"query" => "Second skill"}})
      |> render_change()

      refute has_element?(view, "##{first_id}")
      assert has_element?(view, "##{second_id}[checked]")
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

      assert html =~ "Loading settings data"

      html = render_async(view, 500)

      assert html =~ "Skills"
      assert html =~ ~s(id="skills-table")
      assert html =~ ~s(id="skills-search")
      assert html =~ ~s(id="skills-select-all")
      assert html =~ ~s(id="skills-clear-selection")
      assert html =~ ~s(id="skills-enable-selected")
      assert html =~ ~s(id="skills-disable-selected")
      assert html =~ "global-skill"
      assert html =~ "Global skill description"
      assert html =~ "other-skill"

      assert html
             |> Floki.parse_document!()
             |> Floki.find("td[data-label='Invocation']")
             |> Enum.map(&(Floki.text(&1) |> String.trim())) == ["Manual", "Manual"]

      assert Enum.all?(
               Sigma.Session.Skills.list_global().skills,
               &(!&1.disable_model_invocation?)
             )

      assert html =~ ~s(id="settings-remote-skill-sources")
      assert html =~ "Remote One"
      assert html =~ "Configured"
      assert html =~ "skills.example.test"
      refute html =~ global_skills_dir
      assert html =~ "global"
      assert_settings_table(html, "skills-table")
      assert_skill_enabled(html, "global-skill", true)
      assert_skill_selected(html, "global-skill", false)
      assert_select_all_checked(html, false)
      assert_skill_description_popover(html, "global-skill")
      assert_skill_name_popover(html, "global-skill")

      view
      |> element("input[aria-label='Enable global-skill']")
      |> render_click()

      html = render_async(view, 500)

      assert Sigma.Session.ConfigManager.disabled_global_skills() == ["global-skill"]
      assert_skill_enabled(html, "global-skill", false)

      view
      |> form("#skills-filter-form", %{"skills" => %{"query" => "other"}})
      |> render_change()

      html = render(view)

      assert html =~ "other-skill"
      refute has_element?(view, "input[aria-label='Enable global-skill']")
      assert_select_all_checked(html, false)

      view
      |> element("#skills-select-all")
      |> render_click()

      html = render(view)

      assert_skill_selected(html, "other-skill", true)
      assert_select_all_checked(html, true)

      view
      |> element("#skills-disable-selected")
      |> render_click()

      html = render_async(view, 500)

      assert Sigma.Session.ConfigManager.disabled_global_skills() == [
               "global-skill",
               "other-skill"
             ]

      assert html =~ "other-skill"
      refute has_element?(view, "input[aria-label='Enable global-skill']")
      assert_skill_enabled(html, "other-skill", false)
      assert_skill_selected(html, "other-skill", false)
      assert_select_all_checked(html, false)

      view
      |> element("#skills-select-all")
      |> render_click()

      html = render(view)

      assert_skill_selected(html, "other-skill", true)
      assert_select_all_checked(html, true)

      view
      |> element("#skills-enable-selected")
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

      render_click(view, "new_mcp_server")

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
      assert_settings_table(html, "mcp-servers-table")
      assert_icon_tooltip_action(html, "mcp-edit-server-github", "Edit")
      assert_icon_tooltip_action(html, "mcp-delete-server-github", "Delete")

      view
      |> element("button[phx-click='edit_mcp_server'][phx-value-id='github']")
      |> render_click()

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

      view
      |> element("button[phx-click='confirm_delete_mcp_server'][phx-value-id='github']")
      |> render_click()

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

  defp assert_settings_table(html, id) do
    tree = Floki.parse_document!(html)
    [table] = Floki.find(tree, "##{id}")
    assert class_values(table) =~ "settings-table"

    css = File.read!(@app_css)
    assert css =~ ".settings-table thead"
    assert css =~ "display: table-header-group !important;"
  end

  defp assert_icon_tooltip_action(html, id, label) do
    tree = Floki.parse_document!(html)
    [button] = Floki.find(tree, "##{id}")

    assert attr?(button, "aria-label", label)
    assert Floki.text(button) |> String.trim() == ""

    tooltip_id = "#{id}-tooltip"
    assert html =~ ~s(id="#{tooltip_id}")
    assert html =~ ~s(aria-describedby="#{tooltip_id}")
    assert html =~ ~s(anchor-name: --#{tooltip_id})
    assert html =~ ~s(position-anchor: --#{tooltip_id})

    [tooltip_el] = Floki.find(tree, "##{tooltip_id}")
    assert Floki.text(tooltip_el) |> String.trim() == label
    assert Floki.attribute(tooltip_el, "role") == ["tooltip"]
    assert Floki.attribute(tooltip_el, "popover") == ["hint"]
  end

  defp assert_skill_enabled(html, name, expected) do
    tree = Floki.parse_document!(html)
    [input] = Floki.find(tree, "input[aria-label='Enable #{name}']")
    assert checked?(input) == expected
  end

  defp assert_skill_selected(html, name, expected) do
    tree = Floki.parse_document!(html)
    [input] = Floki.find(tree, "input[aria-label='Select #{name}']")
    assert checked?(input) == expected
  end

  defp assert_select_all_checked(html, expected) do
    tree = Floki.parse_document!(html)
    [input] = Floki.find(tree, "#skills-select-all")
    assert checked?(input) == expected
  end

  defp assert_skill_description_popover(html, name) do
    tree = Floki.parse_document!(html)
    popover_id = "skill-description-#{skill_row_suffix(tree, name)}"
    [popover] = Floki.find(tree, "##{popover_id}")

    assert Floki.find(tree, "p.settings-skills-description-trigger[interestfor='#{popover_id}']") !=
             []

    assert Floki.text(popover) =~ "Global skill description"
    assert Floki.attribute(popover, "popover") == ["auto"]
    assert html =~ "settings-skills-description-cell"

    css = File.read!(@app_css)
    assert css =~ ".settings-skills-description-cell"
    assert css =~ "width: 25%;"
    assert css =~ "max-width: 25%;"
    assert css =~ "overflow: hidden;"
    assert css =~ "text-overflow: ellipsis;"
  end

  defp assert_skill_name_popover(html, name) do
    tree = Floki.parse_document!(html)
    popover_id = "skill-name-#{skill_row_suffix(tree, name)}"
    [popover] = Floki.find(tree, "##{popover_id}")
    assert Floki.find(tree, ".settings-skills-name-trigger[interestfor='#{popover_id}']") != []
    assert Floki.text(popover) =~ name
    assert Floki.attribute(popover, "popover") == ["auto"]

    css = File.read!(@app_css)
    assert css =~ ".settings-skills-name-trigger"
  end

  defp skill_row_suffix(tree, name) do
    ["skill-select-" <> suffix] =
      Floki.attribute(tree, "input[aria-label='Select #{name}']", "id")

    suffix
  end

  defp class_values({_tag, attrs, _children}) do
    attrs
    |> List.keyfind("class", 0, {"class", ""})
    |> elem(1)
  end

  defp checked?({_tag, attrs, _children}) do
    Enum.any?(attrs, fn
      {"checked", _value} -> true
      _ -> false
    end)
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
