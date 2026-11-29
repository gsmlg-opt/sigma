defmodule Sigma.Session.SessionFiles.MutationServer do
  @moduledoc "Serializes local session metadata and identity mutations within this BEAM."
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def run(operation) when is_function(operation, 0) do
    hook = Process.get({Sigma.Session.SessionFiles, :operation_hook})
    GenServer.call(__MODULE__, {:run, operation, hook}, :infinity)
  catch
    :exit, _reason -> {:error, :mutation_server_unavailable}
  end

  @impl true
  def init(_opts), do: {:ok, nil}

  @impl true
  def handle_call({:run, operation, hook}, _from, state) do
    Process.put({Sigma.Session.SessionFiles, :operation_hook}, hook)

    result =
      try do
        operation.()
      rescue
        exception -> {:error, {:file_mutation_failed, exception.__struct__}}
      catch
        kind, reason -> {:error, {:file_mutation_failed, kind, reason}}
      after
        Process.delete({Sigma.Session.SessionFiles, :operation_hook})
      end

    {:reply, result, state}
  end
end
