defmodule Sigma.Web.SessionPromptQueue do
  @moduledoc "Live follow-ups, separate from the React composer and its unsent draft."
  use Sigma.Web, :live_component

  alias Sigma.Agent.PublicRuntime
  alias Sigma.Protocol.Envelope
  alias Sigma.Web.ProtocolContext

  @impl true
  def mount(socket), do: {:ok, assign(socket, page: nil, edit: nil, error: nil)}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if socket.assigns.page && socket.assigns.page["revision"] == assigns.revision do
      {:ok, socket}
    else
      # Notifications only invalidate. A newer mutation may already have
      # committed while this LiveView was rendering the previous page.
      {:ok, reload(socket)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} aria-label="Follow-up queue" class="mx-4 mb-1 max-h-[28dvh] shrink-0 overflow-y-auto rounded-xl border border-outline-variant bg-surface-container-low px-3 text-xs md:mx-6">
      <p :if={@error} role="alert" class="py-2 text-error">{@error}</p>
      <.dm_btn :if={!@page} size="xs" type="button" phx-click="reload" phx-target={@myself}>Reload queue</.dm_btn>
      <%= if @page do %>
        <div class="sticky top-0 z-10 flex flex-wrap items-center justify-between gap-1 bg-surface-container-low py-2">
          <div>
            <span role="status" class="font-semibold">
              {if @page["paused"], do: "Queue paused", else: "Queued"} · {@page["total"]}
            </span>
            <p :if={!@page["paused"] && @active_turn_id} class="text-on-surface-variant">
              Stop alone runs the next message.
            </p>
          </div>
          <.dm_btn
            :if={@page["paused"]}
            id="resume-queue"
            type="button"
            size="xs"
            variant="primary"
            phx-target={@myself}
            phx-click="resume"
            phx-value-revision={@page["revision"]}
            disabled={not @can_resume}
          >Resume queue</.dm_btn>
          <.dm_btn
            :if={!@page["paused"] && @active_turn_id}
            id="stop-and-pause-queue"
            type="button"
            size="xs"
            variant="outline"
            phx-target={@myself}
            phx-click="stop_and_pause"
            phx-value-turn={@active_turn_id}
            title="Stop this turn and hold all follow-ups."
          >Stop &amp; pause queue</.dm_btn>
        </div>
        <ol class="divide-y divide-outline-variant">
          <li :for={{item, index} <- Enum.with_index(@page["items"], @page["offset"])} id={"queued-#{item["messageId"]}"} class="flex min-w-0 items-start gap-2 py-1">
            <span class="pt-1.5 tabular-nums text-on-surface-variant">{index + 1}.</span>
            <%= if @edit && @edit.id == item["messageId"] do %>
              <form id="queue-edit-form" class="min-w-0 flex-1" phx-submit="save" phx-target={@myself}>
                <input type="hidden" name="revision" value={@edit.revision} />
                <input type="hidden" name="message" value={@edit.id} />
                <p :if={@edit.conflict} class="mb-1 whitespace-pre-wrap [overflow-wrap:anywhere]">Currently queued · {item["text"]}</p>
                <.dm_textarea id="queue-edit-text" name="text" value={@edit.text} rows={2} required aria-label="Edit queued message" />
                <div class="mt-1 flex justify-end gap-1">
                  <.dm_btn type="button" size="xs" variant="ghost" phx-click="cancel_edit" phx-target={@myself}>Cancel</.dm_btn>
                  <.dm_btn type="submit" size="xs" variant="primary">{if @edit.conflict, do: "Save my version", else: "Save"}</.dm_btn>
                </div>
              </form>
            <% else %>
              <div class="min-w-0 flex-1 pt-1.5">
                <span class="whitespace-pre-wrap [overflow-wrap:anywhere]">{item["text"]}{if item["truncated"], do: "…"}</span>
                <span :if={item["imageCount"] > 0} class="text-on-surface-variant"> · {item["imageCount"]} {if item["imageCount"] == 1, do: "image", else: "images"}</span>
                <span :if={item["managed"]} class="text-on-surface-variant"> · Managed by Skills</span>
              </div>
              <div :if={!item["managed"]} class="flex shrink-0 items-center">
                <.dm_btn
                  :for={{action, label, icon} <- actions(item, index, @page["total"])}
                  id={"queue-#{action}-#{item["messageId"]}"}
                  type="button"
                  size="xs"
                  variant="ghost"
                  shape="square"
                  aria-label={"#{label} queued message #{index + 1}"}
                  title={label}
                  phx-click={if action == "remove", do: "queue.remove", else: action}
                  phx-target={if action != "remove", do: @myself}
                  phx-value-message={item["messageId"]}
                  phx-value-revision={@page["revision"]}
                >
                  <.dm_icon name={icon} class="h-4 w-4" />
                </.dm_btn>
              </div>
            <% end %>
          </li>
        </ol>
        <div :if={@page["offset"] > 0 || @page["nextOffset"]} class="flex items-center justify-end gap-2 py-1">
          <.dm_btn :if={@page["offset"] > 0} type="button" variant="ghost" size="xs" phx-target={@myself} phx-click="previous">Previous</.dm_btn>
          <.dm_btn :if={@page["nextOffset"]} type="button" variant="ghost" size="xs" phx-target={@myself} phx-click="next">Next</.dm_btn>
        </div>
      <% end %>
    </section>
    """
  end

  defp actions(item, index, total) do
    Enum.reject(
      [
        if(index > 0, do: {"up", "Move up", "ui:arrow-up"}),
        if(index + 1 < total, do: {"down", "Move down", "ui:arrow-down"}),
        if(item["editable"], do: {"edit", "Edit", "ui:edit"}),
        {"remove", "Remove", "ui:close"}
      ],
      &is_nil/1
    )
  end

  @impl true
  def handle_event("reload", _, socket), do: {:noreply, reload(socket)}

  def handle_event(action, _, %{assigns: %{page: page}} = socket)
      when action in ["previous", "next"] and is_map(page) do
    offset = if action == "previous", do: page["previousOffset"], else: page["nextOffset"]
    {:noreply, reload(socket, offset || 0, page["revision"])}
  end

  def handle_event("edit", %{"message" => id, "revision" => revision}, socket) do
    page = socket.assigns.page

    with %{"revision" => ^revision} <- page,
         %{"editable" => true} = item <- Enum.find(page["items"], &(&1["messageId"] == id)) do
      edit = %{id: id, revision: revision, text: item["text"], conflict: false}
      {:noreply, assign(socket, edit: edit, error: nil)}
    else
      _ -> {:noreply, reload(socket)}
    end
  end

  def handle_event("cancel_edit", _, socket),
    do: {:noreply, assign(socket, edit: nil, error: nil)}

  def handle_event("stop_and_pause", %{"turn" => turn}, socket),
    do: change(socket, "turn.cancel_and_pause_queue", %{"expectedTurnId" => turn})

  def handle_event("resume", %{"revision" => revision}, %{assigns: %{can_resume: true}} = socket),
    do: change(socket, "prompt_queue.resume", %{"expectedRevision" => revision})

  def handle_event(action, %{"message" => id, "revision" => revision} = params, socket)
      when action in ["up", "down", "save"] do
    target = %{"messageId" => id, "expectedRevision" => revision}

    case action do
      "save" -> change(socket, "prompt_queue.edit", Map.put(target, "text", params["text"]))
      direction -> change(socket, "prompt_queue.move", Map.put(target, "direction", direction))
    end
  end

  def handle_event(_, _, socket), do: {:noreply, reload(socket)}

  def remove(socket, id, revision) do
    execute(socket, "prompt_queue.remove", %{"messageId" => id, "expectedRevision" => revision})
  end

  defp change(socket, type, payload) do
    case execute(socket, type, payload) do
      {:ok, status} ->
        offset = socket.assigns.page["offset"]
        {:noreply, socket |> assign(:edit, nil) |> reload(offset, status["revision"])}

      {:error, message} ->
        socket = reload(socket)

        # Keep the submitted draft and show the new text for comparison.
        # Only a second, explicit save can replace that revision.
        socket =
          if type == "prompt_queue.edit" and is_map(socket.assigns.page) do
            revision = socket.assigns.page["revision"]

            edit = %{
              id: payload["messageId"],
              revision: revision,
              text: payload["text"],
              conflict: revision != payload["expectedRevision"]
            }

            assign(socket, :edit, edit)
          else
            socket
          end

        {:noreply, assign(socket, :error, message)}
    end
  end

  defp reload(%{assigns: %{page: %{"offset" => offset}, revision: revision}} = socket)
       when offset > 0 and is_binary(revision),
       do: reload(socket, offset, revision)

  defp reload(socket), do: reload(socket, 0, nil)

  defp reload(socket, offset, revision) do
    payload = if revision, do: %{"offset" => offset, "expectedRevision" => revision}, else: %{}

    case execute(socket, "prompt_queue.list", payload) do
      {:ok, %{"items" => [], "previousOffset" => previous}} when offset > 0 ->
        reload(socket, previous, revision)

      {:ok, page} ->
        assign(socket, page: page, error: nil)

      {:error, _} when not is_nil(revision) ->
        reload(socket, 0, nil)

      {:error, message} ->
        assign(socket, page: nil, error: message)
    end
  end

  defp execute(%{assigns: assigns}, type, payload) do
    payload = Map.put(payload, "requiredCapabilities", ["prompt_queue.v1"])
    context = %{repo_path: assigns.workdir, sessions_dir: assigns.sessions_dir}

    with {:ok, command} <- Envelope.command(type, assigns.session_id, payload),
         {:ok, command} <- ProtocolContext.prepare(command, assigns.workdir),
         {:ok, event} <- PublicRuntime.execute(command, context) do
      {:ok, event.payload}
    else
      {:error, %{error: error}} -> {:error, error.message}
      {:error, _} -> {:error, "The queue is unavailable."}
    end
  end
end
