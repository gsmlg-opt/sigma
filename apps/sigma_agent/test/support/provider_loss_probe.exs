# Open a real streaming Provider request in a separate BEAM. The parent test
# observes the HTTP request before terminating this process.
[dir, base_url, hook_mode] = System.argv()
:ok = Application.put_env(:sigma_session, :agent_dir, Path.join(dir, "agent"))
{:ok, _} = Application.ensure_all_started(:sigma_session)

hooks =
  case hook_mode do
    "clean" ->
      []

    "hook" ->
      [
        %Sigma.Coding.Hooks.Spec{
          event: :session_end,
          matcher: :any,
          handler: %Sigma.Coding.Hooks.Spec.Command{cmd: "true", timeout_ms: 5_000},
          origin: {:user, dir},
          dialect: :codex,
          trusted?: true
        }
      ]
  end

{:ok, handle} =
  Sigma.Agent.Runtime.get_session(dir, "hosted",
    cwd: dir,
    transcript_path: Path.join(dir, "hosted.jsonl"),
    provider: Sigma.Ai.Providers.OpenAIResponses,
    model: %{id: "hosted-model", provider: "hosted-provider", api: "openai-responses"},
    native_tools: true,
    native_plugins: nil,
    native_memory_root: Path.join(dir, "memories"),
    tools: [],
    hook_specs: hooks,
    options: [base_url: base_url, api_key: "fixture", receive_timeout: 60_000]
  )

{:accepted, %{turn_id: run_id}} = Sigma.Agent.prompt(handle.agent, "Original unanswered request")
IO.puts("running #{System.pid()} #{run_id}")
Process.sleep(:infinity)
