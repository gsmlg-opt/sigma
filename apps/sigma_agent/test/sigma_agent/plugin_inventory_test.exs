defmodule Sigma.Agent.PluginInventoryTest do
  use ExUnit.Case, async: false

  alias Backplane.PluginProtocol.Archive
  alias Sigma.Agent.{PluginInstallations, PluginInventory}
  alias Sigma.Coding.Hooks.Spec
  alias Sigma.Coding.Hooks.Spec.Command
  alias Sigma.Session.ConfigManager

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous_agent = Application.fetch_env(:sigma_session, :agent_dir)
    previous_builtin = Application.fetch_env(:sigma_session, :builtin_plugin_marketplaces)

    agent_dir = Path.join(dir, "agent")
    File.mkdir_p!(agent_dir)
    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_session, :builtin_plugin_marketplaces, [])

    plugin_files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name" => "atlas-tools",
          "version" => "1.0.0"
        }),
      "skills/atlas-check/SKILL.md" =>
        "---\nname: atlas-check\ndescription: Check atlas repo\n---\nRun atlas checks for $ARGUMENTS.\n",
      "mcp.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
          "mcpServers" => %{
            "atlas_mcp" => %{
              "type" => "stdio",
              "command" => "./bin/atlas",
              "args" => ["--stdio"]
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
                    "command" => "${PLUGIN_ROOT}/bin/hook.sh --data ${PLUGIN_DATA}",
                    "timeout" => 12
                  }
                ]
              }
            ]
          }
        })
    }

    assert {:ok, artifact} = Archive.pack(plugin_files)
    File.write!(Path.join(dir, "artifact.tgz"), artifact)

    release = %{
      "plugin_id" => "plugin-atlas",
      "release_id" => "release-atlas",
      "artifact_digest" => Archive.digest(artifact)
    }

    File.write!(Path.join(dir, "release.json"), Formata.JSON.encode!(release))

    port =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        args: ["-u", "-c", registry(), dir]
      ])

    assert_receive {^port, {:data, address}}, 5_000
    {number, ""} = Integer.parse(String.trim(address))
    url = "http://127.0.0.1:#{number}/marketplaces/backplane"

    on_exit(fn ->
      root = Path.join(agent_dir, "plugins")

      case Registry.lookup(Sigma.Agent.RepositoryRegistry, {:plugin_requests, root}) do
        [{pid, _}] -> GenServer.stop(pid, :normal)
        [] -> :ok
      end

      if Port.info(port), do: Port.close(port)

      case previous_agent do
        {:ok, value} -> Application.put_env(:sigma_session, :agent_dir, value)
        :error -> Application.delete_env(:sigma_session, :agent_dir)
      end

      case previous_builtin do
        {:ok, value} -> Application.put_env(:sigma_session, :builtin_plugin_marketplaces, value)
        :error -> Application.delete_env(:sigma_session, :builtin_plugin_marketplaces)
      end
    end)

    %{dir: dir, url: url}
  end

  test "projects skills, MCP servers, and expanded runtime hook specs from enabled plugins", c do
    assert PluginInventory.skills() == %{skills: [], diagnostics: []}
    assert PluginInventory.mcp_servers() == []
    assert PluginInventory.hooks() == []
    assert PluginInventory.hook_specs() == []

    assert :ok = ConfigManager.add_plugin_marketplace(c.url, "")
    assert {:ok, installed} = PluginInstallations.set_enabled(c.url, "plugin-atlas", "release-atlas", true)

    assert %{skills: [skill], diagnostics: []} = PluginInventory.skills()
    assert skill.source == :plugin
    assert skill.name == "atlas-check"
    assert skill.plugin_name == "atlas-tools"

    ref = Sigma.Agent.Backplane.PluginSkills.reference(skill)
    assert {:ok, expanded} = PluginInventory.prepare_skill(ref, "apps/sigma_agent")
    assert expanded.content =~ "Run atlas checks for apps/sigma_agent."
    Enum.each(expanded.prepared_resources, & &1.release.())

    assert [
             %{
               server_name: "atlas_mcp",
               plugin_name: "atlas-tools",
               source: :plugin,
               server: %{"type" => "stdio", "command" => "./bin/atlas"}
             }
           ] = PluginInventory.mcp_servers()

    assert [
             %{
               event: :pre_tool_use,
               event_name: "PreToolUse",
               plugin_name: "atlas-tools",
               matcher: "Bash",
               source: :plugin,
               handler: %{
                 "type" => "command",
                 "command" => "${PLUGIN_ROOT}/bin/hook.sh --data ${PLUGIN_DATA}",
                 "timeout" => 12
               }
             }
           ] = PluginInventory.hooks()

    assert [
             %Spec{
               event: :pre_tool_use,
               matcher: "Bash",
               origin: {:plugin, "atlas-tools"},
               trusted?: true,
               handler: %Command{
                 cmd: expanded_cmd,
                 timeout_ms: 12_000
               }
             }
           ] = PluginInventory.hook_specs()

    assert expanded_cmd == "#{installed["root"]}/bin/hook.sh --data #{installed["data_dir"]}"

    assert :ok = ConfigManager.set_plugin_marketplace_enabled(c.url, false)
    assert PluginInventory.skills() == %{skills: [], diagnostics: []}
    assert PluginInventory.mcp_servers() == []
    assert PluginInventory.hooks() == []
    assert PluginInventory.hook_specs() == []
  end

  defp registry do
    """
    import http.server,json,pathlib,sys,threading,urllib.parse
    directory=pathlib.Path(sys.argv[1])
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_GET(self):
            path=urllib.parse.urlsplit(self.path).path
            if '/artifacts/' in path:
                body=(directory/'artifact.tgz').read_bytes()
            elif path.endswith('/catalog'):
                item=json.loads((directory/'release.json').read_bytes())
                body=json.dumps({'data':[dict(item,name='Atlas Tools')],'next_cursor':None}).encode()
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
