defmodule Sigma.Agent.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    :ok = Sigma.Agent.CrashRedaction.install_log_filter()

    children = [
      {Registry, keys: :unique, name: Sigma.Agent.RepositoryRegistry},
      {Registry, keys: :unique, name: Sigma.Agent.ProtocolSubscriptionRegistry},
      {Registry, keys: :unique, name: Sigma.Agent.CodeReview.Registry},
      {DynamicSupervisor,
       name: Sigma.Agent.ProtocolSubscriptionSupervisor, strategy: :one_for_one},
      {Task.Supervisor, name: Sigma.Agent.CodeReview.Supervisor},
      {Task.Supervisor, name: Sigma.Agent.Backplane.MemoryCapture.Supervisor},
      Sigma.Agent.Backplane.MemoryCapture,
      Sigma.Agent.Terminals.ResourceLedger,
      {DynamicSupervisor, name: Sigma.Agent.DynamicSupervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children ++ Sigma.Agent.Backplane.Diagnostics.children(),
      strategy: :one_for_one,
      name: Sigma.Agent.Supervisor
    )
  end
end
