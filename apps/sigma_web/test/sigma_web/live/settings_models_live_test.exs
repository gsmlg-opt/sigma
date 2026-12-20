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
