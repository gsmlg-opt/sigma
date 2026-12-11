defmodule Sigma.Web.RemoteSkillSourcesComponent do
  use Sigma.Web, :live_component

  alias Sigma.Session.{ConfigManager, Providers}

  @impl true
  def mount(socket), do: {:ok, assign(socket, form: nil, error: nil)}

  @impl true
  def update(assigns, socket) do
    config = ConfigManager.get_config()

    {:ok,
     assign(socket, assigns)
     |> assign(
       providers: config["providers"],
       credentials: config["credentials"]
     )
     |> validate_connection()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <header class="mb-6 flex flex-wrap items-center justify-between gap-3">
        <div class="flex flex-wrap items-center gap-3">
          <h2 class="text-2xl font-bold font-display">Skills</h2>
          <.dm_badge variant="ghost" size="sm">{if @configuration.mode == "local", do: "Local", else: "Remote"}</.dm_badge>
        </div>
        <div class="flex flex-wrap gap-2">
          <.dm_btn id="refresh-skills" type="button" variant="ghost" phx-click="refresh_skills" disabled={@refreshing}>
            {if @refreshing, do: "Refreshing…", else: "Refresh"}
          </.dm_btn>
          <.dm_btn id="configure-skills" type="button" variant="outline" phx-click="configure_skills" phx-target={@myself}>
            Configure
          </.dm_btn>
        </div>
      </header>

      <.dm_modal :if={@form} id="skill-source-modal" phx-hook="ModalHook" hide_close={true}>
        <:title>Configure skill source</:title>
        <:body>
          <form id="skill-source-form" phx-change="change_skill_source" phx-submit="save_skill_source" phx-target={@myself} class="space-y-4">
            <.dm_select name="source[mode]" value={@form["mode"]} label="Skill source" options={[{"local", "Local"}, {"remote", "Remote"}]} />
            <p :if={@form["mode"] == "local"} class="text-sm text-on-surface-variant">
              <code>~/.agents/skills</code>
            </p>
            <div :if={@form["mode"] == "remote"} class="space-y-4">
              <.dm_select
                :if={length(@configuration.sources) > 1}
                name="source[id]"
                value={@form["id"]}
                label="Saved remote source"
                options={Enum.map(@configuration.sources, &{&1.source_id, &1.name})}
              />
              <input :if={length(@configuration.sources) <= 1} type="hidden" name="source[id]" value={@form["id"]} />
              <.dm_select
                name="source[provider_id]"
                value={@form["provider_id"]}
                label="Backplane provider"
                options={provider_options(@providers, @form, @configuration.sources)}
              />
              <%= case @service do %>
                <% {:ok, nil} -> %>
                  <% source = saved_source(@configuration.sources, @form["id"]) %>
                  <p class="break-all text-sm text-on-surface-variant">{source.base_url}</p>
                <% {:ok, service} -> %>
                  <div class="space-y-1 text-sm text-on-surface-variant">
                    <p class="break-all">{service.origin}</p>
                    <p>Credential: {get_in(@credentials, [service.credential_id, "name"]) || "None"}</p>
                  </div>
                <% {:error, reason} -> %>
                  <p class="text-sm text-error" role="status">{provider_error(reason)}</p>
                  <.dm_link href={~p"/settings/providers"} target="_blank" rel="noopener" class="text-sm underline">
                    Open provider settings in a new tab
                  </.dm_link>
              <% end %>
            </div>
            <p :if={@error} class="text-sm text-error" role="alert">{@error}</p>
            <div class="flex flex-wrap gap-2">
              <.dm_btn native_submit variant="primary" disabled={@form["mode"] == "remote" and match?({:error, _}, @service)}>Save</.dm_btn>
              <.dm_btn id="cancel-skill-source" type="button" variant="ghost" phx-click="cancel_skill_source" phx-target={@myself}>Cancel</.dm_btn>
            </div>
          </form>
        </:body>
      </.dm_modal>
    </div>
    """
  end

  @impl true
  def handle_event("configure_skills", _, socket) do
    configuration = socket.assigns.configuration
    source = configuration.source || List.first(configuration.sources)
    {:noreply, update_form(socket, source_form(configuration.mode, source))}
  end

  def handle_event(
        "change_skill_source",
        %{"source" => attrs, "_target" => ["source", "id"]},
        socket
      ) do
    source = saved_source(socket.assigns.configuration.sources, attrs["id"])
    {:noreply, update_form(socket, source_form("remote", source))}
  end

  def handle_event("change_skill_source", %{"source" => attrs}, socket) do
    {:noreply, update_form(socket, merged_form(socket, attrs))}
  end

  def handle_event("save_skill_source", %{"source" => attrs}, socket) do
    form = merged_form(socket, attrs)

    case ConfigManager.configure_skill_source(form["mode"], form["id"], form["provider_id"]) do
      :ok ->
        {:noreply, assign(socket, form: nil, error: nil)}

      {:error, reason} ->
        {:noreply, socket |> update_form(form) |> assign(:error, provider_error(reason))}
    end
  end

  def handle_event("cancel_skill_source", _, socket),
    do: {:noreply, assign(socket, form: nil, error: nil)}

  defp update_form(socket, form) do
    socket
    |> assign(form: form, error: nil)
    |> validate_connection()
  end

  defp validate_connection(socket) do
    assign(socket, :service, service(socket.assigns.form, socket.assigns.configuration.sources))
  end

  defp source_form(mode, nil), do: %{"mode" => mode, "id" => "backplane", "provider_id" => ""}

  defp source_form(mode, source),
    do: %{"mode" => mode, "id" => source.source_id, "provider_id" => source.provider_id}

  defp merged_form(socket, attrs) do
    Map.merge(socket.assigns.form, Map.take(attrs, ["mode", "id", "provider_id"]))
  end

  defp service(%{"mode" => "remote", "provider_id" => id}, _) when id != "",
    do: Providers.resolve_service(id, :skills)

  defp service(%{"mode" => "remote", "id" => id}, sources) do
    if match?(%{provider_id: "", base_url: url} when url != "", saved_source(sources, id)),
      do: {:ok, nil},
      else: {:error, :provider_required}
  end

  defp service(_form, _sources), do: {:ok, nil}

  defp provider_options(providers, form, sources) do
    backplane =
      providers
      |> Enum.filter(fn {_, provider} -> provider["kind"] == "backplane" end)
      |> Enum.map(fn {id, provider} -> {id, provider["name"] || id} end)
      |> Enum.sort_by(&elem(&1, 1))

    blank =
      if match?(%{provider_id: ""}, saved_source(sources, form["id"])),
        do: "Use saved connection",
        else: "Select a Backplane provider"

    [{"", blank} | backplane]
  end

  defp saved_source(sources, id), do: Enum.find(sources, &(&1.source_id == id))

  defp provider_error(:provider_required), do: "Choose a Backplane provider."

  defp provider_error(:credential_unavailable),
    do: "Select a credential for this provider in Settings."

  defp provider_error(:invalid_service_origin),
    do: "Set a valid Backplane service origin for this provider in Settings."

  defp provider_error(_reason), do: "The Backplane provider is unavailable."
end
