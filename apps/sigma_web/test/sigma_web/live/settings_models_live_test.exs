defmodule Sigma.Web.SettingsModelsLiveTest do
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Sigma.Session.{ConfigManager, Models}
  alias Sigma.Web.ProtocolSessionOptions

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, Path.join(tmp_dir, "agent"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sigma_session, :agent_dir, previous),
        else: Application.delete_env(:sigma_session, :agent_dir)

      Application.delete_env(:sigma_web, :model_discovery_options)
    end)

    {:ok, config} =
      ConfigManager.add_provider(%{
        "name" => "Model connection",
        "api_type" => "openai",
        "base_url" => "https://example.test/v1"
      })

    [provider_id] = Map.keys(config["providers"])
    %{provider_id: provider_id}
  end

  test "manual models validate budgets, edit, set default and confirm removal", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, view, _} = live(conn, "/settings/models")
    assert render(view) =~ "No configured models"
    view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()

    view
    |> form("#model-manual-form", %{
      "model" => %{"id" => "manual", "name" => "Manual", "defaultContextLimit" => "-1"}
    })
    |> render_submit()

    assert render(view) =~ "positive integer"
    assert Models.list() == []

    view
    |> form("#model-manual-form", %{
      "model" => %{"id" => "manual", "name" => "Manual", "defaultContextLimit" => "32000"}
    })
    |> render_submit()

    assert [%{default_context_limit: 32000}] = Models.list()
    view |> element("[phx-click='default_model']") |> render_click()
    config = ConfigManager.get_config()
    assert config["active_provider_id"] == pid
    assert config["default_model_id"] == "manual"
    view |> element("[phx-click='edit_model']") |> render_click()

    view
    |> form("#model-edit-form", %{"model" => %{"name" => "Renamed", "defaultContextLimit" => ""}})
    |> render_submit()

    assert [%{name: "Renamed", default_context_limit: nil}] = Models.list()
    view |> element("[phx-click='confirm_remove_model']") |> render_click()
    assert length(Models.list()) == 1
    view |> element("#model-confirm-remove") |> render_click()
    assert Models.list() == []
    assert ConfigManager.get_config()["default_model_id"] in [nil, ""]
  end

  test "discovery is explicit, selective and selection survives search", %{
    conn: conn,
    provider_id: pid
  } do
    owner = self()

    Application.put_env(:sigma_web, :model_discovery_options,
      transport: fn _request ->
        send(owner, :discovery_requested)

        {:ok,
         %{
           status: 200,
           body: %{"data" => [%{"id" => "alpha"}, %{"id" => "beta"}, %{"id" => "gamma"}]}
         }}
      end
    )

    {:ok, view, _} = live(conn, "/settings/models")
    refute_receive :discovery_requested
    view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
    view |> element("#models-discover") |> render_click()
    html = render_async(view)
    assert_receive :discovery_requested
    assert html =~ "alpha"
    assert Models.list() == []
    view |> element("#candidate-alpha") |> render_click()
    view |> form("#model-candidate-search", %{"query" => "beta"}) |> render_change()
    view |> element("#candidate-beta") |> render_click()
    view |> element("#models-add-selected") |> render_click()
    assert Models.list() |> Enum.map(& &1.model_id) |> Enum.sort() == ["alpha", "beta"]
    view |> form("#model-candidate-search", %{"query" => "gamma"}) |> render_change()
    view |> element("#candidate-gamma") |> render_click()
    view |> element("#models-add-selected") |> render_click()
    assert length(Models.list()) == 3
    view |> form("#model-candidate-search", %{"query" => "alpha"}) |> render_change()
    assert render(view) =~ "Already configured"
  end

  test "discovery errors preserve configured models and hide response details", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, _} = Models.add(pid, [%{"id" => "kept"}])

    Application.put_env(:sigma_web, :model_discovery_options,
      transport: fn _request -> {:ok, %{status: 401, body: "secret-token"}} end
    )

    {:ok, view, _} = live(conn, "/settings/models")
    view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
    view |> element("#models-discover") |> render_click()
    html = render_async(view)
    assert html =~ "authentication"
    refute html =~ "secret-token"
    assert [%{model_id: "kept"}] = Models.list()
  end

  test "Backplane catalog offers one bulk import and retains existing configuration", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, _} = ConfigManager.update_provider(pid, %{"kind" => "backplane"})

    {:ok, _} =
      Models.add(pid, [
        %{"id" => "known", "name" => "My name", "defaultContextLimit" => 6000}
      ])

    {:ok, _} = Models.set_default(pid, "known")
    owner = self()

    Application.put_env(:sigma_web, :model_discovery_options,
      transport: fn request ->
        send(owner, {:catalog_requested, request.url})

        {:ok,
         %{
           status: 200,
           body: %{
             "models" => [
               %{"slug" => "known", "display_name" => "Remote name", "context_window" => 100_000},
               %{
                 "slug" => "provider/alpha",
                 "display_name" => "Alpha",
                 "context_window" => 128_000,
                 "max_output_tokens" => 8192,
                 "input_modalities" => ["text", "image"],
                 "supports_reasoning" => false,
                 "base_instructions" => "Do not import this instruction"
               },
               %{"slug" => "provider/beta", "display_name" => "Beta"}
             ]
           }
         }}
      end
    )

    {:ok, view, _} = live(conn, "/settings/models")
    view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
    refute_received {:catalog_requested, _}
    view |> element("#models-discover") |> render_click()
    render_async(view)
    assert_received {:catalog_requested, "https://example.test/v1/model-catalog/sigma"}
    assert has_element?(view, "#models-add-selected", "Add selected (2)")
    assert has_element?(view, "#candidate-known[disabled]")
    assert length(Models.list()) == 1

    view |> element("#models-clear-selection") |> render_click()
    assert has_element?(view, "#models-add-selected[disabled]", "Add selected (0)")
    view |> form("#model-candidate-search", %{"query" => "Alpha"}) |> render_change()
    view |> element("#models-select-all-new") |> render_click()
    assert has_element?(view, "#models-add-selected", "Add selected (2)")
    view |> element("#models-add-selected") |> render_click()

    rows = Map.new(Models.list(), &{&1.model_id, &1})
    assert Map.keys(rows) |> Enum.sort() == ["known", "provider/alpha", "provider/beta"]
    assert rows["known"].name == "My name"
    assert rows["known"].default_context_limit == 6000

    assert rows["provider/alpha"].metadata == %{
             "id" => "provider/alpha",
             "name" => "Alpha",
             "contextWindow" => 128_000,
             "maxTokens" => 8192,
             "input" => ["text", "image"],
             "reasoning" => false,
             "defaultContextLimit" => nil
           }

    assert {:ok, %{"model" => "provider/alpha"}} = Models.resolve(pid, "provider/alpha")

    assert ConfigManager.get_config()["default_model_id"] == "known"
    assert ConfigManager.get_config()["active_provider_id"] == pid
    refute_received {:catalog_requested, _}

    view |> element("#models-discover") |> render_click()
    render_async(view)
    assert has_element?(view, "#models-add-selected[disabled]", "Add selected (0)")
  end

  test "refresh previews exact catalog changes and retains local overrides until explicitly reset",
       %{conn: conn, provider_id: pid, tmp_dir: dir} do
    {:ok, _} = ConfigManager.update_provider(pid, %{"kind" => "backplane"})

    {:ok, _} =
      Models.add(pid, [
        %{
          "id" => "org/model",
          "name" => "My model",
          "defaultContextLimit" => 8192,
          "contextWindow" => 16_384,
          "customToolFormat" => "none",
          "local" => true
        }
      ])

    {:ok, _} = Models.set_default(pid, "org/model")
    [original] = Models.list()

    catalog([
      %{
        "slug" => "org/model",
        "display_name" => "Catalog name",
        "context_window" => 64_000,
        "supported_reasoning_levels" => [%{"effort" => "high"}, %{"effort" => "xhigh"}],
        "multi_agent_reasoning_effort" => "xhigh",
        "multi_agent_version" => "v2",
        "tool_mode" => "code_mode_only",
        "custom_tool_format" => "text",
        "apply_patch_tool_type" => "freeform"
      }
    ])

    {:ok, view, _} = live(conn, "/settings/models")
    assert has_element?(view, "#configured-models [data-coding-tools]", "JSON functions only")
    refute has_element?(view, "#configured-models code", "apply_patch")
    view |> element("[phx-click='refresh_model']") |> render_click()
    render_async(view)
    assert has_element?(view, "#model-capability-changes", "16384")
    assert has_element?(view, "#model-capability-changes", "64000")
    assert has_element?(view, "#model-capability-changes", "code_mode_only")
    assert has_element?(view, "#model-capabilities-modal [data-coding-tools]", "Local override")
    assert [^original] = Models.list()
    view |> element("#model-cancel-refresh") |> render_click()
    assert [^original] = Models.list()

    view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
    view |> element("#models-discover") |> render_click()
    render_async(view)
    assert has_element?(view, "#models-add-selected[disabled]", "Add selected (0)")
    view |> element("[phx-click='review_candidate']") |> render_click()
    view |> element("#model-apply-refresh") |> render_click()
    refute has_element?(view, "#model-capabilities-modal")

    assert [%{model_id: "org/model", name: "My model", default_context_limit: 8192} = updated] =
             Models.list()

    assert updated.metadata["contextWindow"] == 64_000
    assert updated.metadata["customToolFormat"] == "none"
    assert updated.metadata["local"]
    assert ConfigManager.get_config()["default_model_id"] == "org/model"
    assert has_element?(view, "#configured-models", "high / xhigh")
    refute has_element?(view, "#configured-models code", "apply_patch")

    change_format(view, "")
    assert has_element?(view, "#configured-models [data-coding-tools]", "Text")
    assert has_element?(view, "#configured-models [data-coding-tools]", "Via exec")
    assert has_element?(view, "#configured-models code", "apply_patch")
    assert has_element?(view, "#configured-models code", "wait")
    assert has_element?(view, "#configured-models", "Multi-agent (catalog) · v2 / xhigh effort")
    assert has_element?(view, "#configured-models", "Catalog · code_mode_only / freeform patch")
    snapshot = %{provider_id: pid, model_id: "org/model", cwd: dir, mcp_server_ids: []}
    opts = ProtocolSessionOptions.resolve(snapshot, dir, dir, "updated", %{})
    assert opts[:model]["toolMode"] == "code_mode_only"
    assert opts[:provider].custom_tool_format(opts[:model], opts[:options]) == :text

    change_format(view, "grammar")
    assert has_element?(view, "#configured-models [data-coding-tools]", "Grammar")
    assert has_element?(view, "#configured-models [data-coding-tools]", "Local override")
    assert [final] = Models.list()
    assert final.metadata["customToolFormat"] == "grammar"
    assert final.metadata["catalogCustomToolFormat"]["format"] == "text"
    assert final.default_context_limit == 8192
    view |> element("[phx-click='refresh_model']") |> render_click()
    assert render_async(view) =~ "up to date"
  end

  test "checking one model preserves a pending import and scopes the format to its endpoint",
       %{conn: conn, provider_id: pid} do
    {:ok, _} = ConfigManager.update_provider(pid, %{"kind" => "backplane"})
    {:ok, _} = Models.add(pid, [%{"id" => "known"}])

    catalog([
      %{"slug" => "known", "custom_tool_format" => "grammar"},
      %{"slug" => "selected"},
      %{"slug" => "skipped"}
    ])

    {:ok, view, _} = live(conn, "/settings/models")
    view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
    view |> element("#models-discover") |> render_click()
    render_async(view)
    view |> element("#candidate-skipped") |> render_click()
    view |> element("[phx-click='refresh_model']") |> render_click()
    render_async(view)
    view |> element("#model-apply-refresh") |> render_click()
    assert has_element?(view, "#configured-models [data-coding-tools]", "Grammar")
    assert has_element?(view, "#models-add-selected", "Add selected (1)")
    view |> element("#models-add-selected") |> render_click()
    assert Enum.map(Models.list(), & &1.model_id) == ["known", "selected"]

    {:ok, _} = ConfigManager.update_provider(pid, %{"base_url" => "https://other.test/v1"})
    {:ok, refreshed, _} = live(conn, "/settings/models")
    refute has_element?(refreshed, "#configured-models code", "apply_patch")

    assert has_element?(
             refreshed,
             "#configured-models [data-coding-tools]",
             "JSON functions only"
           )

    refreshed |> element("[phx-click='refresh_model'][phx-value-model='known']") |> render_click()
    render_async(refreshed)
    assert has_element?(refreshed, "#model-capability-changes", "grammar (previous endpoint)")
    refreshed |> element("#model-apply-refresh") |> render_click()
    assert has_element?(refreshed, "#configured-models [data-coding-tools]", "Grammar")
  end

  test "refresh never infers a provider-qualified route from a saved short ID",
       %{conn: conn, provider_id: pid} do
    {:ok, _} = ConfigManager.update_provider(pid, %{"kind" => "backplane"})
    {:ok, _} = Models.add(pid, [%{"id" => "short"}])
    catalog([%{"slug" => "provider/short", "tool_mode" => "code_mode_only"}])
    {:ok, view, _} = live(conn, "/settings/models")
    view |> element("[phx-click='refresh_model']") |> render_click()
    assert render_async(view) =~ "No exact catalog match"
    refute has_element?(view, "#model-apply-refresh")
    assert [%{model_id: "short", metadata: metadata}] = Models.list()
    refute metadata["toolMode"]
    change_format(view, "text")
    assert has_element?(view, "#configured-models code", "apply_patch")
    assert [%{model_id: "short", metadata: %{"customToolFormat" => "text"}}] = Models.list()
  end

  test "a named Backplane endpoint refreshes only its own copy of a shared model ID",
       %{conn: conn, provider_id: first, tmp_dir: dir} do
    {:ok, _} = Models.add(first, [%{"id" => "shared"}])
    [original] = Models.list()
    base = "https://example.test/endpoints/second"

    {:ok, config} =
      ConfigManager.add_provider(%{
        "name" => "Second",
        "api_type" => "openai",
        "kind" => "backplane",
        "base_url" => base
      })

    [second] = Map.keys(config["providers"]) -- [first]
    {:ok, _} = Models.add(second, [%{"id" => "shared", "name" => "Retain this name"}])

    owner = self()

    Application.put_env(:sigma_web, :model_discovery_options,
      transport: fn request ->
        send(owner, {:named_url, request.url})
        model = %{"id" => "shared", "tool_mode" => "direct", "customToolFormat" => "text"}
        {:ok, %{status: 200, body: %{"data" => [model]}}}
      end
    )

    {:ok, view, _} = live(conn, "/settings/models")

    view
    |> element("[phx-click='refresh_model'][phx-value-provider='#{second}']")
    |> render_click()

    render_async(view)
    assert_received {:named_url, "https://example.test/endpoints/second/v1/models"}
    assert has_element?(view, "#model-capabilities-modal code", "apply_patch")
    refute has_element?(view, "#model-capabilities-modal code", "wait")
    view |> element("#model-apply-refresh") |> render_click()
    assert original in Models.list()
    assert Enum.find(Models.list(), &(&1.provider_id == second)).name == "Retain this name"
    snapshot = %{provider_id: second, model_id: "shared", cwd: dir, mcp_server_ids: []}
    opts = ProtocolSessionOptions.resolve(snapshot, dir, dir, "named", %{})
    assert opts[:options][:base_url] == base <> "/v1"
    assert opts[:provider].custom_tool_support(opts[:model], opts[:options]) == {:text, :catalog}
    assert opts[:model]["toolMode"] == "direct"
  end

  test "an outdated connection or model invalidates an open capabilities preview",
       %{conn: conn, provider_id: pid} do
    {:ok, _} = ConfigManager.update_provider(pid, %{"kind" => "backplane"})
    {:ok, _} = Models.add(pid, [%{"id" => "known"}])
    catalog([%{"slug" => "known", "tool_mode" => "direct", "custom_tool_format" => "text"}])
    {:ok, view, _} = live(conn, "/settings/models")

    for change <- [
          fn -> ConfigManager.update_provider(pid, %{"base_url" => "https://other.test/v1"}) end,
          fn -> Models.update(pid, "known", %{"name" => "Changed in another tab"}) end
        ] do
      view |> element("[phx-click='refresh_model']") |> render_click()
      render_async(view)
      assert {:ok, _} = change.()
      view |> element("#model-apply-refresh") |> render_click()
      assert render(view) =~ "connection changed"
      assert [%{metadata: metadata}] = Models.list()
      refute metadata["catalogCustomToolFormat"]
      refute metadata["toolMode"]
    end

    assert [%{name: "Changed in another tab"}] = Models.list()
  end

  defp catalog(models) do
    Application.put_env(:sigma_web, :model_discovery_options,
      transport: fn _ -> {:ok, %{status: 200, body: %{"models" => models}}} end
    )
  end

  defp change_format(view, value) do
    view |> element("[phx-click='edit_model']") |> render_click()

    view
    |> form("#model-edit-form", %{"model" => %{"customToolFormat" => value}})
    |> render_submit()
  end

  test "new sessions use the same Backplane API prefix as the imported catalog", %{
    conn: conn,
    provider_id: pid,
    tmp_dir: dir
  } do
    origin = "https://example.test/gateway"
    owner = self()

    for {api, suffix, provider, base, query} <- [
          {"openai", "", Sigma.Ai.Providers.OpenAIResponses, origin <> "/v1", ""},
          {"anthropic", "/v1/", Sigma.Ai.Providers.Anthropic, origin,
           "?protocol=anthropic_messages"}
        ] do
      {:ok, _} =
        ConfigManager.update_provider(pid, %{
          "kind" => "backplane",
          "api_type" => api,
          "base_url" => origin <> suffix
        })

      model = "provider/" <> api
      catalog = origin <> "/v1/model-catalog/sigma" <> query

      Application.put_env(:sigma_web, :model_discovery_options,
        transport: fn request ->
          send(owner, {:catalog_requested, request.url})
          body = %{"models" => [%{"slug" => model, "context_window" => 128_000}]}
          {:ok, %{status: 200, body: body}}
        end
      )

      {:ok, view, _} = live(conn, "/settings/models")
      view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
      view |> element("#models-discover") |> render_click()
      render_async(view)
      assert_received {:catalog_requested, ^catalog}
      view |> element("#models-add-selected") |> render_click()

      assert {:ok, session} =
               ProtocolSessionOptions.prepare_create(%{
                 "providerId" => pid,
                 "modelId" => model,
                 "metadata" => %{"context_limit" => 32_000, "mcp_server_ids" => []}
               })

      snapshot = %{provider_id: pid, model_id: model, cwd: dir, mcp_server_ids: []}
      opts = ProtocolSessionOptions.resolve(snapshot, dir, dir, "new", session["metadata"])
      assert opts[:provider] == provider
      assert opts[:options][:base_url] == base
      assert opts[:model].id == model
      assert opts[:model]["contextWindow"] == 128_000
      assert opts[:context_limit] == 32_000
      assert ConfigManager.get_provider_config(pid)["base_url"] == origin <> suffix
    end
  end

  test "empty and malformed Backplane catalogs preserve configured models and default", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, _} = ConfigManager.update_provider(pid, %{"kind" => "backplane"})

    {:ok, _} =
      Models.add(pid, [%{"id" => "kept", "name" => "Local", "reasoningEfforts" => ["low"]}])

    {:ok, _} = Models.set_default(pid, "kept")

    for {body, message} <- [
          {%{"models" => []}, "No models discovered"},
          {%{"data" => []}, "Model discovery is unavailable"}
        ] do
      Application.put_env(:sigma_web, :model_discovery_options,
        transport: fn _request -> {:ok, %{status: 200, body: body}} end
      )

      {:ok, view, _} = live(conn, "/settings/models")
      view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
      view |> element("#models-discover") |> render_click()
      assert render_async(view) =~ message
      assert [%{model_id: "kept", name: "Local", metadata: metadata}] = Models.list()
      assert metadata["reasoningEfforts"] == ["low"]
      assert ConfigManager.get_config()["default_model_id"] == "kept"
    end
  end

  test "connection changes discard an in-flight discovery result", %{conn: conn, provider_id: pid} do
    owner = self()

    Application.put_env(:sigma_web, :model_discovery_options,
      transport: fn _request ->
        send(owner, {:discovery_started, self()})

        receive do
          :finish -> {:ok, %{status: 200, body: %{"data" => [%{"id" => "stale"}]}}}
        end
      end
    )

    {:ok, view, _} = live(conn, "/settings/models")
    view |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()
    view |> element("#models-discover") |> render_click()
    assert_receive {:discovery_started, task}
    {:ok, _} = ConfigManager.update_provider(pid, %{"base_url" => "https://changed.test/v1"})
    send(task, :finish)
    html = render_async(view, 1000)
    assert html =~ "connection changed"
    refute html =~ "candidate-stale"
    assert Models.list() == []
  end

  test "open model pages refresh when another page changes configured membership", %{
    conn: conn,
    provider_id: pid
  } do
    {:ok, first, _} = live(conn, "/settings/models")
    {:ok, second, _} = live(conn, "/settings/models")
    first |> form("#models-provider-filter", %{"provider_id" => pid}) |> render_change()

    first
    |> form("#model-manual-form", %{"model" => %{"id" => "shared-model"}})
    |> render_submit()

    assert render(second) =~ "shared-model"
  end
end
