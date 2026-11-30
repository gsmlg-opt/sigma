defmodule Sigma.Web.SettingsLive do
  use Sigma.Web, :live_view

  alias Sigma.Agent.ContextBuilder
  alias Sigma.Session.{ConfigEvents, ConfigManager, Providers, Skills}
  alias Sigma.Session.Skills.RemoteAdapter
  alias Sigma.Web.{SkillInventory, SkillSelection}
  alias Sigma.Web.SkillPreview
  alias Phoenix.LiveView.{AsyncResult, JS}

  @credential_ref_regex ~r/^\{\{credential:([^}]+)\}\}$/

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: ConfigEvents.subscribe()

    {:ok,
     socket
     |> assign(:active_tab, :settings)
     |> assign(:theme, ConfigManager.get_theme())
     |> assign(:settings_data, AsyncResult.loading())
     |> assign(:context_config, %{"system_prompt" => ""})
     |> assign(:mcp_form, nil)
     |> assign(:deleting_mcp_server, nil)
     |> assign(:provider_form, nil)
     |> assign(:deleting_provider, nil)
     |> assign(:credential_form, nil)
     |> assign(:deleting_credential, nil)
     |> assign(:skills_query, "")
     |> assign(:selected_skill_ids, MapSet.new())
     |> assign(:skills_source, nil)
     |> assign(:skills_config_revision, 0)
     |> assign(:skill_preview, nil)
     |> assign(:preview_skill, nil)
     |> assign(:skills_inventory_key, nil)
     |> assign(:skills_inventory, AsyncResult.loading())
     |> assign(:disabled_local_skills, MapSet.new())
     |> assign(:hooks_file, "")
     |> assign(:selected_id, nil)}
  end

  @impl true
  def handle_params(_params, _url, socket) do
    # Default to providers if root /settings is visited
    case socket.assigns.live_action do
      :index ->
        {:noreply, push_patch(socket, to: ~p"/settings/providers")}

      action ->
        socket =
          if action == :skills,
            do: socket,
            else:
              assign(socket,
                skills_source: nil,
                skills_inventory_key: nil,
                preview_skill: nil,
                skill_preview: nil
              )

        {:noreply,
         socket
         |> assign(:selected_id, nil)
         |> load_settings_action(action)}
    end
  end

  @impl true
  def handle_info({:models_changed, agent_dir}, socket) do
    if agent_dir == ConfigManager.agent_dir() do
      socket =
        case socket.assigns.live_action do
          :models ->
            send_update(Sigma.Web.ModelsSettingsComponent, id: "settings-models")
            socket

          :skills ->
            socket
            |> refresh_skills_source()
            |> update(:skills_config_revision, &(&1 + 1))

          :plugins ->
            send_update(Sigma.Web.PluginsSettingsComponent,
              id: "settings-plugins",
              refresh: true
            )

            socket

          _ ->
            reload_current_settings_data(socket)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    nav_action =
      if general_settings_action?(assigns.live_action), do: :general, else: assigns.live_action

    assigns = assign(assigns, :nav_action, nav_action)

    ~H"""
    <div class="flex min-h-[calc(100dvh-4rem)] flex-col md:flex-row has-[>nav[data-collapsed=true]]:flex-row">
      <.dm_left_menu
        id="settings-navigation"
        nav_label="Settings"
        collapsible
        class="top-16 max-h-[50dvh] border-b border-outline-variant bg-secondary p-2 text-secondary-content [--dm-left-menu-width:100%] [--nested-menu-muted:var(--color-secondary-content)] data-[collapsed=true]:sticky data-[collapsed=true]:h-[calc(100dvh-4rem)] data-[collapsed=true]:max-h-none data-[collapsed=true]:border-r data-[collapsed=true]:border-b-0 md:sticky md:h-[calc(100dvh-4rem)] md:max-h-none md:border-r md:border-b-0 md:[--dm-left-menu-width:14rem] lg:[--dm-left-menu-width:16rem]"
      >
        <:title>Settings</:title>
        <:menu :for={{action, label, icon, path} <- settings_navigation()}>
          <.dm_link
            patch={path}
            title={label}
            aria-current={if @nav_action == action, do: if(action == :general, do: "location", else: "page")}
            class={settings_nav_class(@nav_action, action)}
          >
            <.dm_mdi name={icon} class="size-5 shrink-0" aria-hidden="true" />
            <span data-left-menu-label>{label}</span>
          </.dm_link>
        </:menu>
      </.dm_left_menu>

      <main class="min-w-0 flex-1 p-4 md:p-8 bg-surface text-on-surface font-sans overflow-x-hidden">
        <div class="w-full">
          <div class="mb-10 flex justify-between items-end text-on-surface border-b border-outline-variant pb-6">
            <div>
              <h1 class="font-display text-4xl font-bold mb-2 tracking-tight">Settings</h1>
              <p class="text-on-surface-variant text-lg">Manage API credentials, AI provider configurations, and agent resources.</p>
            </div>
          </div>

          <.general_settings_layout action={@live_action}>
            <%= case @live_action do %>
              <% :appearance -> %>
                <.render_appearance theme={@theme} />
              <% :providers -> %>
                <.settings_async_result :let={data} assign={@settings_data}>
                  <.render_providers
                    providers={data.providers}
                    title_config={data.title_config}
                    credentials={data.credentials}
                    form={@provider_form}
                    deleting_provider={@deleting_provider}
                  />
                </.settings_async_result>
              <% :models -> %>
                <.live_component module={Sigma.Web.ModelsSettingsComponent} id="settings-models" />
              <% :credentials -> %>
                <.settings_async_result :let={data} assign={@settings_data}>
                  <.render_credentials
                    credentials={data.credentials}
                    form={@credential_form}
                    deleting_credential={@deleting_credential}
                  />
                </.settings_async_result>
              <% :system_prompt -> %>
                <.render_context
                  agents_md={@context_config["system_prompt"]}
                  system_prompt={ContextBuilder.system_prompt_template()}
                />
              <% :skills -> %>
                <.render_skill_detail :if={@preview_skill} skill={@preview_skill} preview={@skill_preview} />
                <div :if={!@preview_skill}>
                  <.live_component
                    module={Sigma.Web.RemoteSkillSourcesComponent}
                    id="skill-source-settings"
                    configuration={@skills_source}
                    revision={@skills_config_revision}
                  />
                  <.settings_async_result :let={data} assign={@skills_inventory}>
                    <.render_skills
                      skills={current_skills(assigns)}
                      diagnostics={data.diagnostics}
                      query={@skills_query}
                      selected_skill_ids={@selected_skill_ids}
                    />
                  </.settings_async_result>
                </div>
              <% :mcp -> %>
                <.settings_async_result :let={data} assign={@settings_data}>
                  <.render_mcp
                    servers={data.servers}
                    providers={data.providers}
                    credentials={data.credentials}
                    deleting_server_id={@deleting_mcp_server}
                    file={data.file}
                    form={@mcp_form}
                  />
                </.settings_async_result>
              <% :plugins -> %>
                <.live_component module={Sigma.Web.PluginsSettingsComponent} id="settings-plugins" />
              <% :hooks -> %>
                <.render_hooks
                  hooks_file={@hooks_file}
                />
              <% _ -> %>
                <.settings_loading_state />
            <% end %>
          </.general_settings_layout>
        </div>
      </main>
    </div>
    """
  end

  defp settings_navigation do
    [
      {:general, "General", "cog-outline", ~p"/settings/providers"},
      {:plugins, "Plugins", "puzzle-outline", ~p"/settings/plugins"},
      {:skills, "Skills", "auto-fix", ~p"/settings/skills"},
      {:mcp, "MCP", "server-network-outline", ~p"/settings/mcp"},
      {:hooks, "Hooks", "hook", ~p"/settings/hooks"}
    ]
  end

  defp general_settings_navigation do
    [
      {:appearance, "Appearance", "palette-outline", ~p"/settings/appearance"},
      {:providers, "Providers", "robot-outline", ~p"/settings/providers"},
      {:models, "Models", "view-grid-outline", ~p"/settings/models"},
      {:credentials, "Credentials", "key-outline", ~p"/settings/credentials"},
      {:system_prompt, "Context", "text-box-outline", ~p"/settings/system_prompt"}
    ]
  end

  defp general_settings_action?(action) do
    Enum.any?(general_settings_navigation(), fn {key, _, _, _} -> action == key end)
  end

  attr(:action, :atom, required: true)
  slot(:inner_block, required: true)

  defp general_settings_layout(assigns) do
    ~H"""
    <%= if general_settings_action?(@action) do %>
      <div class="grid min-w-0 grid-cols-1 items-start gap-5 lg:grid-cols-[13rem_minmax(0,1fr)]">
        <.dm_left_menu
          id="settings-general-navigation"
          nav_label="General settings"
          class="min-w-0 rounded-lg border border-outline-variant bg-surface-container text-on-surface [--nested-menu-fg:var(--color-on-surface-variant)] [--nested-menu-hover:var(--color-surface-container-high)] [--nested-menu-active-bg:var(--color-primary)] [--nested-menu-active-fg:var(--color-primary-content)] [&>.nested-menu]:grid [&>.nested-menu]:grid-cols-2 sm:[&>.nested-menu]:grid-cols-3 lg:[&>.nested-menu]:flex"
        >
          <:menu :for={{action, label, icon, path} <- general_settings_navigation()}>
            <.dm_link patch={path} aria-current={if @action == action, do: "page"} class="min-w-0 font-medium hover:!opacity-100">
              <.dm_mdi name={icon} class="size-4 shrink-0" aria-hidden="true" />
              <span class="min-w-0 break-words">{label}</span>
            </.dm_link>
          </:menu>
        </.dm_left_menu>

        <section id="settings-general-panel" class="min-w-0 rounded-lg border border-outline-variant bg-surface-container p-4 text-on-surface sm:p-5">
          {render_slot(@inner_block)}
        </section>
      </div>
    <% else %>
      {render_slot(@inner_block)}
    <% end %>
    """
  end

  defp settings_nav_class(current_action, item_action) when current_action == item_action,
    do:
      "flex w-full items-center justify-start gap-3 rounded-lg bg-primary px-4 py-3 font-medium text-primary-content transition-colors hover:bg-primary hover:text-primary-content hover:!opacity-100"

  defp settings_nav_class(_current_action, _item_action),
    do:
      "flex w-full items-center justify-start gap-3 rounded-lg px-4 py-3 font-medium text-secondary-content transition-colors hover:bg-secondary-content/10 hover:text-secondary-content hover:!opacity-100"

  defp settings_async_result(assigns) do
    ~H"""
    <.async_result :let={data} assign={@assign}>
      <:loading>
        <.settings_loading_state />
      </:loading>
      <:failed>
        <div class="rounded-2xl border border-error/30 bg-error/10 p-6 text-error">
          <div class="flex items-center gap-2 font-bold">
            <.dm_mdi name="alert-circle-outline" class="w-5 h-5" />
            <span>Could not load settings data</span>
          </div>
          <p class="mt-2 text-sm">Please try loading this page again.</p>
        </div>
      </:failed>
      {render_slot(@inner_block, data)}
    </.async_result>
    """
  end

  defp settings_loading_state(assigns) do
    ~H"""
    <div class="rounded-2xl border border-outline-variant bg-surface-container-low p-6">
      <div class="flex items-center gap-3 text-on-surface-variant">
        <.dm_loading_spinner size="sm" />
        <span class="text-sm font-medium">Loading settings data...</span>
      </div>
    </div>
    """
  end

  defp render_appearance(assigns) do
    theme = assigns[:theme] || ConfigManager.get_theme()
    assigns = assign(assigns, :current_theme, theme)

    ~H"""
    <div class="space-y-6">
      <div class="flex justify-between items-center text-on-surface">
        <h2 class="text-2xl font-bold font-display">Appearance</h2>
      </div>

      <.dm_card variant="bordered" class="bg-surface-container-low">
        <:title>
          <div class="flex items-center gap-2 text-on-surface">
            <.dm_mdi name="palette-outline" class="w-5 h-5 text-primary" />
            <span>Theme</span>
          </div>
        </:title>
        <p class="text-sm text-on-surface-variant leading-relaxed mb-4">
          Choose how Sigma looks across the app. The auto option follows your operating system's color scheme.
        </p>
        <form
          id="appearance-theme-form"
          phx-hook="AppearanceThemeHook"
          phx-update="ignore"
          class="flex flex-col gap-3"
          role="radiogroup"
          aria-label="Theme"
        >
          <.dm_radio
            name="theme"
            value="default"
            label="Auto"
            checked={@current_theme in [nil, "", "default"]}
          />
          <.dm_radio
            name="theme"
            value="sunshine"
            label="Sunshine"
            checked={@current_theme == "sunshine"}
          />
          <.dm_radio
            name="theme"
            value="moonlight"
            label="Moonlight"
            checked={@current_theme == "moonlight"}
          />
        </form>
      </.dm_card>

      <div class="bg-primary/5 rounded-2xl p-6 border border-primary/10 text-sm space-y-3">
        <div class="flex items-center gap-2 text-primary font-bold">
          <.dm_mdi name="information-outline" class="w-5 h-5" />
          <span>About Themes</span>
        </div>
        <p class="text-on-surface-variant leading-relaxed">
          The theme is applied to the whole app, saved to your Sigma settings, and persists across sessions.
          Three options are available:
        </p>
        <ul class="text-on-surface-variant leading-relaxed list-disc pl-6 space-y-1">
          <li><span class="font-semibold">Auto</span> follows your operating system preference.</li>
          <li><span class="font-semibold">Sunshine</span> is the light theme.</li>
          <li><span class="font-semibold">Moonlight</span> is the dark theme.</li>
        </ul>
      </div>
    </div>
    """
  end

  defp render_providers(assigns) do
    providers =
      case assigns[:providers] do
        list when is_list(list) -> list
        map when is_map(map) -> provider_rows(map)
        _ -> []
      end

    credentials =
      case assigns[:credentials] do
        map when is_map(map) -> map
        list when is_list(list) -> Map.new(list, fn row -> {row.id, row.credential} end)
        _ -> %{}
      end

    assigns =
      assigns
      |> assign(:providers, providers)
      |> assign(:credentials, credentials)

    ~H"""
    <div class="space-y-6">
      <form id="session-titles-settings" phx-submit="save_session_titles" class="space-y-3 rounded-xl border border-outline-variant p-4">
        <h2 class="text-lg font-semibold">Automatic session titles</h2>
        <.dm_select name="titles[enabled]" value={to_string(@title_config["enabled"] == true)} label="Automatic titles" options={[{"true", "Enabled"}, {"false", "Disabled"}]} />
        <.dm_select name="titles[provider_id]" value={@title_config["provider_id"] || ""} label="Backplane connection" options={[{"", "Select a Backplane connection"} | Enum.filter(@providers, &(&1.provider["kind"] == "backplane")) |> Enum.map(&{&1.id, &1.provider["name"] || &1.id})]} />
        <.dm_input name="titles[endpoint]" value={@title_config["endpoint"] || ""} label="Named endpoint (optional)" />
        <.dm_btn type="submit" variant="primary" size="sm">Save title settings</.dm_btn>
      </form>
      <div class="flex justify-between items-center text-on-surface">
        <h2 class="text-2xl font-bold font-display">AI Providers</h2>
        <.dm_btn
          id="provider-new-btn"
          phx-click="add_provider"
          variant="primary"
          size="sm"
        >
          <:prefix><.dm_mdi name="plus" /></:prefix>
          New Provider
        </.dm_btn>
      </div>

      <div
        :if={Enum.empty?(@providers)}
        class="rounded-2xl border border-dashed border-outline-variant bg-surface-container-low p-8 text-center"
      >
        <.dm_mdi name="robot-off-outline" class="w-10 h-10 mx-auto text-on-surface-variant opacity-40 mb-3" />
        <p class="font-semibold text-on-surface">No providers configured</p>
      </div>

      <div id="providers-list" class="grid gap-4 lg:grid-cols-2">
        <.dm_card :for={row <- @providers} variant="bordered" class="bg-surface-container-low min-w-0">
          <:title>{row.provider["name"] || row.id}</:title>
          <dl class="space-y-2 text-sm break-all">
            <div><dt class="text-on-surface-variant">API</dt><dd>{format_api_type(row.provider["api_type"])}</dd></div>
            <div><dt class="text-on-surface-variant">Connection kind</dt><dd>{row.provider["kind"] || "custom"}</dd></div>
            <div><dt class="text-on-surface-variant">LLM Base URL</dt><dd>{blank_fallback(row.provider["base_url"], "Default endpoint")}</dd></div>
            <div :if={row.provider["kind"] == "backplane"}><dt class="text-on-surface-variant">Backplane service origin</dt><dd>{blank_fallback(row.provider["service_origin"], "Not configured")}</dd></div>
            <div><dt class="text-on-surface-variant">Credential</dt><dd>{credential_name(@credentials, row.provider["credential_id"])}</dd></div>
          </dl>
          <div class="mt-4 flex gap-2">
            <.dm_btn id={"provider-edit-#{row.id}"} phx-click="edit_provider" phx-value-id={row.id} variant="outline" size="sm">Edit</.dm_btn>
            <.dm_btn id={"provider-delete-#{row.id}"} phx-click="confirm_delete_provider" phx-value-id={row.id} variant="error" size="sm">Delete</.dm_btn>
          </div>
        </.dm_card>
      </div>

      <.dm_modal :if={@form} id="provider-settings-modal" phx-hook="ModalHook" size="lg" hide_close={true}>
        <:title>
          <div class="flex items-center gap-2 text-on-surface">
            <.dm_mdi name="robot-outline" class="w-6 h-6 text-primary" />
            <span>{if @form["mode"] == "new", do: "New Provider", else: "Edit Provider"}</span>
          </div>
        </:title>
        <:body>
          <form id="provider-settings-form" phx-change="change_provider_form" phx-submit="save_provider" class="space-y-5">
            <input type="hidden" name="provider[mode]" value={@form["mode"]} />
            <input type="hidden" name="provider[id]" value={@form["id"] || ""} />

            <.dm_input
              name="provider[name]"
              value={@form["name"]}
              label="Name"
              placeholder="Anthropic"
              class="w-full"
              size="sm"
            />
            <.dm_select
              name="provider[api_type]"
              value={@form["api_type"]}
              label="API"
              options={provider_api_options()}
              size="sm"
              class="w-full"
            />
            <.dm_select
              name="provider[credential_id]"
              value={@form["credential_id"]}
              label="Credential"
              options={credential_select_options(@credentials)}
              size="sm"
              class="w-full"
            />
            <.dm_select
              name="provider[auth_type]"
              value={@form["auth_type"]}
              label="Auth Type"
              options={provider_auth_type_options()}
              size="sm"
              class="w-full"
            />
            <.dm_input
              :if={@form["auth_type"] == "custom_header"}
              name="provider[auth_header_name]"
              value={@form["auth_header_name"]}
              label="Header Name"
              placeholder="X-API-Key"
              class="w-full"
              size="sm"
            />
            <.dm_select name="provider[kind]" value={@form["kind"]} label="Connection kind" options={[{"custom", "Custom"}, {"backplane", "Backplane"}]} />
            <.dm_input :if={@form["kind"] == "backplane"} name="provider[service_origin]" value={@form["service_origin"]} label="Backplane service origin" placeholder="https://backplane.example" />
            <.dm_input
              name="provider[base_url]"
              value={@form["base_url"]}
              label="LLM Base URL"
              placeholder="https://api.anthropic.com"
              class="w-full"
              size="sm"
            />
          </form>
        </:body>
        <:footer>
          <.dm_btn
            id="provider-cancel-form-btn"
            type="button"
            phx-click="cancel_provider_form"
            variant="ghost"
          >
            Cancel
          </.dm_btn>
          <.dm_btn
            id="provider-save-form-btn"
            type="button"
            onclick="document.getElementById('provider-settings-form').requestSubmit()"
            variant="primary"
          >
            Save Provider
          </.dm_btn>
        </:footer>
      </.dm_modal>

      <.dm_modal :if={@deleting_provider} id="delete-provider-modal" phx-hook="ModalHook">
        <:title>
          <div class="flex items-center gap-2 text-error">
            <.dm_mdi name="alert-circle-outline" class="w-6 h-6" />
            <span>Delete Provider</span>
          </div>
        </:title>
        <:body>
          <p class="text-on-surface">
            Delete the provider <span class="font-bold">"{@deleting_provider["name"]}"</span>?
          </p>
          <p :if={@deleting_provider["error"]} class="mt-3 text-error" role="alert">{@deleting_provider["error"]}</p>
          <div :if={@deleting_provider["references"] != []} class="mt-3 space-y-2 text-sm">
            <p>Remove these references before deleting this connection:</p>
            <ul class="list-disc pl-5">
              <li :for={{kind, id} <- @deleting_provider["references"]}>
                <.dm_link patch={provider_reference_path(kind)}>{provider_reference_label(kind)}: {id}</.dm_link>
              </li>
            </ul>
          </div>
        </:body>
        <:footer>
          <.dm_btn
            id="provider-cancel-delete-btn"
            type="button"
            phx-click="cancel_delete_provider"
            variant="ghost"
          >
            Cancel
          </.dm_btn>
          <.dm_btn
            id="provider-confirm-delete-btn"
            type="button"
            phx-click="delete_provider"
            phx-value-id={@deleting_provider["id"]}
            variant="error"
          >
            Delete
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp provider_reference_label(:titles), do: "Title service"
  defp provider_reference_label(:model), do: "Model"
  defp provider_reference_label(:mcp), do: "MCP server"
  defp provider_reference_label(:skills), do: "Skill source"
  defp provider_reference_path(:titles), do: ~p"/settings/providers"
  defp provider_reference_path(:model), do: ~p"/settings/models"
  defp provider_reference_path(:mcp), do: ~p"/settings/mcp"
  defp provider_reference_path(:skills), do: ~p"/settings/skills"

  defp render_credentials(assigns) do
    credentials =
      case assigns[:credentials] do
        list when is_list(list) -> list
        map when is_map(map) -> credential_rows(map)
        _ -> []
      end

    assigns = assign(assigns, :credentials, credentials)

    ~H"""
    <div class="space-y-6">
      <div class="flex justify-between items-center text-on-surface">
        <h2 class="text-2xl font-bold font-display">API Credentials</h2>
        <.dm_btn
          id="credential-new-btn"
          phx-click="add_credential"
          variant="primary"
          size="sm"
        >
          <:prefix><.dm_mdi name="plus" /></:prefix>
          Add Key
        </.dm_btn>
      </div>

      <div
        :if={Enum.empty?(@credentials)}
        class="rounded-2xl border border-dashed border-outline-variant bg-surface-container-low p-8 text-center"
      >
        <.dm_mdi name="key-off-outline" class="w-10 h-10 mx-auto text-on-surface-variant opacity-40 mb-3" />
        <p class="font-semibold text-on-surface">No credentials configured</p>
      </div>

      <div :if={!Enum.empty?(@credentials)} class="overflow-x-auto rounded-2xl border border-outline-variant bg-surface-container-low">
        <.dm_table id="credentials-table" data={@credentials} compact hover zebra class="settings-table min-w-[48rem]">
          <:col :let={row} label="Name" class="min-w-64">
            <div class="font-semibold text-on-surface">{row.credential["name"] || row.id}</div>
            <div class="text-xs text-on-surface-variant font-mono">{row.id}</div>
          </:col>
          <:col :let={row} label="Secret Key" class="min-w-80">
            <span class="font-mono text-xs text-on-surface-variant">
              {credential_key_preview(row.credential["key"])}
            </span>
          </:col>
          <:col :let={row} label="Actions" class="min-w-32">
            <div class="flex items-center gap-2">
              <span
                interestfor={"credential-edit-#{row.id}-tooltip"}
                aria-describedby={"credential-edit-#{row.id}-tooltip"}
                title="Edit"
                style={"anchor-name: --credential-edit-#{row.id}-tooltip"}
                class="inline-flex"
              >
                <.dm_btn
                  id={"credential-edit-#{row.id}"}
                  type="button"
                  phx-click="edit_credential"
                  phx-value-id={row.id}
                  variant="outline"
                  size="xs"
                  shape="circle"
                  aria-label="Edit"
                >
                  <.dm_mdi name="pencil-outline" />
                </.dm_btn>
              </span>
              <div
                id={"credential-edit-#{row.id}-tooltip"}
                popover="hint"
                role="tooltip"
                class="tooltip tooltip-bottom"
                style={"position-anchor: --credential-edit-#{row.id}-tooltip"}
              >
                Edit
              </div>
              <span
                interestfor={"credential-delete-#{row.id}-tooltip"}
                aria-describedby={"credential-delete-#{row.id}-tooltip"}
                title="Delete"
                style={"anchor-name: --credential-delete-#{row.id}-tooltip"}
                class="inline-flex"
              >
                <.dm_btn
                  id={"credential-delete-#{row.id}"}
                  type="button"
                  phx-click="confirm_delete_credential"
                  phx-value-id={row.id}
                  variant="error"
                  size="xs"
                  shape="circle"
                  aria-label="Delete"
                >
                  <.dm_mdi name="delete-outline" />
                </.dm_btn>
              </span>
              <div
                id={"credential-delete-#{row.id}-tooltip"}
                popover="hint"
                role="tooltip"
                class="tooltip tooltip-bottom"
                style={"position-anchor: --credential-delete-#{row.id}-tooltip"}
              >
                Delete
              </div>
            </div>
          </:col>
        </.dm_table>
      </div>

      <.dm_modal :if={@form} id="credential-settings-modal" phx-hook="ModalHook" size="md" hide_close={true}>
        <:title>
          <div class="flex items-center gap-2 text-on-surface">
            <.dm_mdi name="key-outline" class="w-6 h-6 text-primary" />
            <span>{if @form["mode"] == "new", do: "New Credential", else: "Edit Credential"}</span>
          </div>
        </:title>
        <:body>
          <form id="credential-settings-form" phx-submit="save_credential" class="space-y-5">
            <input type="hidden" name="credential[mode]" value={@form["mode"]} />
            <input type="hidden" name="credential[id]" value={@form["id"] || ""} />

            <.dm_input
              name="credential[name]"
              value={@form["name"]}
              label="Name"
              placeholder="OpenAI Key"
              class="w-full"
              size="sm"
            />
            <.dm_input
              name="credential[key]"
              value={@form["key"]}
              type="password"
              label="Secret Key"
              placeholder="sk-..."
              class="w-full"
              size="sm"
            />
          </form>
        </:body>
        <:footer>
          <.dm_btn
            id="credential-cancel-form-btn"
            type="button"
            phx-click="cancel_credential_form"
            variant="ghost"
          >
            Cancel
          </.dm_btn>
          <.dm_btn
            id="credential-save-form-btn"
            type="button"
            onclick="document.getElementById('credential-settings-form').requestSubmit()"
            variant="primary"
          >
            Save Credential
          </.dm_btn>
        </:footer>
      </.dm_modal>

      <.dm_modal :if={@deleting_credential} id="delete-credential-modal" phx-hook="ModalHook">
        <:title>
          <div class="flex items-center gap-2 text-error">
            <.dm_mdi name="alert-circle-outline" class="w-6 h-6" />
            <span>Delete Credential</span>
          </div>
        </:title>
        <:body>
          <p class="text-on-surface">
            Delete the credential <span class="font-bold">"{@deleting_credential["name"]}"</span>?
            Providers using it will keep their provider record but lose the credential reference.
          </p>
        </:body>
        <:footer>
          <.dm_btn
            id="credential-cancel-delete-btn"
            type="button"
            phx-click="cancel_delete_credential"
            variant="ghost"
          >
            Cancel
          </.dm_btn>
          <.dm_btn
            id="credential-confirm-delete-btn"
            type="button"
            phx-click="delete_credential"
            phx-value-id={@deleting_credential["id"]}
            variant="error"
          >
            Delete
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp render_context(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex justify-between items-center text-on-surface">
        <h2 class="text-2xl font-bold font-display">Context</h2>
      </div>

      <.dm_tab id="context-tabs" active_tab_name="agents-md" variant="bordered" content_class="pt-4">
        <:tab name="agents-md">AGENTS.md</:tab>
        <:tab name="system-prompt">System Prompt</:tab>

        <:tab_content name="agents-md">
          <.dm_card variant="bordered" class="bg-surface-container-low">
            <form phx-submit="save_system_prompt" class="space-y-4">
              <p class="text-sm text-on-surface-variant">User-level context loaded into sessions.</p>
              <.dm_markdown_input
                id="system-prompt-editor"
                phx-update="ignore"
                phx-hook="MarkdownInputHook"
                name="system_prompt"
                value={@agents_md}
                class="w-full"
              />

              <div class="flex justify-end pt-4 border-t border-outline-variant">
                <.dm_btn
                  id="system-prompt-save-btn"
                  type="submit"
                  variant="primary"
                  size="md"
                >
                  Save AGENTS.md
                </.dm_btn>
              </div>
            </form>
          </.dm_card>
        </:tab_content>

        <:tab_content name="system-prompt">
          <.dm_card variant="bordered" class="bg-surface-container-low">
            <p class="mb-4 text-sm text-on-surface-variant">
              Read-only default provider prompt. Runtime-only sections are shown as placeholders.
            </p>
            <div
              id="system-prompt-preview"
              class="rounded-xl border border-outline-variant bg-surface-container p-4 text-on-surface"
            >
              <.dm_markdown content={@system_prompt} />
            </div>
          </.dm_card>
        </:tab_content>
      </.dm_tab>
    </div>
    """
  end

  defp render_skill_detail(assigns) do
    ~H"""
    <section id="skill-detail" class="min-w-0 space-y-6" phx-mounted={JS.focus(to: "#skill-detail-back")}>
      <button id="skill-detail-back" type="button" phx-click="close_skill_preview" class="inline-flex cursor-pointer items-center gap-2 text-sm text-primary hover:underline">
        <.dm_mdi name="arrow-left" class="size-4" />
        Back to Skills
      </button>
      <header class="flex flex-wrap items-center gap-3">
        <h2 class="break-all text-3xl font-bold">{@skill.name}</h2>
        <.dm_badge :if={@skill.disable_model_invocation? == true} variant="secondary" size="sm">Manual only</.dm_badge>
        <.dm_badge variant="ghost" size="sm">{if local_skill?(@skill), do: "Local", else: "Remote"}</.dm_badge>
      </header>

      <p :if={@preview.loading} role="status" class="text-sm text-on-surface-variant">Loading skill…</p>
      <.dm_alert :if={@preview.failed} variant="error">Skill preview could not be loaded.</.dm_alert>

      <div :if={@preview.ok?} class={[
        "grid min-w-0 gap-6",
        length(@preview.result.files) > 1 && "lg:grid-cols-[minmax(12rem,16rem)_minmax(0,1fr)]"
      ]}>
        <nav :if={length(@preview.result.files) > 1} aria-label="Skill files" class="min-w-0">
          <h3 class="mb-2 font-semibold">Files</h3>
          <ul class="max-h-64 space-y-1 overflow-auto lg:max-h-[65vh]">
            <li :for={path <- @preview.result.files}>
              <button
                type="button"
                phx-click="preview_skill_file"
                phx-value-path={path}
                aria-current={path == @preview.result.path && "true"}
                class={[
                  "w-full cursor-pointer break-all rounded px-3 py-2 text-left font-mono text-sm hover:bg-surface-container",
                  path == @preview.result.path && "bg-primary-container text-on-primary-container"
                ]}
              >{path}</button>
            </li>
          </ul>
        </nav>
        <div id="skill-file-preview" class="min-w-0 space-y-4">
          <h3 class="break-all font-mono text-lg font-semibold">{@preview.result.path}</h3>
          <%= case @preview.result.content do %>
            <% {:document, yaml, body} -> %>
              <section :if={yaml != ""}>
                <h4 class="mb-2 text-sm font-semibold">YAML front matter</h4>
                <div id="skill-frontmatter" class="rounded bg-surface-container p-4 text-sm">
                  <code class="language-yaml block font-mono">
                    <span :for={{line, number} <- Enum.with_index(String.split(yaml, ~r/\r?\n/), 1)} class="flex gap-3 leading-6" data-line-number={number}>
                      <span aria-hidden="true" class="w-8 shrink-0 select-none text-right tabular-nums text-on-surface-variant">{number}</span>
                      <span class="min-w-0 flex-1 whitespace-pre-wrap break-words">{line}</span>
                    </span>
                  </code>
                </div>
              </section>
              <.skill_markdown :if={body != ""} source={body} />
            <% {:markdown, body} -> %>
              <.skill_markdown source={body} />
            <% {:text, body} -> %>
              <pre class="overflow-auto rounded bg-surface-container p-4 text-sm"><code>{body}</code></pre>
            <% {:image, uri} -> %>
              <img src={uri} alt={@preview.result.path} class="max-w-full" />
            <% :too_large -> %>
              <p class="text-on-surface-variant">This file is too large to preview.</p>
            <% :unavailable -> %>
              <p class="text-on-surface-variant">Preview unavailable for this file.</p>
          <% end %>
        </div>
      </div>
    </section>
    """
  end

  defp skill_markdown(assigns) do
    ~H"""
    <.dm_markdown_body
      id="skill-markdown"
      class="markdown min-w-0 overflow-x-auto"
      source={@source}
      plugins={[MDExGFM]}
      options={[render: [unsafe: false, hardbreaks: true], sanitize: [rm_tags: ["img"]]]}
    />
    """
  end

  defp render_skills(assigns) do
    query = assigns[:query] || ""
    selected_skill_ids = assigns[:selected_skill_ids] || MapSet.new()
    skills = assigns.skills
    filtered_skills = filter_skills(skills, query)
    selectable = Enum.filter(filtered_skills, &selectable_skill?/1)

    selected_visible_skill_count =
      Enum.count(selectable, &MapSet.member?(selected_skill_ids, Skills.identity(&1)))

    all_visible_skills_selected? =
      selectable != [] and selected_visible_skill_count == length(selectable)

    some_visible_skills_selected? =
      selected_visible_skill_count > 0 and !all_visible_skills_selected?

    assigns =
      assigns
      |> assign(:query, query)
      |> assign(:selected_skill_ids, selected_skill_ids)
      |> assign(:filtered_skills, filtered_skills)
      |> assign(:has_selectable_skills?, selectable != [])
      |> assign(:total_skills, length(skills))
      |> assign(:shown_skills, length(filtered_skills))
      |> assign(:selected_skill_count, MapSet.size(selected_skill_ids))
      |> assign(:all_visible_skills_selected?, all_visible_skills_selected?)
      |> assign(:some_visible_skills_selected?, some_visible_skills_selected?)
      |> assign(:enabled_skills, Enum.count(skills, & &1.enabled?))

    ~H"""
    <div class="space-y-6">
      <div
        :if={@total_skills > 0}
        class="flex flex-col gap-3 rounded-2xl border border-outline-variant bg-surface-container-low p-4 md:flex-row md:items-end md:justify-between"
      >
        <form id="skills-filter-form" phx-change="filter_skills" class="w-full md:max-w-md">
          <.dm_input
            id="skills-search"
            type="search"
            name="skills[query]"
            label="Search"
            value={@query}
            placeholder="Name or description"
            phx-debounce="200"
          />
        </form>

        <div class="flex flex-wrap items-center gap-2">
          <span class="text-xs font-medium text-on-surface-variant">
            {@shown_skills} shown / {@selected_skill_count} selected / {@enabled_skills} enabled
          </span>
          <.dm_btn
            id="skills-clear-selection"
            type="button"
            phx-click="clear_skill_selection"
            variant="outline"
            size="sm"
            disabled={@selected_skill_count == 0}
          >
            <:prefix><.dm_mdi name="checkbox-blank-off-outline" /></:prefix>
            Clear
          </.dm_btn>
          <.dm_btn
            id="skills-enable-selected"
            type="button"
            phx-click="set_selected_skills_enabled"
            phx-value-enabled="true"
            variant="outline"
            size="sm"
            disabled={@selected_skill_count == 0}
          >
            <:prefix><.dm_mdi name="check-circle-outline" /></:prefix>
            Enable selected
          </.dm_btn>
          <.dm_btn
            id="skills-disable-selected"
            type="button"
            phx-click="set_selected_skills_enabled"
            phx-value-enabled="false"
            variant="outline"
            size="sm"
            disabled={@selected_skill_count == 0}
          >
            <:prefix><.dm_mdi name="close-circle-outline" /></:prefix>
            Disable selected
          </.dm_btn>
        </div>
      </div>

      <div
        :if={@total_skills == 0}
        class="rounded-2xl border border-dashed border-outline-variant bg-surface-container-low p-8 text-center"
      >
        <.dm_mdi name="auto-fix-off" class="w-10 h-10 mx-auto text-on-surface-variant opacity-40 mb-3" />
        <p class="font-semibold text-on-surface">No skills found</p>
      </div>

      <div
        :if={@total_skills > 0 and @filtered_skills == []}
        class="rounded-2xl border border-dashed border-outline-variant bg-surface-container-low p-8 text-center"
      >
        <.dm_mdi name="magnify-close" class="w-10 h-10 mx-auto text-on-surface-variant opacity-40 mb-3" />
        <p class="font-semibold text-on-surface">No matching skills</p>
      </div>

      <div
        :if={!Enum.empty?(@filtered_skills)}
        class="overflow-x-auto rounded-2xl border border-outline-variant bg-surface-container-low"
      >
        <table
          role="table"
          id="skills-table"
          class="table table-zebra table-hover table-compact settings-table table-fixed min-w-[72rem]"
        >
          <thead role="row-group" class="sticky top-0">
            <tr role="row">
              <th role="columnheader" scope="col" class="w-16">
                <.dm_checkbox
                  id="skills-select-all"
                  name="skills_select_all"
                  checked={@all_visible_skills_selected?}
                  indeterminate={@some_visible_skills_selected?}
                  disabled={!@has_selectable_skills?}
                  size="sm"
                  aria-label="Select all shown skills"
                  phx-click="toggle_visible_skill_selection"
                  phx-value-selected={to_string(!@all_visible_skills_selected?)}
                />
              </th>
              <th role="columnheader" scope="col" class="min-w-56">Name</th>
              <th role="columnheader" scope="col" class="min-w-28">Enabled</th>
              <th role="columnheader" scope="col" class="min-w-36">Invocation</th>
              <th role="columnheader" scope="col" class="w-56"><code>disable-model-invocation</code></th>
              <th
                role="columnheader"
                scope="col"
                class="settings-skills-description-cell"
              >
                Description
              </th>
            </tr>
          </thead>
          <tbody role="row-group">
            <tr :for={skill <- @filtered_skills} :key={Skills.identity(skill)} role="row">
              <td data-label="Select" role="cell" class="w-16">
                <.dm_checkbox
                  :if={selectable_skill?(skill)}
                  id={"skill-select-#{SkillSelection.dom_key(skill)}"}
                  name={"skill_selected[#{SkillSelection.dom_key(skill)}]"}
                  checked={MapSet.member?(@selected_skill_ids, Skills.identity(skill))}
                  size="sm"
                  aria-label={"Select #{skill.name}"}
                  phx-click="toggle_skill_selection"
                  phx-value-source-id={skill.source_id}
                  phx-value-skill-id={skill.skill_id}
                  phx-value-selected={to_string(!MapSet.member?(@selected_skill_ids, Skills.identity(skill)))}
                />
              </td>
              <td data-label="Name" role="cell" class="min-w-56">
                <div class="flex items-center gap-3 min-w-0">
                  <div class="p-2 bg-primary/10 rounded-lg text-primary shrink-0">
                    <.dm_mdi name="auto-fix" class="w-5 h-5" />
                  </div>
                  <button
                    type="button"
                    id={"skill-name-#{SkillSelection.dom_key(skill)}"}
                    phx-click="preview_skill"
                    phx-value-key={SkillSelection.dom_key(skill)}
                    title={skill.name}
                    class="settings-skills-name-trigger cursor-pointer text-left font-medium text-primary hover:underline focus-visible:outline"
                  >
                    {skill.name}
                  </button>
                </div>
              </td>
              <td data-label="Enabled" role="cell" class="min-w-28">
                <.dm_switch
                  :if={selectable_skill?(skill)}
                  id={"skill-enabled-#{SkillSelection.dom_key(skill)}"}
                  name={"skill_enabled[#{SkillSelection.dom_key(skill)}]"}
                  checked={skill.enabled?}
                  size="sm"
                  aria-label={"Enable #{skill.name}"}
                  phx-click="toggle_skill"
                  phx-value-key={SkillSelection.dom_key(skill)}
                  phx-value-enabled={to_string(!skill.enabled?)}
                />
                <span :if={!selectable_skill?(skill)}>Unavailable</span>
              </td>
              <td data-label="Invocation" role="cell" class="min-w-36">
                <span class="inline-flex rounded-full bg-surface-container-high px-3 py-1 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
                  {skill_invocation(skill)}
                </span>
              </td>
              <td data-label="disable-model-invocation" role="cell">
                <code>{skill_disable_model_invocation(skill)}</code>
              </td>
              <td
                data-label="Description"
                role="cell"
                class="settings-skills-description-cell"
              >
                <.dm_popover
                  id={"skill-description-#{SkillSelection.dom_key(skill)}"}
                  trigger_mode="hover"
                  placement="top-start"
                  arrow={false}
                  class="max-w-md"
                >
                  <:trigger :let={trigger_attrs}>
                    <p
                      {trigger_attrs}
                      title={skill.description}
                      class="settings-skills-description-trigger text-sm text-on-surface-variant cursor-help"
                    >
                      {skill.description}
                    </p>
                  </:trigger>
                  <p class="max-w-md whitespace-normal text-sm leading-relaxed text-on-surface">
                    {skill.description}
                  </p>
                </.dm_popover>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div :if={@diagnostics != []} class="rounded-2xl border border-warning/30 bg-warning/10 p-4 text-warning">
        <div class="flex items-center gap-2 font-bold mb-2">
          <.dm_mdi name="alert-outline" class="w-5 h-5" />
          <span>Some skills could not be loaded</span>
        </div>
        <ul class="space-y-1 text-sm">
          <li :for={diagnostic <- @diagnostics}>
            {diagnostic.message}
          </li>
        </ul>
      </div>
    </div>
    """
  end

  defp render_mcp(assigns) do
    servers =
      case assigns[:servers] do
        list when is_list(list) -> list
        map when is_map(map) -> mcp_server_rows(map)
        _ -> []
      end

    providers =
      case assigns[:providers] do
        map when is_map(map) -> map
        list when is_list(list) -> Map.new(list, fn row -> {row.id, row.provider} end)
        _ -> %{}
      end

    credentials =
      case assigns[:credentials] do
        map when is_map(map) -> map
        list when is_list(list) -> Map.new(list, fn row -> {row.id, row.credential} end)
        _ -> %{}
      end

    assigns =
      assigns
      |> assign(:servers, servers)
      |> assign(:providers, providers)
      |> assign(:credentials, credentials)

    ~H"""
    <div class="space-y-6">
      <div class="flex justify-between items-center text-on-surface">
        <div>
          <h2 class="text-2xl font-bold font-display">MCP Servers</h2>
          <p class="text-sm text-on-surface-variant font-mono mt-1">{@file}</p>
        </div>
        <.dm_btn id="mcp-new-server-btn" phx-click="new_mcp_server" variant="primary" size="sm">
          <:prefix><.dm_mdi name="plus" /></:prefix>
          New Server
        </.dm_btn>
      </div>

      <div
        :if={Enum.empty?(@servers)}
        class="rounded-2xl border border-dashed border-outline-variant bg-surface-container-low p-8 text-center"
      >
        <.dm_mdi name="server-network-off" class="w-10 h-10 mx-auto text-on-surface-variant opacity-40 mb-3" />
        <p class="font-semibold text-on-surface">No MCP servers configured</p>
      </div>

      <div :if={!Enum.empty?(@servers)} class="overflow-x-auto rounded-2xl border border-outline-variant bg-surface-container-low">
        <.dm_table id="mcp-servers-table" data={@servers} compact hover zebra class="settings-table min-w-[64rem]">
          <:col :let={row} label="Server" class="min-w-56">
            <div class="flex items-center gap-3 min-w-0">
              <div class="p-2 bg-primary/10 rounded-lg text-primary shrink-0">
                <.dm_mdi name="server-network-outline" class="w-5 h-5" />
              </div>
              <span class="font-bold truncate">{row.id}</span>
            </div>
          </:col>
          <:col :let={row} label="Transport" class="min-w-28">
            <span class="inline-flex rounded-full bg-surface-container-high px-3 py-1 text-[11px] font-bold uppercase tracking-wider text-on-surface-variant">
              {row.server["type"]}
            </span>
          </:col>
          <:col :let={row} label="Endpoint / Command" class="min-w-96">
            <code class="block font-mono text-xs text-on-surface-variant break-all">
              {mcp_server_summary(row.server)}
            </code>
          </:col>
          <:col :let={row} label="Linked Values" class="min-w-44">
            <div class="flex flex-wrap gap-2 text-[11px] text-on-surface-variant">
              <span :if={row.server["type"] == "stdio"} class="px-2 py-1 rounded-full bg-surface-container-high">
                {length(row.server["args"] || [])} args
              </span>
              <span :if={row.server["type"] == "stdio"} class="px-2 py-1 rounded-full bg-surface-container-high">
                {map_size(row.server["env"] || %{})} env
              </span>
              <span :if={row.server["type"] == "http"} class="px-2 py-1 rounded-full bg-surface-container-high">
                {map_size(row.server["headers"] || %{})} headers
              </span>
            </div>
          </:col>
          <:col :let={row} label="Actions" class="min-w-28">
            <div class="flex items-center gap-2">
              <span
                interestfor={"mcp-edit-server-#{row.id}-tooltip"}
                aria-describedby={"mcp-edit-server-#{row.id}-tooltip"}
                title="Edit"
                style={"anchor-name: --mcp-edit-server-#{row.id}-tooltip"}
                class="inline-flex"
              >
                <.dm_btn
                  id={"mcp-edit-server-#{row.id}"}
                  type="button"
                  phx-click="edit_mcp_server"
                  phx-value-id={row.id}
                  variant="outline"
                  size="xs"
                  shape="circle"
                  aria-label="Edit"
                >
                  <.dm_mdi name="pencil-outline" />
                </.dm_btn>
              </span>
              <div
                id={"mcp-edit-server-#{row.id}-tooltip"}
                popover="hint"
                role="tooltip"
                class="tooltip tooltip-bottom"
                style={"position-anchor: --mcp-edit-server-#{row.id}-tooltip"}
              >
                Edit
              </div>
              <span
                interestfor={"mcp-delete-server-#{row.id}-tooltip"}
                aria-describedby={"mcp-delete-server-#{row.id}-tooltip"}
                title="Delete"
                style={"anchor-name: --mcp-delete-server-#{row.id}-tooltip"}
                class="inline-flex"
              >
                <.dm_btn
                  id={"mcp-delete-server-#{row.id}"}
                  type="button"
                  phx-click="confirm_delete_mcp_server"
                  phx-value-id={row.id}
                  variant="error"
                  size="xs"
                  shape="circle"
                  aria-label="Delete"
                >
                  <.dm_mdi name="delete-outline" />
                </.dm_btn>
              </span>
              <div
                id={"mcp-delete-server-#{row.id}-tooltip"}
                popover="hint"
                role="tooltip"
                class="tooltip tooltip-bottom"
                style={"position-anchor: --mcp-delete-server-#{row.id}-tooltip"}
              >
                Delete
              </div>
            </div>
          </:col>
        </.dm_table>
      </div>

      <.dm_modal :if={@form} id="mcp-server-modal" phx-hook="ModalHook" size="xl" hide_close={true}>
        <:title>
          <div class="flex items-center gap-2 text-on-surface">
            <.dm_mdi name="server-network-outline" class="w-6 h-6 text-primary" />
            <span>{if @form["mode"] == "new", do: "New MCP Server", else: "Edit MCP Server"}</span>
          </div>
        </:title>
        <:body>
          <form id="mcp-server-form" phx-change="change_mcp_form" phx-submit="save_mcp_server" class="space-y-5">
            <input type="hidden" name="mcp[mode]" value={@form["mode"]} />
            <input type="hidden" name="mcp[original_id]" value={@form["original_id"] || ""} />

            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="space-y-1">
                <label class="text-[10px] font-bold opacity-40 uppercase tracking-wider text-on-surface">Server ID</label>
                <.dm_input name="mcp[id]" value={@form["id"]} class="w-full" size="sm" />
              </div>

              <div class="space-y-1">
                <.dm_select name="mcp[type]" value={@form["type"]} label="Transport" size="sm" class="w-full">
                  <option value="stdio" selected={@form["type"] == "stdio"}>stdio</option>
                  <option value="http" selected={@form["type"] == "http"}>HTTP</option>
                </.dm_select>
              </div>
            </div>

            <div :if={@form["type"] == "stdio"} class="space-y-5">
              <div class="space-y-1">
                <label class="text-[10px] font-bold opacity-40 uppercase tracking-wider text-on-surface">Command</label>
                <.dm_input name="mcp[command]" value={@form["command"] || ""} placeholder="npx" class="w-full" size="sm" />
              </div>

              <.mcp_pair_rows
                field="args"
                label="Args"
                key_label="Arg"
                rows={@form["args"]}
                credentials={@credentials}
              />

              <.mcp_pair_rows
                field="env"
                label="Env"
                key_label="Name"
                rows={@form["env"]}
                credentials={@credentials}
              />
            </div>

            <div :if={@form["type"] == "http"} class="space-y-5">
              <.dm_select name="mcp[source]" value={@form["source"]} label="Connection source" options={[{"standalone", "Standalone"}, {"provider", "Saved provider"}]} />
              <div :if={@form["source"] == "provider"} class="space-y-4">
                <.dm_select name="mcp[provider_id]" value={@form["provider_id"]} label="Provider" options={[{"", "Select a Backplane provider"} | backplane_provider_options(@providers)]} />
                <.provider_service_preview provider_id={@form["provider_id"]} service={:mcp} credentials={@credentials} />
                <.dm_select name="mcp[override_enabled]" value={@form["override_enabled"]} label="Override URL" options={[{"false", "Use inherited endpoint"}, {"true", "Override this MCP server URL"}]} />
                <.dm_input :if={@form["override_enabled"] == "true"} name="mcp[url_override]" value={@form["url_override"]} label="MCP URL override" placeholder="https://example.com/mcp" />
              </div>
              <div :if={@form["source"] != "provider"} class="space-y-5">
              <div class="space-y-1">
                <label class="text-[10px] font-bold opacity-40 uppercase tracking-wider text-on-surface">URL</label>
                <.dm_input name="mcp[url]" value={@form["url"] || ""} placeholder="https://example.com/mcp" class="w-full" size="sm" />
              </div>

              <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
                <.dm_select
                  name="mcp[auth_type]"
                  value={@form["auth_type"] || ""}
                  label="Auth Type"
                  size="sm"
                  class="w-full"
                >
                  <option
                    :for={{value, label} <- mcp_auth_type_options()}
                    value={value}
                    selected={(@form["auth_type"] || "") == value}
                  >
                    {label}
                  </option>
                </.dm_select>

                <.dm_input
                  :if={@form["auth_type"] == "custom_header"}
                  name="mcp[auth_header_name]"
                  value={@form["auth_header_name"] || ""}
                  label="Header Name"
                  placeholder="X-API-Key"
                  class="w-full"
                  size="sm"
                />
              </div>

              <div
                :if={mcp_auth_enabled?(@form)}
                class="grid grid-cols-1 md:grid-cols-2 gap-4 items-end"
              >
                <% auth_credential_selected? = mcp_auth_credential_selected?(@form) %>
                <input
                  :if={auth_credential_selected?}
                  type="hidden"
                  name="mcp[auth_value]"
                  value=""
                />
                <.dm_input
                  name="mcp[auth_value]"
                  value={if auth_credential_selected?, do: "", else: @form["auth_value"] || ""}
                  label="Value"
                  placeholder={if auth_credential_selected?, do: "Using credential", else: "Token value"}
                  class="w-full"
                  size="sm"
                  disabled={auth_credential_selected?}
                />
                <.dm_select
                  name="mcp[auth_credential_id]"
                  value={@form["auth_credential_id"] || ""}
                  label="Credential"
                  size="sm"
                  class="w-full"
                >
                  <option value="" selected={(@form["auth_credential_id"] || "") == ""}>
                    Input value
                  </option>
                  <option
                    :for={{credential_id, credential} <- @credentials}
                    value={credential_id}
                    selected={@form["auth_credential_id"] == credential_id}
                  >
                    {credential["name"]}
                  </option>
                </.dm_select>
              </div>

              <.mcp_pair_rows
                field="headers"
                label="Headers"
                key_label="Header"
                rows={@form["headers"]}
                credentials={@credentials}
              />
              </div>
            </div>

            <div class="flex justify-end gap-3 pt-4 border-t border-outline-variant">
              <.dm_btn id="mcp-cancel-server-btn" type="button" phx-click="cancel_mcp_form" variant="ghost">
                Cancel
              </.dm_btn>
              <.dm_btn
                id="mcp-save-server-btn"
                type="button"
                onclick="this.closest('form').requestSubmit()"
                variant="primary"
              >
                Save Server
              </.dm_btn>
            </div>
          </form>
        </:body>
      </.dm_modal>

      <.dm_modal :if={@deleting_server_id} id="delete-mcp-server-modal" phx-hook="ModalHook">
        <:title>
          <div class="flex items-center gap-2 text-error">
            <.dm_mdi name="alert-circle-outline" class="w-6 h-6" />
            <span>Delete MCP Server</span>
          </div>
        </:title>
        <:body>
          <p class="text-on-surface">
            Delete the MCP server <span class="font-bold">"{@deleting_server_id}"</span>?
          </p>
        </:body>
        <:footer>
          <.dm_btn
            id="mcp-cancel-delete-server-btn"
            type="button"
            phx-click="cancel_delete_mcp_server"
            variant="ghost"
          >
            Cancel
          </.dm_btn>
          <.dm_btn
            id="mcp-confirm-delete-server-btn"
            type="button"
            phx-click="delete_mcp_server"
            phx-value-id={@deleting_server_id}
            variant="error"
          >
            Delete
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp provider_service_preview(assigns) do
    assigns =
      assign(assigns, :resolved, Providers.resolve_service(assigns.provider_id, assigns.service))

    ~H"""
    <div class="rounded-lg bg-surface-container-high p-3 text-sm break-all">
      <%= case @resolved do %>
        <% {:ok, service} -> %>
          <p>Inherited endpoint: {service.url}</p>
          <p>Credential: {credential_name(@credentials, service.credential_id)}</p>
        <% _ -> %>
          <p class="text-error" role="status">Provider unavailable. Select a configured Backplane connection with a credential and service origin.</p>
      <% end %>
    </div>
    """
  end

  defp backplane_provider_options(providers) do
    providers
    |> Enum.filter(fn {_, p} -> p["kind"] == "backplane" end)
    |> Enum.map(fn {id, p} -> {id, p["name"] || id} end)
    |> Enum.sort_by(&elem(&1, 1))
  end

  defp render_hooks(assigns) do
    ~H"""
    <div class="space-y-6">
      <div>
        <h2 class="text-2xl font-bold font-display">Hooks</h2>
        <p class="text-sm text-on-surface-variant mt-1">
          User-level lifecycle hooks run for every session.
        </p>
      </div>
      <.live_component
        module={Sigma.Web.HooksSettingsComponent}
        id="settings-hooks"
        path={@hooks_file}
        form_id="settings-hooks-form"
        editor_id="hooks-editor"
      />
    </div>
    """
  end

  defp mcp_pair_rows(assigns) do
    assigns = assign(assigns, :rows, ensure_pair_rows(assigns.rows))

    ~H"""
    <div class="space-y-3">
      <div class="flex items-center justify-between">
        <label class="text-[10px] font-bold opacity-40 uppercase tracking-wider text-on-surface">
          {@label}
        </label>
        <.dm_btn
          id={"mcp-#{@field}-add-row-btn"}
          type="button"
          phx-click="add_mcp_pair"
          phx-value-field={@field}
          variant="outline"
          size="xs"
        >
          <:prefix><.dm_mdi name="plus" class="w-3 h-3" /></:prefix>
          Add
        </.dm_btn>
      </div>

      <div class="space-y-2">
        <div
          :for={{row, idx} <- Enum.with_index(@rows)}
          class="grid grid-cols-1 md:grid-cols-[1fr_1fr_1fr_auto] gap-2 items-end"
        >
          <% credential_selected? = (row["credential_id"] || "") != "" %>
          <.dm_input
            name={"mcp[#{@field}][key][]"}
            value={row["key"] || ""}
            placeholder={@key_label}
            class="w-full"
            size="sm"
          />
          <input
            :if={credential_selected?}
            type="hidden"
            name={"mcp[#{@field}][value][]"}
            value=""
          />
          <.dm_input
            name={"mcp[#{@field}][value][]"}
            value={if credential_selected?, do: "", else: row["value"] || ""}
            placeholder={if credential_selected?, do: "Using credential", else: "Value"}
            class="w-full"
            size="sm"
            disabled={credential_selected?}
          />
          <.dm_select
            name={"mcp[#{@field}][credential_id][]"}
            value={row["credential_id"] || ""}
            label="Credential"
            size="sm"
            class="w-full"
          >
            <option value="" selected={(row["credential_id"] || "") == ""}>Input value</option>
            <option
              :for={{credential_id, credential} <- @credentials}
              value={credential_id}
              selected={row["credential_id"] == credential_id}
            >
              {credential["name"]}
            </option>
          </.dm_select>
          <.dm_btn
            id={"mcp-#{@field}-remove-row-#{idx}-btn"}
            type="button"
            phx-click="remove_mcp_pair"
            phx-value-field={@field}
            phx-value-index={idx}
            variant="ghost"
            size="sm"
            shape="circle"
          >
            <.dm_mdi name="minus" class="w-4 h-4" />
          </.dm_btn>
        </div>
      </div>
    </div>
    """
  end

  # Handlers

  @impl true
  def handle_event("save_session_titles", %{"titles" => titles}, socket) do
    titles = Map.put(titles, "enabled", titles["enabled"] == "true")

    case titles["enabled"] do
      true ->
        case Providers.resolve_service(titles["provider_id"], :titles,
               endpoint: titles["endpoint"]
             ) do
          {:ok, _service} ->
            save_title_settings(titles, socket)

          {:error, _reason} ->
            {:noreply,
             put_flash(socket, :error, "Select an available Backplane connection and endpoint.")}
        end

      false ->
        save_title_settings(titles, socket)
    end
  end

  @impl true
  def handle_event("theme_changed", %{"theme" => theme}, socket) do
    Sigma.Session.ConfigManager.set_theme(theme)
    {:noreply, assign(socket, :theme, Sigma.Session.ConfigManager.get_theme())}
  end

  def handle_event("theme_changed", _params, socket) do
    {:noreply, assign(socket, :theme, Sigma.Session.ConfigManager.get_theme())}
  end

  @impl true
  def handle_event("load_config", _, socket) do
    {:noreply, reload_current_settings_data(socket)}
  end

  # Provider Handlers

  @impl true
  def handle_event("add_provider", _, socket) do
    {:noreply, assign(socket, :provider_form, blank_provider_form())}
  end

  @impl true
  def handle_event("edit_provider", %{"id" => id}, socket) do
    config = ConfigManager.get_config()
    provider = get_in(config, ["providers", id]) || %{"id" => id}
    {:noreply, assign(socket, :provider_form, provider_form_from_config(id, provider))}
  end

  @impl true
  def handle_event("cancel_provider_form", _, socket) do
    {:noreply, assign(socket, :provider_form, nil)}
  end

  @impl true
  def handle_event("change_provider_form", %{"provider" => params}, socket) do
    current_form = socket.assigns.provider_form || blank_provider_form()
    params = maybe_update_default_auth_type(current_form, params)

    form =
      current_form
      |> Map.merge(params)
      |> normalize_provider_form()

    {:noreply, assign(socket, :provider_form, form)}
  end

  @impl true
  def handle_event("save_provider", %{"provider" => params}, socket) do
    form =
      socket.assigns.provider_form
      |> Kernel.||(blank_provider_form())
      |> Map.merge(params)
      |> normalize_provider_form()

    case save_provider_form(form) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:provider_form, nil)
         |> reload_current_settings_data()
         |> put_flash(:info, provider_saved_message(form))}

      {:error, :unsupported_provider_api} ->
        {:noreply,
         socket
         |> assign(:provider_form, form)
         |> put_flash(:error, "Choose Anthropic or OpenAI Responses.")}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(:provider_form, form)
         |> put_flash(:error, "Check the connection fields and service origin.")}
    end
  end

  @impl true
  def handle_event("confirm_delete_provider", %{"id" => id}, socket) do
    provider =
      ConfigManager.get_config() |> get_in(["providers", id]) |> Kernel.||(%{"name" => id})

    {:noreply,
     assign(socket, :deleting_provider, %{
       "id" => id,
       "name" => provider["name"] || id,
       "references" => ConfigManager.provider_references(id),
       "error" => nil
     })}
  end

  @impl true
  def handle_event("cancel_delete_provider", _, socket) do
    {:noreply, assign(socket, :deleting_provider, nil)}
  end

  @impl true
  def handle_event("delete_provider", %{"id" => id}, socket) do
    case ConfigManager.delete_provider(id) do
      {:ok, _} ->
        {:noreply, socket |> assign(:deleting_provider, nil) |> reload_current_settings_data()}

      {:error, {:provider_in_use, references}} ->
        provider = ConfigManager.get_config()["providers"][id] || %{}

        {:noreply,
         assign(socket, :deleting_provider, %{
           "id" => id,
           "name" => provider["name"] || id,
           "references" => references,
           "error" => "This connection is still in use."
         })}
    end
  end

  @impl true
  def handle_event("add_credential", _, socket) do
    {:noreply, assign(socket, :credential_form, blank_credential_form())}
  end

  @impl true
  def handle_event("edit_credential", %{"id" => id}, socket) do
    config = ConfigManager.get_config()
    credential = get_in(config, ["credentials", id]) || %{"id" => id}
    {:noreply, assign(socket, :credential_form, credential_form_from_config(id, credential))}
  end

  @impl true
  def handle_event("cancel_credential_form", _, socket) do
    {:noreply, assign(socket, :credential_form, nil)}
  end

  @impl true
  def handle_event("save_credential", %{"credential" => params}, socket) do
    form =
      socket.assigns.credential_form
      |> Kernel.||(blank_credential_form())
      |> Map.merge(params)

    {:ok, _} = save_credential_form(form)

    {:noreply,
     socket
     |> assign(:credential_form, nil)
     |> reload_current_settings_data()
     |> put_flash(:info, credential_saved_message(form))}
  end

  @impl true
  def handle_event("confirm_delete_credential", %{"id" => id}, socket) do
    credential =
      ConfigManager.get_config() |> get_in(["credentials", id]) |> Kernel.||(%{"name" => id})

    {:noreply,
     assign(socket, :deleting_credential, %{
       "id" => id,
       "name" => credential["name"] || id
     })}
  end

  @impl true
  def handle_event("cancel_delete_credential", _, socket) do
    {:noreply, assign(socket, :deleting_credential, nil)}
  end

  @impl true
  def handle_event("delete_credential", %{"id" => id}, socket) do
    ConfigManager.delete_credential(id)

    {:noreply,
     socket
     |> assign(:deleting_credential, nil)
     |> reload_current_settings_data()}
  end

  @impl true
  def handle_event("save_system_prompt", %{"system_prompt" => prompt}, socket) do
    ConfigManager.update_system_prompt(prompt)
    {:noreply, socket |> load_context() |> put_flash(:info, "AGENTS.md updated")}
  end

  # Skills Handlers

  def handle_event("refresh_skills", _, %{assigns: %{live_action: :skills}} = socket),
    do: {:noreply, refresh_skills_source(socket, true)}

  def handle_event("filter_skills", %{"skills" => %{"query" => query}}, socket) do
    {:noreply, assign(socket, :skills_query, trim_form_value(query))}
  end

  @impl true
  def handle_event("filter_skills", _, socket) do
    {:noreply, assign(socket, :skills_query, "")}
  end

  @impl true
  def handle_event(
        "toggle_skill_selection",
        %{"source-id" => source_id, "skill-id" => skill_id, "selected" => selected},
        socket
      ) do
    identity = {source_id, skill_id}

    valid? =
      Enum.any?(
        current_skills(socket.assigns),
        &(selectable_skill?(&1) and Skills.identity(&1) == identity)
      )

    selection =
      SkillSelection.set(
        socket.assigns.selected_skill_ids,
        if(valid?, do: [identity], else: []),
        selected == "true"
      )

    {:noreply, assign(socket, :selected_skill_ids, selection)}
  end

  @impl true
  def handle_event("toggle_visible_skill_selection", %{"selected" => selected}, socket) do
    visible =
      current_skills(socket.assigns)
      |> Enum.filter(&selectable_skill?/1)
      |> filter_skills(socket.assigns.skills_query)
      |> Enum.map(&Skills.identity/1)

    selection = SkillSelection.set(socket.assigns.selected_skill_ids, visible, selected == "true")
    {:noreply, assign(socket, :selected_skill_ids, selection)}
  end

  @impl true
  def handle_event("clear_skill_selection", _, socket) do
    {:noreply, assign(socket, :selected_skill_ids, MapSet.new())}
  end

  @impl true
  def handle_event("toggle_skill", %{"key" => key, "enabled" => enabled}, socket) do
    skills = Enum.filter(current_skills(socket.assigns), &(SkillSelection.dom_key(&1) == key))
    {:noreply, update_skill_selection(socket, skills, enabled == "true")}
  end

  @impl true
  def handle_event("set_selected_skills_enabled", %{"enabled" => enabled}, socket) do
    skills =
      Enum.filter(
        current_skills(socket.assigns),
        &MapSet.member?(socket.assigns.selected_skill_ids, Skills.identity(&1))
      )

    {:noreply,
     socket
     |> assign(:selected_skill_ids, MapSet.new())
     |> update_skill_selection(skills, enabled == "true")}
  end

  def handle_event("preview_skill", %{"key" => key}, socket) do
    case Enum.find(current_skills(socket.assigns), &(SkillSelection.dom_key(&1) == key)) do
      nil -> {:noreply, socket}
      skill -> {:noreply, load_skill_preview(assign(socket, :preview_skill, skill), nil)}
    end
  end

  def handle_event("preview_skill_file", %{"path" => path}, socket) do
    preview = socket.assigns.skill_preview

    if socket.assigns.preview_skill && preview && preview.ok? && path in preview.result.files,
      do: {:noreply, load_skill_preview(socket, path)},
      else: {:noreply, socket}
  end

  def handle_event("close_skill_preview", _, socket),
    do: {:noreply, assign(socket, preview_skill: nil, skill_preview: nil)}

  @impl true
  def handle_event("new_mcp_server", _, socket) do
    {:noreply, assign(socket, :mcp_form, blank_mcp_form())}
  end

  @impl true
  def handle_event("edit_mcp_server", %{"id" => id}, socket) do
    server = ConfigManager.get_mcp_server(id) || %{"type" => "stdio"}
    {:noreply, assign(socket, :mcp_form, mcp_form_from_server(id, server))}
  end

  @impl true
  def handle_event("cancel_mcp_form", _, socket) do
    {:noreply, assign(socket, :mcp_form, nil)}
  end

  @impl true
  def handle_event("confirm_delete_mcp_server", %{"id" => id}, socket) do
    {:noreply, assign(socket, :deleting_mcp_server, id)}
  end

  @impl true
  def handle_event("cancel_delete_mcp_server", _, socket) do
    {:noreply, assign(socket, :deleting_mcp_server, nil)}
  end

  @impl true
  def handle_event("change_mcp_form", %{"mcp" => params}, socket) do
    form = socket.assigns.mcp_form || blank_mcp_form()
    {:noreply, assign(socket, :mcp_form, merge_mcp_form_params(form, params))}
  end

  @impl true
  def handle_event("add_mcp_pair", %{"field" => field}, socket) do
    {:noreply,
     update(socket, :mcp_form, fn form ->
       update_mcp_pair_rows(form, field, &(&1 ++ [blank_pair_row()]))
     end)}
  end

  @impl true
  def handle_event("remove_mcp_pair", %{"field" => field, "index" => index}, socket) do
    index = String.to_integer(index)

    {:noreply,
     update(socket, :mcp_form, fn form ->
       update_mcp_pair_rows(form, field, &List.delete_at(&1, index))
     end)}
  end

  @impl true
  def handle_event("save_mcp_server", %{"mcp" => params}, socket) do
    form =
      socket.assigns.mcp_form
      |> Kernel.||(blank_mcp_form())
      |> merge_mcp_form_params(params)

    with {:ok, updates} <- mcp_server_updates(form),
         {:ok, _} <- save_mcp_server_form(form, updates) do
      {:noreply,
       socket
       |> assign(:mcp_form, nil)
       |> assign_settings_data_async(:mcp)
       |> put_flash(:info, "MCP server updated")}
    else
      {:error, :invalid_id} ->
        {:noreply, put_flash(socket, :error, "MCP server ID cannot be empty.")}

      {:error, :id_conflict} ->
        {:noreply, put_flash(socket, :error, "Another MCP server already uses that ID.")}

      {:error, _} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "MCP server could not be saved. Check its provider, endpoint, and fields."
         )}
    end
  end

  @impl true
  def handle_event("delete_mcp_server", %{"id" => id}, socket) do
    ConfigManager.delete_mcp_server(id)

    {:noreply,
     socket
     |> assign(:mcp_form, nil)
     |> assign(:deleting_mcp_server, nil)
     |> assign_settings_data_async(:mcp)}
  end

  defp load_settings_action(socket, action)
       when action in [:providers, :credentials, :mcp] do
    socket
    |> clear_settings_transient_state(action)
    |> assign_settings_data_async(action)
  end

  defp load_settings_action(socket, :skills) do
    refresh_skills_source(socket)
  end

  defp load_settings_action(socket, :system_prompt) do
    socket
    |> clear_settings_transient_state(:system_prompt)
    |> load_context()
  end

  defp load_settings_action(socket, :hooks) do
    socket
    |> clear_settings_transient_state(:hooks)
    |> load_hooks()
  end

  defp load_settings_action(socket, _action), do: socket

  defp refresh_skills_source(socket, refresh? \\ false) do
    config = ConfigManager.skill_source_configuration()
    {key, load} = skill_inventory_request(config)
    changed? = key != socket.assigns.skills_inventory_key

    socket =
      socket
      |> assign(:skills_source, config)
      |> assign(:disabled_local_skills, disabled_local_skills(config.mode))

    socket =
      if changed? do
        assign(socket, selected_skill_ids: MapSet.new(), preview_skill: nil, skill_preview: nil)
      else
        socket
      end

    if changed? or refresh? do
      load_skill_inventory(socket, key, load, refresh?)
    else
      socket
    end
  end

  defp skill_inventory_request(%{mode: "remote", source: source}) do
    credential = ConfigManager.credential_supplier(source.credential_id).() || ""
    connection = {Map.delete(source, :disabled_skill_keys), :crypto.hash(:sha256, credential)}

    {{ConfigManager.agent_dir(), :remote, connection},
     fn -> RemoteAdapter.inventory([source]) end}
  end

  defp skill_inventory_request(%{mode: "local"}) do
    scope = {Skills.global_skills_dir(), ConfigManager.load_global_skills?()}
    {{ConfigManager.agent_dir(), :local, scope}, &Skills.list_global/0}
  end

  defp disabled_local_skills("local"), do: MapSet.new(ConfigManager.disabled_global_skills())
  defp disabled_local_skills("remote"), do: MapSet.new()

  defp load_skill_inventory(socket, key, load, refresh?) do
    socket
    |> cancel_async(:skills_inventory)
    |> assign(:skills_inventory_key, key)
    |> assign(:skills_inventory, AsyncResult.loading())
    |> assign_async(:skills_inventory, fn ->
      case SkillInventory.fetch(key, load, refresh?) do
        {:ok, result} -> {:ok, %{skills_inventory: result}}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp current_skills(%{
         skills_source: %{mode: "remote", source: source},
         skills_inventory: %{result: %{skills: skills}}
       }) do
    Enum.map(skills, fn skill ->
      %{
        skill
        | enabled?:
            skill.status == "ready" and
              not MapSet.member?(source.disabled_skill_keys, skill.source_key)
      }
    end)
  end

  defp current_skills(%{
         skills_source: %{mode: "local"},
         skills_inventory: %{result: %{skills: skills}},
         disabled_local_skills: disabled
       }) do
    Enum.map(skills, &%{&1 | enabled?: not MapSet.member?(disabled, &1.name)})
  end

  defp current_skills(_assigns), do: []

  defp update_skill_selection(socket, skills, enabled?) do
    skills = Enum.filter(skills, &selectable_skill?/1)
    names = Enum.map(skills, & &1.name)

    case {skills, socket.assigns.skills_source} do
      {[], _config} ->
        put_flash(socket, :info, "No matching skills")

      {skills, %{mode: "remote", source: source}} ->
        keys = Enum.map(skills, & &1.source_key)

        case ConfigManager.set_remote_skills_enabled(source.source_id, keys, enabled?) do
          :ok ->
            socket
            |> refresh_skills_source()
            |> put_flash(:info, bulk_skill_status_message(names, enabled?))

          {:error, _} ->
            put_flash(socket, :error, "The remote source changed. Try again.")
        end

      {_skills, _config} ->
        :ok = ConfigManager.set_global_skills_enabled(names, enabled?)

        socket
        |> refresh_skills_source()
        |> put_flash(:info, bulk_skill_status_message(names, enabled?))
    end
  end

  defp load_skill_preview(socket, path) do
    skill = socket.assigns.preview_skill
    prepared = if path, do: Map.get(socket.assigns.skill_preview.result, :prepared)

    socket
    |> assign(:skill_preview, AsyncResult.loading())
    |> assign_async(:skill_preview, fn ->
      result =
        if prepared,
          do: SkillPreview.remote_file(prepared, path),
          else: SkillPreview.load(skill, path)

      case result do
        {:ok, preview} -> {:ok, %{skill_preview: preview}}
        {:error, _} -> {:error, :preview_unavailable}
      end
    end)
  end

  defp clear_settings_transient_state(socket, action) do
    socket
    |> clear_mcp_state(action)
    |> clear_provider_state(action)
    |> clear_credential_state(action)
    |> clear_skills_state(action)
  end

  defp clear_mcp_state(socket, :mcp), do: socket

  defp clear_mcp_state(socket, _action) do
    socket
    |> assign(:mcp_form, nil)
    |> assign(:deleting_mcp_server, nil)
  end

  defp clear_provider_state(socket, :providers), do: socket

  defp clear_provider_state(socket, _action) do
    socket
    |> assign(:provider_form, nil)
    |> assign(:deleting_provider, nil)
  end

  defp clear_credential_state(socket, :credentials), do: socket

  defp clear_credential_state(socket, _action) do
    socket
    |> assign(:credential_form, nil)
    |> assign(:deleting_credential, nil)
  end

  defp clear_skills_state(socket, :skills), do: socket

  defp clear_skills_state(socket, _action) do
    socket
    |> assign(:skills_query, "")
    |> assign(:selected_skill_ids, MapSet.new())
  end

  defp assign_settings_data_async(socket, action) do
    socket
    |> assign(:settings_data, AsyncResult.loading())
    |> assign_async(:settings_data, fn ->
      {:ok, %{settings_data: load_settings_data(action)}}
    end)
  end

  defp reload_current_settings_data(%{assigns: %{live_action: action}} = socket)
       when action in [:providers, :credentials, :mcp],
       do: assign_settings_data_async(socket, action)

  defp reload_current_settings_data(socket), do: socket

  defp load_settings_data(:providers) do
    config = ConfigManager.get_config()

    %{
      providers: provider_rows(config["providers"]),
      title_config: config["session_titles"] || %{},
      credentials: config["credentials"] || %{}
    }
  end

  defp load_settings_data(:credentials) do
    config = ConfigManager.get_config()

    %{
      credentials: credential_rows(config["credentials"])
    }
  end

  defp load_settings_data(:mcp) do
    config = ConfigManager.get_config()
    mcp_config = ConfigManager.get_mcp_config()

    %{
      servers: mcp_server_rows(mcp_config["servers"]),
      providers: config["providers"] || %{},
      credentials: config["credentials"] || %{},
      file: ConfigManager.mcp_file()
    }
  end

  defp load_context(socket) do
    assign(socket, :context_config, ConfigManager.get_config())
  end

  defp load_hooks(socket) do
    path = ConfigManager.hooks_file()

    socket
    |> assign(:hooks_file, path)
  end

  defp provider_rows(providers) when is_map(providers) do
    providers
    |> Enum.sort_by(fn {id, provider} -> {String.downcase(provider["name"] || id), id} end)
    |> Enum.map(fn {id, provider} -> %{id: id, provider: provider} end)
  end

  defp provider_rows(_providers), do: []

  defp credential_rows(credentials) when is_map(credentials) do
    credentials
    |> Enum.sort_by(fn {id, credential} -> {String.downcase(credential["name"] || id), id} end)
    |> Enum.map(fn {id, credential} -> %{id: id, credential: credential} end)
  end

  defp credential_rows(_credentials), do: []

  defp mcp_server_rows(servers) when is_map(servers) do
    servers
    |> Enum.sort_by(fn {id, _server} -> id end)
    |> Enum.map(fn {id, server} -> %{id: id, server: server} end)
  end

  defp mcp_server_rows(_servers), do: []

  defp filter_skills(skills, query) do
    query = (query || "") |> to_string() |> String.trim() |> String.downcase()

    if query == "" do
      skills
    else
      Enum.filter(skills, fn skill ->
        skill
        |> skill_search_text()
        |> String.contains?(query)
      end)
    end
  end

  defp skill_search_text(skill) do
    [
      skill.name,
      skill.description,
      skill.source_id,
      if(local_skill?(skill), do: "local", else: "remote"),
      if(skill.enabled?, do: "enabled", else: "disabled"),
      skill_invocation(skill),
      if(skill.disable_model_invocation? == true, do: "disable-model-invocation"),
      if(local_skill?(skill) and not skill.disable_model_invocation?, do: "model")
    ]
    |> Enum.join(" ")
    |> String.downcase()
  end

  defp local_skill?(%Skills.Skill{}), do: true
  defp local_skill?(_skill), do: false

  defp selectable_skill?(%{status: status}), do: status == "ready"
  defp selectable_skill?(%Skills.Skill{}), do: true

  defp skill_invocation(%{manual_only?: false, disable_model_invocation?: false}), do: "Model"
  defp skill_invocation(%{manual_only?: false}), do: "—"
  defp skill_invocation(_skill), do: "Manual"

  defp skill_disable_model_invocation(%{disable_model_invocation?: value})
       when is_boolean(value),
       do: to_string(value)

  defp skill_disable_model_invocation(_skill), do: "—"

  defp skill_status_message(name, true), do: "#{name} enabled"
  defp skill_status_message(name, false), do: "#{name} disabled"

  defp bulk_skill_status_message([name], enabled?), do: skill_status_message(name, enabled?)

  defp bulk_skill_status_message(names, true), do: "#{length(names)} skills enabled"
  defp bulk_skill_status_message(names, false), do: "#{length(names)} skills disabled"

  defp credential_select_options(credentials) do
    [
      {"", "No Key Selected"}
      | Enum.map(credential_rows(credentials), &{&1.id, &1.credential["name"] || &1.id})
    ]
  end

  defp provider_api_options do
    [
      {"anthropic", "Anthropic"},
      {"openai", "OpenAI Responses"}
    ]
  end

  defp provider_auth_type_options do
    [
      {"x-api-key", "x-api-key"},
      {"bearer", "Bearer Token"},
      {"custom_header", "Custom Header"}
    ]
  end

  defp format_api_type("anthropic"), do: "Anthropic"
  defp format_api_type("openai"), do: "OpenAI Responses"
  defp format_api_type("openai-responses"), do: "OpenAI Responses"
  defp format_api_type(value), do: blank_fallback(value, "-")

  defp credential_name(_credentials, id) when id in [nil, ""], do: "No Key Selected"

  defp credential_name(credentials, id) when is_map(credentials) do
    case credentials[id] do
      %{"name" => name} when is_binary(name) and name != "" -> name
      _ -> id
    end
  end

  defp credential_name(_credentials, id), do: id || "No Key Selected"

  defp blank_fallback(value, fallback) when value in [nil, ""], do: fallback
  defp blank_fallback(value, _fallback), do: value

  defp credential_key_preview(value) when value in [nil, ""], do: "Not set"

  defp credential_key_preview(value) do
    value = to_string(value)
    "********" <> String.slice(value, -4, 4)
  end

  defp blank_provider_form do
    %{
      "mode" => "new",
      "id" => "",
      "name" => "New Provider",
      "api_type" => "anthropic",
      "credential_id" => "",
      "auth_type" => "x-api-key",
      "auth_header_name" => "",
      "kind" => "custom",
      "service_origin" => "",
      "base_url" => "https://api.anthropic.com"
    }
  end

  defp provider_form_from_config(id, provider) do
    api_type = provider["api_type"] || "anthropic"
    auth_type = normalize_provider_auth_type(provider["auth_type"], default_auth_type(api_type))

    blank_provider_form()
    |> Map.merge(%{
      "mode" => "edit",
      "id" => id,
      "name" => provider["name"] || "",
      "api_type" => api_type,
      "credential_id" => provider["credential_id"] || "",
      "auth_type" => auth_type,
      "auth_header_name" =>
        normalize_provider_auth_header_name(auth_type, provider["auth_header_name"]),
      "kind" => provider["kind"] || "custom",
      "service_origin" => provider["service_origin"] || "",
      "base_url" => provider["base_url"] || ""
    })
  end

  defp save_provider_form(%{"mode" => "edit", "id" => id} = form)
       when is_binary(id) and id != "" do
    with :ok <- validate_provider_form(form),
         do: ConfigManager.update_provider(id, provider_form_updates(form))
  end

  defp save_provider_form(form) do
    with :ok <- validate_provider_form(form),
         do: ConfigManager.add_provider(provider_form_updates(form))
  end

  defp validate_provider_form(%{"api_type" => api_type})
       when api_type not in ["anthropic", "openai"],
       do: {:error, :unsupported_provider_api}

  defp validate_provider_form(%{"kind" => "backplane"} = form) do
    origin = String.trim(form["service_origin"] || "")
    uri = URI.parse(origin)

    if Providers.valid_http_url?(origin) and uri.path in [nil, "", "/"] and is_nil(uri.query),
      do: :ok,
      else: {:error, :invalid_service_origin}
  end

  defp validate_provider_form(_), do: :ok

  defp provider_form_updates(form) do
    auth_type =
      normalize_provider_auth_type(form["auth_type"], default_auth_type(form["api_type"]))

    %{
      "name" => trim_form_value(form["name"]),
      "api_type" => normalize_provider_api_type(form["api_type"]),
      "credential_id" => form["credential_id"] || "",
      "auth_type" => auth_type,
      "auth_header_name" =>
        normalize_provider_auth_header_name(auth_type, form["auth_header_name"]),
      "kind" => form["kind"] || "custom",
      "service_origin" => trim_form_value(form["service_origin"]),
      "base_url" => trim_form_value(form["base_url"])
    }
  end

  defp normalize_provider_api_type("openai-responses"), do: "openai"
  defp normalize_provider_api_type(api_type), do: api_type

  defp normalize_provider_form(form) do
    api_type = normalize_provider_api_type(form["api_type"])
    auth_type = normalize_provider_auth_type(form["auth_type"], default_auth_type(api_type))

    form
    |> Map.put("api_type", api_type)
    |> Map.put("auth_type", auth_type)
    |> Map.put(
      "auth_header_name",
      normalize_provider_auth_header_name(auth_type, form["auth_header_name"])
    )
  end

  defp default_auth_type(api_type)
       when api_type in ["openai", "openai-responses"],
       do: "bearer"

  defp default_auth_type(_api_type), do: "x-api-key"

  defp maybe_update_default_auth_type(current_form, params) do
    current_api_type = normalize_provider_api_type(current_form["api_type"])
    next_api_type = normalize_provider_api_type(params["api_type"] || current_api_type)

    current_auth_type =
      normalize_provider_auth_type(current_form["auth_type"], default_auth_type(current_api_type))

    submitted_auth_type =
      normalize_provider_auth_type(params["auth_type"], current_auth_type)

    current_default? = current_auth_type == default_auth_type(current_api_type)
    submitted_current? = submitted_auth_type == current_auth_type

    if current_api_type != next_api_type and current_default? and submitted_current? do
      Map.put(params, "auth_type", default_auth_type(next_api_type))
    else
      params
    end
  end

  defp normalize_provider_auth_type(value, fallback) do
    normalize_provider_auth_type_value(value) || normalize_provider_auth_type_value(fallback) ||
      "x-api-key"
  end

  defp normalize_provider_auth_type_value(value) when is_atom(value) do
    value
    |> Atom.to_string()
    |> normalize_provider_auth_type_value()
  end

  defp normalize_provider_auth_type_value(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "x-api-key" -> "x-api-key"
      "x_api_key" -> "x-api-key"
      "bearer" -> "bearer"
      "bearer_token" -> "bearer"
      "bearer token" -> "bearer"
      "custom" -> "custom_header"
      "custom_header" -> "custom_header"
      "custom header" -> "custom_header"
      _ -> nil
    end
  end

  defp normalize_provider_auth_type_value(_value), do: nil

  defp normalize_provider_auth_header_name("custom_header", value), do: trim_form_value(value)
  defp normalize_provider_auth_header_name(_auth_type, _value), do: ""

  defp provider_saved_message(%{"mode" => "new"}), do: "Provider created"
  defp provider_saved_message(_form), do: "Provider updated"

  defp blank_credential_form do
    %{
      "mode" => "new",
      "id" => "",
      "name" => "New Key",
      "key" => ""
    }
  end

  defp credential_form_from_config(id, credential) do
    blank_credential_form()
    |> Map.merge(%{
      "mode" => "edit",
      "id" => id,
      "name" => credential["name"] || "",
      "key" => credential["key"] || ""
    })
  end

  defp save_credential_form(%{"mode" => "edit", "id" => id} = form)
       when is_binary(id) and id != "" do
    ConfigManager.update_credential(id, credential_form_updates(form))
  end

  defp save_credential_form(form) do
    updates = credential_form_updates(form)
    ConfigManager.add_credential(updates["name"], updates["key"])
  end

  defp credential_form_updates(form) do
    %{
      "name" => trim_form_value(form["name"]),
      "key" => form["key"] || ""
    }
  end

  defp credential_saved_message(%{"mode" => "new"}), do: "Credential created"
  defp credential_saved_message(_form), do: "Credential updated"

  defp trim_form_value(value) when is_binary(value), do: String.trim(value)
  defp trim_form_value(_value), do: ""

  defp blank_mcp_form do
    %{
      "mode" => "new",
      "original_id" => "",
      "id" => "server_#{System.unique_integer([:positive])}",
      "type" => "stdio",
      "command" => "",
      "source" => "standalone",
      "provider_id" => "",
      "override_enabled" => "false",
      "url_override" => "",
      "url" => "",
      "auth_type" => "",
      "auth_header_name" => "",
      "auth_value" => "",
      "auth_credential_id" => "",
      "args" => [blank_pair_row()],
      "env" => [blank_pair_row()],
      "headers" => [blank_pair_row()]
    }
  end

  defp mcp_form_from_server(id, server) do
    type = normalize_mcp_type(server["type"])
    headers = server["headers"] || %{}
    auth_type = normalize_mcp_auth_type(server["authType"] || infer_mcp_auth_type(headers))
    auth_header_name = mcp_auth_header_name(auth_type, server["authHeaderName"])

    {auth_header_key, auth_header_value} =
      mcp_auth_header_entry(headers, auth_type, auth_header_name)

    auth_row = mcp_auth_row_from_header_value(auth_type, auth_header_value)

    visible_headers =
      if auth_header_key == "", do: headers, else: Map.delete(headers, auth_header_key)

    %{
      "mode" => "edit",
      "original_id" => id,
      "id" => id,
      "type" => type,
      "command" => server["command"] || "",
      "source" => if(server["providerId"], do: "provider", else: "standalone"),
      "provider_id" => server["providerId"] || "",
      "override_enabled" => if(server["urlOverride"] not in [nil, ""], do: "true", else: "false"),
      "url_override" => server["urlOverride"] || "",
      "url" => server["url"] || "",
      "auth_type" => auth_type,
      "auth_header_name" => auth_header_name,
      "auth_value" => auth_row["value"],
      "auth_credential_id" => auth_row["credential_id"],
      "args" => args_to_pair_rows(server["args"] || []),
      "env" => map_to_pair_rows(server["env"] || %{}),
      "headers" => map_to_pair_rows(visible_headers)
    }
  end

  defp merge_mcp_form_params(form, params) do
    form
    |> Map.merge(
      Map.take(params, [
        "mode",
        "original_id",
        "id",
        "command",
        "url",
        "source",
        "provider_id",
        "override_enabled",
        "url_override",
        "auth_type",
        "auth_header_name",
        "auth_value",
        "auth_credential_id"
      ])
    )
    |> Map.put("type", normalize_mcp_type(params["type"] || form["type"]))
    |> merge_pair_rows(params, "args")
    |> merge_pair_rows(params, "env")
    |> merge_pair_rows(params, "headers")
    |> normalize_mcp_auth_form()
  end

  defp merge_pair_rows(form, params, field) do
    if Map.has_key?(params, field) do
      Map.put(form, field, pair_rows_from_params(params[field]))
    else
      form
    end
  end

  defp update_mcp_pair_rows(nil, field, fun) do
    blank_mcp_form()
    |> update_mcp_pair_rows(field, fun)
  end

  defp update_mcp_pair_rows(form, field, fun) when field in ["args", "env", "headers"] do
    rows =
      form
      |> Map.get(field, [])
      |> ensure_pair_rows()
      |> fun.()
      |> ensure_pair_rows()

    Map.put(form, field, rows)
  end

  defp update_mcp_pair_rows(form, _field, _fun), do: form

  defp mcp_server_updates(form) do
    id = form["id"] |> to_string() |> String.trim()
    type = normalize_mcp_type(form["type"])

    cond do
      id == "" ->
        {:error, :invalid_id}

      type == "http" and form["source"] == "provider" ->
        with {:ok, _} <- Providers.resolve_service(form["provider_id"], :mcp),
             true <-
               form["override_enabled"] != "true" or
                 Providers.valid_http_url?(String.trim(form["url_override"] || "")) do
          {:ok, mcp_server_updates_for_type(id, type, form)}
        else
          _ -> {:error, :provider_unavailable}
        end

      true ->
        {:ok, mcp_server_updates_for_type(id, type, form)}
    end
  end

  defp mcp_server_updates_for_type(id, "http", %{"source" => "provider"} = form) do
    %{"id" => id, "type" => "http", "providerId" => form["provider_id"]}
    |> then(fn server ->
      if form["override_enabled"] == "true",
        do: Map.put(server, "urlOverride", String.trim(form["url_override"] || "")),
        else: server
    end)
  end

  defp mcp_server_updates_for_type(id, "http", form) do
    headers =
      form["headers"]
      |> map_from_pair_rows()
      |> put_mcp_auth_header(form)

    %{
      "id" => id,
      "type" => "http",
      "url" => String.trim(form["url"] || ""),
      "headers" => headers
    }
    |> put_mcp_auth_metadata(form)
  end

  defp mcp_server_updates_for_type(id, "stdio", form) do
    %{
      "id" => id,
      "type" => "stdio",
      "command" => String.trim(form["command"] || ""),
      "args" => args_from_pair_rows(form["args"]),
      "env" => map_from_pair_rows(form["env"])
    }
  end

  defp save_mcp_server_form(%{"mode" => "new"}, updates) do
    if Map.has_key?(ConfigManager.list_mcp_servers(), updates["id"]) do
      {:error, :id_conflict}
    else
      ConfigManager.put_mcp_server(updates["id"], Map.drop(updates, ["id"]))
    end
  end

  defp save_mcp_server_form(%{"original_id" => original_id}, updates) do
    updates =
      Map.merge(
        %{"providerId" => nil, "urlOverride" => nil, "authType" => nil, "authHeaderName" => nil},
        updates
      )

    ConfigManager.update_mcp_server(original_id, updates)
  end

  defp save_mcp_server_form(_form, updates), do: save_mcp_server_form(%{"mode" => "new"}, updates)

  defp blank_pair_row, do: %{"key" => "", "value" => "", "credential_id" => ""}

  defp ensure_pair_rows(rows) do
    rows =
      rows
      |> List.wrap()
      |> Enum.reject(&is_nil/1)

    if rows == [], do: [blank_pair_row()], else: rows
  end

  defp pair_rows_from_params(nil), do: [blank_pair_row()]

  defp pair_rows_from_params(params) do
    keys = list_param(params["key"])
    values = list_param(params["value"])
    credential_ids = list_param(params["credential_id"])
    count = Enum.max([length(keys), length(values), length(credential_ids), 1])

    Enum.map(0..(count - 1), fn index ->
      %{
        "key" => Enum.at(keys, index, ""),
        "value" => Enum.at(values, index, ""),
        "credential_id" => Enum.at(credential_ids, index, "")
      }
    end)
  end

  defp list_param(value) when is_list(value), do: value
  defp list_param(nil), do: []
  defp list_param(value), do: [value]

  defp args_to_pair_rows(args) do
    args
    |> List.wrap()
    |> Enum.chunk_every(2, 2, [""])
    |> Enum.map(fn [key, value] -> pair_row_from_value(key, value) end)
    |> ensure_pair_rows()
  end

  defp map_to_pair_rows(values) when is_map(values) do
    values
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map(fn {key, value} -> pair_row_from_value(key, value) end)
    |> ensure_pair_rows()
  end

  defp map_to_pair_rows(_values), do: [blank_pair_row()]

  defp pair_row_from_value(key, value) do
    case credential_id_from_value(value) do
      nil ->
        %{"key" => to_string(key), "value" => to_string(value || ""), "credential_id" => ""}

      credential_id ->
        %{"key" => to_string(key), "value" => "", "credential_id" => credential_id}
    end
  end

  defp credential_id_from_value(value) when is_binary(value) do
    case Regex.run(@credential_ref_regex, value) do
      [_, credential_id] -> credential_id
      _ -> nil
    end
  end

  defp credential_id_from_value(_value), do: nil

  defp args_from_pair_rows(rows) do
    rows
    |> ensure_pair_rows()
    |> Enum.flat_map(fn row ->
      key = String.trim(row["key"] || "")
      value = pair_row_value(row)

      cond do
        key == "" and value == "" -> []
        key == "" -> [value]
        value == "" -> [key]
        true -> [key, value]
      end
    end)
  end

  defp map_from_pair_rows(rows) do
    rows
    |> ensure_pair_rows()
    |> Enum.reduce(%{}, fn row, acc ->
      key = String.trim(row["key"] || "")

      if key == "" do
        acc
      else
        Map.put(acc, key, pair_row_value(row))
      end
    end)
  end

  defp pair_row_value(row) do
    credential_id = String.trim(row["credential_id"] || "")

    if credential_id == "" do
      String.trim(row["value"] || "")
    else
      "{{credential:#{credential_id}}}"
    end
  end

  defp mcp_auth_type_options do
    [
      {"", "None"},
      {"x-api-key", "x-api-key"},
      {"bearer", "Bearer Token"},
      {"custom_header", "Custom Header"}
    ]
  end

  defp mcp_auth_enabled?(form) do
    normalize_mcp_auth_type(form["auth_type"]) != ""
  end

  defp mcp_auth_credential_selected?(form) do
    String.trim(form["auth_credential_id"] || "") != ""
  end

  defp normalize_mcp_auth_form(form) do
    auth_type = normalize_mcp_auth_type(form["auth_type"])

    form
    |> Map.put("auth_type", auth_type)
    |> Map.put("auth_header_name", mcp_auth_header_name(auth_type, form["auth_header_name"]))
    |> Map.put("auth_value", String.trim(form["auth_value"] || ""))
    |> Map.put("auth_credential_id", String.trim(form["auth_credential_id"] || ""))
  end

  defp normalize_mcp_auth_type(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "x-api-key" -> "x-api-key"
      "x_api_key" -> "x-api-key"
      "bearer" -> "bearer"
      "bearer_token" -> "bearer"
      "bearer token" -> "bearer"
      "custom" -> "custom_header"
      "custom_header" -> "custom_header"
      "custom header" -> "custom_header"
      _ -> ""
    end
  end

  defp normalize_mcp_auth_type(_value), do: ""

  defp mcp_auth_header_name("x-api-key", _header_name), do: "x-api-key"
  defp mcp_auth_header_name("bearer", _header_name), do: "Authorization"
  defp mcp_auth_header_name("custom_header", header_name), do: String.trim(header_name || "")
  defp mcp_auth_header_name(_auth_type, _header_name), do: ""

  defp mcp_auth_header_entry(headers, auth_type, auth_header_name) do
    case mcp_header_entry(headers, mcp_auth_header_name(auth_type, auth_header_name)) do
      nil -> {"", ""}
      entry -> entry
    end
  end

  defp mcp_header_entry(_headers, ""), do: nil

  defp mcp_header_entry(headers, header_name) do
    header_name = String.downcase(header_name)

    Enum.find(headers, fn {key, _value} ->
      key |> to_string() |> String.downcase() == header_name
    end)
  end

  defp infer_mcp_auth_type(headers) do
    cond do
      match?({_key, "Bearer " <> _token}, mcp_header_entry(headers, "Authorization")) ->
        "bearer"

      mcp_header_entry(headers, "x-api-key") != nil ->
        "x-api-key"

      true ->
        ""
    end
  end

  defp mcp_auth_row_from_header_value("bearer", "Bearer " <> value) do
    pair_row_from_value("", value)
  end

  defp mcp_auth_row_from_header_value(_auth_type, value), do: pair_row_from_value("", value)

  defp put_mcp_auth_header(headers, form) do
    auth_type = normalize_mcp_auth_type(form["auth_type"])
    header_name = mcp_auth_header_name(auth_type, form["auth_header_name"])
    value = mcp_auth_header_value(auth_type, form)

    cond do
      auth_type == "" -> headers
      header_name == "" -> headers
      value == "" -> headers
      true -> Map.put(headers, header_name, value)
    end
  end

  defp mcp_auth_header_value(auth_type, form) do
    value =
      case String.trim(form["auth_credential_id"] || "") do
        "" -> String.trim(form["auth_value"] || "")
        credential_id -> "{{credential:#{credential_id}}}"
      end

    case {auth_type, value} do
      {_auth_type, ""} -> ""
      {"bearer", value} -> "Bearer #{value}"
      {_auth_type, value} -> value
    end
  end

  defp put_mcp_auth_metadata(updates, form) do
    auth_type = normalize_mcp_auth_type(form["auth_type"])
    header_name = mcp_auth_header_name(auth_type, form["auth_header_name"])

    if auth_type == "" do
      updates
    else
      updates
      |> Map.put("authType", auth_type)
      |> Map.put("authHeaderName", header_name)
    end
  end

  defp normalize_mcp_type(type) when type in ["http", "streamable-http", "sse"], do: "http"
  defp normalize_mcp_type(_type), do: "stdio"

  defp mcp_server_summary(%{"type" => "http", "url" => url}), do: "http: #{url}"

  defp mcp_server_summary(%{"type" => "stdio", "command" => command, "args" => args}) do
    [command | args || []]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  defp mcp_server_summary(%{"providerId" => id} = server) do
    case Providers.resolve_service(id, :mcp) do
      {:ok, service} -> "http: " <> (server["urlOverride"] || service.url)
      _ -> "Provider unavailable"
    end
  end

  defp mcp_server_summary(_server), do: "Unavailable configuration"

  defp save_title_settings(titles, socket) do
    config = ConfigManager.get_config() |> Map.put("session_titles", titles)

    case ConfigManager.save_config(config) do
      {:ok, _config} ->
        {:noreply,
         socket |> reload_current_settings_data() |> put_flash(:info, "Title settings saved.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Unable to save title settings.")}
    end
  end
end
