defmodule Sigma.Agent.BackplaneSkillResourcesTest do
  use ExUnit.Case, async: false

  alias Backplane.AgentRuntime.Error
  alias Backplane.AgentRuntime.Codex.{ExtensionRuntime, Session}
  alias Sigma.Agent.Backplane.{CodexResources, NativeTools, SkillResources}
  alias Sigma.Agent.{Runtime, Subagents}
  alias Sigma.Session.RepoManager

  @moduletag :tmp_dir
  @skills NativeTools.skill_names()

  defmodule Provider do
    @behaviour Sigma.Ai.Provider

    def stream(params) do
      send(params.options[:test_pid], {:skills_provider, self(), params})

      receive do
        {:skills_response, content} ->
          reason = if Enum.any?(content, &(&1.type == :tool_call)), do: :tool_use, else: :stop

          message = %{
            role: :assistant,
            content: content,
            stop_reason: reason,
            usage: %{input: 1, output: 1, total_tokens: 2, cost: %{total: 0.0}},
            model: "test",
            provider: "test",
            api: "openai-responses",
            timestamp: System.system_time(:millisecond)
          }

          [{:start, %{message | content: []}}, {:done, reason, message}]
      end
    end
  end

  setup %{tmp_dir: dir} do
    previous =
      for key <- [:agent_dir, :global_skills_dir],
          into: %{},
          do: {key, Application.fetch_env(:sigma_session, key)}

    global = Path.join(dir, "global")
    Application.put_env(:sigma_session, :agent_dir, Path.join(dir, "agent"))
    Application.put_env(:sigma_session, :global_skills_dir, global)

    on_exit(fn ->
      case Runtime.lookup(dir, :supervisor) do
        nil -> :ok
        pid -> DynamicSupervisor.terminate_child(Sigma.Agent.DynamicSupervisor, pid)
      end

      for {key, value} <- previous do
        case value do
          {:ok, original} -> Application.put_env(:sigma_session, key, original)
          :error -> Application.delete_env(:sigma_session, key)
        end
      end
    end)

    {:ok, dir: dir, global: global}
  end

  test "real Engine exposes the skill discovery extensions even with an empty catalog", ctx do
    agent = agent!(ctx.dir)
    {provider, params} = prompt!(agent)

    assert Enum.sort(Enum.map(params.context.tools, & &1.name)) ==
             Enum.sort(
               NativeTools.names() ++
                 NativeTools.async_names() ++
                 @skills ++
                 NativeTools.memory_names() ++
                 NativeTools.archive_names() ++
                 NativeTools.goal_names() ++
                 NativeTools.board_names() ++
                 NativeTools.environment_names() ++ Subagents.collaboration_tools()
             )

    {provider, result} = call!(agent, provider, "skills::list", %{"authority" => "executor"})
    assert result["skills"] == []
    assert result["warnings"] == []
    refute result["next_cursor"]
    refute last_result(agent).is_error

    {provider, result} = call!(agent, provider, "skills::list", %{"authority" => "cloud"})
    assert last_result(agent).is_error
    assert result["error"]["class"] == "unsupported_capability"
    refute Map.has_key?(result, "skills")
    finish!(provider)
  end

  test "an already bound skill owner can list local skills after a code reload", ctx do
    skill!(repo_root(ctx.dir), "existing", "Existing local skill")
    {binding, context, _profile, resources} = bound_resources!(ctx.dir)
    cache = :sys.get_state(resources).skill_resources
    :sys.replace_state(cache, &Map.drop(&1, [:remote_skills, :remote_packages]))

    assert {:ok, %{skills: [%{reference: "repo:existing"}], warnings: []}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    assert Process.alive?(cache)
    detach!(binding)
  end

  test "an existing skill owner can bind the next run after a code reload", ctx do
    {binding, _context, _profile, resources} = bound_resources!(ctx.dir)
    cache = :sys.get_state(resources).skill_resources
    detach!(binding)
    :sys.replace_state(cache, &Map.delete(&1, :remote_skills))

    assert {:ok, next} = CodexResources.bind(resources, authority("next"))

    assert %{binding: ^next, remote_skills: %{skills: [], diagnostics: []}} =
             :sys.get_state(cache)

    assert {:ok, %{status: :confirmed}} = CodexResources.close(resources)
  end

  test "real catalog preserves source identity and reads packaged instructions and references",
       ctx do
    repo = skill!(repo_root(ctx.dir), "shared", "Repository body")
    skill!(ctx.global, "shared", "Global body")
    File.mkdir_p!(Path.join(repo, "references"))
    File.write!(Path.join(repo, "references/guide.md"), "Guide body")
    File.mkdir_p!(Path.join(repo, "scripts"))
    marker = Path.join(ctx.dir, "executed")
    File.write!(Path.join(repo, "scripts/run.sh"), "#!/bin/sh\ntouch #{marker}\n")

    agent = agent!(ctx.dir)
    {provider, _} = prompt!(agent)
    {provider, listed} = call!(agent, provider, "skills::list", %{"authority" => "executor"})

    assert Enum.sort(Enum.map(listed["skills"], & &1["reference"])) ==
             ["global:shared", "repo:shared"]

    local = Enum.find(listed["skills"], &(&1["reference"] == "repo:shared"))
    global = Enum.find(listed["skills"], &(&1["reference"] == "global:shared"))
    assert local["source_id"] =~ "repo-"
    assert local["skill_id"] == local["source_id"] <> ":shared"
    assert %{"source_id" => "global", "skill_id" => "global:shared"} = global
    assert local["authority"] == "executor"
    assert local["package"] != global["package"]
    assert local["main_resource"] =~ "skill://"

    {provider, read} = call!(agent, provider, "skills::read", %{"package" => local["package"]})
    assert read["contents"] == File.read!(Path.join(repo, "SKILL.md"))
    assert read["resource"] == local["main_resource"]
    assert File.dir?(read["skill_root"])

    guide = String.replace_suffix(local["main_resource"], "SKILL.md", "references/guide.md")

    {provider, read} =
      call!(agent, provider, "skills::read", %{
        "package" => local["package"],
        "resource" => guide
      })

    assert read["contents"] == "Guide body"

    {provider, read} = call!(agent, provider, "skills::read", %{"package" => global["package"]})
    assert read["contents"] =~ "Global body"
    refute File.exists?(marker)
    refute Enum.any?(Sigma.Agent.messages(agent), &(&1.role == :skill_activation))
    finish!(provider)
  end

  test "manual-only and disabled skills cannot be listed or read with guessed references", ctx do
    skill!(repo_root(ctx.dir), "automatic", "Automatic")
    skill!(repo_root(ctx.dir), "manual", "Manual", "disable-model-invocation: true\n")
    skill!(repo_root(ctx.dir), "disabled", "Disabled")
    assert {:ok, _} = RepoManager.add_repo(ctx.dir)
    assert {:ok, _} = RepoManager.set_disabled_skills(ctx.dir, ["disabled"])
    agent = agent!(ctx.dir)
    {provider, _} = prompt!(agent)
    {provider, listed} = call!(agent, provider, "skills::list", %{"authority" => "executor"})
    assert Enum.map(listed["skills"], & &1["reference"]) == ["repo:automatic"]

    provider =
      Enum.reduce(["repo:manual", "repo:disabled", "manual", "disabled"], provider, fn package,
                                                                                       provider ->
        {provider, result} = call!(agent, provider, "skills::read", %{"package" => package})
        assert last_result(agent).is_error
        refute Map.has_key?(result, "contents")
        provider
      end)

    finish!(provider)
  end

  test "issued resources reject traversal, absolute paths, foreign packages and binary content",
       ctx do
    root = skill!(repo_root(ctx.dir), "safe", "Safe")
    File.write!(Path.join(root, "binary.bin"), <<0, 255, 1>>)
    File.write!(Path.join(ctx.dir, "secret"), "DO NOT LEAK")
    {binding, context, _profile} = bound!(ctx.dir)

    assert {:ok, %{skills: [skill]}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    for resource <- [
          "../secret",
          Path.join(ctx.dir, "secret"),
          "..\\secret",
          "skill://foreign/SKILL.md",
          String.replace_suffix(skill.main_resource, "SKILL.md", "../secret"),
          String.replace_suffix(skill.main_resource, "SKILL.md", "binary.bin")
        ] do
      assert {:error, %Error{}} =
               execute(context, binding, "skills::read", %{
                 "package" => skill.package,
                 "resource" => resource
               })
    end

    assert {:error, %Error{}} =
             execute(context, binding, "skills::read", %{
               "package" => "foreign",
               "resource" => skill.main_resource
             })

    detach!(binding)
  end

  test "catalog pagination pins descriptors while first read prepares the current content", ctx do
    for index <- 1..45 do
      skill!(repo_root(ctx.dir), name(index), "Original #{index}")
    end

    {binding, context, _profile} = bound!(ctx.dir)
    assert {:ok, first} = execute(context, binding, "skills::list", %{"authority" => "executor"})
    assert is_binary(first.next_cursor)
    [entry | _] = first.skills
    skill!(repo_root(ctx.dir), entry.name, "Changed before first read")
    skill!(repo_root(ctx.dir), "added-later", "Not in pinned catalog")
    entries = first.skills ++ list_rest!(context, binding, first.next_cursor)
    assert length(entries) == 45
    assert Enum.uniq_by(entries, &{&1.source_id, &1.skill_id}) == entries
    assert Enum.sort(Enum.map(entries, & &1.name)) == Enum.map(1..45, &name/1)
    assert {:ok, read} = execute(context, binding, "skills::read", %{"package" => entry.package})
    assert read.contents =~ "Changed before first read"

    skill!(repo_root(ctx.dir), entry.name, "Changed after snapshot")

    assert {:ok, refreshed} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    source_id = entry.source_id
    skill_id = entry.skill_id

    assert %{source_id: ^source_id, skill_id: ^skill_id} =
             fresh =
             Enum.find(refreshed.skills, &(&1.name == entry.name))

    refute fresh.package == entry.package
    assert {:ok, ^read} = execute(context, binding, "skills::read", %{"package" => entry.package})

    assert {:ok, latest} =
             execute(context, binding, "skills::read", %{"package" => fresh.package})

    assert latest.contents =~ "Changed after snapshot"
    detach!(binding)
  end

  test "text pagination is immutable UTF-8 and cursors are bound to the exact resource", ctx do
    root = skill!(repo_root(ctx.dir), "long", "Entry")
    File.mkdir_p!(Path.join(root, "references"))
    contents = String.duplicate("你好σ\n", 20_000)
    File.write!(Path.join(root, "references/long.md"), contents)
    File.write!(Path.join(root, "references/other.md"), "Other")
    {binding, context, _profile} = bound!(ctx.dir)

    assert {:ok, %{skills: [skill]}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    resource = String.replace_suffix(skill.main_resource, "SKILL.md", "references/long.md")
    args = %{"package" => skill.package, "resource" => resource}
    assert {:ok, first} = execute(context, binding, "skills::read", args)
    assert is_binary(first.next_cursor)
    assert byte_size(first.contents) <= 64 * 1024
    assert String.valid?(first.contents)
    File.write!(Path.join(root, "references/long.md"), "Changed source")
    assert first.contents <> read_rest!(context, binding, args, first.next_cursor) == contents

    for wrong <- [
          Map.put(args, "package", "foreign"),
          Map.put(args, "resource", skill.main_resource)
        ] do
      assert {:error, %Error{}} =
               execute(
                 context,
                 binding,
                 "skills::read",
                 Map.put(wrong, "cursor", first.next_cursor)
               )
    end

    assert {:error, %Error{}} =
             execute(context, binding, "skills::list", %{
               "authority" => "executor",
               "cursor" => first.next_cursor
             })

    detach!(binding)
  end

  test "policy revocation invalidates already issued packages and continuation cursors", ctx do
    root = skill!(repo_root(ctx.dir), "revoked", "Body")
    File.write!(Path.join(root, "long.md"), String.duplicate("data\n", 30_000))
    assert {:ok, _} = RepoManager.add_repo(ctx.dir)
    {binding, context, _profile} = bound!(ctx.dir)

    assert {:ok, %{skills: [skill]}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    args = %{
      "package" => skill.package,
      "resource" => String.replace_suffix(skill.main_resource, "SKILL.md", "long.md")
    }

    assert {:ok, first} = execute(context, binding, "skills::read", args)
    assert is_binary(first.next_cursor)
    assert {:ok, _} = RepoManager.set_disabled_skills(ctx.dir, ["revoked"])
    assert {:error, %Error{class: :forbidden}} = execute(context, binding, "skills::read", args)

    assert {:error, %Error{class: :forbidden}} =
             execute(context, binding, "skills::read", Map.put(args, "cursor", first.next_cursor))

    detach!(binding)
  end

  test "public Session fences reject forged incarnation and successful next run rotates extensions",
       ctx do
    skill!(repo_root(ctx.dir), "owned", "Owned")
    {binding, context, profile, resources} = bound_resources!(ctx.dir)

    assert {:error, %Error{class: :forbidden}} =
             execute(context, %{binding | run_incarnation: 999}, "skills::list", %{
               "authority" => "executor"
             })

    assert {:ok, %{skills: [skill]}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    assert {:ok, read} = execute(context, binding, "skills::read", %{"package" => skill.package})
    detach!(binding)

    assert {:error, %Error{class: :forbidden}} =
             execute(context, binding, "skills::read", %{"package" => skill.package})

    assert {:ok, next} = CodexResources.bind(resources, authority("next"))
    assert {:ok, next_context} = CodexResources.context(resources, next)
    refute next_context.extension_runtime == context.extension_runtime
    refute Process.alive?(context.extension_runtime)

    assert {:ok, next_profile} =
             NativeTools.profile(next_context, authority("next"), %{hook_specs: []},
               tools: @skills
             )

    assert :ok = Session.attach(next, next_profile)

    assert {:error, %Error{}} =
             execute(next_context, next, "skills::read", %{"package" => skill.package})

    assert {:ok, %{skills: [_]}} =
             execute(next_context, next, "skills::list", %{"authority" => "executor"})

    assert Map.keys(profile.registry.tools) |> Enum.sort() == Enum.sort(@skills)
    detach!(next)
    assert {:ok, %{status: :confirmed}} = CodexResources.close(resources)
    refute Process.alive?(next_context.extension_runtime)
    refute File.exists?(read.skill_root)
  end

  test "owner death stops the extension runtime and releases prepared package roots", ctx do
    skill!(repo_root(ctx.dir), "cleanup", "Cleanup")
    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> if Process.alive?(owner), do: send(owner, :stop) end)
    {binding, context, _profile, resources} = bound_resources!(ctx.dir, owner_pid: owner)

    assert {:ok, %{skills: [skill]}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    assert {:ok, read} = execute(context, binding, "skills::read", %{"package" => skill.package})
    detach!(binding)
    monitors = Enum.map([resources, context.extension_runtime], &{&1, Process.monitor(&1)})
    send(owner, :stop)

    for {pid, monitor} <- monitors do
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 10_000
    end

    refute File.exists?(read.skill_root)
  end

  test "failed package cleanup stays unconfirmed and can be retried after ownership repair",
       ctx do
    skill!(repo_root(ctx.dir), "cleanup-failure", "Cleanup failure")
    {binding, context, _profile, resources} = bound_resources!(ctx.dir)

    assert {:ok, %{skills: [skill]}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    assert {:ok, read} =
             execute(context, binding, "skills::read", %{"package" => skill.package})

    detach!(binding)
    marker = Path.join(Path.dirname(read.skill_root), ".sigma-skill-owner")
    token = File.read!(marker)

    snapshot = %{
      root: read.skill_root,
      ownership: %{operation_root: Path.dirname(read.skill_root), token: token}
    }

    on_exit(fn -> apply(Sigma.Session.Skills.Snapshot, :release, [snapshot]) end)
    File.write!(marker, "different-owner")

    try do
      assert {:error, %Error{class: :unknown_outcome}} = CodexResources.close(resources)
      assert File.dir?(read.skill_root)
      assert Process.alive?(resources)
    after
      File.write!(marker, token)
    end

    assert {:ok, %{status: :confirmed}} = CodexResources.close(resources)
    refute File.exists?(read.skill_root)
  end

  test "failed old-run cleanup refuses replacement binding and retains a retryable package",
       ctx do
    skill!(repo_root(ctx.dir), "bind-cleanup", "Bind cleanup")
    {binding, context, _profile, resources} = bound_resources!(ctx.dir)

    assert {:ok, %{skills: [skill]}} =
             execute(context, binding, "skills::list", %{"authority" => "executor"})

    assert {:ok, read} = execute(context, binding, "skills::read", %{"package" => skill.package})
    detach!(binding)

    with_broken_ownership(read, fn ->
      assert {:error, %Error{class: :unknown_outcome}} =
               CodexResources.bind(resources, authority("replacement"))

      assert File.dir?(read.skill_root)
      assert {:error, %Error{class: :forbidden}} = CodexResources.context(resources, binding)
    end)

    assert {:ok, %{status: :confirmed}} = CodexResources.close(resources)
    refute File.exists?(read.skill_root)
  end

  test "expired cache refuses dispatch until failed cleanup can be confirmed", ctx do
    skill!(repo_root(ctx.dir), "ttl-cleanup", "TTL cleanup")
    {binding, _context, _profile} = bound!(ctx.dir)
    cache = start_supervised!({SkillResources, workspace: ctx.dir})
    assert :ok = SkillResources.bind(cache, binding)

    assert {:ok, %{skills: [skill]}} =
             cache_execute(cache, binding, "skills::list", %{"authority" => "executor"})

    assert {:ok, read} =
             cache_execute(cache, binding, "skills::read", %{"package" => skill.package})

    # Advance only this Sigma-owned cache's deadline; no Runtime internals or
    # production clock/configuration API is needed to exercise real expiration.
    :sys.replace_state(cache, &%{&1 | expires_at: System.monotonic_time(:millisecond) - 1})

    with_broken_ownership(read, fn ->
      assert {:error, %Error{class: :unknown_outcome}} =
               cache_execute(cache, binding, "skills::list", %{"authority" => "executor"})

      assert File.dir?(read.skill_root)
    end)

    assert {:ok, %{skills: [fresh]}} =
             cache_execute(cache, binding, "skills::list", %{"authority" => "executor"})

    refute fresh.package == skill.package
    refute File.exists?(read.skill_root)

    assert {:error, %Error{class: :not_found}} =
             cache_execute(cache, binding, "skills::read", %{"package" => skill.package})

    detach!(binding)
  end

  defp with_broken_ownership(read, callback) do
    operation_root = Path.dirname(read.skill_root)
    marker = Path.join(operation_root, ".sigma-skill-owner")
    token = File.read!(marker)

    snapshot = %{
      root: read.skill_root,
      ownership: %{operation_root: operation_root, token: token}
    }

    on_exit(fn -> apply(Sigma.Session.Skills.Snapshot, :release, [snapshot]) end)
    File.write!(marker, "different-owner")

    try do
      callback.()
    after
      File.write!(marker, token)
    end
  end

  defp configure_cloud_source!(ctx, opts \\ []) do
    alias Sigma.Session.ConfigManager
    alias Backplane.SkillProtocol.{Bundle, SkillRef, Wire}
    previous = Application.fetch_env(:sigma_session, :remote_skill_source_options)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:sigma_session, :remote_skill_source_options, value)
        :error -> Application.delete_env(:sigma_session, :remote_skill_source_options)
      end
    end)

    package_root =
      skill!(
        Path.join(ctx.dir, "package"),
        "remote-review",
        "Remote quartzneedle" <> String.duplicate(" packaged text", 2000)
      )

    File.mkdir_p!(Path.join(package_root, "references"))
    File.write!(Path.join(package_root, "references/checklist.md"), "Checklist version one")
    File.write!(Path.join(package_root, "references/extra.md"), "Unseen resource")

    pack = fn variant, revision ->
      assert {:ok, bundle} =
               Bundle.pack(package_root, Path.join(ctx.dir, "#{variant}.tar.gz"),
                 ref: %SkillRef{source_id: "remote-one", skill_id: "review", revision: revision}
               )

      {bundle.manifest, File.read!(bundle.archive_path)}
    end

    first = pack.(:first, "rev-1")

    versions =
      if opts[:versions] do
        second = pack.(:second, "rev-2")
        File.write!(Path.join(package_root, "references/checklist.md"), "Checklist version three")
        %{first: first, second: second, revised: pack.(:revised, "rev-2")}
      else
        %{first: first}
      end

    active = start_supervised!({Agent, fn -> :first end})
    File.mkdir_p!(ConfigManager.agent_dir())

    File.write!(
      Path.join(ConfigManager.agent_dir(), "auth.json"),
      Formata.JSON.encode!(%{"fixture" => %{"type" => "api_key", "key" => "test-fixture"}})
    )

    {:ok, _} =
      ConfigManager.put_skill_source("remote-one", %{
        "discovery" => true,
        "name" => "Shared catalog",
        "baseUrl" => "https://skills.test",
        "credentialId" => "fixture"
      })

    if opts[:second_source] do
      {:ok, _} =
        ConfigManager.put_skill_source("remote-two", %{
          "discovery" => true,
          "name" => "Shared catalog",
          "baseUrl" => "https://skills-two.test",
          "credentialId" => "fixture"
        })
    end

    owner = self()

    transport = fn request ->
      uri = URI.parse(request.url)
      query = URI.decode_query(uri.query || "")
      send(owner, {:remote_request, uri.path, query})

      if opts[:second_source] && uri.path == "/skill-protocol/v1/artifact" do
        send(owner, {:artifact_host, uri.host})
      end

      current = Agent.get(active, & &1)

      {manifest, archive} =
        case {uri.path, query["revision"]} do
          {"/skill-protocol/v1/catalog", _} -> first
          {_, "rev-1"} -> first
          _ -> Map.fetch!(versions, current)
        end

      descriptor = %{
        "skill_id" => "review",
        "name" => "remote-review",
        "description" => "Remote review",
        "revision" => manifest.ref.revision,
        "artifact_digest" => manifest.artifact_digest,
        "publication_status" => "ready",
        "disable_model_invocation" => false
      }

      response =
        case uri.path do
          "/skill-protocol/v1/catalog" ->
            Formata.JSON.encode!(%{
              "protocol_version" => "1",
              "view" => "always",
              "data" => if(opts[:duplicates], do: [descriptor, descriptor], else: [descriptor]),
              "next_cursor" => nil
            })

          "/skill-protocol/v1/search" ->
            Formata.JSON.encode!(%{
              "protocol_version" => "1",
              "view" => "search",
              "data" => if(opts[:duplicates], do: [descriptor, descriptor], else: [descriptor]),
              "next_cursor" => nil
            })

          "/skill-protocol/v1/resolve" ->
            Formata.JSON.encode!(Wire.manifest_map(manifest))

          "/skill-protocol/v1/artifact" ->
            archive
        end

      {:ok, %{status: 200, body: response}}
    end

    Application.put_env(:sigma_session, :remote_skill_source_options,
      transport: transport,
      cache_root: Path.join(ctx.dir, "cache"),
      binding_path: Path.join(ctx.dir, "bindings.json")
    )

    active
  end

  test "repeated cloud lists reuse the issued package and its text snapshot until expiration",
       ctx do
    configure_cloud_source!(ctx)
    skill!(repo_root(ctx.dir), "local-only", "Repository body")
    {binding, context, _profile, resources} = bound_resources!(ctx.dir)
    assert {:ok, listing} = execute(context, binding, "skills::list", %{"authority" => "cloud"})

    assert [%{authority: "cloud", reference: "remote-one:review", package: package}] =
             listing.skills

    assert {:ok, %{contents: contents, next_cursor: cursor} = read} =
             execute(context, binding, "skills::read", %{"package" => package})

    assert contents =~ "Remote quartzneedle"
    assert is_binary(cursor)
    assert_receive {:remote_request, "/skill-protocol/v1/artifact", %{"revision" => "rev-1"}}

    assert [first] = listing.skills

    for _ <- 1..9 do
      assert {:ok, %{skills: [again]}} =
               execute(context, binding, "skills::list", %{"authority" => "cloud"})

      assert again.package == first.package
      assert again.main_resource == first.main_resource
    end

    assert %{source_id: "remote-one", skill_id: "remote-one:review"} = first
    assert {:ok, ^read} = execute(context, binding, "skills::read", %{"package" => package})
    refute_received {:remote_request, "/skill-protocol/v1/artifact", _}

    cache = :sys.get_state(resources).skill_resources
    :sys.replace_state(cache, &%{&1 | expires_at: System.monotonic_time(:millisecond) - 1})

    assert {:ok, %{skills: [fresh]}} =
             execute(context, binding, "skills::list", %{"authority" => "cloud"})

    refute fresh.package == package

    assert {:error, %Error{class: :not_found}} =
             execute(context, binding, "skills::read", %{"package" => package})
  end

  if "skills::search" in NativeTools.skill_names() and
       Sigma.Session.Skills.RemoteSource.discovery_available?() do
    test "cloud authority searches Backplane and reads the returned cloud package", ctx do
      configure_cloud_source!(ctx)
      {binding, context, _profile} = bound!(ctx.dir)

      args = %{"authority" => "cloud", "source_id" => "remote-one", "query" => "quartzneedle"}

      assert {:ok, %{skills: [%{authority: "cloud", package: package} = first]}} =
               execute(context, binding, "skills::search", args)

      assert {:ok, %{skills: [^first]}} =
               execute(context, binding, "skills::list", %{"authority" => "cloud"})

      assert {:ok, %{skills: [^first]}} = execute(context, binding, "skills::search", args)

      assert {:ok, %{skills: [%{authority: "executor", package: executor_package}]}} =
               execute(context, binding, "skills::search", %{args | "authority" => "executor"})

      refute executor_package == package

      assert {:ok, %{contents: contents}} =
               execute(context, binding, "skills::read", %{"package" => package})

      assert contents =~ "Remote quartzneedle"
    end

    test "deduplication by source and skill keeps same-named sources independent", ctx do
      configure_cloud_source!(ctx, second_source: true, duplicates: true)
      {binding, context, _profile} = bound!(ctx.dir)
      args = %{"authority" => "cloud"}

      assert {:ok, %{skills: [one, two], sources: sources}} =
               execute(context, binding, "skills::list", args)

      assert [%{name: "Shared catalog"}, %{name: "Shared catalog"}] = sources
      assert %{source_id: "remote-one", skill_id: "remote-one:review"} = one
      assert %{source_id: "remote-two", skill_id: "remote-two:review"} = two
      assert one.name == two.name
      assert one.revision == two.revision
      assert one.artifact_digest == two.artifact_digest
      refute one.package == two.package

      for {skill, host} <- [{one, "skills.test"}, {two, "skills-two.test"}] do
        search_args =
          Map.merge(args, %{"source_id" => skill.source_id, "query" => "quartzneedle"})

        assert {:ok, %{skills: [^skill]}} =
                 execute(context, binding, "skills::search", search_args)

        assert {:ok, %{resource: resource}} =
                 execute(context, binding, "skills::read", %{"package" => skill.package})

        assert resource == skill.main_resource
        assert_receive {:artifact_host, ^host}
      end
    end

    test "revision and digest changes issue new handles while the old version remains readable",
         ctx do
      active = configure_cloud_source!(ctx, versions: true)
      {binding, context, _profile, resources} = bound_resources!(ctx.dir)
      args = %{"authority" => "cloud"}
      search = Map.merge(args, %{"source_id" => "remote-one", "query" => "quartzneedle"})
      assert {:ok, %{skills: [first]}} = execute(context, binding, "skills::list", args)

      Agent.update(active, fn _ -> :second end)
      assert {:ok, %{skills: [second]}} = execute(context, binding, "skills::search", search)
      assert second.revision != first.revision
      assert second.artifact_digest == first.artifact_digest
      assert second.package != first.package

      assert {:ok, %{contents: contents}} =
               execute(context, binding, "skills::read", %{"package" => second.package})

      assert contents =~ "Remote quartzneedle"

      Agent.update(active, fn _ -> :revised end)
      assert {:ok, %{skills: [third]}} = execute(context, binding, "skills::search", search)
      assert third.revision == second.revision
      assert third.artifact_digest != second.artifact_digest
      assert third.package not in [first.package, second.package]
      assert {:ok, %{skills: [^first]}} = execute(context, binding, "skills::list", args)

      for {skill, contents} <- [
            {first, "Checklist version one"},
            {third, "Checklist version three"}
          ] do
        assert {:ok, %{contents: ^contents}} =
                 execute(context, binding, "skills::read", %{
                   "package" => skill.package,
                   "resource" =>
                     String.replace_suffix(
                       skill.main_resource,
                       "SKILL.md",
                       "references/checklist.md"
                     )
                 })
      end

      assert {:error, %Error{class: :forbidden}} =
               execute(context, binding, "skills::read", %{"package" => second.package})

      detach!(binding)
      assert {:ok, next} = CodexResources.bind(resources, authority("next"))
      assert {:ok, next_context} = CodexResources.context(resources, next)

      assert {:ok, profile} =
               NativeTools.profile(next_context, authority("next"), %{hook_specs: []},
                 tools: @skills
               )

      assert :ok = Session.attach(next, profile)
      assert {:ok, %{skills: [fresh]}} = execute(next_context, next, "skills::list", args)
      refute fresh.package == first.package

      assert {:error, %Error{class: :not_found}} =
               execute(next_context, next, "skills::read", %{"package" => first.package})
    end

    test "remote defaults and search issue exact packages and read complete bundle resources",
         ctx do
      alias Sigma.Session.ConfigManager
      configure_cloud_source!(ctx)
      {binding, context, _profile} = bound!(ctx.dir)

      assert {:ok, listing} =
               execute(context, binding, "skills::list", %{"authority" => "executor"})

      assert [%{reference: "remote-one:review", revision: "rev-1"} = listed] = listing.skills
      assert [%{source_id: "remote-one"}] = listing.sources

      assert {:ok, search} =
               execute(context, binding, "skills::search", %{
                 "source_id" => "remote-one",
                 "query" => "quartzneedle"
               })

      assert [%{package: package, main_resource: resource} = ^listed] = search.skills
      refute_received {:remote_request, "/skill-protocol/v1/artifact", _}

      assert {:ok, %{contents: body, next_cursor: text_cursor}} =
               execute(context, binding, "skills::read", %{"package" => package})

      assert body =~ "Remote quartzneedle"
      assert is_binary(text_cursor)
      assert_receive {:remote_request, "/skill-protocol/v1/resolve", %{"revision" => "rev-1"}}
      assert_receive {:remote_request, "/skill-protocol/v1/artifact", %{"revision" => "rev-1"}}

      assert {:ok, %{skills: [^listed]}} =
               execute(context, binding, "skills::list", %{"authority" => "executor"})

      assert {:ok, %{contents: "Checklist version one"}} =
               execute(context, binding, "skills::read", %{
                 "package" => package,
                 "resource" => String.replace(resource, "SKILL.md", "references/checklist.md")
               })

      refute_received {:remote_request, "/skill-protocol/v1/artifact", _}

      Application.put_env(:sigma_session, :remote_skill_source_options,
        transport: fn _ ->
          {:ok, %{status: 403, body: "private provider detail"}}
        end
      )

      assert {:ok, %{contents: continuation}} =
               execute(context, binding, "skills::read", %{
                 "package" => package,
                 "cursor" => text_cursor
               })

      assert continuation != ""

      for args <- [
            %{"package" => package},
            %{
              "package" => package,
              "resource" => String.replace(resource, "SKILL.md", "references/extra.md")
            }
          ] do
        assert {:error, %Error{details: %{reason: :forbidden}}} =
                 execute(context, binding, "skills::read", args)
      end

      assert {:error, %Error{details: %{reason: :forbidden}}} =
               execute(context, binding, "skills::search", %{
                 "source_id" => "remote-one",
                 "query" => "quartzneedle"
               })

      {:ok, _} = ConfigManager.put_skill_source("remote-one", %{"enabled" => false})

      assert {:error, %Error{class: :forbidden}} =
               execute(context, binding, "skills::read", %{
                 "package" => package,
                 "cursor" => text_cursor
               })
    end
  end

  if "skills::create" in NativeTools.skill_names() and
       Sigma.Session.Skills.RemoteSource.create_available?() do
    test "native creation publishes to the selected source and can read the returned exact package",
         ctx do
      alias Sigma.Session.ConfigManager
      alias Backplane.SkillProtocol.{Bundle, SkillRef, Wire}
      previous = Application.fetch_env(:sigma_session, :remote_skill_source_options)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:sigma_session, :remote_skill_source_options, value)
          :error -> Application.delete_env(:sigma_session, :remote_skill_source_options)
        end
      end)

      root = skill!(Path.join(ctx.dir, "publication"), "created-review", "Created instructions")

      assert {:ok, bundle} =
               Bundle.pack(root, Path.join(ctx.dir, "created.tar.gz"),
                 ref: %SkillRef{
                   source_id: "remote-one",
                   skill_id: "created",
                   revision: "created-rev"
                 }
               )

      archive = File.read!(bundle.archive_path)
      File.mkdir_p!(ConfigManager.agent_dir())

      File.write!(
        Path.join(ConfigManager.agent_dir(), "auth.json"),
        Formata.JSON.encode!(%{"fixture" => %{"type" => "api_key", "key" => "test-fixture"}})
      )

      {:ok, _} =
        ConfigManager.put_skill_source("remote-one", %{
          "discovery" => true,
          "baseUrl" => "https://skills.test",
          "credentialId" => "fixture"
        })

      settings = File.read!(Path.join(ConfigManager.agent_dir(), "settings.json"))
      {:ok, writes} = Agent.start_link(fn -> 0 end)
      on_exit(fn -> if Process.alive?(writes), do: Agent.stop(writes) end)
      owner = self()

      transport = fn request ->
        path = URI.parse(request.url).path
        send(owner, {:creation_http, path})

        case path do
          "/skill-protocol/v1/catalog" ->
            {:ok,
             %{
               status: 200,
               body:
                 Formata.JSON.encode!(%{
                   "protocol_version" => "1",
                   "view" => "always",
                   "data" => [],
                   "next_cursor" => nil
                 })
             }}

          "/skill-protocol/v1/skills" ->
            assert request.method == :post
            assert Formata.JSON.decode!(request.body)["slug"] == "created"
            number = Agent.get_and_update(writes, &{&1, &1 + 1})

            if number == 0,
              do:
                {:ok,
                 %{status: 201, body: Formata.JSON.encode!(Wire.manifest_map(bundle.manifest))}},
              else: {:ok, %{status: 409, body: "conflict"}}

          "/skill-protocol/v1/resolve" ->
            {:ok, %{status: 200, body: Formata.JSON.encode!(Wire.manifest_map(bundle.manifest))}}

          "/skill-protocol/v1/artifact" ->
            {:ok, %{status: 200, body: archive}}
        end
      end

      Application.put_env(:sigma_session, :remote_skill_source_options,
        transport: transport,
        cache_root: Path.join(ctx.dir, "cache"),
        binding_path: Path.join(ctx.dir, "bindings.json")
      )

      {binding, context, _profile, resources} = bound_resources!(ctx.dir)

      args = %{
        "source_id" => "remote-one",
        "slug" => "created",
        "name" => "created-review",
        "description" => "Fixture skill",
        "content" => "Created instructions"
      }

      assert {:ok,
              %{
                package: package,
                source_id: "remote-one",
                skill_id: "remote-one:created",
                reference: "remote-one:created",
                revision: "created-rev",
                artifact_digest: digest
              }} = execute(context, binding, "skills::create", args)

      assert digest == bundle.manifest.artifact_digest
      assert is_binary(package)
      refute_received {:creation_http, "/skill-protocol/v1/artifact"}

      assert {:ok, %{contents: content}} =
               execute(context, binding, "skills::read", %{"package" => package})

      assert content =~ "Created instructions"

      assert {:error, %Error{details: %{code: :already_exists}}} =
               execute(context, binding, "skills::create", args)

      assert Agent.get(writes, & &1) == 2
      cache = :sys.get_state(resources).skill_resources
      :sys.replace_state(cache, &%{&1 | packages: Map.new(1..4096, fn id -> {id, %{}} end)})

      assert {:error, %Error{class: :overloaded}} =
               execute(context, binding, "skills::create", %{args | "slug" => "another"})

      assert Agent.get(writes, & &1) == 2
      refute File.exists?(Path.join(ctx.global, "created-review"))
      refute File.exists?(Path.join(repo_root(ctx.dir), "created-review"))
      assert File.read!(Path.join(ConfigManager.agent_dir(), "settings.json")) == settings
    end
  end

  defp cache_execute(cache, binding, name, args) do
    operation = %{
      tool_name: name,
      arguments: args,
      run_id: binding.run_id,
      incarnation: binding.run_incarnation
    }

    SkillResources.execute(operation, %{}, %{resources: cache, binding: binding})
  end

  defp agent!(dir) do
    assert {:ok, handle} =
             Runtime.get_session(dir, "skills",
               cwd: dir,
               transcript_path: Path.join(dir, "skills.jsonl"),
               native_tools: true,
               native_plugins: nil,
               provider: Provider,
               model: %{id: "test", provider: "test", api: "openai-responses"},
               tools: [],
               hook_specs: [],
               options: [test_pid: self()]
             )

    :ok = Sigma.Agent.subscribe(handle.agent)
    handle.agent
  end

  defp prompt!(agent) do
    assert {:accepted, _} = Sigma.Agent.prompt(agent, "Exercise skill resources")
    provider!()
  end

  defp provider! do
    assert_receive {:skills_provider, provider, params}, 8_000
    {provider, params}
  end

  defp call!(agent, provider, name, arguments) do
    send(
      provider,
      {:skills_response,
       [
         %{
           type: :tool_call,
           id: "skill-#{System.unique_integer([:positive])}",
           name: name,
           arguments: arguments,
           input_kind: :function
         }
       ]}
    )

    {provider, _} = provider!()
    {provider, last_result(agent).metadata.structured_result}
  end

  defp last_result(agent),
    do: Sigma.Agent.messages(agent) |> Enum.reverse() |> Enum.find(&(&1.role == :tool_result))

  defp finish!(provider) do
    send(provider, {:skills_response, [%{type: :text, text: "done"}]})
    assert_receive {:agent_end, _}, 5_000
  end

  defp bound!(dir) do
    {binding, context, profile, _resources} = bound_resources!(dir)
    {binding, context, profile}
  end

  defp bound_resources!(dir, opts \\ []) do
    resources =
      start_supervised!(
        {CodexResources, Keyword.merge([workspace: dir, owner_pid: self()], opts)}
      )

    assert {:ok, binding} = CodexResources.bind(resources, authority("first"))
    assert {:ok, context} = CodexResources.context(resources, binding)

    assert Map.has_key?(context, :extension_runtime),
           "native resources must own a skills extension runtime"

    assert {:ok, profile} =
             NativeTools.profile(context, authority("first"), %{hook_specs: []}, tools: @skills)

    assert :ok = Session.attach(binding, profile)
    {binding, context, profile, resources}
  end

  defp authority(run_id),
    do: %{caller: "skills-test", run_id: run_id, grants: @skills, tool_revision: 1}

  defp execute(context, binding, name, args) do
    ExtensionRuntime.call(%{
      tool_name: name,
      arguments: args,
      run_id: binding.run_id,
      incarnation: binding.run_incarnation,
      backend_context: %{runtime: context.extension_runtime}
    })
  end

  defp detach!(binding) do
    assert :ok = Session.prepare_detach(binding)
    assert {:ok, %{status: :retained}} = Session.detach(binding)
  end

  defp list_rest!(_context, _binding, nil), do: []

  defp list_rest!(context, binding, cursor) do
    assert {:ok, page} =
             execute(context, binding, "skills::list", %{
               "authority" => "executor",
               "cursor" => cursor
             })

    page.skills ++ list_rest!(context, binding, page.next_cursor)
  end

  defp read_rest!(_context, _binding, _args, nil), do: ""

  defp read_rest!(context, binding, args, cursor) do
    assert {:ok, page} =
             execute(context, binding, "skills::read", Map.put(args, "cursor", cursor))

    assert String.valid?(page.contents)
    page.contents <> read_rest!(context, binding, args, page.next_cursor)
  end

  defp name(index), do: "skill-" <> String.pad_leading(Integer.to_string(index), 2, "0")
  defp repo_root(dir), do: Path.join([dir, ".agents", "skills"])

  defp skill!(skills_root, name, body, policy \\ "") do
    root = Path.join(skills_root, name)
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "SKILL.md"),
      "---\nname: #{name}\ndescription: #{name}\n#{policy}---\n#{body}"
    )

    root
  end
end
