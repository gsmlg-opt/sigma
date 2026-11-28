defmodule Sigma.Agent.Backplane.ProviderIsolation do
  @moduledoc """
  Prospective recovery evidence for a root with an isolated Provider request.

  A Linux file lease excludes a second recovery owner for this Store. The
  kernel's process birth identity distinguishes host loss from a live owner
  or PID reuse. A separate record captures the original request's effect scope
  before dispatch. Neither record reports a Provider outcome or cleanup receipt.
  """

  alias Backplane.AgentRuntime.Error
  alias Backplane.AgentRuntime.Codex.Reconciliation.Evidence
  alias Sigma.Ai.Providers.{Anthropic, OpenAIResponses}

  def candidate(
        %{
          native_tools: true,
          hook_specs: [],
          native_plugins: nil,
          mcp_servers: servers,
          mcp_session: %{handles: [], clients: clients},
          provider: provider
        } = state
      )
      when servers == %{} and clients == %{} and provider in [Anthropic, OpenAIResponses] do
    get_in(state.host_retirement, [:identity, :host_lifetime_id])
  end

  def candidate(_state), do: nil

  def owner do
    with {:unix, :linux} <- :os.type(),
         {:ok, machine} <- File.read("/etc/machine-id"),
         {:ok, boot} <- File.read("/proc/sys/kernel/random/boot_id"),
         {:ok, namespace} <- File.read_link("/proc/self/ns/pid"),
         pid = System.pid(),
         {:ok, birth} <- birth(pid) do
      {:ok,
       %{
         "machine" => String.trim(machine),
         "boot" => String.trim(boot),
         "namespace" => namespace,
         "pid" => pid,
         "birth" => birth
       }}
    else
      _ -> unavailable("kernel process identity is unavailable")
    end
  end

  def excluded?(%{
        "machine" => machine,
        "boot" => boot,
        "namespace" => namespace,
        "pid" => pid,
        "birth" => original
      })
      when is_binary(pid) and is_binary(original) do
    with {:ok, %{"machine" => ^machine, "boot" => ^boot, "namespace" => ^namespace}} <- owner(),
         {number, ""} when number > 0 <- Integer.parse(pid) do
      case birth(pid) do
        {:error, :enoent} -> true
        {:ok, current} -> current != original
        _ -> false
      end
    else
      _ -> false
    end
  end

  def excluded?(_), do: false

  defp birth(pid) do
    with {:ok, record} <- File.read("/proc/#{pid}/stat"),
         [_prefix, fields] <- String.split(record, ") ", parts: :infinity) |> Enum.take(-2),
         value when is_binary(value) <- Enum.at(String.split(fields), 19),
         {_ticks, ""} <- Integer.parse(value) do
      {:ok, value}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_process_stat}
    end
  end

  def acquire(path) do
    with executable when is_binary(executable) <- System.find_executable("flock"),
         shell when is_binary(shell) <- System.find_executable("sh"),
         cat when is_binary(cat) <- System.find_executable("cat") do
      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          {:args,
           [
             "-n",
             "--",
             Path.join(path, "provider-isolation.lock"),
             shell,
             "-c",
             "printf 'locked\\n'; exec \"$1\" >/dev/null",
             "sigma-provider-isolation",
             cat
           ]}
        ])

      receive do
        {^port, {:data, "locked\n"}} -> {:ok, port}
        {^port, {:exit_status, _}} -> unavailable("another host owns Provider-loss recovery")
      after
        2_000 ->
          close(port)
          unavailable("could not acquire the Provider-loss recovery lease")
      end
    else
      _ -> unavailable("Provider-loss recovery lease is unavailable")
    end
  rescue
    ErlangError -> unavailable("Provider-loss recovery lease is unavailable")
  end

  def held?(port) when is_port(port), do: is_list(Port.info(port))
  def held?(_port), do: false

  defp close(port) do
    if held?(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  def effect_path(path, run_id), do: path(path, run_id, ".provider-effect")
  def fence_path(path, run_id), do: path(path, run_id, ".provider-exclusion")

  defp path(directory, run_id, suffix),
    do:
      Path.join(
        directory,
        Base.url_encode64(:crypto.hash(:sha256, run_id), padding: false) <> suffix
      )

  def proof_ref(kind, record), do: kind <> ":" <> Evidence.digest(record)

  def unavailable(message), do: {:error, Error.new(:resource_conflict, message)}
end
