defmodule Sigma.Web.PluginsSettingsLiveTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Sigma.Web.DataGridCase

  alias Backplane.PluginProtocol.Archive
  alias Sigma.Session.{ConfigEvents, ConfigManager}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:sigma_session, :agent_dir)
    agent_dir = Path.join(dir, "agent")
    Application.put_env(:sigma_session, :agent_dir, agent_dir)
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
    end)

    %{
      dir: dir,
      config: config,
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

  test "marketplaces feed one searchable plugin grid with independent saved switches", c do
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

  defp toggle_plugin(view, row) do
    view
    |> with_target(to_string(row["target"]))
    |> render_click("toggle_plugin", %{"id" => row["id"]})

    render_async(view, 5_000)
  end

  defp enabled_plugins do
    Sigma.Agent.Backplane.PluginResources.enabled_installations(ConfigManager.get_plugin_config())
  end

  defp registry do
    """
    import http.server,json,pathlib,sys,threading,urllib.parse
    directory,root,log_path=map(pathlib.Path,sys.argv[1:])
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_GET(self):
            with log_path.open('a') as log: log.write(json.dumps({'path':self.path})+'\\n')
            path=urllib.parse.urlsplit(self.path).path
            if path.startswith('/unavailable/'):
                self.send_error(503)
                return
            failure=(directory/'install-error')
            if path.endswith('/resolve') and failure.exists() and failure.read_text().isdigit():
                self.send_error(int(failure.read_text()))
                return
            if '/artifacts/' in path:
                if (directory/'break-refresh').exists(): (root/'requests.json').write_text('{')
                body=(directory/'artifact.tgz').read_bytes()
                if failure.exists() and failure.read_text() == 'digest': body=b'changed package'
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
