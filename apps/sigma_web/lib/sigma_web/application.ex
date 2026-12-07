defmodule Sigma.Web.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      %{id: Sigma.Session.ConfigEvents, start: {:pg, :start_link, [Sigma.Session.ConfigEvents]}},
      {Phoenix.PubSub, name: Sigma.Web.PubSub},
      Sigma.Web.SamgitaHost.Commands,
      Sigma.Web.SamgitaHost.EventInbox,
      Sigma.Web.SamgitaConnector,
      {Registry, keys: :unique, name: Sigma.Web.SamgitaHost.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: Sigma.Web.SamgitaHost.ThreadStreams},
      Sigma.Web.SkillInventory.supervisor_spec(),
      Sigma.Web.Endpoint
    ]

    opts = [strategy: :one_for_one, name: Sigma.Web.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    Sigma.Web.Endpoint.config_change(changed, removed)
    :ok
  end
end
