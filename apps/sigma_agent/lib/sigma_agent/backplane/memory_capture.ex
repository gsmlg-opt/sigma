defmodule Sigma.Agent.Backplane.MemoryCapture do
  @moduledoc """
  Best-effort capture of live, committed journal events.

  A bounded, application-owned queue serializes each journal independently of
  its Agent. Only the Host Agent owns durable delivery. Nothing here replays a
  transcript or retries an ambiguous submission.
  """
  use GenServer

  alias Sigma.Agent.{Hooks, Memory}
  alias Sigma.Ai.HTTP

  @timeout 2_000
  @capacity 128
  @internal_prompts ~w(internal host_feedback synthetic automatic_recovery goal_continuation goal_instruction collaboration)a
  @empty %{
    "pending" => 0,
    "accepted" => 0,
    "duplicate" => 0,
    "failed" => 0,
    "dropped" => 0,
    "last_error" => nil
  }

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def status(url) do
    GenServer.call(__MODULE__, {:status, url})
  catch
    :exit, _ -> {%{@empty | "last_error" => "capture_unavailable"}, %{}}
  end

  # Only retain the last observation of each kind. Records, arguments and
  # responses never enter process-wide status or the settings page.
  def observe(url, operation, status) do
    GenServer.cast(__MODULE__, {:observed, url, operation, status})
  end

  def message(state, %{role: role} = message, run_id) when role in [:user, :tool_result],
    do: capture(state, fn -> event(message, run_id) end)

  def message(_, _, _), do: :ok

  def stop(state, turn_id) when is_binary(turn_id),
    do: capture(state, fn -> {"stop", %{turn_id: turn_id}} end)

  def compaction(state, {:metrics, :compaction, %{status: status, trigger: trigger}})
      when status in [:started, :committed] and trigger in [:manual, :auto] do
    hook = if status == :started, do: "pre-compact", else: "post-compact"
    capture(state, fn -> {hook, %{trigger: Atom.to_string(trigger)}} end)
  end

  def compaction(_, _), do: :ok

  def subagent(%{memory_parent_id: parent, identity: %{child_session_id: child}} = state, hook)
      when is_binary(parent) and hook in ["subagent-start", "subagent-stop"] do
    capture(state, fn -> {hook, %{child_session_id: child, parent_session_id: parent}} end)
  end

  def subagent(_, _), do: :ok

  defp capture(%{host_retirement: %{identity: _}} = state, build) do
    path = root_path(state)

    with %{generate_memories: true, base_url: url} <- Memory.settings(path),
         {hook, payload} <- build.() do
      submit(state, path, url, hook, payload)
    end

    :ok
  rescue
    _ -> rejected()
  end

  defp capture(_, _), do: :ok

  def finish(%{host_retirement: %{identity: identity}} = state, reason) do
    path = root_path(state)

    case Memory.settings(path) do
      %{generate_memories: true, base_url: url} ->
        submit(state, path, url, "session-end", %{reason: reason})

      _ ->
        GenServer.cast(__MODULE__, {:closed, identity.host_lifetime_id})
    end
  rescue
    _ -> rejected()
  end

  def finish(_, _), do: :ok

  defp root_path(%{config: config}), do: config[:memory_transcript_path]
  defp root_path(state), do: state.transcript_path

  defp event(%{redacted: true}, _), do: nil

  defp event(%{role: :user, id: id} = message, _) do
    metadata = Map.get(message, :metadata) || %{}

    unless Enum.any?(@internal_prompts, &(metadata[&1] || metadata[Atom.to_string(&1)])) do
      text = Hooks.message_text(message)

      if is_binary(text) and String.trim(text) != "" do
        {"user-prompt-submit", %{message_id: id, content: bounded(text)}}
      end
    end
  end

  defp event(%{role: :tool_result, tool_call_id: id, tool_name: name} = message, run)
       when is_binary(id) and is_binary(run) and is_binary(name) do
    # Only the public text projection is eligible. Exclude raw runtime metadata,
    # binary attachments, image blocks, provider options and tool arguments.
    result = Hooks.message_text(message) || ""

    {"post-tool-use",
     %{
       tool_call_id: "#{byte_size(run)}:#{run}:#{id}",
       tool_name: name,
       is_error: message.is_error == true,
       result: bounded(result)
     }}
  end

  defp event(_, _), do: nil

  defp bounded(text) when byte_size(text) <= 262_144, do: text

  defp bounded(text) do
    case :unicode.characters_to_binary(binary_part(text, 0, 262_128)) do
      {:incomplete, prefix, _} -> prefix <> "\n[truncated]"
      prefix when is_binary(prefix) -> prefix <> "\n[truncated]"
    end
  end

  defp submit(state, path, url, hook, payload) do
    identity = state.host_retirement.identity
    cwd = if Map.has_key?(state, :config), do: state.config.cwd, else: state.cwd
    owner = Map.get(state, :control_pid) || self()

    context = %{
      url: url,
      path: path,
      session: identity.transcript_header_id,
      lifetime: identity.host_lifetime_id,
      cwd: cwd,
      owner: owner,
      deadline: System.monotonic_time(:millisecond) + @timeout
    }

    # Admission never waits for HTTP, including during orderly retirement.
    GenServer.call(__MODULE__, {:submit, context, hook, payload}, 100)
  catch
    :exit, _ -> :ok
  end

  defp rejected, do: GenServer.cast(__MODULE__, :rejected)

  @impl true
  def init(_), do: {:ok, %{open: %{}, queues: %{}, tasks: %{}, counts: @empty, shared: %{}}}

  @impl true
  def handle_call({:status, url}, _from, state) do
    shared = for {key, {^url, observation}} <- state.shared, into: %{}, do: {key, observation}
    {:reply, {state.counts, shared}, state}
  end

  def handle_call({:submit, context, hook, payload}, _from, state) do
    %{lifetime: lifetime, url: url} = context
    opened? = match?({^url, _}, state.open[lifetime])
    closing? = hook == "session-end"
    state = if closing? or not opened?, do: close(state, lifetime), else: state

    cond do
      closing? and not opened? ->
        {:reply, :ok, state}

      state.counts["pending"] + if(opened?, do: 1, else: 2) > @capacity ->
        {:reply, :ok, count(state, "dropped", "queue_full")}

      true ->
        state =
          if opened? do
            state
          else
            state
            |> put_in([:open, lifetime], {url, Process.monitor(context.owner)})
            |> enqueue(context, "session-start", %{})
          end

        {:reply, :ok, enqueue(state, context, hook, payload)}
    end
  end

  @impl true
  def handle_cast({:observed, url, operation, status}, state) do
    observation = %{"status" => status, "observedAt" => DateTime.to_iso8601(DateTime.utc_now())}
    {:noreply, put_in(state, [:shared, operation], {url, observation})}
  end

  def handle_cast({:closed, lifetime}, state), do: {:noreply, close(state, lifetime)}
  def handle_cast(:rejected, state), do: {:noreply, count(state, "dropped", "invalid_event")}

  defp close(state, lifetime) do
    case Map.pop(state.open, lifetime) do
      {nil, _} ->
        state

      {{_, ref}, open} ->
        Process.demonitor(ref, [:flush])
        %{state | open: open}
    end
  end

  defp enqueue(state, context, hook, payload) do
    key = {context.url, context.session}
    job = {context, hook, payload, DateTime.utc_now() |> DateTime.to_iso8601()}
    state = count(state, "pending")

    case Map.fetch(state.queues, key) do
      {:ok, queue} -> put_in(state, [:queues, key], :queue.in(job, queue))
      :error -> start_job(put_in(state, [:queues, key], :queue.new()), key, job)
    end
  end

  defp start_job(state, key, {context, _, _, _} = job) do
    remaining = context.deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      task = Task.Supervisor.async_nolink(__MODULE__.Supervisor, fn -> deliver(job) end)
      timer = Process.send_after(self(), {:timeout, task.ref}, remaining)
      put_in(state, [:tasks, task.ref], {key, task.pid, timer})
    else
      complete(state, key, {:dropped, "expired"})
    end
  end

  @impl true
  def handle_info({ref, outcome}, %{tasks: tasks} = state) when is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, settled(state, ref, outcome)}
  end

  def handle_info({:timeout, ref}, state) do
    case state.tasks[ref] do
      {_, pid, _} ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:noreply, settled(state, ref, {:failed, "timeout"})}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    if Map.has_key?(state.tasks, ref) do
      {:noreply, settled(state, ref, {:failed, "transport"})}
    else
      {:noreply,
       %{state | open: Map.reject(state.open, fn {_, {_, monitor}} -> monitor == ref end)}}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp settled(state, ref, outcome) do
    {{key, _, timer}, tasks} = Map.pop(state.tasks, ref)
    Process.cancel_timer(timer)
    complete(%{state | tasks: tasks}, key, outcome)
  end

  defp complete(state, key, {status, reason}) do
    state =
      state
      |> update_in([:counts, "pending"], &(&1 - 1))
      |> count(Atom.to_string(status), reason)

    case :queue.out(state.queues[key]) do
      {:empty, _} -> %{state | queues: Map.delete(state.queues, key)}
      {{:value, job}, queue} -> start_job(put_in(state, [:queues, key], queue), key, job)
    end
  end

  defp count(state, key, error \\ nil) do
    state = update_in(state, [:counts, key], &(&1 + 1))
    if error, do: put_in(state, [:counts, "last_error"], error), else: state
  end

  defp deliver({%{url: url} = context, hook, payload, timestamp}) do
    id = apply(Sigma.Session.Titles, :uuid, [])

    data = %{
      schema_version: "1.0",
      event_id: id,
      session_id: context.session,
      cwd: context.cwd,
      timestamp: timestamp,
      agent_id: "sigma",
      payload: payload
    }

    with %{generate_memories: true, base_url: ^url} <- Memory.settings(context.path),
         {:ok, body} when byte_size(body) <= 480_000 <- Sigma.Ai.JSON.encode(data),
         remaining when remaining > 0 <- context.deadline - System.monotonic_time(:millisecond),
         {:ok, %{status: 202, body: %{"ok" => true, "event_id" => ^id, "status" => status}}}
         when status in ["accepted", "duplicate"] <-
           HTTP.request(
             method: :post,
             url: url <> "/capture/v1/hooks/sigma/" <> hook,
             headers: [{"content-type", "application/json"}],
             body: body,
             receive_timeout: remaining,
             http2_unprocessed_retry: false
           ) do
      if status == "accepted", do: {:accepted, nil}, else: {:duplicate, nil}
    else
      %{generate_memories: _} -> {:dropped, "settings_changed"}
      {:ok, %{status: code}} -> {:failed, "unconfirmed_http_#{code}"}
      {:ok, _} -> {:dropped, "payload_too_large"}
      n when is_integer(n) -> {:dropped, "expired"}
      _ -> {:failed, "transport"}
    end
  rescue
    _ -> {:failed, "transport"}
  catch
    :exit, _ -> {:failed, "transport"}
  end
end
