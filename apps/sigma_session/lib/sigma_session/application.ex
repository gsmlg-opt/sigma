defmodule Sigma.Session.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    workers = %{
      id: Sigma.Session.TitleWorkers,
      start:
        {Supervisor, :start_link,
         [
           [
             Sigma.Session.SessionFiles.MutationServer,
             {Task.Supervisor, name: Sigma.Session.TitleTaskSupervisor},
             Sigma.Session.Titles.Coordinator
           ],
           [strategy: :one_for_all, name: Sigma.Session.TitleWorkers]
         ]}
    }

    Supervisor.start_link(
      [
        {Registry, keys: :duplicate, name: Sigma.Session.TitleRegistry},
        workers
      ],
      strategy: :rest_for_one,
      name: Sigma.Session.Supervisor
    )
  end
end
