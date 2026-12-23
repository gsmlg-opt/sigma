defmodule Sigma.Web.SettingsServicesLiveTest do
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Sigma.Web.DataGridCase
  alias Sigma.Session.ConfigManager

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:sigma_session, :agent_dir)
    previous_opts = Application.get_env(:sigma_session, :remote_skill_source_options)
    previous_local = Application.get_env(:sigma_session, :global_skills_dir)
    Application.put_env(:sigma_session, :agent_dir, Path.join(tmp_dir, "agent"))
    Application.put_env(:sigma_session, :global_skills_dir, Path.join(tmp_dir, "no-local-skills"))

    on_exit(fn ->
      restore(:agent_dir, previous)
      restore(:remote_skill_source_options, previous_opts)
      restore(:global_skills_dir, previous_local)
    end)

    {:ok, config} = ConfigManager.add_credential("Shared service credential", "never-in-dom")
    [credential_id] = Map.keys(config["credentials"])

    {:ok, config} =
      ConfigManager.add_provider(%{
        "name" => "Shared Backplane",
        "api_type" => "openai",
        "kind" => "backplane",
        "service_origin" => "https://services.example",
        "base_url" => "https://llm.example/v1",
        "credential_id" => credential_id
      })

    [provider_id] = Map.keys(config["providers"])
    %{provider_id: provider_id}
  end

  test "MCP inherits provider service and saves only its own URL override", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, view, _} = live(conn, "/settings/mcp")
    render_async(view, 1000)
    render_click(view, "new_mcp_server")

    html =
      render_change(view, "change_mcp_form", %{
        "mcp" => %{"type" => "http", "source" => "provider", "provider_id" => pid}
      })

    assert html =~ "https://services.example/mcp"
    assert html =~ "Shared service credential"
    refute html =~ "never-in-dom"

    render_submit(view, "save_mcp_server", %{
      "mcp" => %{
        "id" => "shared",
        "override_enabled" => "true",
        "url_override" => "https://override.example/mcp"
      }
    })

    server = ConfigManager.list_mcp_servers()["shared"]
    assert server["providerId"] == pid
    assert server["urlOverride"] == "https://override.example/mcp"
    refute inspect(server) =~ "never-in-dom"
    assert ConfigManager.get_config()["providers"][pid]["base_url"] == "https://llm.example/v1"

    assert ConfigManager.get_config()["providers"][pid]["service_origin"] ==
             "https://services.example"

    render_async(view, 1000)
    render_click(view, "edit_mcp_server", %{"id" => "shared"})
    render_submit(view, "save_mcp_server", %{"mcp" => %{"override_enabled" => "false"}})
    refute Map.has_key?(ConfigManager.list_mcp_servers()["shared"], "urlOverride")
    render_async(view, 1000)
    render_click(view, "edit_mcp_server", %{"id" => "shared"})

    render_submit(view, "save_mcp_server", %{
      "mcp" => %{"source" => "standalone", "url" => "https://standalone.example/mcp"}
    })

    standalone = ConfigManager.list_mcp_servers()["shared"]
    refute Map.has_key?(standalone, "providerId")
    assert standalone["url"] == "https://standalone.example/mcp"
  end

  test "a remote source draft can be saved after fixing its provider in another tab", %{
    conn: conn,
    provider_id: pid
  } do
    credential_id = ConfigManager.get_config()["providers"][pid]["credential_id"]
    {:ok, _} = ConfigManager.update_provider(pid, %{"credential_id" => "missing-credential"})

    {:ok, view, _} = live(conn, "/settings/skills")
    render_async(view, 2000)
    view |> element("#configure-skills") |> render_click()

    view |> form("#skill-source-form", %{"source" => %{"mode" => "remote"}}) |> render_change()

    view
    |> form("#skill-source-form", %{"source" => %{"provider_id" => pid}})
    |> render_change()

    assert has_element?(view, "#skill-source-form", "Select a credential for this provider")

    assert has_element?(
             view,
             "#skill-source-form a[href='/settings/providers'][target='_blank']"
           )

    assert has_element?(view, "#skill-source-form button[type='submit'][disabled]")

    {:ok, providers, _} = live(conn, "/settings/providers")
    render_async(providers, 2000)
    providers |> element("#provider-edit-#{pid}") |> render_click()

    providers
    |> form("#provider-settings-form", %{"provider" => %{"credential_id" => credential_id}})
    |> render_submit()

    assert {:ok, %{credential_id: ^credential_id}} =
             Sigma.Session.Providers.resolve_service(pid, :skills)

    form =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find("#skill-source-form")
      |> Floki.text()

    assert form =~ "Shared service credential"
    refute has_element?(view, "#skill-source-form button[type='submit'][disabled]")
    view |> form("#skill-source-form") |> render_submit()
    assert [%{source_id: "backplane", provider_id: ^pid}] = ConfigManager.skill_sources()
  end

  test "saves and loads a remote source with no provider credential", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, _} = ConfigManager.update_provider(pid, %{"credential_id" => ""})
    owner = self()

    Application.put_env(:sigma_session, :remote_skill_source_options,
      transport: fn request ->
        send(owner, {:catalog_headers, request.headers})
        {:ok, %{status: 200, body: ~s({"protocol_version":"1","data":[],"next_cursor":null})}}
      end
    )

    {:ok, view, _} = live(conn, "/settings/skills")
    render_async(view, 2000)
    view |> element("#configure-skills") |> render_click()

    view |> form("#skill-source-form", %{"source" => %{"mode" => "remote"}}) |> render_change()

    view
    |> form("#skill-source-form", %{"source" => %{"provider_id" => pid}})
    |> render_change()

    assert has_element?(view, "#skill-source-form", "Credential: None")
    view |> form("#skill-source-form") |> render_submit()

    assert [%{source_id: "backplane", credential_id: "", provider_id: ^pid}] =
             ConfigManager.skill_sources()

    assert render_async(view, 2000) =~ "No skills found"
    assert_receive {:catalog_headers, headers}
    refute Map.has_key?(headers, "authorization")
  end

  test "switches between exclusive sources, previews skill files, and bulk updates remote skills",
       %{
         conn: conn,
         provider_id: pid,
         tmp_dir: tmp_dir
       } do
    owner = self()
    previous = Application.get_env(:sigma_session, :global_skills_dir)
    local = Path.join(tmp_dir, "local")
    Application.put_env(:sigma_session, :global_skills_dir, local)
    on_exit(fn -> restore(:global_skills_dir, previous) end)
    local_skill = Path.join(local, "local-skill")
    File.mkdir_p!(local_skill)
    File.write!(Path.join(local_skill, "notes.md"), "# Local notes")

    File.write!(
      Path.join(local_skill, "SKILL.md"),
      "---\nname: local-skill\ndescription: Local skill\ndisable-model-invocation: true\n---\n# Local instructions"
    )

    remote = Path.join(tmp_dir, "review")
    File.mkdir_p!(remote)
    File.write!(Path.join(remote, "notes.md"), "# Remote notes")

    File.write!(
      Path.join(remote, "SKILL.md"),
      "---\nname: review\ndescription: Review code\ndisable-model-invocation: true\n---\n# Remote instructions"
    )

    assert {:ok, bundle} =
             Backplane.SkillProtocol.Bundle.pack(remote, Path.join(tmp_dir, "review.tar.gz"),
               ref: %Backplane.SkillProtocol.SkillRef{
                 source_id: "backplane",
                 skill_id: "review",
                 revision: "r1"
               }
             )

    review = %{
      "skill_id" => "review",
      "name" => "Remote Review",
      "description" => "Review code",
      "revision" => "r1",
      "artifact_digest" => bundle.manifest.artifact_digest,
      "publication_status" => "ready"
    }

    Application.put_env(:sigma_session, :remote_skill_source_options,
      max_attempts: 1,
      transport: fn request ->
        uri = URI.parse(request.url)
        query = URI.decode_query(uri.query || "")
        send(owner, {:catalog_request, uri.path, query})

        body =
          case {uri.path, query["cursor"]} do
            {"/skill-protocol/v1/artifact", nil} ->
              File.read!(bundle.archive_path)

            {"/skill-protocol/v1/resolve", nil} ->
              Formata.JSON.encode!(Backplane.SkillProtocol.Wire.manifest_map(bundle.manifest))

            {"/skill-protocol/v1/catalog", "next-page"} ->
              Formata.JSON.encode!(%{
                "protocol_version" => "1",
                "data" => [
                  %{
                    "skill_id" => "second",
                    "name" => "Second Remote",
                    "publication_status" => "ready"
                  },
                  %{
                    "skill_id" => "pending",
                    "name" => "Pending Remote",
                    "publication_status" => "pending"
                  }
                ],
                "next_cursor" => nil
              })

            {"/skill-protocol/v1/catalog", nil} ->
              Formata.JSON.encode!(%{
                "protocol_version" => "1",
                "data" => [review],
                "next_cursor" => "next-page"
              })
          end

        {:ok, %{status: 200, body: body}}
      end
    )

    {:ok, view, _} = live(conn, "/settings/skills")
    render_async(view, 2000)
    refute_receive {:catalog_request, _, _}
    assert find_skill(view, "local-skill")
    render_click(view, "preview_skill", %{"key" => find_skill(view, "local-skill")["id"]})
    render_async(view, 2000)
    assert has_element?(view, "#skill-frontmatter", "disable-model-invocation: true")
    assert has_element?(view, "#skill-markdown h1", "Local instructions")
    view |> element("button[phx-value-path='notes.md']") |> render_click()
    render_async(view, 2000)
    assert has_element?(view, "#skill-markdown h1", "Local notes")
    view |> element("button[phx-click='close_skill_preview']") |> render_click()

    view |> element("#configure-skills") |> render_click()

    view |> form("#skill-source-form", %{"source" => %{"mode" => "remote"}}) |> render_change()

    view
    |> form("#skill-source-form", %{"source" => %{"provider_id" => pid}})
    |> render_change()

    html = render(view)
    assert html =~ "https://services.example"
    assert html =~ "Shared service credential"
    refute html =~ "never-in-dom"
    view |> form("#skill-source-form") |> render_submit()
    refute ConfigManager.load_global_skills?()
    assert [%{source_id: "backplane", enabled?: true}] = ConfigManager.skill_sources()
    render_async(view, 2000)
    assert_receive {:catalog_request, "/skill-protocol/v1/catalog", %{"limit" => "100"}}
    assert_receive {:catalog_request, "/skill-protocol/v1/catalog", %{"cursor" => "next-page"}}

    assert_receive {:catalog_request, "/skill-protocol/v1/resolve",
                    %{"skill_id" => "review", "revision" => "r1"}}

    refute find_skill(view, "local-skill")
    assert find_skill(view, "Remote Review")
    assert find_skill(view, "Second Remote")
    assert find_skill(view, "Remote Review")["disable_model_invocation"] == "true"
    refute render(view) =~ "https://services.example"

    render_click(view, "toggle_visible_skill_selection", %{"selected" => "true"})
    assert find_skill(view, "Remote Review")["selected"]
    assert find_skill(view, "Second Remote")["selected"]
    refute find_skill(view, "Pending Remote")["selectable"]
    view |> element("#skills-disable-selected-confirm") |> render_click()
    assert find_skill(view, "Remote Review")["enabled"] == "Disabled"
    assert find_skill(view, "Second Remote")["enabled"] == "Disabled"
    assert [%{disabled_skill_keys: keys}] = ConfigManager.skill_sources()
    assert keys == MapSet.new(["review", "second"])

    assert {:error, %{code: :skill_disabled}} =
             Sigma.Session.Skills.RemoteAdapter.prepare("backplane:review", "")

    render_click(view, "preview_skill", %{"key" => find_skill(view, "Remote Review")["id"]})
    render_async(view, 2000)
    assert has_element?(view, "#skill-frontmatter", "disable-model-invocation: true")
    assert has_element?(view, "#skill-markdown h1", "Remote instructions")
    assert_receive {:catalog_request, "/skill-protocol/v1/artifact", _}
    view |> element("button[phx-value-path='notes.md']") |> render_click()
    render_async(view, 2000)
    assert has_element?(view, "#skill-markdown h1", "Remote notes")
    refute_receive {:catalog_request, "/skill-protocol/v1/artifact", _}
    view |> element("button[phx-click='close_skill_preview']") |> render_click()

    render_click(view, "toggle_visible_skill_selection", %{"selected" => "true"})
    view |> element("#skills-enable-selected-confirm") |> render_click()
    assert find_skill(view, "Remote Review")["enabled"] == "Enabled"
    assert find_skill(view, "Second Remote")["enabled"] == "Enabled"

    view |> element("#configure-skills") |> render_click()
    view |> form("#skill-source-form", %{"source" => %{"mode" => "local"}}) |> render_submit()
    render_async(view, 2000)
    assert ConfigManager.load_global_skills?()
    assert [%{source_id: "backplane", enabled?: false}] = ConfigManager.skill_sources()
    assert find_skill(view, "local-skill")
    refute find_skill(view, "Remote Review")
  end

  test "unavailable provider references do not fall back to saved standalone values", %{
    conn: conn
  } do
    {:ok, _} =
      ConfigManager.put_mcp_server("missing", %{
        "type" => "http",
        "providerId" => "removed",
        "url" => "https://old.example/mcp"
      })

    {:ok, view, _} = live(conn, "/settings/mcp")
    html = render_async(view, 1000)
    assert html =~ "Provider unavailable"
    refute html =~ "old.example"
    render_click(view, "edit_mcp_server", %{"id" => "missing"})
    render_submit(view, "save_mcp_server", %{"mcp" => %{"id" => "missing"}})
    assert render(view) =~ "Check its provider"
    assert ConfigManager.list_mcp_servers()["missing"]["providerId"] == "removed"
  end

  test "remote source catalog errors are safe and keep the source", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, _} =
      ConfigManager.put_skill_source("remote-error", %{
        "providerId" => pid,
        "name" => "Error source"
      })

    Application.put_env(:sigma_session, :remote_skill_source_options,
      max_attempts: 1,
      transport: fn _ -> {:ok, %{status: 403, body: "never-in-dom"}} end
    )

    {:ok, view, _} = live(conn, "/settings/skills")
    html = render_async(view, 2000)

    assert [
             %{
               "name" => "Error source",
               "selectable" => false,
               "diagnostic_only" => true,
               "diagnostics" => [%{"message" => message}]
             }
           ] = grid_rows(html, "skills-table")

    assert is_binary(message) and message != ""
    refute html =~ "Some skills could not be loaded"
    refute html =~ "never-in-dom"
    assert length(ConfigManager.skill_sources()) == 1
  end

  test "loads the skills page after a code reload introduces the inventory supervisor", %{
    conn: conn
  } do
    spec = Sigma.Web.SkillInventory.supervisor_spec()
    :ok = Supervisor.terminate_child(Sigma.Web.Supervisor, spec.id)
    :ok = Supervisor.delete_child(Sigma.Web.Supervisor, spec.id)

    on_exit(fn ->
      unless Process.whereis(Sigma.Web.SkillInventory) do
        {:ok, _pid} = Supervisor.start_child(Sigma.Web.Supervisor, spec)
      end
    end)

    html = conn |> get("/settings/skills") |> html_response(200)
    refute html =~ "Loading settings data"
    refute html =~ "No skills found"
    refute Process.whereis(Sigma.Web.SkillInventory)

    {:ok, view, _} = live(conn, "/settings/skills")
    assert render_async(view, 2000) =~ "No skills found"
    assert Process.whereis(Sigma.Web.SkillInventory)
    assert Process.whereis(Sigma.Web.SkillInventoryTasks)
  end

  test "reuses a remote inventory across visits until explicitly refreshed", %{
    conn: conn,
    provider_id: pid
  } do
    :ok = ConfigManager.configure_skill_source("remote", "backplane", pid)
    owner = self()

    Application.put_env(:sigma_session, :remote_skill_source_options,
      max_attempts: 1,
      transport: fn request ->
        send(owner, {:catalog_load, URI.parse(request.url).path, self()})

        receive do
          :finish_catalog ->
            {:ok,
             %{
               status: 200,
               body:
                 ~s({"protocol_version":"1","data":[{"skill_id":"cached","name":"Cached Skill","publication_status":"ready"}],"next_cursor":null})
             }}

          :catalog_unavailable ->
            {:ok, %{status: 503, body: ""}}
        after
          3000 -> flunk("catalog fixture was not released")
        end
      end
    )

    {:ok, first, cold} = live(conn, "/settings/skills")
    refute cold =~ "Loading settings data"
    refute cold =~ "No skills found"
    assert_receive {:catalog_load, "/skill-protocol/v1/catalog", task}, 1000
    {:ok, concurrent, _} = live(conn, "/settings/skills")
    refute_receive {:catalog_load, _, _}
    send(task, :finish_catalog)
    assert render_async(first, 2000) =~ "Cached Skill"
    assert render_async(concurrent, 2000) =~ "Cached Skill"

    html = conn |> get("/settings/skills") |> html_response(200)
    refute html =~ "Loading settings data"
    assert html =~ "Cached Skill"

    {:ok, second, connected} = live(conn, "/settings/skills")
    assert connected =~ "Cached Skill"
    refute_receive {:catalog_load, _, _}

    second |> element("#refresh-skills") |> render_click()
    assert_receive {:catalog_load, "/skill-protocol/v1/catalog", task}, 1000
    assert find_skill(second, "Cached Skill")
    assert conn |> get("/settings/skills") |> html_response(200) =~ "Cached Skill"
    send(task, :catalog_unavailable)
    html = render_async(second, 2000)

    assert Enum.any?(
             grid_rows(html, "skills-table"),
             &(&1["diagnostic_only"] && &1["diagnostics"] != [])
           )

    assert find_skill(second, "Cached Skill")
    reopened = conn |> get("/settings/skills") |> html_response(200)
    assert reopened =~ "Cached Skill"
    assert reopened =~ "Showing the list cached at"
    refute reopened =~ "Some skills could not be loaded"
    assert Enum.any?(grid_rows(reopened, "skills-table"), & &1["diagnostic_only"])
    refute_receive {:catalog_load, _, _}
  end

  test "switching remote sources hides the previous catalog while loading", %{
    conn: conn,
    provider_id: pid
  } do
    owner = self()

    {:ok, config} =
      ConfigManager.add_provider(%{
        "name" => "Second source",
        "api_type" => "openai",
        "kind" => "backplane",
        "service_origin" => "https://second.example",
        "credential_id" => ConfigManager.get_config()["providers"][pid]["credential_id"]
      })

    second_pid = config["providers"] |> Map.keys() |> Enum.find(&(&1 != pid))
    {:ok, _} = ConfigManager.put_skill_source("first-source", %{"providerId" => pid})
    {:ok, _} = ConfigManager.put_skill_source("second-source", %{"providerId" => second_pid})

    Application.put_env(:sigma_session, :remote_skill_source_options,
      max_attempts: 1,
      transport: fn request ->
        uri = URI.parse(request.url)

        if uri.host == "second.example" do
          send(owner, {:second_started, self()})

          receive do
            :finish -> :ok
          after
            2_000 -> :ok
          end
        end

        {:ok,
         %{
           status: 200,
           body:
             Formata.JSON.encode!(%{
               "protocol_version" => "1",
               "data" => [
                 %{
                   "skill_id" => "review",
                   "name" =>
                     if(uri.host == "second.example", do: "Second catalog", else: "First catalog"),
                   "publication_status" => "ready"
                 }
               ],
               "next_cursor" => nil
             })
         }}
      end
    )

    {:ok, view, _} = live(conn, "/settings/skills")
    assert render_async(view, 2000) =~ "First catalog"
    view |> element("#configure-skills") |> render_click()

    view
    |> form("#skill-source-form", %{
      "source" => %{"mode" => "remote", "id" => "second-source", "provider_id" => second_pid}
    })
    |> render_submit()

    assert [%{enabled?: false}, %{enabled?: true}] = ConfigManager.skill_sources()
    assert_receive {:second_started, task}, 1000
    refute find_skill(view, "First catalog")
    send(task, :finish)
    assert render_async(view, 2000) =~ "Second catalog"
    assert [%{enabled?: false}, %{enabled?: true}] = ConfigManager.skill_sources()
  end

  defp find_skill(view, name),
    do: Enum.find(grid_rows(view, "skills-table"), &(&1["name"] == name))

  defp restore(key, nil), do: Application.delete_env(:sigma_session, key)
  defp restore(key, value), do: Application.put_env(:sigma_session, key, value)
end
