defmodule Sigma.Web.ModelsSettingsComponent do
  use Sigma.Web, :live_component
  alias Sigma.Agent.Backplane.NativeTools
  alias Sigma.Ai.{ProviderEndpoint, ReasoningEffort}
  alias Sigma.Ai.Providers.{Anthropic, OpenAIResponses}
  alias Sigma.Session.{ConfigManager, Models}

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       provider_id: "",
       query: "",
       candidates: nil,
       selected: MapSet.new(),
       discovery: :idle,
       discovery_request: nil,
       checking: nil,
       review: nil,
       notice: nil,
       error: nil,
       editing: nil,
       removing: nil,
       manual: %{}
     )}
  end

  @impl true
  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> refresh()}

  defp refresh(socket) do
    config = ConfigManager.get_config()

    assign(socket,
      providers: config["providers"] || %{},
      rows: Models.list(config),
      default_pair: {config["active_provider_id"], config["default_model_id"]}
    )
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :visible_candidates,
        filter_candidates(assigns.candidates || [], assigns.query)
      )

    ~H"""
    <section id={@id} class="space-y-6">
      <div><h2 class="text-2xl font-bold">Models</h2><p class="text-sm text-on-surface-variant mt-1">Only configured models can be selected for sessions. Context budget is separate from a model's context window.</p></div>
      <p :if={@error} role="alert" class="text-error">{@error}</p>
      <form id="models-provider-filter" phx-change="select_provider" phx-target={@myself}>
        <.dm_select id="models-provider" name="provider_id" value={@provider_id} label="Provider" options={[{"", "All providers"} | provider_options(@providers)]} />
      </form>
      <p :if={@rows == []} class="text-on-surface-variant">No configured models. Select a provider to add models.</p>
      <div id="configured-models" class="grid gap-4 lg:grid-cols-2">
        <.dm_card :for={row <- @rows} :if={@provider_id == "" or row.provider_id == @provider_id} variant="bordered" class="bg-surface-container-low min-w-0">
          <:title><span class="break-all">{row.name}</span></:title>
          <p class="text-sm break-all">{row.provider_name} / <code>{row.model_id}</code></p>
          <p class="text-sm text-on-surface-variant mt-2">Context budget: {row.default_context_limit || "Session fallback"}</p>
          <p :if={row.metadata["contextWindow"]} class="text-sm text-on-surface-variant">Context window: {row.metadata["contextWindow"]}</p>
          <.coding_tools provider={@providers[row.provider_id]} model={row.metadata} />
          <p :if={!Models.available_provider?(@providers[row.provider_id])} class="text-on-surface-variant text-sm">Unavailable for sessions</p>
          <p :if={Models.available_provider?(@providers[row.provider_id]) and @default_pair == {row.provider_id, row.model_id}} class="text-success text-sm">Global default</p>
          <p :if={@notice && @notice.id == {row.provider_id, row.model_id}} role="status" class="mt-2 text-sm text-on-surface-variant break-words">{@notice.text}</p>
          <div class="mt-4 flex flex-wrap gap-2">
            <.dm_btn :if={Models.available_provider?(@providers[row.provider_id])} id={row_id("default", row)} phx-click="default_model" phx-value-provider={row.provider_id} phx-value-model={row.model_id} phx-target={@myself} variant="outline" size="sm">Set global default</.dm_btn>
            <.dm_btn :if={Models.available_provider?(@providers[row.provider_id])} id={row_id("refresh", row)} phx-click="refresh_model" phx-value-provider={row.provider_id} phx-value-model={row.model_id} phx-target={@myself} variant="outline" size="sm" disabled={@discovery == :loading}>
              {if @checking == row and @discovery == :loading, do: "Checking…", else: "Refresh capabilities"}
            </.dm_btn>
            <div class="flex gap-2">
              <.dm_btn id={row_id("edit", row)} phx-click="edit_model" phx-value-provider={row.provider_id} phx-value-model={row.model_id} phx-target={@myself} variant="outline" size="sm">Edit</.dm_btn>
              <.dm_btn id={row_id("remove", row)} phx-click="confirm_remove_model" phx-value-provider={row.provider_id} phx-value-model={row.model_id} phx-target={@myself} variant="error" size="sm">Remove</.dm_btn>
            </div>
          </div>
        </.dm_card>
      </div>
      <div :if={Models.available_provider?(@providers[@provider_id])} class="space-y-5 rounded-xl border border-outline-variant p-4">
        <h3 class="text-lg font-bold">Add models</h3>
        <form id="model-manual-form" phx-submit="add_manual_model" phx-target={@myself} class="grid gap-3 md:grid-cols-3">
          <.dm_input name="model[id]" value={@manual["id"] || ""} label="Model ID" required />
          <.dm_input name="model[name]" value={@manual["name"] || ""} label="Display name" />
          <.dm_input name="model[defaultContextLimit]" value={@manual["defaultContextLimit"] || ""} label="Default context budget" type="number" min="1" placeholder="Session fallback" />
          <.dm_btn id="model-manual-add" native_submit variant="primary">Add model</.dm_btn>
        </form>
        <.dm_btn id="models-discover" phx-click="discover_models" phx-target={@myself} variant="outline" disabled={@discovery == :loading}>Discover candidates</.dm_btn>
        <p :if={@discovery == :loading and is_nil(@checking)} role="status">Loading model candidates…</p>
        <div :if={is_list(@candidates)} class="space-y-3">
          <form id="model-candidate-search" phx-change="search_candidates" phx-target={@myself}>
            <.dm_input name="query" value={@query} label="Search candidates" />
          </form>
          <p :if={@candidates == []}>No models discovered. You can add a model manually.</p>
          <p :if={@candidates != [] and @visible_candidates == []}>No candidates match your search.</p>
          <div :if={@candidates != []} class="flex flex-wrap gap-2">
            <.dm_btn id="models-select-all-new" type="button" phx-click="select_all_candidates" phx-target={@myself} variant="outline" size="sm">Select all new</.dm_btn>
            <.dm_btn id="models-clear-selection" type="button" phx-click="clear_candidate_selection" phx-target={@myself} variant="ghost" size="sm" disabled={MapSet.size(@selected) == 0}>Clear selection</.dm_btn>
          </div>
          <div :for={candidate <- @visible_candidates} class="flex flex-wrap items-center gap-3 rounded-lg border border-outline-variant p-3">
            <.dm_checkbox id={candidate_id(candidate["id"])} name="candidate" value={candidate["id"]} checked={MapSet.member?(@selected, candidate["id"])} disabled={configured?(@rows, @provider_id, candidate["id"])} phx-click="toggle_candidate" phx-value-id={candidate["id"]} phx-target={@myself} label={candidate["name"] || candidate["id"]} />
            <code class="text-xs break-all">{candidate["id"]}</code>
            <span :if={configured?(@rows, @provider_id, candidate["id"])} class="text-sm text-on-surface-variant">Already configured</span>
            <.dm_btn :if={configured?(@rows, @provider_id, candidate["id"])} phx-click="review_candidate" phx-value-id={candidate["id"]} phx-target={@myself} variant="outline" size="sm" disabled={@discovery == :loading}>Review capabilities</.dm_btn>
          </div>
          <.dm_btn id="models-add-selected" phx-click="add_selected_models" phx-target={@myself} variant="primary" disabled={@discovery == :loading or MapSet.size(@selected) == 0}>Add selected ({MapSet.size(@selected)})</.dm_btn>
        </div>
      </div>
      <.dm_modal :if={@review} id="model-capabilities-modal" phx-hook="ModalHook" hide_close={true} size="lg"
        phx-window-keydown="cancel_refresh" phx-key="Escape" phx-target={@myself}>
        <:title>Review capabilities</:title>
        <:body>
          <div class="space-y-4 text-sm">
            <p class="break-all">{@review.row.provider_name} / <code>{@review.row.model_id}</code></p>
            <p class="text-on-surface-variant">Your display name, context budget and tool format override will be kept. Running turns are unchanged.</p>
            <dl id="model-capability-changes" class="divide-y divide-outline-variant">
              <div :for={{key, value} <- @review.changes} class="py-2">
                <dt class="font-medium">{field_label(key)}</dt>
                <dd class="flex flex-wrap items-center gap-2 break-all">
                  <span class="text-on-surface-variant">{previous_value(@review.row.metadata[key], value)}</span>
                  <span aria-hidden="true">→</span>
                  <span class="sr-only">changes to</span>
                  <span>{display_value(value)}</span>
                </dd>
              </div>
            </dl>
            <.coding_tools provider={@providers[@review.row.provider_id]} model={Map.merge(@review.row.metadata, @review.changes)} />
          </div>
        </:body>
        <:footer>
          <.dm_btn id="model-cancel-refresh" phx-click="cancel_refresh" phx-target={@myself} variant="ghost">Cancel</.dm_btn>
          <.dm_btn id="model-apply-refresh" phx-click="apply_refresh" phx-target={@myself} variant="primary">Apply changes</.dm_btn>
        </:footer>
      </.dm_modal>
      <.dm_modal :if={@editing} id="model-edit-modal" phx-hook="ModalHook" hide_close={true}
        phx-window-keydown="cancel_model_edit" phx-key="Escape" phx-target={@myself}>
        <:title>Edit model</:title>
        <:body>
          <p :if={@error} class="text-error" role="alert">{@error}</p>
          <form id="model-edit-form" phx-submit="save_model" phx-target={@myself} class="space-y-4">
            <p class="text-sm break-all">{@editing.provider_id} / {@editing.model_id}</p>
            <.dm_input name="model[name]" value={@editing.name} label="Display name" />
            <.dm_input name="model[defaultContextLimit]" value={@editing.default_context_limit || ""} label="Default context budget" type="number" min="1" placeholder="Session fallback" />
            <.dm_select
              :if={responses?(@providers[@editing.provider_id])}
              id="model-custom-tool-format"
              name="model[customToolFormat]"
              value={@editing.metadata["customToolFormat"] || ""}
              label="Custom tool format"
              options={[{"", "Automatic"}, {"none", "JSON functions only"}, {"text", "Text"}, {"grammar", "Grammar (Lark)"}]}
              helper="Automatic uses the catalog or endpoint default. Choose Text or Grammar only if the connection supports it."
            />
            <div class="flex gap-2"><.dm_btn native_submit variant="primary">Save model</.dm_btn><.dm_btn id="model-cancel-edit" phx-click="cancel_model_edit" phx-target={@myself} variant="ghost">Cancel</.dm_btn></div>
          </form>
        </:body>
      </.dm_modal>
      <.dm_modal :if={@removing} id="model-remove-modal" phx-hook="ModalHook" hide_close={true}>
        <:title>Remove model</:title>
        <:body><p>Remove {@removing.name}? Removing the global default also clears the default selection.</p></:body>
        <:footer><.dm_btn id="model-confirm-remove" phx-click="remove_model" phx-target={@myself} variant="error">Remove model</.dm_btn><.dm_btn id="model-cancel-remove" phx-click="cancel_model_remove" phx-target={@myself} variant="ghost">Cancel</.dm_btn></:footer>
      </.dm_modal>
    </section>
    """
  end

  defp coding_tools(%{provider: %{"api_type" => api} = config, model: model} = assigns)
       when api in ["openai", "openai-responses", "anthropic"] do
    provider = if api == "anthropic", do: Anthropic, else: OpenAIResponses
    options = [base_url: ProviderEndpoint.invocation_base(config)]

    assigns =
      assign(assigns,
        tools: NativeTools.coding_tools(provider, model, options),
        levels: ReasoningEffort.levels(provider, model)
      )

    ~H"""
    <div class="mt-3 flex-1 space-y-1 border-t border-outline-variant pt-3 text-sm" data-coding-tools>
      <div class="flex flex-wrap items-center gap-2">
        <span class="font-medium">Coding tools</span>
        <.dm_badge size="sm" variant="secondary">{format_label(@tools.format)}</.dm_badge>
        <span class="text-xs text-on-surface-variant">{source_label(@tools.source)}</span>
      </div>
      <p class="flex flex-wrap items-baseline gap-1">
        <span class="text-on-surface-variant">Direct</span>
        <code :for={name <- @tools.direct} class="text-xs">{name}</code>
      </p>
      <p :if={@tools.nested != []} class="flex flex-wrap items-baseline gap-1">
        <span class="text-on-surface-variant">Via exec</span>
        <code :for={name <- @tools.nested} class="text-xs">{name}</code>
      </p>
      <p :if={@tools.source == :fallback} class="text-xs text-on-surface-variant">
        No custom format declared. Edit the model to enable a supported format.
      </p>
      <p :if={@levels != []} class="text-xs text-on-surface-variant break-words">Reasoning · {Enum.join(@levels, " / ")}</p>
      <p :if={@model["toolMode"] || @model["applyPatchToolType"]} class="text-xs text-on-surface-variant break-words">
        Catalog · {catalog_summary(@model["toolMode"], @model["applyPatchToolType"], "patch")}
      </p>
      <p :if={@model["multiAgentVersion"] || @model["multiAgentReasoningEffort"]} class="text-xs text-on-surface-variant break-words">
        Multi-agent (catalog) · {catalog_summary(@model["multiAgentVersion"], @model["multiAgentReasoningEffort"], "effort")}
      </p>
    </div>
    """
  end

  defp coding_tools(assigns), do: ~H""

  defp catalog_summary(first, second, label) do
    detail = if is_binary(second), do: "#{second} #{label}"
    Enum.join(Enum.filter([first, detail], &is_binary/1), " / ")
  end

  defp format_label(:none), do: "JSON functions only"
  defp format_label(:grammar), do: "Grammar"
  defp format_label(:text), do: "Text"
  defp format_label(:native), do: "Anthropic"

  defp source_label(:openai), do: "OpenAI default"
  defp source_label(:fallback), do: "Endpoint default"
  defp source_label(:override), do: "Local override"
  defp source_label(:catalog), do: "Catalog"
  defp source_label(:provider), do: "Provider adapter"

  defp field_label("contextWindow"), do: "Context window"
  defp field_label("maxTokens"), do: "Maximum output tokens"
  defp field_label("input"), do: "Input types"
  defp field_label("reasoning"), do: "Reasoning"
  defp field_label("reasoningEfforts"), do: "Reasoning levels"
  defp field_label("default_reasoning_level"), do: "Default reasoning level"
  defp field_label("toolMode"), do: "Tool mode"
  defp field_label("applyPatchToolType"), do: "Patch type"
  defp field_label("multiAgentVersion"), do: "Multi-agent version"
  defp field_label("multiAgentReasoningEffort"), do: "Multi-agent effort"
  defp field_label("catalogCustomToolFormat"), do: "Catalog tool format"

  defp previous_value(%{"endpointSha256" => old} = declaration, %{"endpointSha256" => new})
       when old != new,
       do: display_value(declaration) <> " (previous endpoint)"

  defp previous_value(value, _), do: display_value(value)

  defp display_value(nil), do: "Not declared"
  defp display_value([]), do: "None"
  defp display_value(%{"format" => format}), do: display_value(format)

  defp display_value(values) when is_list(values),
    do: Enum.map_join(values, ", ", &display_value/1)

  defp display_value(value) when is_binary(value), do: value
  defp display_value(value), do: inspect(value)

  defp responses?(provider), do: provider["api_type"] in ["openai", "openai-responses"]

  @impl true
  def handle_event("select_provider", %{"provider_id" => id}, socket) do
    {:noreply,
     socket
     |> cancel_async(:model_discovery)
     |> assign(
       provider_id: id,
       candidates: nil,
       selected: MapSet.new(),
       query: "",
       discovery: :idle,
       discovery_request: nil,
       checking: nil,
       review: nil,
       notice: nil,
       error: nil
     )
     |> refresh()}
  end

  def handle_event("add_manual_model", %{"model" => attrs}, socket) do
    with {:ok, attrs} <- model_attrs(attrs),
         {:ok, _} <- Models.add(socket.assigns.provider_id, [attrs]) do
      {:noreply, socket |> assign(manual: %{}, error: nil) |> refresh()}
    else
      _ ->
        {:noreply,
         assign(socket,
           manual: attrs,
           error:
             "Enter a model ID and a positive integer context budget, or leave the budget blank."
         )}
    end
  end

  def handle_event("edit_model", params, socket),
    do: {:noreply, assign(socket, editing: find_row(socket, params), notice: nil, error: nil)}

  def handle_event("cancel_model_edit", _, socket),
    do: {:noreply, assign(socket, editing: nil, error: nil)}

  def handle_event("confirm_remove_model", params, socket),
    do: {:noreply, assign(socket, :removing, find_row(socket, params))}

  def handle_event("cancel_model_remove", _, socket),
    do: {:noreply, assign(socket, :removing, nil)}

  def handle_event("save_model", %{"model" => attrs}, %{assigns: %{editing: row}} = socket)
      when not is_nil(row) do
    with {:ok, edits} <- model_attrs(Map.put(attrs, "id", row.model_id)),
         {:ok, edits} <- format_override(edits, attrs, socket.assigns.providers[row.provider_id]),
         {:ok, _} <- Models.update(row.provider_id, row.model_id, Map.delete(edits, "id")) do
      {:noreply, socket |> assign(editing: nil, error: nil) |> refresh()}
    else
      {:error, :invalid_format} ->
        {:noreply, assign(socket, :error, "Choose a supported custom tool format.")}

      _ ->
        {:noreply,
         assign(
           socket,
           :error,
           "Enter a positive integer context budget, or leave the budget blank."
         )}
    end
  end

  def handle_event("remove_model", _, %{assigns: %{removing: row}} = socket)
      when not is_nil(row) do
    {:noreply,
     apply_result(socket, Models.remove(row.provider_id, row.model_id)) |> assign(:removing, nil)}
  end

  def handle_event("default_model", %{"provider" => pid, "model" => mid}, socket),
    do: {:noreply, apply_result(socket, Models.set_default(pid, mid))}

  def handle_event("discover_models", _, socket),
    do: discover(socket, socket.assigns.provider_id, nil)

  def handle_event("refresh_model", params, socket) do
    case find_row(socket, params) do
      nil -> {:noreply, stale_preview(socket)}
      row -> discover(socket, row.provider_id, row)
    end
  end

  def handle_event("review_candidate", %{"id" => id}, socket) do
    pid = socket.assigns.provider_id
    row = find_row(socket, %{"provider" => pid, "model" => id})

    if row && current_request?(socket, pid) do
      {:noreply, review(socket, row, socket.assigns.candidates || [])}
    else
      {:noreply, stale_preview(socket)}
    end
  end

  def handle_event("cancel_refresh", _, socket), do: {:noreply, assign(socket, review: nil)}

  def handle_event("apply_refresh", _, %{assigns: %{review: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("apply_refresh", _, socket) do
    %{row: row, candidate: candidate} = socket.assigns.review

    result =
      ConfigManager.transaction(fn ->
        if current_request?(socket, row.provider_id),
          do: Models.refresh_capabilities(row, candidate),
          else: {:error, :stale_connection}
      end)

    case result do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(review: nil, error: nil)
         |> notice(row, "Capabilities updated.")
         |> refresh()}

      {:error, _} ->
        {:noreply, stale_preview(socket)}
    end
  end

  def handle_event("search_candidates", %{"query" => query}, socket),
    do: {:noreply, assign(socket, :query, query)}

  def handle_event("select_all_candidates", _, socket),
    do:
      {:noreply,
       assign(socket, :selected, new_candidate_ids(socket, socket.assigns.candidates || []))}

  def handle_event("clear_candidate_selection", _, socket),
    do: {:noreply, assign(socket, :selected, MapSet.new())}

  def handle_event("toggle_candidate", %{"id" => id}, socket) do
    selected = socket.assigns.selected

    valid? =
      Enum.any?(socket.assigns.candidates || [], &(&1["id"] == id)) and
        not configured?(socket.assigns.rows, socket.assigns.provider_id, id)

    selected =
      if valid?,
        do:
          if(MapSet.member?(selected, id),
            do: MapSet.delete(selected, id),
            else: MapSet.put(selected, id)
          ),
        else: selected

    {:noreply, assign(socket, :selected, selected)}
  end

  def handle_event("add_selected_models", _, socket) do
    pid = socket.assigns.provider_id
    selected = socket.assigns.selected
    attrs = Enum.filter(socket.assigns.candidates || [], &MapSet.member?(selected, &1["id"]))

    result =
      ConfigManager.transaction(fn ->
        if current_request?(socket, pid),
          do: Models.add(pid, attrs),
          else: {:error, :stale_connection}
      end)

    case result do
      {:error, :stale_connection} ->
        {:noreply, stale_discovery(socket)}

      result ->
        {:noreply, apply_result(socket, result) |> assign(:selected, MapSet.new())}
    end
  end

  @impl true
  def handle_async(:model_discovery, {:ok, result}, socket) do
    checking = socket.assigns.checking
    pid = if checking, do: checking.provider_id, else: socket.assigns.provider_id
    socket = assign(socket, checking: nil)

    if current_request?(socket, pid) do
      case result do
        {:ok, candidates} when not is_nil(checking) ->
          socket =
            if is_list(socket.assigns.candidates) do
              selected =
                MapSet.intersection(
                  socket.assigns.selected,
                  new_candidate_ids(socket, candidates)
                )

              assign(socket, candidates: candidates, selected: selected)
            else
              socket
            end

          {:noreply, socket |> assign(discovery: :ready) |> review(checking, candidates)}

        {:ok, candidates} ->
          socket = refresh(socket)

          selected =
            if socket.assigns.providers[socket.assigns.provider_id]["kind"] == "backplane",
              do: new_candidate_ids(socket, candidates),
              else: MapSet.new()

          {:noreply,
           assign(socket, discovery: :ready, candidates: candidates, selected: selected)}

        {:error, code} ->
          {:noreply, assign(socket, discovery: :error, error: discovery_error(code))}
      end
    else
      {:noreply, stale_discovery(socket)}
    end
  end

  def handle_async(:model_discovery, {:exit, _}, socket),
    do:
      {:noreply,
       assign(socket,
         discovery: :error,
         checking: nil,
         error: "Model discovery is unavailable. Try again or add a model manually."
       )}

  defp discover(socket, pid, checking) do
    config = ConfigManager.get_provider_config(pid)

    if Models.available_provider?(config) do
      opts = Application.get_env(:sigma_web, :model_discovery_options, [])
      request = {pid, connection_snapshot(config)}
      keep_selection = checking != nil and socket.assigns.discovery_request == request

      {:noreply,
       socket
       |> assign(
         discovery: :loading,
         candidates: if(keep_selection, do: socket.assigns.candidates),
         selected: if(keep_selection, do: socket.assigns.selected, else: MapSet.new()),
         error: nil,
         notice: nil,
         review: nil,
         checking: checking,
         discovery_request: request
       )
       |> start_async(:model_discovery, fn -> Sigma.Ai.ModelDiscovery.discover(config, opts) end)}
    else
      {:noreply, assign(socket, :error, "Provider connection is unavailable.")}
    end
  end

  defp notice(socket, row, text),
    do: assign(socket, notice: %{id: {row.provider_id, row.model_id}, text: text})

  defp review(socket, row, candidates) do
    case Enum.find(candidates, &(&1["id"] == row.model_id)) do
      nil ->
        notice(socket, row, "No exact catalog match. The saved model ID is unchanged.")

      candidate ->
        case Models.capability_changes(row.metadata, candidate) do
          changes when map_size(changes) == 0 ->
            notice(socket, row, "Capabilities are up to date.")

          changes ->
            assign(socket,
              review: %{row: row, candidate: candidate, changes: changes},
              notice: nil,
              error: nil
            )
        end
    end
  end

  defp stale_discovery(socket) do
    assign(socket,
      discovery: :idle,
      candidates: nil,
      selected: MapSet.new(),
      error: "Provider connection changed. Discover candidates again."
    )
  end

  defp stale_preview(socket) do
    socket
    |> assign(
      review: nil,
      notice: nil,
      candidates: nil,
      selected: MapSet.new(),
      error: "Model or provider connection changed. Refresh capabilities again."
    )
    |> refresh()
  end

  defp current_request?(socket, pid) do
    case socket.assigns.discovery_request do
      {^pid, snapshot} -> snapshot == connection_snapshot(ConfigManager.get_provider_config(pid))
      _ -> false
    end
  end

  defp connection_snapshot(nil), do: nil

  defp connection_snapshot(provider) do
    Map.take(provider, [
      "kind",
      "service_origin",
      "api_type",
      "base_url",
      "credential_id",
      "auth_type",
      "auth_header_name",
      "resolved_key"
    ])
  end

  defp format_override(edits, %{"customToolFormat" => format}, provider) do
    cond do
      not responses?(provider) -> {:ok, edits}
      format == "" -> {:ok, Map.put(edits, "customToolFormat", nil)}
      format in ~w(none text grammar) -> {:ok, Map.put(edits, "customToolFormat", format)}
      true -> {:error, :invalid_format}
    end
  end

  defp format_override(edits, _, _), do: {:ok, edits}

  defp model_attrs(attrs) do
    attrs = Map.take(attrs, ~w(id name defaultContextLimit))
    id = String.trim(attrs["id"] || "")
    budget = String.trim(to_string(attrs["defaultContextLimit"] || ""))

    case {id, Integer.parse(budget)} do
      {"", _} ->
        {:error, :invalid_id}

      {_, {n, ""}} when n > 0 ->
        {:ok, Map.merge(attrs, %{"id" => id, "defaultContextLimit" => n})}

      {_, _} when budget == "" ->
        {:ok, Map.merge(attrs, %{"id" => id, "defaultContextLimit" => nil})}

      _ ->
        {:error, :invalid_budget}
    end
  end

  defp find_row(_socket, %{"provider" => pid, "model" => mid}),
    do: Enum.find(Models.list(), &(&1.provider_id == pid and &1.model_id == mid))

  defp apply_result(socket, {:ok, _}), do: socket |> assign(:error, nil) |> refresh()

  defp apply_result(socket, _),
    do:
      socket
      |> assign(
        :error,
        "Model is unavailable or could not be saved. Refresh the page and try again."
      )
      |> refresh()

  defp configured?(rows, pid, mid),
    do: Enum.any?(rows, &(&1.provider_id == pid and &1.model_id == mid))

  defp new_candidate_ids(socket, candidates) do
    candidates
    |> Enum.reject(&configured?(socket.assigns.rows, socket.assigns.provider_id, &1["id"]))
    |> MapSet.new(& &1["id"])
  end

  defp provider_options(providers),
    do:
      providers |> Enum.map(fn {id, p} -> {id, p["name"] || id} end) |> Enum.sort_by(&elem(&1, 1))

  defp row_id(action, row),
    do:
      "model-#{action}-" <>
        Base.url_encode64(row.provider_id <> ":" <> row.model_id, padding: false)

  defp candidate_id(id), do: "candidate-" <> URI.encode(id, &URI.char_unreserved?/1)

  defp filter_candidates(candidates, query) do
    query = String.downcase(String.trim(query))

    Enum.filter(
      candidates,
      &String.contains?(String.downcase((&1["name"] || "") <> " " <> &1["id"]), query)
    )
  end

  defp discovery_error(code) when code in [:unauthorized, :authentication_failed, :forbidden],
    do: "Provider authentication failed. Check its credential."

  defp discovery_error(:unsupported),
    do: "Discovery is unavailable for this API. Add a model manually."

  defp discovery_error(_),
    do: "Model discovery is unavailable. Try again or add a model manually."
end
