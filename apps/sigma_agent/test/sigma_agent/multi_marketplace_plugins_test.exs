defmodule Sigma.Agent.MultiMarketplacePluginsTest do
  use ExUnit.Case, async: false

  alias Backplane.PluginProtocol.Archive
  alias Sigma.Agent.{PluginInstallations, Runtime, Subagents}
  alias Sigma.Agent.Backplane.{NativeTools, PluginResources}
  alias Sigma.Session.{ConfigManager, Log, Writer}

  @moduletag :tmp_dir
  @root "multi-marketplace-root"
  @list "list_available_plugins_to_install"
  @request "request_plugin_install"

  defmodule Provider do
    @behaviour Sigma.Ai.Provider

    def stream(params) do
      send(params.options[:test_pid], {:mp_provider, self(), params})

      receive do
        {:mp_response, content} ->
          reason = if Enum.any?(content, &(&1.type == :tool_call)), do: :tool_use, else: :stop

          message = %{
            role: :assistant,
            content: content,
            stop_reason: reason,
            usage: %{input: 1, output: 1, total_tokens: 2},
            model: "mp-test",
            provider: "mp-test",
            api: "openai-responses",
            timestamp: System.system_time(:millisecond)
          }

          [{:start, %{message | content: []}}, {:done, reason, message}]
      end
    end
  end

  setup %{tmp_dir: dir} do
    previous_agent_dir = Application.fetch_env(:sigma_session, :agent_dir)
    previous_builtin = Application.fetch_env(:sigma_session, :builtin_plugin_marketplaces)
    previous_skills = Application.fetch_env(:sigma_session, :global_skills_dir)

    agent_dir = Path.join(dir, "agent")
    File.mkdir_p!(agent_dir)
    Application.put_env(:sigma_session, :agent_dir, agent_dir)
    Application.put_env(:sigma_session, :global_skills_dir, Path.join(dir, "global-skills"))
    Application.put_env(:sigma_session, :builtin_plugin_marketplaces, [])

    state_file = Path.join(dir, "marketplaces_state.json")
    log_file = Path.join(dir, "http.jsonl")
    File.write!(log_file, "")

    artifact_builtin = pack_plugin!("builtin-tools", "1.0.0", "from-builtin")
    artifact_a = pack_plugin!("shared-tools", "1.0.0", "from-marketplace-a")
    artifact_b = pack_plugin!("shared-tools", "2.0.0", "from-marketplace-b")
    artifact_only_b = pack_plugin!("b-only-tools", "1.0.0", "from-only-b")

    File.write!(Path.join(dir, "artifact_builtin.tgz"), artifact_builtin)
    File.write!(Path.join(dir, "artifact_a.tgz"), artifact_a)
    File.write!(Path.join(dir, "artifact_b.tgz"), artifact_b)
    File.write!(Path.join(dir, "artifact_only_b.tgz"), artifact_only_b)

    state = %{
      "builtin" => %{
        "plugins" => %{
          "builtin-plugin" => %{
            "name" => "Built-in Tools",
            "release_id" => "rel-builtin-1",
            "artifact" => "artifact_builtin.tgz",
            "artifact_digest" => Archive.digest(artifact_builtin)
          }
        }
      },
      "market-a" => %{
        "plugins" => %{
          "shared-plugin" => %{
            "name" => "Shared Plugin",
            "release_id" => "rel-a-1",
            "artifact" => "artifact_a.tgz",
            "artifact_digest" => Archive.digest(artifact_a)
          }
        }
      },
      "market-b" => %{
        "plugins" => %{
          "shared-plugin" => %{
            "name" => "Shared Plugin",
            "release_id" => "rel-b-2",
            "artifact" => "artifact_b.tgz",
            "artifact_digest" => Archive.digest(artifact_b)
          },
          "b-only-plugin" => %{
            "name" => "B Only Plugin",
            "release_id" => "rel-b-only-1",
            "artifact" => "artifact_only_b.tgz",
            "artifact_digest" => Archive.digest(artifact_only_b)
          }
        }
      }
    }

    File.write!(state_file, Formata.JSON.encode!(state))

    python = System.find_executable("python3")
    assert is_binary(python)

    port =
      Port.open({:spawn_executable, python}, [
        :binary,
        :exit_status,
        args: ["-u", "-c", multi_registry(), dir, state_file, log_file]
      ])

    assert_receive {^port, {:data, address}}, 5_000
    {port_num, ""} = Integer.parse(String.trim(address))
    base_url = "http://127.0.0.1:#{port_num}"

    root = Path.join(agent_dir, "plugins")

    on_exit(fn ->
      stop_repository(dir)

      case Registry.lookup(Sigma.Agent.RepositoryRegistry, {:plugin_requests, root}) do
        [{pid, _}] -> GenServer.stop(pid, :normal)
        [] -> :ok
      end

      if Port.info(port), do: Port.close(port)

      restore_env(:sigma_session, :agent_dir, previous_agent_dir)
      restore_env(:sigma_session, :builtin_plugin_marketplaces, previous_builtin)
      restore_env(:sigma_session, :global_skills_dir, previous_skills)
    end)

    %{
      dir: dir,
      agent_dir: agent_dir,
      settings_path: Path.join(agent_dir, "settings.json"),
      plugins_root: root,
      requests_path: Path.join(root, "requests.json"),
      state_file: state_file,
      state: state,
      log_file: log_file,
      base_url: base_url,
      builtin_url: base_url <> "/builtin",
      url_a: base_url <> "/market-a",
      url_b: base_url <> "/market-b"
    }
  end

  test "covers all plugin configuration modes from Agent startup through discovery, install, and restart",
       c do
    builtin_entry = %{
      "id" => "backplane",
      "name" => "Backplane",
      "registryUrl" => c.builtin_url,
      "builtin" => true,
      "enabled" => true
    }

    # 1. Default built-in (settings.json missing -> resolves built-in marketplace automatically)
    Application.put_env(:sigma_session, :builtin_plugin_marketplaces, [builtin_entry])
    refute File.exists?(c.settings_path)
    agent = start_agent!(c, "mode-default-builtin")
    root = prompt!(agent, "mode-default-builtin")
    assert Enum.all?(NativeTools.plugin_names(), &(&1 in tool_names(root)))
    root = call!(root, @list, %{})
    listed = result_data!(root, @list)
    assert Enum.map(listed["marketplaces"], & &1["registry_url"]) == [c.builtin_url]
    assert [%{"plugin_id" => "builtin-plugin", "registry_url" => url}] = listed["data"]
    assert url == c.builtin_url
    finish!(root, agent, "mode-default-builtin")
    stop_repository(c.dir)

    # 2. Built-in toggle only (no top-level registryUrl)
    assert :ok = ConfigManager.set_plugin_marketplace_enabled(c.builtin_url, true)
    assert ConfigManager.get_plugin_config()["registryUrl"] == nil
    agent = start_agent!(c, "mode-builtin-toggle")
    root = prompt!(agent, "mode-builtin-toggle")
    assert Enum.all?(NativeTools.plugin_names(), &(&1 in tool_names(root)))
    finish!(root, agent, "mode-builtin-toggle")
    stop_repository(c.dir)

    # 3. All disabled (built-in disabled, no custom marketplaces) -> ordinary native session still works!
    assert :ok = ConfigManager.set_plugin_marketplace_enabled(c.builtin_url, false)
    assert ConfigManager.enabled_plugin_marketplaces(ConfigManager.get_plugin_config()) == []
    agent = start_agent!(c, "mode-all-disabled")
    root = prompt!(agent, "mode-all-disabled")
    refute Enum.any?(NativeTools.plugin_names(), &(&1 in tool_names(root)))
    finish!(root, agent, "mode-all-disabled")
    stop_repository(c.dir)

    # 4. Explicit native_plugins: nil overrides active built-in & custom marketplaces
    assert :ok = ConfigManager.set_plugin_marketplace_enabled(c.builtin_url, true)
    agent = start_agent!(c, "mode-explicit-nil", native_plugins: nil)
    root = prompt!(agent, "mode-explicit-nil")
    refute Enum.any?(NativeTools.plugin_names(), &(&1 in tool_names(root)))
    assert {:ok, nil} = Sigma.Agent.plugin_installation_host(agent)
    finish!(root, agent, "mode-explicit-nil")
    stop_repository(c.dir)

    # 5. Legacy single marketplace (registryUrl only, built-in disabled)
    assert :ok = ConfigManager.set_plugin_marketplace_enabled(c.builtin_url, false)
    File.write!(c.settings_path, Formata.JSON.encode!(%{"plugins" => %{"registryUrl" => c.url_a, "builtinMarketplaces" => %{"backplane" => %{"enabled" => false}}}}))
    agent = start_agent!(c, "mode-legacy-single")
    root = prompt!(agent, "mode-legacy-single")
    assert Enum.all?(NativeTools.plugin_names(), &(&1 in tool_names(root)))
    root = call!(root, @list, %{})
    assert Enum.map(result_data!(root, @list)["marketplaces"], & &1["registry_url"]) == [c.url_a]
    finish!(root, agent, "mode-legacy-single")
    stop_repository(c.dir)

    # 6. Primary + secondary marketplaces
    assert :ok = ConfigManager.add_plugin_marketplace(c.url_b, "")
    agent = start_agent!(c, "mode-primary-secondary")
    root = prompt!(agent, "mode-primary-secondary")
    root = call!(root, @list, %{})
    assert Enum.map(result_data!(root, @list)["marketplaces"], & &1["registry_url"]) == [c.url_a, c.url_b]
    finish!(root, agent, "mode-primary-secondary")
    stop_repository(c.dir)

    # 7. Disabled primary + enabled secondary
    assert :ok = ConfigManager.set_plugin_marketplace_enabled(c.url_a, false)
    agent = start_agent!(c, "mode-disabled-primary")
    root = prompt!(agent, "mode-disabled-primary")
    root = call!(root, @list, %{})
    assert Enum.map(result_data!(root, @list)["marketplaces"], & &1["registry_url"]) == [c.url_b]
    finish!(root, agent, "mode-disabled-primary")
    stop_repository(c.dir)
  end

  test "same-name same-ID plugins across marketplaces require disambiguation, pin release and source, and diagnose removed source or withdrawn release",
       c do
    assert :ok = ConfigManager.add_plugin_marketplace(c.url_a, "")
    assert :ok = ConfigManager.add_plugin_marketplace(c.url_b, "")

    agent = start_agent!(c, "disambiguation")
    root = prompt!(agent, "disambiguation")

    # Catalog lists both sources with distinct qualified tool_ids
    root = call!(root, @list, %{})
    listed = result_data!(root, @list)
    shared = Enum.filter(listed["data"], &(&1["plugin_id"] == "shared-plugin"))
    assert length(shared) == 2
    assert Enum.map(shared, & &1["registry_url"]) == [c.url_a, c.url_b]
    assert Enum.map(shared, & &1["release_id"]) == ["rel-a-1", "rel-b-2"]

    # Unqualified request for ambiguous plugin returns selectable sources instead of guessing
    root =
      call!(root, @request, %{
        "tool_type" => "plugin",
        "action_type" => "install",
        "tool_id" => "shared-plugin",
        "suggest_reason" => "Install shared plugin"
      })

    ambiguous_data = result_data!(root, @request)
    host_payload = ambiguous_data["host"]
    assert host_payload["status"] == "ambiguous_source"
    assert host_payload["error"]["details"]["reason"] == "ambiguous_plugin_source"
    candidates = host_payload["candidates"]
    assert Enum.map(candidates, & &1["registry_url"]) == [c.url_a, c.url_b]
    assert Enum.map(candidates, & &1["release_id"]) == ["rel-a-1", "rel-b-2"]
    refute File.exists?(c.requests_path)

    # Qualified request for marketplace B without release_id resolves and pins rel-b-2 at creation
    qualified_b_no_release = PluginResources.encode_tool_id(c.url_b, "shared-plugin")

    send_call(root, @request, %{
      "tool_type" => "plugin",
      "action_type" => "install",
      "tool_id" => qualified_b_no_release,
      "suggest_reason" => "Install shared plugin from B"
    })

    assert eventually(fn -> File.exists?(c.requests_path) end)
    [saved_b] = saved_requests!(c)
    assert saved_b["registry_url"] == c.url_b
    assert saved_b["plugin_id"] == "shared-plugin"
    assert saved_b["release_id"] == "rel-b-2"

    # Even if marketplace A has higher priority, installing installs from B with rel-b-2
    assert {:ok, host} = PluginInstallations.configured()
    assert {:ok, page} = PluginInstallations.list(host)
    assert [item] = page["items"]
    assert item["registryUrl"] == c.url_b
    assert item["pluginId"] == "shared-plugin"
    assert item["releaseId"] == "rel-b-2"
    assert item["releasePinned"] == true
    assert item["sourceAvailable"] == true

    assert {:ok, receipt} = PluginInstallations.install(host, saved_b["id"], :settings)
    assert receipt["registryUrl"] == c.url_b
    assert receipt["releaseId"] == "rel-b-2"
    assert receipt["status"] == "installed"

    # Confirm actual installed content came from marketplace B (not higher-priority A)
    installations =
      Path.join(c.plugins_root, "installations.json")
      |> File.read!()
      |> Formata.JSON.decode!()
      |> Map.fetch!("installations")

    [installed_record] = installations
    assert File.read!(Path.join(installed_record["root"], "marker.txt")) == "from-marketplace-b"

    root = provider!("disambiguation")
    completed = result_data!(root, @request)
    assert completed["status"] == "completed"
    assert completed["tool_id"] == qualified_b_no_release

    # Test withdrawn release after request creation: preserves original request and returns clear error
    qualified_b_only = PluginResources.encode_tool_id(c.url_b, "b-only-plugin", "rel-b-only-1")

    send_call(root, @request, %{
      "tool_type" => "plugin",
      "action_type" => "install",
      "tool_id" => qualified_b_only,
      "suggest_reason" => "Install b-only plugin"
    })

    assert eventually(fn -> length(saved_requests!(c)) == 2 end)
    withdrawn_req = List.last(saved_requests!(c))
    assert withdrawn_req["release_id"] == "rel-b-only-1"

    # Cancel waiting turn so we test host-side install of withdrawn release cleanly
    assert {:cancelling, _} = Sigma.Agent.cancel(agent)
    assert eventually(fn -> Sigma.Agent.status(agent).phase == :cancelled end)

    # Withdraw rel-b-only-1 from marketplace B before user installs
    updated_state =
      update_in(c.state, ["market-b", "plugins"], &Map.delete(&1, "b-only-plugin"))

    File.write!(c.state_file, Formata.JSON.encode!(updated_state))

    assert {:error, %{class: :execution_failure, cause: {:http_status, 404}}} =
             PluginInstallations.install(host, withdrawn_req["id"], :settings)

    # Original request is preserved for inspection
    assert length(saved_requests!(c)) == 2
    assert Enum.any?(saved_requests!(c), &(&1["id"] == withdrawn_req["id"]))

    stop_repository(c.dir)

    # Reopen and verify installed receipt persists cleanly without replay
    assert {:ok, reopened_host} = PluginInstallations.configured()
    assert {:ok, reopened_page} = PluginInstallations.list(reopened_host)
    installed_summary = Enum.find(reopened_page["items"], &(&1["requestId"] == saved_b["id"]))
    assert installed_summary["status"] == "installed"
    assert installed_summary["releaseId"] == "rel-b-2"
    assert installed_summary["registryUrl"] == c.url_b
  end

  test "adding custom marketplaces A and B, creating a request on A, then deleting A keeps B working for reopened root and child sessions while preserving old request on A",
       c do
    # 1. Add custom marketplace A, then B
    assert :ok = ConfigManager.add_plugin_marketplace(c.url_a, "")
    assert :ok = ConfigManager.add_plugin_marketplace(c.url_b, "")
    assert ConfigManager.get_plugin_config()["registryUrl"] == c.url_a

    # 2. Create install request on A from a real Agent session
    agent = start_agent!(c, @root)
    root = prompt!(agent, @root)
    qualified_a = PluginResources.encode_tool_id(c.url_a, "shared-plugin")

    send_call(root, @request, %{
      "tool_type" => "plugin",
      "action_type" => "install",
      "tool_id" => qualified_a,
      "suggest_reason" => "Need shared plugin from A"
    })

    assert eventually(fn -> File.exists?(c.requests_path) end)
    [request_a] = saved_requests!(c)
    assert request_a["registry_url"] == c.url_a
    assert request_a["plugin_id"] == "shared-plugin"
    assert request_a["release_id"] == "rel-a-1"

    # Cancel waiting turn so we can close and delete A
    assert {:cancelling, _} = Sigma.Agent.cancel(agent)
    assert eventually(fn -> Sigma.Agent.status(agent).phase == :cancelled end)
    assert {:ok, _} = Writer.flush(Runtime.lookup(c.dir, @root, :writer))
    stop_repository(c.dir)

    # 3. Delete marketplace A: top-level registryUrl removed, B preserved in marketplaces
    assert :ok = ConfigManager.delete_plugin_marketplace(c.url_a)
    plugin_config = ConfigManager.get_plugin_config()
    refute Map.has_key?(plugin_config, "registryUrl")
    assert Enum.map(ConfigManager.enabled_plugin_marketplaces(plugin_config), & &1["registryUrl"]) == [c.url_b]

    # 4. Reopen root session and spawn a managed child session: both work and discover B
    reopened_agent = start_agent!(c, @root)
    root = prompt!(reopened_agent, @root)
    assert Enum.all?(NativeTools.plugin_names(), &(&1 in tool_names(root)))
    root = call!(root, @list, %{})
    root_catalog = result_data!(root, @list)
    assert Enum.map(root_catalog["marketplaces"], & &1["registry_url"]) == [c.url_b]
    assert Enum.all?(root_catalog["data"], &(&1["registry_url"] == c.url_b))
    assert Enum.any?(root_catalog["data"], &(&1["plugin_id"] == "b-only-plugin"))

    # Spawn managed child and verify it also works and discovers B
    send_call(root, "spawn_agent", %{
      "task_name" => "plugin_checker",
      "message" => "List available plugins",
      "fork_turns" => "none"
    })

    child = provider!(:child)
    root = provider!(@root)
    refute result_msg!(root, "spawn_agent").is_error
    assert Enum.all?(NativeTools.plugin_names(), &(&1 in tool_names(child)))
    child = call!(child, @list, %{})
    child_catalog = result_data!(child, @list)
    assert Enum.map(child_catalog["marketplaces"], & &1["registry_url"]) == [c.url_b]
    assert Enum.any?(child_catalog["data"], &(&1["plugin_id"] == "b-only-plugin"))

    finish!(child, reopened_agent, child.params.session_id)
    finish!(root, reopened_agent, @root)

    # 5. Old request still points to A, reports sourceAvailable: false, and fails explicitly on install without deleting the request
    assert {:ok, host} = PluginInstallations.configured()
    assert {:ok, page} = PluginInstallations.list(host)
    assert page["configured"] == true
    assert page["marketplaces"] == [c.url_b]

    old_req = Enum.find(page["items"], &(&1["requestId"] == request_a["id"]))
    assert old_req["registryUrl"] == c.url_a
    assert old_req["pluginId"] == "shared-plugin"
    assert old_req["releaseId"] == "rel-a-1"
    assert old_req["sourceAvailable"] == false

    assert {:error, %{class: :validation, details: %{reason: :marketplace_unavailable}}} =
             PluginInstallations.install(host, request_a["id"], :settings)

    assert Enum.any?(saved_requests!(c), &(&1["id"] == request_a["id"]))
  end

  test "stale configured host re-checks disabled marketplace at install boundary, makes zero downloads, unblocks waiting tool call, and retains history after disabling last marketplace",
       c do
    assert :ok = ConfigManager.add_plugin_marketplace(c.url_a, "")

    # First complete one installation so we have both a completed record and a pending request
    agent = start_agent!(c, "stale-host-session")
    root = prompt!(agent, "stale-host-session")
    assert Sigma.Agent.active_plugin_count(agent) == 0
    qualified_a = PluginResources.encode_tool_id(c.url_a, "shared-plugin", "rel-a-1")

    send_call(root, @request, %{
      "tool_type" => "plugin",
      "action_type" => "install",
      "tool_id" => qualified_a,
      "suggest_reason" => "Install before disable"
    })

    assert eventually(fn -> File.exists?(c.requests_path) end)
    [req1] = saved_requests!(c)
    assert {:ok, host1} = PluginInstallations.configured()

    assert {:ok, %{"status" => "installed"}} =
             PluginInstallations.install(host1, req1["id"], :settings)

    root = provider!("stale-host-session")
    assert result_data!(root, @request)["status"] == "completed"
    assert Sigma.Agent.active_plugin_count(agent) == 0
    finish!(root, agent, "stale-host-session")
    root = prompt!(agent, "stale-host-session")
    assert Sigma.Agent.active_plugin_count(agent) == 1

    # Now issue a SECOND request that stays waiting in native request_plugin_install
    send_call(root, @request, %{
      "tool_type" => "plugin",
      "action_type" => "install",
      "tool_id" => qualified_a,
      "suggest_reason" => "Waiting when marketplace disabled"
    })

    assert eventually(fn -> length(saved_requests!(c)) == 2 end)
    req2 = List.last(saved_requests!(c))

    # Capture a STALE host BEFORE another tab disables the last marketplace
    assert {:ok, stale_host} = PluginInstallations.configured()
    assert stale_host.sources != []

    downloads_before =
      c.log_file
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.count(&String.contains?(&1, "/artifacts/"))

    # Hold the writer until the confirmation has queued, then change the source.
    :sys.suspend(stale_host.writer)

    install =
      try do
        task =
          Task.async(fn -> PluginInstallations.install(stale_host, req2["id"], :settings) end)

        assert eventually(fn ->
                 {:messages, queued} = Process.info(stale_host.writer, :messages)
                 Enum.any?(queued, &match?({:"$gen_call", _, {:install, _, _, :settings}}, &1))
               end)

        assert :ok = ConfigManager.set_plugin_marketplace_enabled(c.url_a, false)
        task
      after
        :sys.resume(stale_host.writer)
      end

    assert {:error, %{class: :validation, details: %{reason: :marketplace_unavailable}}} =
             Task.await(install)

    assert Sigma.Agent.active_plugin_count(agent) == 1

    downloads_after =
      c.log_file
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.count(&String.contains?(&1, "/artifacts/"))

    assert downloads_after == downloads_before

    # The waiting native tool call MUST receive an explicit rejection result (unblocks immediately without cancelling the turn)
    root = provider!("stale-host-session")
    tool_data = result_data!(root, @request)
    assert tool_data["host"]["status"] == "rejected"
    assert tool_data["host"]["is_error"] == true
    assert tool_data["host"]["error"]["details"]["reason"] == "marketplace_unavailable"
    finish!(root, agent, "stale-host-session")

    # Even with ZERO enabled marketplaces, history queries still read the request store!
    assert {:ok, zero_host} = PluginInstallations.configured()
    assert {:ok, page} = PluginInstallations.list(zero_host)
    assert {:ok, session_store} = Sigma.Agent.plugin_installation_host(agent)
    assert {:ok, ^page} = PluginInstallations.list(session_store)
    assert page["configured"] == false
    assert page["marketplaces"] == []
    assert page["total"] == 2
    assert Enum.find(page["items"], &(&1["requestId"] == req1["id"]))["status"] == "installed"
    pending_item = Enum.find(page["items"], &(&1["requestId"] == req2["id"]))
    assert pending_item["status"] == "requested"
    assert pending_item["sourceAvailable"] == false
  end

  defp start_agent!(c, session_id, extra \\ []) do
    path = Path.join(c.dir, session_id <> ".jsonl")
    assert {:ok, snapshot} = Log.snapshot(path)

    opts =
      [
        cwd: c.dir,
        transcript_path: path,
        messages: snapshot.messages,
        context_messages: snapshot.context_messages,
        context_window: snapshot.context_window,
        active_leaf: snapshot.active_leaf_id,
        context_revision: length(snapshot.branch_entry_ids),
        context_source: :journal_replay,
        native_tools: true,
        native_memory_root: Path.join(c.dir, "memories"),
        provider: Provider,
        model: %{id: "mp-test", provider: "mp-test", api: "openai-responses"},
        tools: [],
        hook_specs: [],
        options: [test_pid: self()]
      ]
      |> Keyword.merge(extra)

    assert {:ok, handle} = Runtime.get_session(c.dir, session_id, opts)
    assert :ok = Sigma.Agent.subscribe(handle.agent)
    handle.agent
  end

  defp prompt!(agent, session_id) do
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "Check configured plugins")
    provider!(session_id)
  end

  defp provider!(session) do
    receive do
      {:mp_provider, pid, %{session_id: "child_" <> _} = params} when session == :child ->
        %{pid: pid, params: params}

      {:mp_provider, pid, %{session_id: ^session} = params} ->
        %{pid: pid, params: params}

      {:turn_error, error} ->
        flunk("turn failed: #{inspect(error)}")
    after
      10_000 -> flunk("Provider did not start for #{inspect(session)}")
    end
  end

  defp call!(provider, name, arguments) do
    send_call(provider, name, arguments)
    provider!(provider.params.session_id)
  end

  defp send_call(provider, name, arguments) do
    content = [
      %{
        type: :tool_call,
        id: "mp-#{System.unique_integer([:positive])}",
        name: name,
        arguments: arguments,
        input_kind: if(is_binary(arguments), do: :custom, else: :function)
      }
    ]

    send(provider.pid, {:mp_response, content})
  end

  defp finish!(provider, agent, session_id) do
    send(provider.pid, {:mp_response, [%{type: :text, text: "done"}]})

    case session_id do
      "child_" <> _ = id ->
        host = Runtime.lookup(Path.dirname(provider.params.options[:cwd] || "."), @root, :subagents) ||
                 find_subagents_host(agent)

        assert eventually(fn ->
                 assert {:ok, %{subagents: roster}} = Subagents.snapshot(host)

                 Enum.any?(
                   roster.agents,
                   &(&1.child_session_id == id and &1.run_id == provider.params.turn_id and
                       &1.status == :completed)
                 )
               end)

      _ ->
        turn_id = provider.params.turn_id
        assert_receive {:turn_completed, ^turn_id}, 10_000
        assert_receive {:agent_end, _}, 10_000
        assert %{phase: :completed, turn_id: ^turn_id} = Sigma.Agent.status(agent)
    end
  end

  defp find_subagents_host(agent), do: :sys.get_state(agent).subagents

  defp tool_names(provider), do: Enum.map(provider.params.context.tools, & &1.name)

  defp result_msg!(provider, name) do
    Enum.find(Enum.reverse(provider.params.context.messages), &(field(&1, :tool_name) == name)) ||
      flunk("missing #{name} result")
  end

  defp result_data!(provider, name), do: structured!(result_msg!(provider, name))

  defp structured!(message) do
    field(field(message, :metadata) || %{}, :structured_result) ||
      message
      |> field(:content)
      |> Enum.find(&(field(&1, :type) in [:text, "text"]))
      |> field(:text)
      |> Formata.JSON.decode!()
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp saved_requests!(c), do: Formata.JSON.decode!(File.read!(c.requests_path))["requests"]

  defp pack_plugin!(name, version, marker) do
    {:ok, bytes} =
      Archive.pack(%{
        "plugin.json" =>
          Formata.JSON.encode!(%{
            "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
            "name" => name,
            "version" => version
          }),
        "marker.txt" => marker
      })

    bytes
  end

  defp stop_repository(dir) do
    case Runtime.lookup(dir, :supervisor) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
    end
  end

  defp restore_env(app, key, {:ok, value}), do: Application.put_env(app, key, value)
  defp restore_env(app, key, :error), do: Application.delete_env(app, key)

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

  defp multi_registry do
    """
    import http.server,json,pathlib,sys,threading,urllib.parse
    directory,state_path,log_path=map(pathlib.Path,sys.argv[1:])
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_GET(self):
            with log_path.open('a') as log: log.write(json.dumps({'path':self.path})+'\\n')
            parsed=urllib.parse.urlsplit(self.path)
            parts=[p for p in parsed.path.split('/') if p]
            if len(parts)<3 or parts[1]!='plugin-protocol' or parts[2]!='v1':
                self.send_error(404)
                return
            market=parts[0]
            state=json.loads(state_path.read_text())
            mstate=state.get(market)
            if not mstate:
                self.send_error(404)
                return
            endpoint='/'.join(parts[3:])
            if endpoint=='catalog':
                items=[]
                for pid,p in mstate['plugins'].items():
                    items.append({
                        'plugin_id':pid,
                        'name':p['name'],
                        'release_id':p['release_id'],
                        'artifact_digest':p['artifact_digest']
                    })
                body=json.dumps({'data':items,'next_cursor':None}).encode()
                ctype='application/json'
            elif endpoint=='resolve':
                q=urllib.parse.parse_qs(parsed.query)
                pid=(q.get('plugin_id') or [''])[0]
                rel=(q.get('release_id') or [None])[0]
                p=mstate['plugins'].get(pid)
                if not p or (rel is not None and rel != p['release_id']):
                    self.send_error(404)
                    return
                body=json.dumps({
                    'plugin_id':pid,
                    'release_id':p['release_id'],
                    'artifact_digest':p['artifact_digest']
                }).encode()
                ctype='application/json'
            elif endpoint.startswith('artifacts/'):
                digest=endpoint.split('/',1)[1]
                found=None
                for p in mstate['plugins'].values():
                    if p['artifact_digest']==digest:
                        found=p
                        break
                if not found:
                    self.send_error(404)
                    return
                body=(directory/found['artifact']).read_bytes()
                ctype='application/octet-stream'
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header('content-type',ctype)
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
