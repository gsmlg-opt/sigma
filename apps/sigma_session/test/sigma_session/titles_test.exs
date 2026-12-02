defmodule Sigma.Session.TitlesTest do
  use ExUnit.Case, async: false
  alias Sigma.Agent.{Message, SessionProcess}
  alias Sigma.Session.{Log, SessionFiles, Titles, Writer}
  alias Sigma.Session.Titles.{Client, Coordinator}
  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    id = "title-session"

    :ok =
      SessionFiles.create(directory, id, %{"context_limit" => 100}, directory,
        model: {"test", "test"}
      )

    writer =
      start_supervised!(
        {Writer, storage_id: Path.join(directory, id <> ".jsonl"), session_id: id, cwd: directory}
      )

    {:ok, journal} = Writer.selected_journal(writer)
    message = Message.user("user-1", "修复会话标题的并发更新")
    {:ok, entry_id} = Writer.append(writer, {:message_end, message})

    %{
      directory: directory,
      id: id,
      writer: writer,
      message: message,
      entry_id: entry_id,
      checkpoint: journal.leaf_id
    }
  end

  test "new sessions initialize independent title state and existing names stay protected", c do
    assert {:ok,
            %{
              "title_state" => %{
                "source" => "provisional",
                "auto_attempted" => false,
                "revision" => 0
              }
            }} = Titles.read(c.directory, c.id)

    :ok = SessionFiles.create(c.directory, "named", %{"title" => "Keep this"}, c.directory)
    assert {:ok, %{"title_state" => %{"source" => "manual"}}} = Titles.read(c.directory, "named")
    assert {:ok, %{"generation" => %{"status" => "pending"}}} = claim(c)
    assert {:error, :ineligible} = claim(c)
  end

  test "manual rename before a candidate and confirmation of the same text establish manual ownership",
       c do
    {:ok, claim} = claim(c)
    assert :ok = Titles.set_manual(c.directory, c.id, "My title")

    assert {:error, :stale_title} =
             Titles.complete(c.directory, c.id, c.writer, claim, "Automatic")

    assert :ok = Titles.set_manual(c.directory, c.id, "My title")

    assert {:ok,
            %{"title" => "My title", "title_state" => %{"source" => "manual", "revision" => 3}}} =
             Titles.read(c.directory, c.id)
  end

  test "manual rename after auto success wins and all repository subscribers receive durable revisions",
       c do
    Titles.subscribe(c.directory)
    {:ok, claim} = claim(c)
    assert :ok = Titles.complete(c.directory, c.id, c.writer, claim, "Generated")
    assert_receive {:session_title_updated, %{"title" => "Generated", "titleRevision" => 2}}
    assert :ok = Titles.set_manual(c.directory, c.id, "Generated")

    assert_receive {:session_title_updated,
                    %{"title" => "Generated", "titleSource" => "manual", "titleRevision" => 3}}

    {:ok, metadata} = Titles.read(c.directory, c.id)
    assert metadata["title_state"]["source"] == "manual"
  end

  test "context metadata and title updates serialize without losing either write", c do
    test = self()
    barrier = make_ref()

    context =
      Task.async(fn ->
        SessionFiles.update_metadata(c.directory, c.id, %{"context_limit" => 500},
          operation_hook: fn :before_meta_update, _ ->
            send(test, {:metadata_waiting, self()})

            receive do
              {^barrier, :release} -> :ok
            end
          end
        )
      end)

    assert_receive {:metadata_waiting, gate}
    rename = Task.async(fn -> Titles.set_manual(c.directory, c.id, "Concurrent title") end)
    send(gate, {barrier, :release})
    assert :ok = Task.await(context)
    assert :ok = Task.await(rename)

    assert {:ok, %{"context_limit" => 500, "title" => "Concurrent title"}} =
             Titles.read(c.directory, c.id)
  end

  test "checkout retaining the source, ordinary appends and metadata updates preserve a pending title",
       c do
    {:ok, claim} = claim(c)

    {:ok, later} =
      Writer.append(c.writer, {:message_end, Message.user("user-2", "Another message")})

    assert :ok = Writer.checkout(c.writer, c.entry_id, later)

    assert {:ok, selected} =
             Writer.append(c.writer, {:message_end, Message.user("user-3", "Selected message")})

    :ok = SessionFiles.update_metadata(c.directory, c.id, %{"context_limit" => 800})
    assert :ok = Titles.complete(c.directory, c.id, c.writer, claim, "Still valid")
    {:ok, snapshot} = Log.snapshot(Path.join(c.directory, c.id <> ".jsonl"), leaf_id: selected)
    assert Enum.map(snapshot.messages, & &1.id) == ["user-1", "user-3"]

    assert {:ok, %{"title" => "Still valid", "context_limit" => 800}} =
             Titles.read(c.directory, c.id)
  end

  test "failed title fence preserves the selected branch and the pending candidate", c do
    window = %{run_id: "reset", incarnation: 1, window: 2}
    assert {:ok, leaf} = Writer.append(c.writer, {:context_window_started, window})
    owner = Titles.uuid()
    assert {:ok, _} = Registry.register(Sigma.Session.TitleRegistry, {:owner, owner}, nil)

    assert {:ok, claim} =
             Titles.claim(c.directory, c.id, c.writer, c.entry_id, Titles.uuid(), owner)

    assert {:ok, metadata} = Titles.read(c.directory, c.id)
    before = :sys.get_state(c.writer)

    assert before.active_leaf_id == leaf
    assert before.message_entry_ids == %{"user-1" => c.entry_id}
    assert before.context_window_entry_ids == %{{"reset", 1, 2} => leaf}

    test = self()
    barrier = make_ref()

    checkout =
      Task.async(fn ->
        Process.put({SessionFiles, :operation_hook}, fn :before_meta_update, %{source: path} ->
          send(test, {barrier, self()})

          receive do
            {^barrier, :fail_replace} ->
              File.rm!(path)
              :ok
          after
            2_000 -> {:error, :barrier_timeout}
          end
        end)

        Writer.checkout(c.writer, c.checkpoint, leaf)
      end)

    assert_receive {^barrier, fence}, 2_000
    send(fence, {barrier, :fail_replace})
    assert {:error, :enoent} = Task.await(checkout, 2_000)

    assert :sys.get_state(c.writer) == before
    assert {:ok, ^metadata} = Titles.read(c.directory, c.id)
    refute_received :title_cancel

    assert {:ok, appended} =
             Writer.append(c.writer, {:message_end, Message.user("user-2", "After failure")})

    assert {:ok, %{entries: entries, leaf_id: ^appended}} = Writer.selected_journal(c.writer)
    assert %{"parentId" => ^leaf} = Enum.find(entries, &(&1["id"] == appended))

    assert :ok =
             Task.async(fn -> Writer.checkout(c.writer, c.checkpoint, appended) end)
             |> Task.await(2_000)

    assert_received :title_cancel

    assert {:error, :stale_title} =
             Titles.complete(c.directory, c.id, c.writer, claim, "Wrong branch")
  end

  test "checkout excluding the source cancels its candidate, including checkout rollback", c do
    {:ok, claim} = claim(c)
    {:ok, journal} = Writer.selected_journal(c.writer)
    assert :ok = Writer.checkout(c.writer, c.checkpoint, journal.leaf_id)

    assert {:error, :stale_title} =
             Titles.complete(c.directory, c.id, c.writer, claim, "Wrong branch")

    assert :ok = Writer.checkout(c.writer, journal.leaf_id, c.checkpoint)

    assert {:error, :stale_title} =
             Titles.complete(c.directory, c.id, c.writer, claim, "Restored source")
  end

  test "checkout propagates a corrupt metadata error and supports an absent legacy sidecar", c do
    {:ok, path} = SessionFiles.meta_path(c.directory, c.id)
    File.write!(path, "invalid metadata")
    before = :sys.get_state(c.writer)

    assert {:error, :invalid_session_metadata} =
             Writer.checkout(c.writer, c.checkpoint, c.entry_id)

    assert :sys.get_state(c.writer) == before
    File.rm!(path)
    assert :ok = Writer.checkout(c.writer, c.checkpoint, c.entry_id)
    assert {:error, :enoent} = File.read(path)
  end

  test "cross repository adoption cancels pending and a callback cannot recreate the old path",
       c do
    {:ok, claim} = claim(c)
    target = Path.join(c.directory, "target")
    File.mkdir_p!(target)
    assert :ok = SessionFiles.adopt(c.directory, target, c.id, c.directory)
    assert {:error, :enoent} = Titles.complete(c.directory, c.id, c.writer, claim, "Late")
    refute File.exists?(Path.join(c.directory, c.id <> ".meta.json"))

    assert {:ok, %{"title_state" => %{"generation" => %{"status" => "cancelled"}}}} =
             Titles.read(target, c.id)
  end

  test "ConfigManager directory migration fences a pending title and preserves its state", c do
    config = Path.join(c.directory, "migration-config")
    File.mkdir_p!(config)
    configure_service(config, "http://127.0.0.1:9")
    old = Sigma.Session.ConfigManager.legacy_sessions_dir(c.directory)
    File.mkdir_p!(old)
    id = "migrated-title"
    :ok = SessionFiles.create(old, id, %{}, c.directory)

    writer =
      start_supervised!(
        {Writer, storage_id: Path.join(old, id <> ".jsonl"), session_id: id, cwd: c.directory},
        id: :migration_writer
      )

    {:ok, source} =
      Writer.append(writer, {:message_end, Message.user("migration-user", "Move the directory")})

    {:ok, claim} = Titles.claim(old, id, writer, source, Titles.uuid(), Titles.uuid())
    target = Sigma.Session.ConfigManager.ensure_sessions_dir(c.directory)
    assert target != old
    refute File.exists?(old)
    assert {:error, :enoent} = Titles.complete(old, id, writer, claim, "Late migration result")

    assert {:ok, %{"title_state" => %{"generation" => %{"status" => "cancelled"}}}} =
             Titles.read(target, id)
  end

  test "a delayed claim from an old Writer cannot consume a recreated session's eligibility", c do
    :ok = SessionFiles.delete(c.directory, c.id)
    :ok = SessionFiles.create(c.directory, c.id, %{}, c.directory)
    assert Process.alive?(c.writer)
    assert {:error, :source_not_selected} = claim(c)

    assert {:ok,
            %{
              "title_state" => %{
                "auto_attempted" => false,
                "revision" => 0,
                "generation" => %{"status" => "idle"}
              }
            }} = Titles.read(c.directory, c.id)
  end

  test "deletion and ID reuse fence late candidates with a fresh incarnation", c do
    {:ok, claim} = claim(c)
    :ok = SessionFiles.delete(c.directory, c.id)
    assert {:error, :enoent} = Titles.complete(c.directory, c.id, c.writer, claim, "Late")
    :ok = SessionFiles.create(c.directory, c.id, %{}, c.directory)
    assert {:error, :stale_title} = Titles.complete(c.directory, c.id, c.writer, claim, "Late")

    assert {:ok, %{"title_state" => %{"revision" => 0, "auto_attempted" => false}}} =
             Titles.read(c.directory, c.id)
  end

  test "fork has a fresh identity and no pending task, while inherited and explicit names are protected",
       c do
    {:ok, claim} = claim(c)
    assert {:ok, _} = SessionFiles.fork(c.directory, c.id, "fork", c.message.id)
    {:ok, metadata} = Titles.read(c.directory, "fork")
    assert metadata["title_state"]["incarnation"] != claim["incarnation"]
    assert metadata["title_state"]["source"] == "provisional"
    assert metadata["title_state"]["generation"] == %{"status" => "idle"}
    :ok = Titles.set_manual(c.directory, c.id, "Parent")
    assert {:ok, _} = SessionFiles.fork(c.directory, c.id, "named-fork", c.message.id)

    assert {:ok, %{"title" => "Parent", "title_state" => %{"source" => "legacy"}}} =
             Titles.read(c.directory, "named-fork")
  end

  test "legacy unnamed sessions remain ineligible and manual rename creates protected state", c do
    {:ok, path} = SessionFiles.meta_path(c.directory, c.id)
    File.write!(path, "{}")
    assert {:error, :ineligible} = claim(c)
    assert :ok = Titles.set_manual(c.directory, c.id, "Legacy manual")
    assert {:ok, %{"title_state" => %{"source" => "manual"}}} = Titles.read(c.directory, c.id)
  end

  test "failed attempts and owner loss never regain automatic eligibility", c do
    {:ok, claim} = claim(c)
    assert :ok = Titles.fail(c.directory, c.id, claim, :network)
    assert {:error, :ineligible} = claim(c)

    assert {:ok, %{"title_state" => %{"generation" => %{"status" => "failed"}}}} =
             Titles.read(c.directory, c.id)
  end

  test "recover only fails a pending generation after its registered owner exits", c do
    owner = Titles.uuid()
    Registry.register(Sigma.Session.TitleRegistry, {:owner, owner}, nil)
    {:ok, _claim} = Titles.claim(c.directory, c.id, c.writer, c.entry_id, Titles.uuid(), owner)
    assert :ok = Titles.recover(c.directory, c.id)

    assert {:ok, %{"title_state" => %{"generation" => %{"status" => "pending"}}}} =
             Titles.read(c.directory, c.id)

    Registry.unregister(Sigma.Session.TitleRegistry, {:owner, owner})
    assert :ok = Titles.recover(c.directory, c.id)

    assert {:ok,
            %{
              "title_state" => %{
                "generation" => %{"status" => "failed", "reason" => "owner_lost"}
              }
            }} = Titles.read(c.directory, c.id)
  end

  test "eligible source extraction bounds graphemes and bytes and excludes controls and internal messages" do
    text = String.duplicate("👨‍👩‍👧‍👦", 2_100)
    selected = Titles.source_text(Message.user("source", text))
    assert String.valid?(selected)
    assert byte_size(selected) <= 8_192
    assert String.length(selected) <= 2_000

    assert Titles.source_text(%{
             Message.user("expanded", "Expanded skill instructions")
             | metadata: %{original_user_text: "/skill review check the patch"}
           }) == "/skill review check the patch"

    assert Titles.source_text(Message.user("control", "/compact")) == nil

    assert Titles.source_text(Message.user("path", "/home/gao/project fails to build")) ==
             "/home/gao/project fails to build"

    assert Titles.source_text(Message.user("path", "/compact/file.txt fails to load")) ==
             "/compact/file.txt fails to load"

    assert Titles.source_text(%{
             Message.user("internal", "feedback")
             | metadata: %{host_feedback: %{}}
           }) == nil

    for metadata <- [
          %{goal_continuation: true},
          %{automatic_recovery: true},
          %{continuation_id: "resumed"}
        ] do
      assert Titles.source_text(%{
               Message.user("system-continuation", "Internal continuation")
               | metadata: metadata
             }) == nil
    end

    assert Titles.source_text(Message.user("images", [%{type: :image, data: "bytes"}])) == nil
  end

  test "coordinator claims once, runs independently, and accepts appends during a held response",
       c do
    owner = self()

    client = fn _service, input, generation_id ->
      send(owner, {:title_http, self(), input, generation_id})

      receive do
        :release_title -> {:ok, "Independent title"}
      end
    end

    Titles.subscribe(c.directory)
    options = [service: %{url: "mock"}, client: client]
    Coordinator.schedule(c.writer, c.id, c.message, options)
    assert_receive {:title_http, task, "修复会话标题的并发更新", _generation_id}, 2_000
    Coordinator.schedule(c.writer, c.id, c.message, options)

    {:ok, _} =
      Writer.append(c.writer, {:message_end, Message.user("user-2", "Main chat continues")})

    send(task, :release_title)
    assert_receive {:session_title_updated, %{"title" => "Independent title"}}, 2_000
    Coordinator.schedule(c.writer, c.id, c.message, options)
    refute_receive {:title_http, _, _, _}, 100
  end

  test "missing configuration consumes the first opportunity and enabling later cannot resubmit",
       c do
    Coordinator.schedule(c.writer, c.id, c.message, config: %{"enabled" => false})
    jobs = :sys.get_state(Coordinator)

    case Enum.find(jobs, fn {_ref, job} -> job.writer == c.writer end) do
      {_ref, job} ->
        monitor = Process.monitor(job.pid)
        assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000

      nil ->
        :ok
    end

    assert {:ok,
            %{
              "title_state" => %{
                "auto_attempted" => true,
                "generation" => %{"status" => "failed", "reason" => "titles_unconfigured"}
              }
            }} = Titles.read(c.directory, c.id)

    next = Message.user("after-configuration", "This later message cannot generate a title")
    {:ok, _} = Writer.append(c.writer, {:message_end, next})
    owner = self()

    client = fn _, _, _ ->
      send(owner, :unexpected_title_request)
      {:ok, "Too late"}
    end

    Coordinator.schedule(c.writer, c.id, next, service: %{url: "mock"}, client: client)
    refute_receive :unexpected_title_request, 100
  end

  test "404 and 429 failures preserve the placeholder and never resubmit", c do
    owner = self()

    for status <- [404, 429] do
      id = "failed-#{status}"
      :ok = SessionFiles.create(c.directory, id, %{}, c.directory)

      writer =
        start_supervised!(
          {Writer,
           storage_id: Path.join(c.directory, id <> ".jsonl"), session_id: id, cwd: c.directory},
          id: {:failure, status}
        )

      message = Message.user("failure-user-#{status}", "Keep the chat available")
      {:ok, _} = Writer.append(writer, {:message_end, message})

      client = fn service, input, generation_id ->
        Client.generate(service, input, generation_id,
          transport: fn _request ->
            send(owner, {:failed_post, self(), status})
            {:ok, %{status: status, body: "{}"}}
          end
        )
      end

      options = [service: %{url: "mock", credential_supplier: fn -> "" end}, client: client]
      Coordinator.schedule(writer, id, message, options)
      assert_receive {:failed_post, worker, ^status}, 2_000
      monitor = Process.monitor(worker)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000
      {:ok, metadata} = Titles.read(c.directory, id)
      assert metadata["title"] == nil
      assert metadata["title_state"]["auto_attempted"]
      assert metadata["title_state"]["generation"]["status"] == "failed"
      assert metadata["title_state"]["generation"]["reason"] == "http_#{status}"
      Coordinator.schedule(writer, id, message, options)
      refute_receive {:failed_post, _, ^status}, 50
    end
  end

  test "four HTTP permits bound concurrency and a rejected fifth attempt cannot retry", c do
    owner = self()

    client = fn _service, input, _generation_id ->
      send(owner, {:permit_acquired, self(), input})

      receive do
        :finish_permit -> {:ok, input}
      end
    end

    Titles.subscribe(c.directory)

    fixtures =
      for number <- 1..5 do
        id = "permit-#{number}"
        :ok = SessionFiles.create(c.directory, id, %{}, c.directory)

        writer =
          start_supervised!(
            {Writer,
             storage_id: Path.join(c.directory, id <> ".jsonl"), session_id: id, cwd: c.directory},
            id: {:permit, number}
          )

        message = Message.user("permit-user-#{number}", "Request #{number}")
        {:ok, _} = Writer.append(writer, {:message_end, message})
        {id, writer, message}
      end

    options = [service: %{url: "mock"}, client: client]

    workers =
      for {id, writer, message} <- Enum.take(fixtures, 4) do
        Coordinator.schedule(writer, id, message, options)
        assert_receive {:permit_acquired, worker, _input}, 2_000
        worker
      end

    {id, writer, message} = List.last(fixtures)
    Coordinator.schedule(writer, id, message, options)
    jobs = :sys.get_state(Coordinator)

    case Enum.find(jobs, fn {_ref, job} -> job.writer == writer end) do
      {_ref, job} ->
        monitor = Process.monitor(job.pid)
        assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000

      nil ->
        :ok
    end

    assert {:ok,
            %{
              "title_state" => %{
                "auto_attempted" => true,
                "generation" => %{"status" => "failed", "reason" => "concurrency_limit"}
              }
            }} = Titles.read(c.directory, id)

    Enum.each(workers, &send(&1, :finish_permit))
    for _ <- 1..4, do: assert_receive({:session_title_updated, _}, 2_000)
    Coordinator.schedule(writer, id, message, options)
    refute_receive {:permit_acquired, _, _}, 100
  end

  test "candidate schema validates generation identity and independent correlation fields" do
    generation_id = Titles.uuid()

    valid = %{
      "title" => "A title",
      "generation_id" => generation_id,
      "request_id" => "request",
      "policy_version" => "p1",
      "future" => 1
    }

    assert :ok = Client.validate(valid, generation_id)

    for invalid <- [
          Map.put(valid, "generation_id", Titles.uuid()),
          Map.put(valid, "title", "two\nlines"),
          Map.put(valid, "title", ""),
          Map.put(valid, "policy_version", 1)
        ] do
      assert {:error, :invalid_title_response} = Client.validate(invalid, generation_id)
    end
  end

  test "HTTP client uses the current credential, one request and the bounded public contract" do
    generation_id = Titles.uuid()

    service = %{
      url: "https://backplane.test/endpoints/private/api/llm/titles",
      credential_supplier: fn -> "current-key" end
    }

    transport = fn request ->
      assert request.http2_unprocessed_retry == false
      assert request.url == service.url
      assert {"authorization", "Bearer current-key"} in request.headers

      assert Formata.JSON.decode!(request.body) == %{
               "input" => "User text",
               "generation_id" => generation_id
             }

      {:ok,
       %{
         status: 200,
         body:
           Formata.JSON.encode!(%{
             "title" => "Generated",
             "generation_id" => generation_id,
             "request_id" => "req",
             "policy_version" => "p1"
           })
       }}
    end

    assert {:ok, "Generated"} =
             Client.generate(service, "User text", generation_id, transport: transport)

    assert {:error, _} =
             Client.generate(service, "User text", generation_id,
               transport: fn _ -> {:ok, %{status: 200, body: String.duplicate("x", 8_193)}} end
             )
  end

  test "real HTTP cancellation aborts a request while response headers are pending" do
    owner = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        request = read_http_request(socket)
        send(owner, {:headers_pending, request})
        send(owner, {:client_closed, :gen_tcp.recv(socket, 0, 5_000)})
        :gen_tcp.close(socket)
      end)

    service = %{url: "http://127.0.0.1:#{port}/api/llm/titles", credential_supplier: fn -> "" end}
    task = Task.async(fn -> Client.generate(service, "Pending", Titles.uuid()) end)
    assert_receive {:headers_pending, request}, 2_000
    assert request =~ "POST /api/llm/titles HTTP/1.1"
    send(task.pid, :title_cancel)
    assert {:error, %Sigma.Ai.HTTP.TransportError{reason: :cancelled}} = Task.await(task, 7_000)
    assert_receive {:client_closed, {:error, :closed}}, 2_000
    Task.await(server)
    :gen_tcp.close(listener)
  end

  test "manual rename cancels the owned HTTP before headers and preserves its title", c do
    owner = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        read_http_request(socket)
        send(owner, :owned_http_waiting)
        send(owner, {:owned_http_closed, :gen_tcp.recv(socket, 0, 5_000)})
        :gen_tcp.close(socket)
      end)

    service = %{url: "http://127.0.0.1:#{port}/api/llm/titles", credential_supplier: fn -> "" end}
    Coordinator.schedule(c.writer, c.id, c.message, service: service)
    assert_receive :owned_http_waiting, 2_000
    assert :ok = Titles.set_manual(c.directory, c.id, "Manual while generating")
    assert_receive {:owned_http_closed, {:error, :closed}}, 2_000

    assert {:ok,
            %{
              "title" => "Manual while generating",
              "title_state" => %{"source" => "manual", "generation" => %{"status" => "cancelled"}}
            }} = Titles.read(c.directory, c.id)

    Task.await(server)
    :gen_tcp.close(listener)
  end

  test "normal SessionProcess persistence dispatches title HTTP while main replies continue", c do
    owner = self()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        [_head, body] = String.split(read_http_request(socket), "\r\n\r\n", parts: 2)
        input = Formata.JSON.decode!(body)
        send(owner, {:normal_title_http, self(), input})

        receive do
          :release_title_http -> :ok
        end

        response =
          Formata.JSON.encode!(%{
            "title" => "Live title",
            "generation_id" => input["generation_id"],
            "request_id" => "test",
            "policy_version" => "p1"
          })

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(response)}\r\nconnection: close\r\n\r\n" <>
            response
        )

        :gen_tcp.close(socket)
      end)

    configure_service(c.directory, "http://127.0.0.1:#{port}")
    Titles.subscribe(c.directory)

    session =
      start_supervised!(
        {SessionProcess,
         name: __MODULE__.Session,
         repo_path: c.directory,
         session_id: c.id,
         idle_timeout_ms: 60_000,
         writer: c.writer}
      )

    user = Message.user("persisted-user", "Real persisted user input")
    assert :ok = SessionProcess.record_event(session, {:message_end, user}, nil)

    assert_receive {:normal_title_http, server_pid, %{"input" => "Real persisted user input"}},
                   2_000

    reply =
      Message.assistant("main-reply", %{
        content: [%{type: :text, text: "Main response continues"}]
      })

    assert :ok =
             SessionProcess.record_event(
               session,
               {:message_update, reply, {:text_delta, "Main response continues"}},
               nil
             )

    assert :ok = SessionProcess.record_event(session, {:message_end, reply}, nil)
    send(server_pid, :release_title_http)
    assert_receive {:session_title_updated, %{"title" => "Live title"}}, 2_000

    assert {:ok, %{"title" => "Live title", "title_state" => %{"source" => "auto"}}} =
             Titles.read(c.directory, c.id)

    {:ok, snapshot} = Log.snapshot(Path.join(c.directory, c.id <> ".jsonl"))
    assert Enum.any?(snapshot.messages, &(&1.id == "main-reply"))
    assert Enum.count(snapshot.messages, &(&1.role == :user)) == 2
    Task.await(server)
    :gen_tcp.close(listener)
  end

  defp configure_service(directory, origin) do
    previous = Application.get_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, directory)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sigma_session, :agent_dir, previous),
        else: Application.delete_env(:sigma_session, :agent_dir)
    end)

    File.write!(
      Path.join(directory, "auth.json"),
      Formata.JSON.encode!(%{"title-key" => %{"type" => "api_key", "key" => "test-current"}})
    )

    File.write!(
      Path.join(directory, "models.json"),
      Formata.JSON.encode!(%{
        "providers" => %{
          "title-backplane" => %{
            "kind" => "backplane",
            "serviceOrigin" => origin,
            "credential_id" => "title-key"
          }
        }
      })
    )

    File.write!(
      Path.join(directory, "settings.json"),
      Formata.JSON.encode!(%{
        "sessionTitles" => %{"enabled" => true, "provider_id" => "title-backplane"}
      })
    )
  end

  defp read_http_request(socket, bytes \\ "") do
    complete =
      case String.split(bytes, "\r\n\r\n", parts: 2) do
        [head, body] ->
          [_, length] = Regex.run(~r/content-length:\s*(\d+)/i, head)
          byte_size(body) >= String.to_integer(length)

        _ ->
          false
      end

    if complete do
      bytes
    else
      {:ok, chunk} = :gen_tcp.recv(socket, 0, 2_000)
      read_http_request(socket, bytes <> chunk)
    end
  end

  defp claim(c),
    do: Titles.claim(c.directory, c.id, c.writer, c.entry_id, Titles.uuid(), Titles.uuid())
end
