defmodule Sigma.Web.SettingsMemoryTest do
  use Sigma.Web.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Sigma.Session.ConfigManager

  @moduletag :tmp_dir

  defmodule Host do
    import Plug.Conn

    def init(owner), do: owner

    def call(conn, owner) do
      {:ok, body, conn} = read_body(conn)
      request = Formata.JSON.decode!(body)
      send(owner, {:memory_settings_request, conn.request_path, request})

      {status, result} =
        case request do
          %{"method" => "initialize", "id" => id} ->
            {200, rpc(id, %{"instructions" => "Use memory__search before exploring."})}

          %{"method" => "notifications/initialized"} ->
            {202, %{}}

          %{"method" => "tools/list", "id" => id} ->
            tools =
              for name <- ~w(search get recent remember forget) do
                %{
                  "name" => "memory__" <> name,
                  "description" => "Shared memory " <> name,
                  "inputSchema" => %{"type" => "object", "properties" => %{}}
                }
              end

            {200, rpc(id, %{"tools" => tools})}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Formata.JSON.encode!(result))
    end

    defp rpc(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, dir)

    on_exit(fn ->
      root = Path.join(dir, "memories")

      case Registry.lookup(Sigma.Agent.RepositoryRegistry, {:memory_resources, root}) do
        [{pid, _}] -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
        [] -> :ok
      end

      case previous do
        {:ok, value} -> Application.put_env(:sigma_session, :agent_dir, value)
        :error -> Application.delete_env(:sigma_session, :agent_dir)
      end
    end)

    {:ok, agent_dir: dir, memory_root: Path.join(dir, "memories")}
  end

  test "defaults expose independent recall and generation preferences with honest status", ctx do
    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)

    assert has_element?(
             view,
             ~s(h2 svg[data-icon="brand:backplane-host-agent"][aria-hidden="true"])
           )

    assert has_element?(view, "#memory-use-enabled[checked]")
    refute has_element?(view, "#memory-generate-enabled[checked]")
    assert has_element?(view, "#memory-status", "Off")
    assert has_element?(view, "#memory-summary-empty")
    assert has_element?(view, "#memory-capture-status [data-memory-capture=accepted]")

    assert has_element?(view, "#memory-capture-version", "1.10.136 or later")

    assert has_element?(view, "#memory-distillation-status", "unavailable here")
    refute File.exists?(ctx.memory_root)
  end

  test "recall and generation save independently and disconnect retains the generation preference",
       ctx do
    host = start_supervised!({Gaoxy.HTTP, plug: {Host, self()}, ip: {127, 0, 0, 1}, port: 0})
    %{local: {:ok, {_, port}}} = Gaoxy.info(host, :http)
    url = "http://127.0.0.1:#{port}"
    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)

    view
    |> form("#backplane-memory-settings",
      memory: %{
        enabled: true,
        base_url: url,
        use_memories: false,
        generate_memories: true
      }
    )
    |> render_submit()

    render_async(view)
    settings = ConfigManager.memory_settings()
    assert settings.enabled
    refute settings.use_memories
    assert settings.generate_memories
    assert has_element?(view, "#memory-status", "5 tools available")
    assert has_element?(view, "#memory-generate-enabled[checked]")
    refute has_element?(view, "#memory-use-enabled[checked]")

    view
    |> form("#backplane-memory-settings",
      memory: %{
        enabled: false,
        base_url: url,
        use_memories: false,
        generate_memories: true
      }
    )
    |> render_submit()

    render_async(view)
    refute ConfigManager.memory_settings().enabled
    assert ConfigManager.memory_settings().generate_memories
    assert has_element?(view, "#memory-generation-inactive", "inactive")
    refute_received {:memory_settings_request, "/memory/sigma/call/" <> _, _}
  end

  test "status refresh reloads the local summary", ctx do
    File.mkdir_p!(ctx.memory_root)
    summary = Path.join(ctx.memory_root, "memory_summary.md")
    File.write!(summary, "Existing preference 中文")
    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)
    assert has_element?(view, "#memory-summary", "Existing preference 中文")

    File.write!(summary, "Updated preference 中文")
    view |> element("#refresh-memory-status") |> render_click()
    render_async(view)
    assert has_element?(view, "#memory-summary", "Updated preference 中文")
  end

  test "summary read failures remain visible and can recover after refresh", ctx do
    summary = Path.join(ctx.memory_root, "memory_summary.md")
    File.mkdir_p!(summary)
    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)
    assert has_element?(view, "#memory-summary-error", "could not be read")
    File.rmdir!(summary)
    File.write!(summary, "Recovered summary")
    view |> element("#refresh-memory-status") |> render_click()
    render_async(view)
    assert has_element?(view, "#memory-summary", "Recovered summary")
    refute has_element?(view, "#memory-summary-error")
  end

  test "local reset requires confirmation and preserves sessions and session notes", ctx do
    File.mkdir_p!(ctx.memory_root)
    File.write!(Path.join(ctx.memory_root, "memory_summary.md"), "Local preference")
    File.mkdir_p!(Path.join(ctx.agent_dir, "sessions"))
    File.write!(Path.join(ctx.agent_dir, "sessions/session.jsonl"), "journal")
    File.write!(Path.join(ctx.agent_dir, "notes.json"), "session notes")
    {:ok, view, _} = live(ctx.conn, "/settings/memory")
    render_async(view)
    assert has_element?(view, "#memory-summary", "Local preference")

    render_hook(view, "reset_local_memory", %{})
    assert File.exists?(Path.join(ctx.memory_root, "memory_summary.md"))
    view |> element("#reset-local-memory") |> render_click()
    assert has_element?(view, "#reset-local-memory-modal")
    view |> element("#cancel-reset-local-memory") |> render_click()
    refute has_element?(view, "#reset-local-memory-modal")
    assert File.exists?(Path.join(ctx.memory_root, "memory_summary.md"))

    view |> element("#reset-local-memory") |> render_click()
    view |> element("#confirm-reset-local-memory") |> render_click()
    assert render_async(view, 3_000) =~ "Local memory reset."
    assert File.ls!(ctx.memory_root) == []

    # The reset callback starts a separate async refresh of the summary.
    render_async(view, 3_000)
    assert has_element?(view, "#memory-summary-empty")
    assert File.read!(Path.join(ctx.agent_dir, "sessions/session.jsonl")) == "journal"
    assert File.read!(Path.join(ctx.agent_dir, "notes.json")) == "session notes"
  end
end
