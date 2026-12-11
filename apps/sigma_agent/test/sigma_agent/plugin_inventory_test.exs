defmodule Sigma.Agent.PluginInventoryTest do
  use ExUnit.Case, async: false

  alias Backplane.PluginProtocol.Archive
  alias Sigma.Agent.{PluginInstallations, PluginInventory}
  alias Sigma.Coding.Hooks.Spec
  alias Sigma.Coding.Hooks.Spec.Command
  alias Sigma.Session.ConfigManager

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = context do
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

    plugin_files = Map.merge(plugin_files, Map.get(context, :extra_plugin_files, %{}))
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
    assert PluginInventory.active_plugin_count() == 0
  end

  @tag extra_plugin_files: %{
         "skills/expected-name/SKILL.md" =>
           "---\nname: declared-name\ndescription: Valid description\n---\nBody",
         "skills/no-description/SKILL.md" => "---\nname: no-description\n---\nBody",
         "skills/bad-flag/SKILL.md" =>
           "---\nname: bad-flag\ndescription: Valid description\ndisable-model-invocation: not-boolean\n---\nBody",
         "skills/bad-extension/SKILL.md" =>
           "---\nname: bad-extension\ndescription: Valid description\nbackplane: invalid\n---\nBody"
       }
  test "skill diagnostics preserve the protocol findings and identify the installed release", c do
    assert :ok = ConfigManager.add_plugin_marketplace(c.url, "")

    assert {:ok, installed} =
             PluginInstallations.set_enabled(c.url, "plugin-atlas", "release-atlas", true)

    assert %{skills: [%{name: "atlas-check"}], diagnostics: diagnostics} =
             PluginInventory.skills()

    assert length(diagnostics) == 4

    assert Enum.all?(diagnostics, fn diagnostic ->
             Map.take(diagnostic, [:plugin_id, :plugin_name, :registry_url, :release_id]) ==
               %{
                 plugin_id: "plugin-atlas",
                 plugin_name: "atlas-tools",
                 registry_url: c.url,
                 release_id: "release-atlas"
               }
           end)

    by_path = Map.new(diagnostics, &{&1.path, &1})
    assert {:ok, package} = Backplane.PluginProtocol.load_directory(installed["root"])
    assert Enum.any?(package.diagnostics, &(&1.path == "skills/expected-name/SKILL.md"))

    for finding <- package.diagnostics do
      assert Map.take(by_path[finding.path], Map.keys(finding)) == finding
    end

    assert %{
             field: "name",
             reason: :name_directory_mismatch,
             context: %{declared_name: "declared-name", expected_name: "expected-name"}
           } = by_path["skills/expected-name/SKILL.md"]

    assert by_path["skills/bad-flag/SKILL.md"].field == "disable-model-invocation"
    assert by_path["skills/bad-extension/SKILL.md"].message == "backplane metadata is invalid"
    assert PluginInventory.skill_diagnostics(c.url) == diagnostics
    assert PluginInventory.skill_diagnostics("https://other.example/marketplace") == []
  end

  test "verification failures keep the installation identity when no package name is available",
       c do
    assert :ok = ConfigManager.add_plugin_marketplace(c.url, "")

    assert {:ok, installed} =
             PluginInstallations.set_enabled(c.url, "plugin-atlas", "release-atlas", true)

    File.write!(Path.join(installed["root"], "changed.txt"), "changed")

    assert [
             %{
               plugin_id: "plugin-atlas",
               plugin_name: "plugin-atlas",
               registry_url: url,
               release_id: "release-atlas",
               path: "plugin-atlas",
               message: "installed plugin content changed"
             }
           ] =
             PluginInventory.skill_diagnostics(c.url)

    assert url == c.url
  end

  test "active_plugin_count counts distinct active plugins rather than contributed skills (3-skill plugin = 1, MCP-only plugin = 1)",
       %{dir: dir} do
    # Pack plugin 1 with 3 skills
    multi_skill_files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name" => "three-skills",
          "version" => "1.0.0"
        }),
      "skills/skill-one/SKILL.md" => "---\nname: skill-one\ndescription: Skill 1\n---\nBody 1\n",
      "skills/skill-two/SKILL.md" => "---\nname: skill-two\ndescription: Skill 2\n---\nBody 2\n",
      "skills/skill-three/SKILL.md" =>
        "---\nname: skill-three\ndescription: Skill 3\n---\nBody 3\n"
    }

    # Pack plugin 2 with 0 skills and 1 MCP server
    mcp_only_files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name" => "mcp-only",
          "version" => "1.0.0"
        }),
      "mcp.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
          "mcpServers" => %{
            "solo_mcp" => %{"type" => "stdio", "command" => "./bin/solo", "args" => []}
          }
        })
    }

    assert {:ok, art1} = Archive.pack(multi_skill_files)
    assert {:ok, art2} = Archive.pack(mcp_only_files)
    File.write!(Path.join(dir, "art1.tgz"), art1)
    File.write!(Path.join(dir, "art2.tgz"), art2)

    multi_dir = Path.join(dir, "multi_server")
    File.mkdir_p!(multi_dir)

    manifest = %{
      "plugin-three-skills" => %{
        "plugin_id" => "plugin-three-skills",
        "release_id" => "rel-1",
        "artifact" => Path.join(dir, "art1.tgz"),
        "artifact_digest" => Archive.digest(art1)
      },
      "plugin-mcp-only" => %{
        "plugin_id" => "plugin-mcp-only",
        "release_id" => "rel-2",
        "artifact" => Path.join(dir, "art2.tgz"),
        "artifact_digest" => Archive.digest(art2)
      }
    }

    manifest_path = Path.join(multi_dir, "manifest.json")
    File.write!(manifest_path, Formata.JSON.encode!(manifest))

    script = """
    import http.server,json,pathlib,sys,threading,urllib.parse
    manifest=json.loads(pathlib.Path(sys.argv[1]).read_text())
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self,*a): pass
        def do_GET(self):
            p=urllib.parse.urlsplit(self.path)
            if '/artifacts/' in p.path:
                d=p.path.split('/artifacts/',1)[1]
                item=next(v for v in manifest.values() if v['artifact_digest']==d)
                body=pathlib.Path(item['artifact']).read_bytes()
                ct='application/octet-stream'
            elif p.path.endswith('/catalog'):
                items=[{'plugin_id':v['plugin_id'],'release_id':v['release_id'],'artifact_digest':v['artifact_digest'],'name':v['plugin_id']} for v in manifest.values()]
                body=json.dumps({'data':items,'next_cursor':None}).encode()
                ct='application/json'
            else:
                q=urllib.parse.parse_qs(p.query)
                pid=q['plugin_id'][0]
                v=manifest[pid]
                body=json.dumps({'plugin_id':v['plugin_id'],'release_id':v['release_id'],'artifact_digest':v['artifact_digest']}).encode()
                ct='application/json'
            self.send_response(200)
            self.send_header('content-type',ct)
            self.send_header('content-length',str(len(body)))
            self.end_headers()
            self.wfile.write(body)
    s=http.server.ThreadingHTTPServer(('127.0.0.1',0),H)
    print(s.server_address[1],flush=True)
    threading.Thread(target=lambda:(sys.stdin.buffer.read(),s.shutdown()),daemon=True).start()
    s.serve_forever()
    s.server_close()
    """

    port =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        args: ["-u", "-c", script, manifest_path]
      ])

    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
    assert_receive {^port, {:data, addr}}, 5_000
    {pnum, ""} = Integer.parse(String.trim(addr))
    url = "http://127.0.0.1:#{pnum}"

    assert :ok = ConfigManager.add_plugin_marketplace(url, "")

    # Enable ONLY the 3-skill plugin -> 3 skills, but Active plugins == 1
    assert {:ok, _} = PluginInstallations.set_enabled(url, "plugin-three-skills", "rel-1", true)
    assert length(PluginInventory.skills().skills) == 3
    assert PluginInventory.active_plugin_count() == 1

    # Enable the MCP-only plugin too -> still 3 skills, Active plugins == 2
    assert {:ok, _} = PluginInstallations.set_enabled(url, "plugin-mcp-only", "rel-2", true)
    assert length(PluginInventory.skills().skills) == 3
    assert PluginInventory.active_plugin_count() == 2

    # Disable the 3-skill plugin -> 0 skills, but MCP-only plugin still counts as 1!
    assert {:ok, _} = PluginInstallations.set_enabled(url, "plugin-three-skills", nil, false)
    assert PluginInventory.skills().skills == []
    assert PluginInventory.active_plugin_count() == 1
    assert [%{plugin_id: "plugin-mcp-only"}] = PluginInventory.active_plugins()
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
