defmodule Sigma.Session.Titles.Coordinator do
  @moduledoc "Supervises at most four independent title requests without occupying the chat process."
  use GenServer
  alias Sigma.Session.{ConfigManager, Providers, Titles, Writer}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def schedule(writer, session_id, message, opts \\ []) do
    case Titles.source_text(message) do
      nil ->
        :ignored

      text ->
        GenServer.cast(
          __MODULE__,
          {:schedule, writer, session_id, text, message.id, self(), opts}
        )
    end
  end

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_cast({:recover, writer, id, owner}, jobs) do
    Task.Supervisor.start_child(Sigma.Session.TitleTaskSupervisor, fn ->
      case Writer.storage_identity(writer) do
        %{path: path, storage_mod: Sigma.Session.Storage.JsonlFile} when is_binary(path) ->
          directory = Path.dirname(path)
          Titles.recover(directory, id)

          case Titles.read(directory, id) do
            {:ok, metadata} ->
              if not Titles.eligible?(metadata), do: send(owner, :title_ineligible)

            _ ->
              :ok
          end

        _ ->
          :ok
      end
    end)

    {:noreply, jobs}
  end

  def handle_cast({:schedule, writer, id, text, message_id, owner, opts}, jobs) do
    if not Enum.any?(jobs, fn {_ref, job} -> job.writer == writer end) do
      admitted = Enum.count(jobs, fn {_ref, job} -> job.admitted end) < 4
      opts = Keyword.put(opts, :admitted, admitted)
      coordinator = self()

      task =
        Task.Supervisor.async_nolink(Sigma.Session.TitleTaskSupervisor, fn ->
          execute(coordinator, writer, id, text, message_id, opts)
        end)

      timer = Process.send_after(self(), {:timeout, task.ref}, 20_000)
      monitor = Process.monitor(owner)

      job = %{
        pid: task.pid,
        admitted: admitted,
        writer: writer,
        directory: nil,
        id: id,
        claim: nil,
        timer: timer,
        owner_monitor: monitor
      }

      {:noreply, Map.put(jobs, task.ref, job)}
    else
      {:noreply, jobs}
    end
  end

  def handle_cast({:cancel, directory, id}, jobs) do
    Enum.each(jobs, fn {_ref, job} ->
      if job.directory == directory and job.id == id, do: send(job.pid, :title_cancel)
    end)

    {:noreply, jobs}
  end

  @impl true
  def handle_info({:claimed, pid, directory, claim}, jobs) do
    jobs =
      Map.new(jobs, fn {ref, job} ->
        if job.pid == pid,
          do: {ref, %{job | directory: directory, claim: claim}},
          else: {ref, job}
      end)

    {:noreply, jobs}
  end

  def handle_info({ref, _result}, jobs) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(jobs, ref)}
  end

  def handle_info({:timeout, ref}, jobs) do
    if job = jobs[ref], do: send(job.pid, :title_cancel)
    {:noreply, jobs}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, jobs) do
    case jobs[ref] do
      nil ->
        Enum.each(jobs, fn {_ref, job} ->
          if job.owner_monitor == ref, do: send(job.pid, :title_cancel)
        end)

      job ->
        if job.claim do
          Task.Supervisor.start_child(Sigma.Session.TitleTaskSupervisor, fn ->
            Titles.fail(job.directory, job.id, job.claim, :owner_lost)
          end)
        end
    end

    {:noreply, finish(jobs, ref)}
  end

  @impl true
  def terminate(_reason, jobs) do
    Enum.each(jobs, fn {_ref, job} -> send(job.pid, :title_cancel) end)
  end

  defp execute(coordinator, writer, id, text, message_id, opts) do
    with %{path: path, storage_mod: Sigma.Session.Storage.JsonlFile} <-
           Writer.storage_identity(writer),
         directory <- path |> Path.dirname() |> Path.expand(),
         {:ok, metadata} <- Titles.read(directory, id),
         true <- Titles.eligible?(metadata),
         {:ok, journal} <- Writer.selected_journal(writer),
         {:ok, snapshot} <-
           Sigma.Session.Journal.replay(journal.entries, leaf_id: journal.leaf_id),
         entry_id when is_binary(entry_id) <- snapshot.message_entry_ids[message_id] do
      generation_id = Titles.uuid()
      owner = Titles.uuid()
      Registry.register(Sigma.Session.TitleRegistry, {:owner, owner}, nil)

      with {:ok, claim} <- Titles.claim(directory, id, writer, entry_id, generation_id, owner) do
        send(coordinator, {:claimed, self(), directory, claim})

        case generate(opts, text, generation_id) do
          {:ok, title} ->
            case Titles.complete(directory, id, writer, claim, title) do
              :ok -> :ok
              {:error, _} -> Titles.fail(directory, id, claim, :source_changed)
            end

          {:error, reason} ->
            Titles.fail(directory, id, claim, failure_reason(reason))
        end
      end
    else
      _ -> :ok
    end
  end

  defp generate(opts, text, generation_id) do
    receive do
      :title_cancel -> {:error, :cancelled}
    after
      0 ->
        if opts[:admitted] do
          with {:ok, service} <- selected_service(opts) do
            (opts[:client] || (&Sigma.Session.Titles.Client.generate/3)).(
              service,
              text,
              generation_id
            )
          end
        else
          {:error, :concurrency_limit}
        end
    end
  end

  defp selected_service(opts) do
    case opts[:service] do
      nil -> resolve(opts[:config] || ConfigManager.get_config()["session_titles"] || %{})
      service -> {:ok, service}
    end
  end

  defp failure_reason({:http_status, status}), do: "http_#{status}"
  defp failure_reason(%Sigma.Ai.HTTP.TransportError{reason: reason}), do: failure_reason(reason)

  defp failure_reason(reason)
       when reason in [
              :timeout,
              :cancelled,
              :concurrency_limit,
              :titles_unconfigured,
              :credential_unavailable,
              :provider_unavailable,
              :service_unavailable,
              :invalid_service_origin
            ],
       do: reason

  defp failure_reason(_reason), do: :request_failed

  defp resolve(%{"enabled" => true, "provider_id" => provider_id} = config) do
    Providers.resolve_service(provider_id, :titles, endpoint: config["endpoint"])
  end

  defp resolve(_config), do: {:error, :titles_unconfigured}

  defp finish(jobs, ref) do
    case Map.pop(jobs, ref) do
      {nil, jobs} ->
        jobs

      {job, jobs} ->
        Process.cancel_timer(job.timer)
        Process.demonitor(job.owner_monitor, [:flush])
        jobs
    end
  end
end
