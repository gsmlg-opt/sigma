defmodule Sigma.Web.PluginsSettingsLiveTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Sigma.Web.DataGridCase

  alias Backplane.PluginProtocol.Archive
  alias Sigma.Agent.Backplane.PluginResources
  alias Sigma.Agent.{PluginInstallations, PluginInventory}
  alias Sigma.Session.{ConfigEvents, ConfigManager, RepoManager}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = context do
    previous = Application.fetch_env(:sigma_session, :agent_dir)
    previous_builtin = Application.fetch_env(:sigma_session, :builtin_plugin_marketplaces)
    previous_global_skills = Application.fetch_env(:sigma_session, :global_skills_dir)
    agent_dir = Path.join(dir, "agent")
    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_session, :builtin_plugin_marketplaces, [])
    Application.put_env(:sigma_session, :global_skills_dir, Path.join(dir, "global-skills"))
    File.mkdir_p!(agent_dir)

    log = Path.join(dir, "http.jsonl")
    File.write!(log, "")
    root = Path.join(dir, "plugins")
    python = System.find_executable("python3")
    assert is_binary(python)

    port =
      Port.open({:spawn_executable, python}, [
        :binary,
        :exit_status,
        args: ["-u", "-c", registry(), dir, root, log]
      ])

    assert_receive {^port, {:data, address}}, 5_000
    {number, ""} = Integer.parse(String.trim(address))

    config = %{
      "registryUrl" => "http://127.0.0.1:#{number}",
      "requestsRoot" => root
    }

    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name" => "example",
          "version" => "1.0.0"
        }),
      "skills/example/SKILL.md" =>
        "---\r\nname: example\r\ndescription: Installed example\r\n---\r\n  精确原文\r\n"
    }

    files = Map.merge(files, Map.get(context, :extra_files, %{}))
    assert {:ok, artifact} = Archive.pack(files)
    File.write!(Path.join(dir, "artifact.tgz"), artifact)

    File.write!(
      Path.join(dir, "release.json"),
      Formata.JSON.encode!(%{
        "plugin_id" => "plugin-example",
        "release_id" => "release-example",
        "artifact_digest" => Archive.digest(artifact)
      })
    )

    on_exit(fn ->
      case Registry.lookup(Sigma.Agent.RepositoryRegistry, {:plugin_requests, root}) do
        [{pid, _}] -> GenServer.stop(pid, :normal)
        [] -> :ok
      end

      if Port.info(port), do: Port.close(port)

      case previous do
        {:ok, value} -> Application.put_env(:sigma_session, :agent_dir, value)
        :error -> Application.delete_env(:sigma_session, :agent_dir)
      end

      case previous_builtin do
        {:ok, value} -> Application.put_env(:sigma_session, :builtin_plugin_marketplaces, value)
        :error -> Application.delete_env(:sigma_session, :builtin_plugin_marketplaces)
      end

      case previous_global_skills do
        {:ok, value} -> Application.put_env(:sigma_session, :global_skills_dir, value)
        :error -> Application.delete_env(:sigma_session, :global_skills_dir)
      end
    end)

    %{
      dir: dir,
      config: config,
      base_url: "http://127.0.0.1:#{number}",
      root: root,
      requests: Path.join(root, "requests.json"),
      log: log,
      files: files,
      settings: Path.join(agent_dir, "settings.json")
    }
  end

  test "the settings entry remains unconfigured without choosing a registry", c do
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    html = render_async(view, 5_000)

    assert has_element?(view, "a[href='/settings/plugins']", "Plugins")
    assert html =~ "No plugin registry is configured."
    refute File.exists?(c.requests)
    assert installation_requests(c) == []

    view |> element("#plugins-refresh") |> render_click()
    assert render_async(view, 5_000) =~ "No plugin registry is configured."
    refute File.exists?(c.requests)
  end

  test "requests are read without effects, paged, and refreshed when their revision changes", c do
    configure!(c)
    requests!(c, 22)
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)

    cards =
      view
      |> element("#plugin-requests")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find("article[id^='plugin-request-']")

    assert length(cards) == 20
    assert has_element?(view, "#plugin-page-position", "of 22")
    before = File.read!(c.requests)
    view |> element("#plugins-next") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#plugin-page-position", "of 22")
    refute has_element?(view, "#plugins-next")
    assert File.read!(c.requests) == before
    assert installation_requests(c) == []

    view |> element("#plugins-first") |> render_click()
    render_async(view, 5_000)
    requests!(c, 23)
    changed = File.read!(c.requests)
    view |> element("#plugins-next") |> render_click()
    render_async(view, 5_000)
    html = render_async(view, 5_000)
    assert html =~ "Plugin requests changed. Showing the first page again."
    assert has_element?(view, "#plugin-page-position", "of 23")
    assert has_element?(view, "#plugins-next")
    assert File.read!(c.requests) == changed
    assert installation_requests(c) == []
  end

  test "an explicit installation downloads once and reloads its durable installed receipt", c do
    configure!(c)
    [request] = requests!(c, 1)
    original = File.read!(c.requests)
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)
    assert installation_requests(c) == []

    view |> element("[phx-click='install_plugin']") |> render_click()
    render_async(view, 5_000)
    html = render_async(view, 5_000)
    assert html =~ "Installed plugin-example"
    assert has_element?(view, "#plugin-installation-result", "release-example")
    refute has_element?(view, "[phx-click='install_plugin']")

    [installed] = installations(c)
    assert installed["request_id"] == request["id"]
    assert installed["status"] == "installed"
    assert length(installation_requests(c)) == 2

    for {relative, bytes} <- c.files do
      assert File.read!(Path.join(installed["root"], relative)) == bytes
    end

    assert File.read!(c.requests) == original
    before = File.read!(Path.join(c.root, "installations.json"))
    view |> element("#plugins-refresh") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#plugin-installation-result", "Installed plugin-example")
    assert File.read!(Path.join(c.root, "installations.json")) == before
    assert length(installation_requests(c)) == 2

    {:ok, reopened, _} = live(c.conn, "/settings/plugins")
    render_async(reopened, 5_000)
    assert has_element?(reopened, "#plugin-requests", "Installed")
    refute has_element?(reopened, "[phx-click='install_plugin']")
    assert File.read!(c.requests) == original
    assert File.read!(Path.join(c.root, "installations.json")) == before
    assert length(installation_requests(c)) == 2
  end

  test "a committed installation stays visible if its subsequent list refresh fails", c do
    configure!(c)
    requests!(c, 1)
    File.write!(Path.join(c.dir, "break-refresh"), "yes")
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)

    view |> element("[phx-click='install_plugin']") |> render_click()
    render_async(view, 5_000)
    render_async(view, 5_000)

    assert has_element?(view, "#plugin-installation-result", "Installed plugin-example")
    assert has_element?(view, "#plugins-error")
    assert [%{"status" => "installed"}] = installations(c)
    assert length(installation_requests(c)) == 2
  end

  test "configuration notifications reload the selected registry without starting installation",
       c do
    configure!(c)
    requests!(c, 1)
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)
    assert has_element?(view, "#plugin-requests", "plugin-example")

    File.write!(c.settings, "{}")
    ConfigEvents.broadcast()
    render_async(view, 5_000)
    render_async(view, 5_000)
    assert has_element?(view, "#plugins-unconfigured")
    assert installation_requests(c) == []
    refute File.exists?(Path.join(c.root, "installations.json"))
    assert ConfigManager.get_plugin_config() == nil
  end

  defp configure!(c), do: File.write!(c.settings, Formata.JSON.encode!(%{"plugins" => c.config}))

  test "marketplaces feed one searchable plugin grid with confirmed status changes", c do
    configure!(c)
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)
    primary = c.config["registryUrl"]
    secondary = primary <> "/marketplaces/backplane/sigma"
    unavailable = primary <> "/unavailable"

    for url <- [secondary, unavailable] do
      view
      |> form("#plugin-marketplace-form", marketplace: %{registryUrl: url})
      |> render_submit()

      render_async(view, 5_000)
    end

    assert has_element?(view, "[role=tab]", "Marketplaces")
    assert has_element?(view, "[role=tab]", "Plugins")

    document = Floki.parse_document!(render(view))
    icons = ~w(add edit trash download check-circle close-circle globe warning-triangle)

    for icon <- icons do
      assert [svg] = Floki.find(document, "defs #settings-grid-icon-#{icon}")
      assert Floki.attribute(svg, "data-icon") == ["ui:#{icon}"]
    end

    assert Enum.map(grid_rows(view, "plugin-marketplaces-grid"), & &1["url"]) ==
             [primary, secondary, unavailable]

    assert ConfigManager.get_plugin_config()["registryUrl"] == primary
    assert has_element?(view, "[role=alert]", "HTTP 503")
    assert [first, second] = grid_rows(view, "marketplace-plugins")
    assert {first["marketplace"], second["marketplace"]} == {primary, secondary}
    assert first["name"] == second["name"]
    refute first["id"] == second["id"]
    assert first["enabled"] == "Disabled"
    assert second["enabled"] == "Disabled"
    assert installation_requests(c) == []

    grid_request_status(view, second, true)
    assert has_element?(view, "#marketplace-plugins-status-dialog", secondary)
    view |> element("#marketplace-plugins-status-dialog button", "Cancel") |> render_click()
    refute has_element?(view, "#marketplace-plugins-status-dialog")
    assert installation_requests(c) == []

    toggle_plugin(view, second)

    assert Enum.any?(
             installation_requests(c),
             &String.contains?(&1, "release_id=release-example")
           )

    assert {:ok, [record]} = enabled_plugins()
    assert record["registry_url"] == secondary
    assert record["release_id"] == "release-example"

    [first, second] = grid_rows(view, "marketplace-plugins")
    assert first["enabled"] == "Disabled"
    assert second["enabled"] == "Enabled"
    refute second["busy"]
    toggle_plugin(view, second)
    assert {:ok, []} = enabled_plugins()
    assert [%{"status" => "installed"}] = installations(c)

    {:ok, reopened, _} = live(c.conn, "/settings/plugins")
    render_async(reopened, 5_000)
    assert [_, %{"enabled" => "Disabled"} = second] = grid_rows(reopened, "marketplace-plugins")
    toggle_plugin(reopened, second)
    assert {:ok, [^record]} = enabled_plugins()
    assert length(installation_requests(c)) == 2
  end

  test "plugin header checkbox selects only current page rows, resets on filter change, and persists bulk activation",
       c do
    configure!(c)
    team_one = c.base_url <> "/marketplaces/team-one"
    team_two = c.base_url <> "/marketplaces/team-two"

    for url <- [team_one, team_two] do
      assert :ok = ConfigManager.add_plugin_marketplace(url, "")
    end

    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)
    assert has_element?(view, "#plugins-enable-selected[disabled]")
    assert [_primary, first, second] = grid_rows(view, "marketplace-plugins")
    assert first["name"] == second["name"]

    select_plugin(view, first)

    assert Enum.map(grid_rows(view, "marketplace-plugins"), & &1["selected"]) ==
             [false, true, false]

    assert has_element?(view, "#plugins-selection-count", "1 selected")
    assert has_element?(view, "#plugins-enable-selected", "Enable selected (1)")
    assert has_element?(view, "#plugins-disable-selected", "Disable selected (1)")
    assert has_element?(view, "#plugins-clear-selection", "Clear (1)")
    assert %{"checked" => false, "indeterminate" => true} = plugin_selection_header(view)
    view |> element("#plugins-clear-selection") |> render_click()
    assert has_element?(view, "#plugins-selection-count", "0 selected")
    assert Enum.all?(grid_rows(view, "marketplace-plugins"), &(&1["selected"] == false))

    grid_query(view, "marketplace-plugins", %{
      "filters" => [%{"columnId" => "marketplace", "operator" => "contains", "value" => "team-"}],
      "pageSize" => 1
    })

    assert grid_snapshot(view, "marketplace-plugins")["rowCount"] == 2
    assert grid_snapshot(view, "marketplace-plugins")["query"]["pageIndex"] == 0

    # Header select-all on page 0 must select only the visible row on page 0, never page 1.
    select_matching_plugins(view)
    assert %{"checked" => true, "indeterminate" => false} = plugin_selection_header(view)
    assert has_element?(view, "#plugins-selection-count", "1 selected")
    assert has_element?(view, "#plugins-enable-selected", "Enable selected (1)")
    assert has_element?(view, "#plugins-clear-selection", "Clear (1)")
    assert [%{"id" => first_id, "selected" => true}] = grid_rows(view, "marketplace-plugins")
    assert first_id == first["id"]

    grid_query(view, "marketplace-plugins", %{"pageIndex" => 1})
    assert [%{"id" => second_id, "selected" => false}] = grid_rows(view, "marketplace-plugins")
    assert second_id == second["id"]
    assert %{"checked" => false, "indeterminate" => false} = plugin_selection_header(view)
    assert has_element?(view, "#plugins-selection-count", "1 selected")

    # Changing the filter clears previous selection, resets pageIndex to 0, and updates rowCount.
    grid_query(view, "marketplace-plugins", %{
      "filters" => [
        %{"columnId" => "marketplace", "operator" => "contains", "value" => "team-two"}
      ],
      "pageIndex" => 1
    })

    snapshot = grid_snapshot(view, "marketplace-plugins")
    assert snapshot["rowCount"] == 1
    assert snapshot["query"]["pageIndex"] == 0
    assert [%{"id" => ^second_id, "selected" => false}] = snapshot["rows"]
    assert has_element?(view, "#plugins-selection-count", "0 selected")
    assert has_element?(view, "#plugins-enable-selected[disabled]")

    # Sorting changes which row is on page 0; header select-all follows the sorted visible page.
    grid_query(view, "marketplace-plugins", %{
      "filters" => [%{"columnId" => "marketplace", "operator" => "contains", "value" => "team-"}],
      "sorting" => [%{"columnId" => "marketplace", "direction" => "desc"}],
      "pageSize" => 1
    })

    assert grid_snapshot(view, "marketplace-plugins")["rowCount"] == 2
    assert [%{"id" => ^second_id, "selected" => false}] = grid_rows(view, "marketplace-plugins")
    select_matching_plugins(view)
    assert [%{"id" => ^second_id, "selected" => true}] = grid_rows(view, "marketplace-plugins")
    assert has_element?(view, "#plugins-selection-count", "1 selected")

    grid_query(view, "marketplace-plugins", %{"pageIndex" => 1})
    assert [%{"id" => ^first_id, "selected" => false}] = grid_rows(view, "marketplace-plugins")
    select_matching_plugins(view)
    assert [%{"id" => ^first_id, "selected" => true}] = grid_rows(view, "marketplace-plugins")
    assert has_element?(view, "#plugins-selection-count", "2 selected")
    assert has_element?(view, "#plugins-enable-selected", "Enable selected (2)")
    assert installation_requests(c) == []

    view |> element("#plugins-enable-selected-confirm") |> render_click()
    render_async(view, 5_000)
    assert {:ok, records} = enabled_plugins()
    assert Enum.sort(Enum.map(records, & &1["registry_url"])) == [team_one, team_two]

    requests = installation_requests(c)
    assert length(requests) == 4
    {:ok, reopened, _} = live(c.conn, "/settings/plugins")
    render_async(reopened, 5_000)

    rows = grid_rows(reopened, "marketplace-plugins")

    assert Enum.map(rows, &{&1["enabled"], &1["selected"]}) ==
             [{"Disabled", false}, {"Enabled", false}, {"Enabled", false}]

    [primary, first, _second] = rows
    select_plugin(reopened, primary)
    select_plugin(reopened, first)
    assert has_element?(reopened, "#plugins-disable-selected", "Disable selected (2)")
    reopened |> element("#plugins-disable-selected-confirm") |> render_click()
    render_async(reopened, 5_000)
    assert {:ok, [%{"registry_url" => ^team_two}]} = enabled_plugins()
    assert installation_requests(c) == requests
    assert has_element?(reopened, "#plugins-disable-selected[disabled]")
  end

  test "a failed bulk activation keeps only the failed marketplace plugin selected for retry",
       c do
    configure!(c)
    failed = c.base_url <> "/withdrawn"
    assert :ok = ConfigManager.add_plugin_marketplace(failed, "")
    File.touch!(Path.join(c.dir, "withdraw-release"))
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)

    select_matching_plugins(view)
    view |> element("#plugins-enable-selected-confirm") |> render_click()
    settle_async(view)
    assert has_element?(view, "#plugin-activation-error", failed)
    assert has_element?(view, "#plugin-activation-error", "no longer available")

    # Manual catalog refresh must keep the activation error visible.
    view |> element("#refresh-plugin-catalogs") |> render_click()
    settle_async(view)
    assert has_element?(view, "#plugin-activation-error", failed)

    assert [
             %{"selected" => false, "enabled" => "Enabled"},
             %{"selected" => true, "enabled" => "Disabled", "marketplace" => ^failed}
           ] = grid_rows(view, "marketplace-plugins")

    File.rm!(Path.join(c.dir, "withdraw-release"))
    view |> element("#plugins-enable-selected-confirm") |> render_click()
    settle_async(view)
    refute has_element?(view, "#plugin-activation-error")
    assert {:ok, records} = enabled_plugins()
    assert Enum.sort(Enum.map(records, & &1["registry_url"])) == [c.base_url, failed]
    assert Enum.all?(grid_rows(view, "marketplace-plugins"), &(&1["selected"] == false))
    assert Enum.count(installation_requests(c), &String.contains?(&1, "/artifacts/")) == 2
  end

  test "bulk activation error persists whether catalog refresh finishes before or after activation",
       c do
    configure!(c)
    failed = c.base_url <> "/withdrawn"
    assert :ok = ConfigManager.add_plugin_marketplace(failed, "")
    File.touch!(Path.join(c.dir, "withdraw-release"))

    # Case 1: Refresh finishes BEFORE activation completes (gate the failing /resolve).
    {:ok, view_refresh_first, _} = live(c.conn, "/settings/plugins")
    settle_async(view_refresh_first)
    catalogs_before = catalog_request_count(c)

    File.touch!(Path.join(c.dir, "gate-withdrawn"))
    select_matching_plugins(view_refresh_first)
    view_refresh_first |> element("#plugins-enable-selected-confirm") |> render_click()

    assert eventually(fn -> File.exists?(Path.join(c.dir, "withdrawn-hit")) end)
    # Wait for the config-triggered catalog refresh to complete while activation is still gated.
    assert eventually(fn -> catalog_request_count(c) >= catalogs_before + 2 end)
    File.touch!(Path.join(c.dir, "release-withdrawn"))

    settle_async(view_refresh_first)
    assert has_element?(view_refresh_first, "#plugin-activation-error", failed)
    assert has_element?(view_refresh_first, "#plugin-activation-error", "no longer available")

    assert [
             %{"selected" => false, "enabled" => "Enabled"},
             %{"selected" => true, "enabled" => "Disabled", "marketplace" => ^failed}
           ] = grid_rows(view_refresh_first, "marketplace-plugins")

    assert Enum.count(installation_requests(c), &String.contains?(&1, "/artifacts/")) == 1

    # Clean up state for Case 2.
    for file <- ["gate-withdrawn", "withdrawn-hit", "release-withdrawn"] do
      File.rm(Path.join(c.dir, file))
    end

    assert {:ok, nil} = PluginInstallations.set_enabled(c.base_url, "plugin-example", nil, false)
    File.rm(Path.join(c.root, "installations.json"))

    # Case 2: Activation finishes BEFORE catalog refresh completes (gate /catalog).
    {:ok, view_activation_first, _} = live(c.conn, "/settings/plugins")
    settle_async(view_activation_first)

    File.touch!(Path.join(c.dir, "gate-catalog"))
    select_matching_plugins(view_activation_first)
    view_activation_first |> element("#plugins-enable-selected-confirm") |> render_click()

    # Wait until the activation failure is recorded AND the refresh hit the catalog gate.
    assert eventually(fn ->
             has_element?(view_activation_first, "#plugin-activation-error") and
               File.exists?(Path.join(c.dir, "catalog-hit"))
           end)

    # Now release the catalog refresh so it completes AFTER activation finished.
    File.touch!(Path.join(c.dir, "release-catalog"))
    settle_async(view_activation_first)

    # Error and failure selection must survive the late catalog refresh completion.
    assert has_element?(view_activation_first, "#plugin-activation-error", failed)
    assert has_element?(view_activation_first, "#plugin-activation-error", "no longer available")

    assert [
             %{"selected" => false, "enabled" => "Enabled"},
             %{"selected" => true, "enabled" => "Disabled", "marketplace" => ^failed}
           ] = grid_rows(view_activation_first, "marketplace-plugins")

    # Retrying installs only the failed plugin and clears the error.
    for file <- ["gate-catalog", "catalog-hit", "release-catalog", "withdraw-release"] do
      File.rm(Path.join(c.dir, file))
    end

    artifacts_before_retry =
      Enum.count(installation_requests(c), &String.contains?(&1, "/artifacts/"))

    view_activation_first |> element("#plugins-enable-selected-confirm") |> render_click()
    settle_async(view_activation_first)
    refute has_element?(view_activation_first, "#plugin-activation-error")

    assert Enum.count(installation_requests(c), &String.contains?(&1, "/artifacts/")) ==
             artifacts_before_retry + 1

    assert {:ok, records} = enabled_plugins()
    assert Enum.sort(Enum.map(records, & &1["registry_url"])) == [c.base_url, failed]
  end

  test "invalid URL values leave the existing marketplace intact", c do
    configure!(c)

    for value <- [nil, [], %{}, "", "invalid"] do
      assert {:error, :invalid_marketplace} = ConfigManager.set_plugin_marketplace(value, "")
      assert ConfigManager.get_plugin_config() == c.config
    end
  end

  test "failed downloads and withdrawn versions show the cause and leave no installation", c do
    configure!(c)
    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)

    for {reply, message} <- [
          {"401", "HTTP 401"},
          {"403", "HTTP 403"},
          {"404", "no longer available"},
          {"digest", "SHA-256 digest"}
        ] do
      File.write!(Path.join(c.dir, "install-error"), reply)
      assert [row] = grid_rows(view, "marketplace-plugins")
      toggle_plugin(view, row)
      assert has_element?(view, "#plugin-activation-error", message)
      assert [%{"enabled" => "Disabled"}] = grid_rows(view, "marketplace-plugins")
      refute File.exists?(Path.join(c.root, "installations.json"))
    end
  end

  test "built-in Backplane marketplace defaults, disable-only enforcement, and canonical URLs",
       c do
    Application.delete_env(:sigma_session, :builtin_plugin_marketplaces)
    expected_url = "https://backplane.gsmlg.net/marketplaces/backplane"

    assert ConfigManager.get_plugin_config() == nil

    assert [
             %{
               "id" => "backplane",
               "name" => "Backplane",
               "registryUrl" => ^expected_url,
               "builtin" => true,
               "enabled" => true
             }
           ] = ConfigManager.list_plugin_marketplaces()

    assert ConfigManager.normalize_marketplace_url(expected_url <> ".git/") == expected_url
    assert {:error, :builtin_marketplace} = ConfigManager.delete_plugin_marketplace(expected_url)

    assert :ok = ConfigManager.set_plugin_marketplace_enabled(expected_url <> ".git", false)

    assert [%{"registryUrl" => ^expected_url, "enabled" => false}] =
             ConfigManager.list_plugin_marketplaces()

    assert ConfigManager.enabled_plugin_marketplaces(ConfigManager.get_plugin_config()) == []

    assert :ok = ConfigManager.set_plugin_marketplace_enabled(expected_url, true)

    assert [%{"registryUrl" => ^expected_url, "enabled" => true}] =
             ConfigManager.enabled_plugin_marketplaces(ConfigManager.get_plugin_config())

    assert {:error, :marketplace_already_added} =
             ConfigManager.add_plugin_marketplace(expected_url, "")

    assert {:ok, _} = ConfigManager.add_credential("Backplane Key", "bp-secret-1")

    {bp_key_id, _} =
      Enum.find(ConfigManager.get_config()["credentials"], fn {_id, cred} ->
        cred["name"] == "Backplane Key"
      end)

    assert {:error, :invalid_credential} =
             ConfigManager.set_plugin_marketplace_credential(expected_url, "missing-cred")

    assert :ok =
             ConfigManager.set_plugin_marketplace_credential(expected_url <> ".git", bp_key_id)

    assert [%{"registryUrl" => ^expected_url, "credentialId" => ^bp_key_id, "enabled" => true}] =
             ConfigManager.list_plugin_marketplaces()

    # Even if a legacy top-level registryUrl had a credential, clearing via builtin override wins
    settings = Formata.JSON.decode!(File.read!(c.settings))

    updated_plugins =
      settings["plugins"]
      |> Map.put("registryUrl", expected_url)
      |> Map.put("credentialId", bp_key_id)

    File.write!(c.settings, Formata.JSON.encode!(Map.put(settings, "plugins", updated_plugins)))

    assert :ok = ConfigManager.set_plugin_marketplace_credential(expected_url, "")

    assert [%{"registryUrl" => ^expected_url, "credentialId" => "", "enabled" => true}] =
             ConfigManager.list_plugin_marketplaces()

    assert File.exists?(c.settings)
  end

  test "built-in and custom marketplaces can configure and clear credentials from Settings", c do
    builtin_url = c.base_url <> "/marketplaces/backplane"
    custom_url = c.base_url <> "/marketplaces/private"

    Application.put_env(:sigma_session, :builtin_plugin_marketplaces, [
      %{
        "id" => "backplane",
        "name" => "Backplane",
        "registryUrl" => builtin_url,
        "builtin" => true,
        "enabled" => true
      }
    ])

    File.write!(Path.join(c.dir, "require-auth"), "secret-token-123")
    assert {:ok, _} = ConfigManager.add_credential("Backplane Token", "secret-token-123")
    assert {:ok, _} = ConfigManager.add_credential("Alt Token", "wrong-token")

    {bp_token_id, _} =
      Enum.find(ConfigManager.get_config()["credentials"], fn {_id, cred} ->
        cred["name"] == "Backplane Token"
      end)

    {:ok, view, _} = live(c.conn, "/settings/plugins")
    html = settle_async(view)

    # Without credential, the built-in marketplace fails with HTTP 401
    assert html =~ "HTTP 401"

    assert [
             %{"url" => ^builtin_url, "origin" => "Built-in", "credential" => "None"} =
               builtin_row
           ] =
             grid_rows(view, "plugin-marketplaces-grid")

    # Open credential modal on built-in marketplace
    view
    |> with_target(to_string(builtin_row["target"]))
    |> render_click("edit_marketplace", %{"id" => builtin_row["id"]})

    assert has_element?(view, "#marketplace-credential-modal", builtin_url)
    assert has_element?(view, "#marketplace-credential-modal a[href='/settings/credentials']")

    # Save valid credential on built-in marketplace
    view
    |> form("#marketplace-credential-form", marketplace_edit: %{credentialId: bp_token_id})
    |> render_submit()

    html = settle_async(view)
    refute has_element?(view, "#marketplace-credential-modal")
    refute html =~ "HTTP 401"

    assert [
             %{
               "url" => ^builtin_url,
               "origin" => "Built-in",
               "credential" => "Backplane Token"
             }
           ] = grid_rows(view, "plugin-marketplaces-grid")

    assert [%{"marketplace" => ^builtin_url, "name" => "Example tools"}] =
             grid_rows(view, "marketplace-plugins")

    # Add a custom marketplace without credential, then configure its credential via edit modal
    view
    |> form("#plugin-marketplace-form", marketplace: %{registryUrl: custom_url, credentialId: ""})
    |> render_submit()

    html = settle_async(view)
    assert html =~ "HTTP 401"

    custom_row =
      Enum.find(grid_rows(view, "plugin-marketplaces-grid"), &(&1["url"] == custom_url))

    assert custom_row["credential"] == "None"

    view
    |> with_target(to_string(custom_row["target"]))
    |> render_click("edit_marketplace", %{"id" => custom_row["id"]})

    view
    |> form("#marketplace-credential-form", marketplace_edit: %{credentialId: bp_token_id})
    |> render_submit()

    html = settle_async(view)
    refute html =~ "HTTP 401"

    assert [
             %{"url" => ^builtin_url, "credential" => "Backplane Token"},
             %{"url" => ^custom_url, "credential" => "Backplane Token"}
           ] = grid_rows(view, "plugin-marketplaces-grid")

    # Clear credential on built-in marketplace back to None
    view
    |> with_target(to_string(builtin_row["target"]))
    |> render_click("edit_marketplace", %{"id" => builtin_row["id"]})

    view
    |> form("#marketplace-credential-form", marketplace_edit: %{credentialId: ""})
    |> render_submit()

    html = settle_async(view)
    assert html =~ "HTTP 401"

    assert [
             %{"url" => ^builtin_url, "credential" => "None"},
             %{"url" => ^custom_url, "credential" => "Backplane Token"}
           ] = grid_rows(view, "plugin-marketplaces-grid")
  end

  test "built-in marketplace can be disabled but not deleted alongside multiple custom marketplaces",
       c do
    builtin_url = c.base_url <> "/marketplaces/backplane"
    custom1 = c.base_url <> "/marketplaces/team-one"
    custom2 = c.base_url <> "/marketplaces/team-two"

    Application.put_env(:sigma_session, :builtin_plugin_marketplaces, [
      %{
        "id" => "backplane",
        "name" => "Backplane",
        "registryUrl" => builtin_url,
        "builtin" => true,
        "enabled" => true
      }
    ])

    {:ok, view, _} = live(c.conn, "/settings/plugins")
    render_async(view, 5_000)

    for url <- [custom1, custom2] do
      view
      |> form("#plugin-marketplace-form", marketplace: %{registryUrl: url})
      |> render_submit()

      render_async(view, 5_000)
    end

    rows = grid_rows(view, "plugin-marketplaces-grid")
    assert Enum.map(rows, & &1["url"]) == [builtin_url, custom1, custom2]
    assert Enum.map(rows, & &1["origin"]) == ["Built-in", "Custom", "Custom"]
    assert Enum.map(rows, & &1["enabled"]) == ["Enabled", "Enabled", "Enabled"]

    [builtin_row, custom1_row, custom2_row] = rows

    view
    |> with_target(to_string(builtin_row["target"]))
    |> render_click("delete_marketplace", %{"id" => builtin_row["id"]})

    assert has_element?(view, "#marketplace-error", "cannot be deleted")

    assert Enum.map(grid_rows(view, "plugin-marketplaces-grid"), & &1["url"]) ==
             [builtin_url, custom1, custom2]

    builtin_plugin =
      Enum.find(
        grid_rows(view, "marketplace-plugins"),
        &(&1["marketplace"] == builtin_url)
      )

    toggle_plugin(view, builtin_plugin)
    assert {:ok, [%{"registry_url" => ^builtin_url}]} = enabled_plugins()

    grid_confirm_status(view, "plugin-marketplaces-grid", builtin_row, false)

    render_async(view, 5_000)

    assert [
             %{"url" => ^builtin_url, "enabled" => "Disabled"},
             %{"url" => ^custom1, "enabled" => "Enabled"},
             %{"url" => ^custom2, "enabled" => "Enabled"}
           ] = grid_rows(view, "plugin-marketplaces-grid")

    assert {:ok, []} = enabled_plugins()

    refute Enum.any?(
             grid_rows(view, "marketplace-plugins"),
             &(&1["marketplace"] == builtin_url)
           )

    grid_confirm_status(view, "plugin-marketplaces-grid", builtin_row, true)

    render_async(view, 5_000)
    assert {:ok, [%{"registry_url" => ^builtin_url}]} = enabled_plugins()

    grid_confirm_status(view, "plugin-marketplaces-grid", custom1_row, false)

    view
    |> with_target(to_string(custom2_row["target"]))
    |> render_click("delete_marketplace", %{"id" => custom2_row["id"]})

    render_async(view, 5_000)

    assert [
             %{"url" => ^builtin_url, "enabled" => "Enabled"},
             %{"url" => ^custom1, "enabled" => "Disabled"}
           ] = grid_rows(view, "plugin-marketplaces-grid")
  end

  test "marketplace diagnostics belong to the installed release and survive grid queries", c do
    configure!(c)
    other = c.base_url <> "/other"
    assert :ok = ConfigManager.add_plugin_marketplace(other, "")

    assert {:ok, installed} =
             PluginInstallations.set_enabled(
               c.base_url,
               "plugin-example",
               "release-example",
               true
             )

    missing = Path.join(c.dir, "absent-plugin")
    File.rename!(installed["root"], missing)
    release_file = Path.join(c.dir, "release.json")

    latest =
      release_file |> File.read!() |> Formata.JSON.decode!() |> Map.put("release_id", "next")

    File.write!(release_file, Formata.JSON.encode!(latest))

    {:ok, view, _} = live(c.conn, "/settings/plugins")
    settle_async(view)
    [affected, unaffected] = grid_rows(view, "marketplace-plugins")
    assert affected["marketplace"] == c.base_url
    assert affected["upgrade"]
    assert affected["release"] == "next"

    assert [
             %{
               "message" => "installed plugin content could not be read",
               "plugin_name" => _,
               "path" => _
             }
           ] = affected["diagnostics"]

    assert unaffected["marketplace"] == other
    assert unaffected["plugin_id"] == affected["plugin_id"]
    assert unaffected["diagnostics"] == []

    assert Enum.any?(
             grid_snapshot(view, "marketplace-plugins")["columns"],
             &(&1["id"] == "name" and &1["renderer"] == "pluginName")
           )

    before = File.read!(c.log)
    File.rename!(missing, installed["root"])
    grid_query(view, "marketplace-plugins", %{"keyword" => "Example tools", "pageSize" => 1})
    [row] = grid_rows(view, "marketplace-plugins")
    assert row["diagnostics"] == affected["diagnostics"]
    select_plugin(view, row)
    assert [selected] = grid_rows(view, "marketplace-plugins")
    assert selected["selected"]
    assert selected["diagnostics"] == affected["diagnostics"]

    grid_query(view, "marketplace-plugins", %{"pageIndex" => 1})

    assert [%{"marketplace" => ^other, "diagnostics" => []}] =
             grid_rows(view, "marketplace-plugins")

    grid_query(view, "marketplace-plugins", %{"pageIndex" => 0})
    assert [^selected] = grid_rows(view, "marketplace-plugins")
    assert File.read!(c.log) == before

    view |> element("#refresh-plugin-catalogs") |> render_click()
    settle_async(view)
    assert [%{"diagnostics" => []}] = grid_rows(view, "marketplace-plugins")
  end

  @tag extra_files: %{
         "skills/expected-name/SKILL.md" =>
           "---\nname: declared-name\ndescription: Valid description\n---\nBody"
       }
  test "Skills and Plugins show both names for a mismatched installed skill", c do
    configure!(c)

    assert {:ok, _} =
             PluginInstallations.set_enabled(
               c.base_url,
               "plugin-example",
               "release-example",
               true
             )

    {:ok, skills, _} = live(c.conn, "/settings/skills")
    render_async(skills, 5_000)
    [warning] = Enum.filter(grid_rows(skills, "skills-table"), & &1["diagnostic_only"])

    {:ok, plugins, _} = live(c.conn, "/settings/plugins")
    settle_async(plugins)
    [plugin] = grid_rows(plugins, "marketplace-plugins")

    for row <- [warning, plugin] do
      assert %{"field" => "name", "message" => message} =
               Enum.find(row["diagnostics"], &(&1["path"] == "skills/expected-name/SKILL.md"))

      assert message =~ "declared-name"
      assert message =~ "expected-name"
    end
  end

  test "a warm Skills page retains the remote catalog and its installed plugin warning", c do
    configure!(c)

    assert {:ok, _} =
             PluginInstallations.set_enabled(
               c.base_url,
               "plugin-example",
               "release-example",
               true
             )

    [installed] = installations(c)
    File.rename!(installed["root"], Path.join(c.dir, "unavailable-plugin"))

    {:ok, config} =
      ConfigManager.add_provider(%{
        "name" => "Skills registry",
        "credential_id" => "",
        "kind" => "backplane",
        "api_type" => "openai",
        "service_origin" => c.base_url
      })

    [provider_id] = Map.keys(config["providers"])
    :ok = ConfigManager.configure_skill_source("remote", "backplane", provider_id)

    {:ok, cold, _} = live(c.conn, "/settings/skills")
    cold_html = render_async(cold, 5_000)
    assert_plugin_skill_warning(cold_html)
    requests_after_cold = catalog_request_count(c)
    assert requests_after_cold > 0

    conn = get(c.conn, "/settings/skills")
    initial_html = html_response(conn, 200)
    {:ok, warm, _} = live(conn)
    render_async(warm, 5_000)

    assert_plugin_skill_warning(initial_html)
    assert catalog_request_count(c) == requests_after_cold

    [warning] = Enum.filter(grid_rows(warm, "skills-table"), & &1["diagnostic_only"])
    render_click(warm, "preview_skill", %{"key" => warning["id"]})
    refute has_element?(warm, "#skill-preview")
  end

  defp assert_plugin_skill_warning(html) do
    rows = grid_rows(html, "skills-table")
    assert Enum.any?(rows, &(&1["name"] == "Remote Review"))

    assert [
             %{
               "selectable" => false,
               "diagnostics" => [%{"message" => "installed plugin content could not be read"}]
             }
           ] = Enum.filter(rows, & &1["diagnostic_only"])

    refute html =~ "Some skills could not be loaded"
  end

  test "enabled plugin skills, MCP servers, and hooks are labeled with plugin source across UI pages",
       c do
    plugin_files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name" => "atlas-tools",
          "version" => "1.2.0"
        }),
      "skills/atlas-review/SKILL.md" =>
        "---\nname: atlas-review\ndescription: Review changes with Atlas\n---\nRun atlas checks.\n",
      "mcp.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
          "mcpServers" => %{
            "atlas_mcp" => %{
              "type" => "stdio",
              "command" => "./bin/server",
              "args" => ["--port", "0"]
            }
          }
        }),
      "hooks/hooks.json" =>
        Formata.JSON.encode!(%{
          "hooks" => %{
            "PreToolUse" => [
              %{
                "matcher" => "Bash",
                "hooks" => [
                  %{
                    "type" => "command",
                    "command" => "${PLUGIN_ROOT}/bin/check.sh",
                    "timeout" => 15
                  }
                ]
              }
            ]
          }
        })
    }

    assert {:ok, artifact} = Archive.pack(plugin_files)
    File.write!(Path.join(c.dir, "artifact.tgz"), artifact)

    File.write!(
      Path.join(c.dir, "release.json"),
      Formata.JSON.encode!(%{
        "plugin_id" => "plugin-atlas",
        "release_id" => "release-atlas",
        "artifact_digest" => Archive.digest(artifact)
      })
    )

    builtin_url = c.base_url <> "/marketplaces/backplane"

    Application.put_env(:sigma_session, :builtin_plugin_marketplaces, [
      %{
        "id" => "backplane",
        "name" => "Backplane",
        "registryUrl" => builtin_url,
        "builtin" => true,
        "enabled" => true
      }
    ])

    assert {:ok, _} =
             PluginInstallations.set_enabled(builtin_url, "plugin-atlas", "release-atlas", true)

    # 1. Settings -> Skills
    {:ok, skills_view, _} = live(c.conn, "/settings/skills")
    render_async(skills_view, 5_000)

    assert [
             %{
               "name" => "atlas-review",
               "source_label" => "Plugin: atlas-tools",
               "from_plugin" => true,
               "selectable" => true,
               "enabled" => "Enabled"
             } = skill_row
           ] = grid_rows(skills_view, "skills-table")

    render_click(skills_view, "preview_skill", %{"key" => skill_row["id"]})
    preview_html = render_async(skills_view, 5_000)
    assert preview_html =~ "Plugin: atlas-tools"
    skills_view |> element("#skill-detail-back") |> render_click()

    # 2. Project -> Skills (Global tab)
    workdir = Path.join(c.dir, "repo")
    File.mkdir_p!(workdir)
    {:ok, _repo} = RepoManager.add_repo(workdir, name: "Repo")
    encoded_repo = Base.url_encode64(workdir, padding: false)

    {:ok, project_skills_view, _} = live(c.conn, "/repository/#{encoded_repo}/skills?tab=global")
    render_async(project_skills_view, 5_000)

    assert [
             %{
               "name" => "atlas-review",
               "source_label" => "Plugin: atlas-tools",
               "from_plugin" => true,
               "selectable" => true,
               "enabled" => "Enabled",
               "overridden" => false
             } = project_skill
           ] = grid_rows(project_skills_view, "project-skills-table")

    # 3. Settings -> MCP
    {:ok, _} =
      ConfigManager.put_mcp_server("user_local", %{
        "type" => "stdio",
        "command" => "echo",
        "args" => ["hi"]
      })

    {:ok, mcp_view, _} = live(c.conn, "/settings/mcp")
    render_async(mcp_view, 5_000)
    mcp_rows = grid_rows(mcp_view, "mcp-servers-table")

    assert Enum.any?(
             mcp_rows,
             &(&1["name"] == "user_local" and &1["source_label"] == "User" and
                 &1["from_plugin"] == false)
           )

    assert %{
             "name" => "atlas_mcp",
             "source_label" => "Plugin: atlas-tools",
             "enabled" => "Disabled"
           } =
             mcp = Enum.find(mcp_rows, & &1["from_plugin"])

    assert [%{enabled?: false, overridden?: false}] = PluginInventory.mcp_servers(workdir)
    grid_confirm_status(mcp_view, "mcp-servers-table", mcp, true)
    render_async(mcp_view, 5_000)
    assert [%{enabled?: true, overridden?: false}] = PluginInventory.mcp_servers(workdir)
    assert [%{enabled?: true}] = PluginInventory.skills(workdir).skills

    {:ok, settings, _} = live(c.conn, "/repository/#{encoded_repo}/settings")
    render_async(settings, 5_000)
    action = "#project-mcp-" <> Base.url_encode64(mcp["id"], padding: false)
    settings |> element(action <> "-confirm") |> render_click()
    render_async(settings, 5_000)
    assert [%{enabled?: false, overridden?: true}] = PluginInventory.mcp_servers(workdir)
    assert [%{enabled?: true}] = PluginInventory.mcp_servers()

    [current_skill] = grid_rows(skills_view, "skills-table")
    grid_confirm_status(skills_view, "skills-table", current_skill, false)
    assert [%{"enabled" => "Disabled"}] = grid_rows(skills_view, "skills-table")

    assert [%{enabled?: false, overridden?: false} = skill] =
             PluginInventory.skills(workdir).skills

    ref = Sigma.Agent.Backplane.PluginSkills.reference(skill)
    assert {:error, _} = PluginInventory.prepare_skill(ref, "", cwd: workdir)

    {:ok, project, _} = live(c.conn, "/repository/#{encoded_repo}/skills?tab=global")
    render_async(project, 5_000)

    assert [%{"id" => id, "enabled" => "Disabled"} = inherited] =
             grid_rows(project, "project-skills-table")

    assert project_skill["id"] == id
    grid_confirm_status(project, "project-skills-table", inherited, true)
    render_async(project, 5_000)

    assert [%{"enabled" => "Enabled", "overridden" => true} = overridden] =
             grid_rows(project, "project-skills-table")

    assert [%{enabled?: false}] = PluginInventory.skills().skills
    assert {:ok, expanded} = PluginInventory.prepare_skill(ref, "", cwd: workdir)
    assert expanded.content =~ "Run atlas checks."
    Enum.each(expanded.prepared_resources, & &1.release.())
    assert [%{enabled?: false}] = PluginInventory.mcp_servers(workdir)

    grid_confirm_status(project, "project-skills-table", overridden, :inherit)
    render_async(project, 5_000)

    assert [%{"enabled" => "Disabled", "overridden" => false}] =
             grid_rows(project, "project-skills-table")

    settings |> element(action <> "-inherit-confirm") |> render_click()
    render_async(settings, 5_000)
    assert [%{enabled?: true, overridden?: false}] = PluginInventory.mcp_servers(workdir)
    assert RepoManager.disabled_skills(workdir) == []

    # 4. Settings -> Hooks
    {:ok, hooks_view, _hooks_html} = live(c.conn, "/settings/hooks")
    hooks_html = render_async(hooks_view, 5_000)
    assert hooks_html =~ "1 from plugin"
    assert has_element?(hooks_view, ~s([data-hook-plugin="atlas-tools"]))
    assert has_element?(hooks_view, ~s([data-hook-command="${PLUGIN_ROOT}/bin/check.sh"]))
    refute File.exists?(ConfigManager.hooks_file())

    # 5. Disabling the marketplace removes plugin skills, MCP servers, and hooks
    assert :ok = ConfigManager.set_plugin_marketplace_enabled(builtin_url, false)

    {:ok, skills_after, _} = live(c.conn, "/settings/skills")
    render_async(skills_after, 5_000)
    assert grid_rows(skills_after, "skills-table") == []

    {:ok, mcp_after, _} = live(c.conn, "/settings/mcp")
    render_async(mcp_after, 5_000)
    assert [%{"name" => "user_local"}] = grid_rows(mcp_after, "mcp-servers-table")

    {:ok, hooks_after, _hooks_after_html} = live(c.conn, "/settings/hooks")
    hooks_after_html = render_async(hooks_after, 5_000)
    refute hooks_after_html =~ "1 from plugin"
    refute has_element?(hooks_after, ~s([data-hook-plugin="atlas-tools"]))
  end

  test "multi-marketplace requests display legacy unpinned semantics, removed sources, and install from pinned secondary source",
       c do
    configure!(c)
    secondary = c.base_url <> "/marketplaces/secondary"
    removed = c.base_url <> "/marketplaces/removed"
    assert :ok = ConfigManager.add_plugin_marketplace(secondary, "")

    requests = [
      %{
        "id" => "req-legacy-unpinned",
        "status" => "requested",
        "registry_url" => c.base_url,
        "arguments" => %{
          "tool_type" => "plugin",
          "action_type" => "install",
          "tool_id" => "plugin-example",
          "suggest_reason" => "Legacy request"
        },
        "invocation" => %{"invocation_id" => "legacy-1"},
        "requested_at" => 1_700_000_000_000_001
      },
      %{
        "id" => "req-secondary-pinned",
        "status" => "requested",
        "registry_url" => secondary,
        "plugin_id" => "plugin-example",
        "release_id" => "release-example",
        "arguments" => %{
          "tool_type" => "plugin",
          "action_type" => "install",
          "tool_id" =>
            PluginResources.encode_tool_id(secondary, "plugin-example", "release-example"),
          "suggest_reason" => "Secondary pinned request"
        },
        "invocation" => %{"invocation_id" => "sec-1"},
        "requested_at" => 1_700_000_000_000_002
      },
      %{
        "id" => "req-removed-source",
        "status" => "requested",
        "registry_url" => removed,
        "plugin_id" => "plugin-example",
        "release_id" => "release-example",
        "arguments" => %{
          "tool_type" => "plugin",
          "action_type" => "install",
          "tool_id" =>
            PluginResources.encode_tool_id(removed, "plugin-example", "release-example"),
          "suggest_reason" => "Removed marketplace request"
        },
        "invocation" => %{"invocation_id" => "rem-1"},
        "requested_at" => 1_700_000_000_000_003
      }
    ]

    File.mkdir_p!(c.root)
    File.write!(c.requests, Formata.JSON.encode!(%{"version" => 1, "requests" => requests}))

    {:ok, view, _} = live(c.conn, "/settings/plugins")
    html = settle_async(view)

    # Legacy unpinned request shows explicit legacy semantics
    assert html =~ "Latest available at install (legacy request without pinned release)"
    # Removed marketplace request stays visible with warning
    assert html =~ removed
    assert html =~ "Marketplace removed or disabled"
    # Pinned secondary request shows its marketplace and release
    assert html =~ secondary
    assert html =~ "release-example"

    # Clicking install on removed-source request gives explicit error and preserves request
    removed_btn = "#plugin-install-" <> Base.url_encode64("req-removed-source", padding: false)
    view |> element(removed_btn) |> render_click()
    settle_async(view)
    assert has_element?(view, "#plugins-error", "no longer configured or enabled")
    assert length(Formata.JSON.decode!(File.read!(c.requests))["requests"]) == 3

    # Clicking install on secondary pinned request installs from secondary marketplace
    sec_btn = "#plugin-install-" <> Base.url_encode64("req-secondary-pinned", padding: false)
    view |> element(sec_btn) |> render_click()
    settle_async(view)
    assert has_element?(view, "#plugin-installation-result", secondary)

    assert [
             %{
               "registry_url" => ^secondary,
               "release_id" => "release-example",
               "status" => "installed"
             }
           ] =
             installations(c)
  end

  test "stale Settings tab rejects install after another tab disables the last marketplace with zero downloads and still shows history",
       c do
    configure!(c)
    [req1, req2] = requests!(c, 2)

    # Complete req1 while marketplace is enabled
    assert {:ok, host} = PluginInstallations.configured()
    assert {:ok, _} = PluginInstallations.install(host, req1["id"], :settings)

    # Tab 1 opens Settings and loads req2 while marketplace is still enabled
    {:ok, tab1, _} = live(c.conn, "/settings/plugins")
    settle_async(tab1)
    req2_btn = "#plugin-install-" <> Base.url_encode64(req2["id"], padding: false)
    assert has_element?(tab1, req2_btn)

    downloads_before =
      c.log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.count(&String.contains?(&1, "/artifacts/"))

    {:ok, tab2, _} = live(c.conn, "/settings/plugins")
    settle_async(tab2)
    [source] = grid_rows(tab2, "plugin-marketplaces-grid")

    # Model the first tab's confirmation waiting behind another installation.
    :sys.suspend(host.writer)

    try do
      tab1 |> element(req2_btn) |> render_click()

      grid_confirm_status(tab2, "plugin-marketplaces-grid", source, false)

      assert ConfigManager.enabled_plugin_marketplaces(ConfigManager.get_plugin_config()) == []
    after
      :sys.resume(host.writer)
    end

    html = settle_async(tab1)

    downloads_after =
      c.log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.count(&String.contains?(&1, "/artifacts/"))

    assert downloads_after == downloads_before
    assert has_element?(tab1, "#plugins-error", "no longer configured or enabled")

    # Even with 0 enabled marketplaces, Settings still shows completed req1 and disabled-source req2!
    assert has_element?(tab1, "#plugins-unconfigured")
    assert html =~ "Installed"
    assert html =~ "Marketplace removed or disabled"
    assert has_element?(tab1, "#plugin-page-position", "of 2")
  end

  defp requests!(c, count) do
    requests =
      Enum.map(1..count, fn index ->
        %{
          "id" => "plugin-request-#{index}",
          "status" => "requested",
          "registry_url" => c.config["registryUrl"],
          "arguments" => %{
            "tool_type" => "plugin",
            "action_type" => "install",
            "tool_id" => "plugin-example",
            "suggest_reason" => "  请安装\r\n完整原文 #{index}"
          },
          "invocation" => %{"invocation_id" => "ui-fixture-#{index}"},
          "requested_at" => 1_700_000_000_000_000 + index
        }
      end)

    File.mkdir_p!(c.root)
    File.write!(c.requests, Formata.JSON.encode!(%{"version" => 1, "requests" => requests}))
    requests
  end

  defp installations(c) do
    c.root
    |> Path.join("installations.json")
    |> File.read!()
    |> Formata.JSON.decode!()
    |> Map.fetch!("installations")
  end

  defp installation_requests(c) do
    c.log
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.contains?(&1, "/catalog"))
  end

  defp catalog_request_count(c) do
    c.log
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.count(&String.contains?(&1, "/catalog"))
  end

  defp eventually(fun, attempts \\ 300)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end

  defp settle_async(view, passes \\ 10)
  defp settle_async(view, 0), do: render_async(view, 5_000)

  defp settle_async(view, passes) do
    html = render_async(view, 5_000)

    if html =~ "Loading plugins…" or html =~ "Loading plugin requests…" or
         html =~ "Saving plugin status…" do
      settle_async(view, passes - 1)
    else
      html
    end
  end

  defp toggle_plugin(view, row) do
    grid_confirm_status(view, "marketplace-plugins", row, row["enabled"] != "Enabled")
    settle_async(view)
  end

  defp select_plugin(view, row) do
    view
    |> with_target(to_string(row["target"]))
    |> render_click("toggle_plugin_selection", %{"id" => row["id"], "selected" => "true"})
  end

  defp select_matching_plugins(view) do
    %{"event" => event, "target" => target} = plugin_selection_header(view)

    view
    |> with_target(to_string(target))
    |> render_click(event, %{"selected" => "true"})
  end

  defp plugin_selection_header(view) do
    grid_snapshot(view, "marketplace-plugins")["columns"]
    |> Enum.find(&(&1["renderer"] == "pluginSelection"))
    |> Map.fetch!("selectionHeader")
  end

  defp enabled_plugins do
    PluginResources.enabled_installations(ConfigManager.get_plugin_config() || %{})
  end

  defp registry do
    """
    import http.server,json,pathlib,sys,threading,time,urllib.parse
    directory,root,log_path=map(pathlib.Path,sys.argv[1:])
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_GET(self):
            with log_path.open('a') as log: log.write(json.dumps({'path':self.path})+'\\n')
            path=urllib.parse.urlsplit(self.path).path
            if path.startswith('/unavailable/'):
                self.send_error(503)
                return
            auth_file=(directory/'require-auth')
            if auth_file.exists() and self.headers.get('authorization') != 'Bearer ' + auth_file.read_text().strip():
                self.send_error(401)
                return
            if path.endswith('/catalog') and (directory/'gate-catalog').exists():
                (directory/'catalog-hit').write_text('1')
                deadline=time.monotonic()+10.0
                while not (directory/'release-catalog').exists() and time.monotonic()<deadline:
                    time.sleep(0.01)
            failure=(directory/'install-error')
            if path.startswith('/withdrawn/') and path.endswith('/resolve') and (directory/'withdraw-release').exists():
                if (directory/'gate-withdrawn').exists():
                    (directory/'withdrawn-hit').write_text('1')
                    deadline=time.monotonic()+10.0
                    while not (directory/'release-withdrawn').exists() and time.monotonic()<deadline:
                        time.sleep(0.01)
                self.send_error(404)
                return
            if path.endswith('/resolve') and failure.exists() and failure.read_text().isdigit():
                self.send_error(int(failure.read_text()))
                return
            if '/artifacts/' in path:
                if (directory/'break-refresh').exists(): (root/'requests.json').write_text('{')
                body=(directory/'artifact.tgz').read_bytes()
                if failure.exists() and failure.read_text() == 'digest': body=b'changed package'
            elif path == '/skill-protocol/v1/catalog':
                skill={'skill_id':'review','name':'Remote Review','publication_status':'ready'}
                body=json.dumps({'protocol_version':'1','data':[skill],'next_cursor':None}).encode()
            elif path.endswith('/catalog'):
                item=json.loads((directory/'release.json').read_bytes())
                body=json.dumps({'data':[dict(item,name='Example tools')],'next_cursor':None}).encode()
            else:
                body=(directory/'release.json').read_bytes()
            self.send_response(200)
            self.send_header('content-type','application/octet-stream' if '/artifacts/' in path else 'application/json')
            self.send_header('content-length',str(len(body)))
            self.end_headers()
            self.wfile.write(body)
    server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
    print(server.server_address[1],flush=True)
    def close_on_eof():
        sys.stdin.buffer.read()
        server.shutdown()
    threading.Thread(target=close_on_eof,daemon=True).start()
    server.serve_forever()
    server.server_close()
    """
  end
end
