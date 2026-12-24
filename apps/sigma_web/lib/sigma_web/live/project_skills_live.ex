defmodule Sigma.Web.ProjectSkillsLive do
  use Sigma.Web, :live_view

  alias Phoenix.LiveView.AsyncResult
  alias Sigma.Agent.PluginInventory
  alias Sigma.Session.{RepoManager, Skills}
  alias Sigma.Session.Skills.Facade
  alias Sigma.Web.{SettingsDataGrid, SkillDiagnosticRows, SkillSelection}
  import Sigma.Web.ProjectSidebar

  @empty_skills %{skills: [], diagnostics: []}

  @impl true
  def mount(%{"repository" => encoded_repository}, _session, socket) do
    case fetch_registered_repo(encoded_repository) do
      {:ok, workdir, _repo} ->
        {:ok,
         socket
         |> assign(:active_tab, :repository)
         |> assign(:workdir, workdir)
         |> assign(:encoded_repository, encoded_repository)
         |> assign(:tab, :project)
         |> assign(:skills_query, %{})
         |> assign(:selected_skill_ids, MapSet.new())
         |> assign(:project_skills, @empty_skills)
         |> assign(:skills_result, @empty_skills)
         |> assign(:project_skill_count, 0)
         |> assign(:project_skill_total, 0)
         |> assign(:global_skill_count, 0)
         |> assign(:global_skill_total, 0)
         |> assign(:remote_skill_sources, [])
         |> assign(:skill_inventory, AsyncResult.loading())}

      {:error, :unknown_repository} ->
        {:ok, redirect_unknown_repository(socket)}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    tab = normalize_tab(params["tab"])
    workdir = socket.assigns.workdir
    project = Skills.list_repository(workdir)

    {:noreply,
     socket
     |> assign(:tab, tab)
     |> assign(:skills_query, %{})
     |> assign(:selected_skill_ids, MapSet.new())
     |> assign(:project_skills, project)
     |> assign(:project_skill_count, count_enabled_skills(project))
     |> assign(:project_skill_total, count_skills(project))
     |> assign(:remote_skill_sources, Facade.remote_sources())
     |> maybe_assign_skill_inventory(workdir)}
  end

  @impl true
  def render(assigns) do
    assigns = skill_view_assigns(assigns)

    ~H"""
    <div class="flex min-h-[calc(100dvh-4rem)] flex-col md:flex-row">
      <.project_sidebar
        workdir={@workdir}
        encoded_repository={@encoded_repository}
        active_item={:skills}
      />

      <main class="min-w-0 flex-1 bg-surface p-4 font-sans text-on-surface md:p-8">
        <div class="w-full">
          <div class="mb-6 border-b border-outline-variant pb-6">
            <h1 class="font-display text-4xl font-bold">Project Skills</h1>
            <p class="text-on-surface-variant mt-2 text-lg">
              Skills available to sessions in this repository.
            </p>
          </div>

          <div class="flex flex-wrap items-center gap-2 mb-6">
            <.dm_link
              patch={~p"/repository/#{@encoded_repository}/skills"}
              class={"btn btn-sm #{if @tab == :project, do: "btn-primary", else: "btn-ghost"}"}
            >
              <div class="flex items-center gap-2">
                <%!-- WORKAROUND(upstream): duskmoon-dev/design#9. Use folder-code when published. --%>
                <.dm_icon name="ui:folder" class="w-4 h-4" />
                <span>Project Skills</span>
                <span class="badge badge-sm badge-ghost">
                  {@project_skill_count} / {@project_skill_total}
                </span>
              </div>
            </.dm_link>
            <.dm_link
              patch={~p"/repository/#{@encoded_repository}/skills?tab=global"}
              class={"btn btn-sm #{if @tab == :global, do: "btn-primary", else: "btn-ghost"}"}
            >
              <div class="flex items-center gap-2">
                <.dm_icon name="ui:globe" class="w-4 h-4" />
                <span>Global Skills</span>
                <span class="badge badge-sm badge-ghost">
                  {if @skill_inventory.ok?,
                    do: "#{@global_skill_count} / #{@global_skill_total}",
                    else: "…"}
                </span>
              </div>
            </.dm_link>
          </div>

          <SettingsDataGrid.action_icons />
          <.project_skills_tab_content {assigns} />

          <div :if={@remote_skill_sources != []} id="remote-skill-sources" class="mt-6 border-t border-outline-variant pt-4">
            <h2 class="text-sm font-bold text-on-surface">Remote sources</h2>
            <ul class="mt-2 space-y-1 text-sm text-on-surface-variant">
              <li :for={source <- @remote_skill_sources}>
                <span class="font-medium text-on-surface">{source.name}</span>
                <span class="font-mono text-xs">{source.source_id}</span>
                <span>{source.status}</span>
                <.live_component
                  :if={source.status == "configured"}
                  module={Sigma.Web.ProjectRemoteSkillsComponent}
                  id={"project-remote-skills-" <> Base.url_encode64(source.source_id, padding: false)}
                  source_id={source.source_id}
                />
              </li>
            </ul>
          </div>

        </div>
      </main>
    </div>
    """
  end

  defp project_skills_tab_content(%{tab: :global} = assigns) do
    assigns = prepare_skill_table(assigns)

    ~H"""
    <div class="space-y-6">
      <p class="text-sm text-on-surface-variant">
        Skills inherit their global status until you override it for this project. Use
        <.dm_link navigate={~p"/settings/skills"} class="link link-primary">
          Settings → Skills
        </.dm_link>
        to enable or disable skills globally.
      </p>
      <div
        :if={!@skill_inventory.ok? and is_nil(@skill_inventory.failed)}
        class="flex items-center gap-3 rounded-xl border border-outline-variant bg-surface-container-low p-4 text-sm text-on-surface-variant"
      >
        <.dm_loading_spinner size="sm" />
        <span>Loading global skills...</span>
      </div>
      <div
        :if={@skill_inventory.failed}
        class="rounded-xl border border-error/30 bg-error/10 p-4 text-sm text-error"
      >
        Could not load global skills.
      </div>
      <div :if={@skill_inventory.ok?}>
        <.skills_toolbar {assigns} />
        <.skills_table {assigns} />
      </div>
    </div>
    """
  end

  defp project_skills_tab_content(%{tab: :project} = assigns) do
    assigns = prepare_skill_table(assigns)

    ~H"""
    <div class="space-y-6">
      <p class="text-sm text-on-surface-variant">
        Repository skills are enabled by default. Changes apply only to this project.
      </p>
      <.skills_toolbar {assigns} />
      <.skills_table {assigns} />
    </div>
    """
  end

  defp skills_toolbar(assigns) do
    ~H"""
    <div
      :if={!Enum.empty?(@skills_result.skills)}
      class="flex flex-wrap items-center gap-2"
    >
      <span class="text-xs font-medium text-on-surface-variant">
        {@shown_skills} matches / {@selected_skill_count} selected / {@enabled_skills} enabled
      </span>
      <.dm_btn
        id="project-skills-clear-selection"
        type="button"
        phx-click="clear_skill_selection"
        variant="outline"
        size="sm"
        disabled={@selected_skill_count == 0}
      >
        <:prefix><.dm_icon name="ui:checkbox-unchecked" /></:prefix>
        Clear
      </.dm_btn>
      <.dm_btn
        id="project-skills-enable-selected"
        confirm_title="Enable project skills"
        confirm={"Enable #{@selected_skill_count} selected skills for this project?"}
        confirm_text="Enable"
        type="button"
        phx-click="set_selected_skills_enabled"
        phx-value-enabled="true"
        variant="outline"
        size="sm"
        disabled={@selected_skill_count == 0}
      >
        <:prefix><.dm_icon name="ui:check-circle" /></:prefix>
        Enable selected
      </.dm_btn>
      <.dm_btn
        id="project-skills-disable-selected"
        confirm_title="Disable project skills"
        confirm={"Disable #{@selected_skill_count} selected skills for this project?"}
        confirm_text="Disable"
        type="button"
        phx-click="set_selected_skills_enabled"
        phx-value-enabled="false"
        variant="outline"
        size="sm"
        disabled={@selected_skill_count == 0}
      >
        <:prefix><.dm_icon name="ui:close-circle" /></:prefix>
        Disable selected
      </.dm_btn>
    </div>

    <div
      :if={@rows == []}
      class="rounded-2xl border border-dashed border-outline-variant bg-surface-container-low p-8 text-center"
    >
      <.dm_icon name="ui:sparkles-off" class="w-10 h-10 mx-auto text-on-surface-variant opacity-40 mb-3" />
      <p class="font-semibold text-on-surface">
        {if @tab == :global, do: "No global skills found", else: "No project skills found"}
      </p>
    </div>
    """
  end

  defp skills_table(assigns) do
    ~H"""
    <.live_component
      :if={@rows != []}
      module={SettingsDataGrid}
      id="project-skills-table"
      status_event="toggle_skill"
      reset_key={@tab}
      columns={@columns}
      rows={@rows}
      search={@query}
      track_search={true}
    />
    """
  end

  # Shared table-state computation for both tabs.
  defp prepare_skill_table(assigns) do
    query = assigns[:skills_query] || %{}
    selected_skill_ids = assigns[:selected_skill_ids] || MapSet.new()
    skills = assigns.skills_result.skills

    scope = if assigns.tab == :project, do: "Repository", else: "Local"

    rows =
      SkillDiagnosticRows.rows(assigns.skills_result.diagnostics, scope) ++
        skill_grid_rows(skills, selected_skill_ids)

    columns = skill_grid_columns()

    assign(assigns,
      query: query,
      rows: rows,
      columns: columns,
      shown_skills: length(SettingsDataGrid.matching_rows(rows, columns, query)),
      selected_skill_count: MapSet.size(selected_skill_ids),
      enabled_skills: Enum.count(skills, & &1.enabled?)
    )
  end

  @impl true
  def handle_info(
        {:settings_grid_search, "project-skills-table", tab, keyword},
        %{assigns: %{tab: tab}} = socket
      ),
      do: {:noreply, assign(socket, :skills_query, keyword)}

  def handle_info({:settings_grid_search, "project-skills-table", _, _}, socket),
    do: {:noreply, socket}

  @impl true
  def handle_event(
        "toggle_skill_selection",
        %{"source-id" => source_id, "skill-id" => skill_id, "selected" => selected},
        socket
      ) do
    selection =
      SkillSelection.set(
        socket.assigns.selected_skill_ids,
        [{source_id, skill_id}],
        selected == "true"
      )

    {:noreply, assign(socket, :selected_skill_ids, selection)}
  end

  @impl true
  def handle_event("toggle_visible_skill_selection", %{"selected" => selected}, socket) do
    visible =
      current_skills_result(socket).skills
      |> selectable_matches(socket.assigns.skills_query)

    selection = SkillSelection.set(socket.assigns.selected_skill_ids, visible, selected == "true")
    {:noreply, assign(socket, :selected_skill_ids, selection)}
  end

  @impl true
  def handle_event("clear_skill_selection", _, socket) do
    {:noreply, assign(socket, :selected_skill_ids, MapSet.new())}
  end

  @impl true
  def handle_event("toggle_skill", %{"key" => key, "enabled" => enabled}, socket)
      when enabled in ["true", "false", "inherit"] do
    case Enum.find(current_skills_result(socket).skills, &(SkillSelection.dom_key(&1) == key)) do
      nil ->
        {:noreply, socket}

      skill ->
        value = if enabled == "inherit", do: :inherit, else: enabled == "true"
        save_availability(socket, [skill], value, skill_status_message(skill.name, value))
    end
  end

  @impl true
  def handle_event("set_selected_skills_enabled", %{"enabled" => enabled}, socket)
      when enabled in ["true", "false"] do
    enabled? = enabled == "true"
    selected = socket.assigns.selected_skill_ids

    skills =
      Enum.filter(
        current_skills_result(socket).skills,
        &MapSet.member?(selected, Skills.identity(&1))
      )

    save_availability(
      assign(socket, :selected_skill_ids, MapSet.new()),
      skills,
      enabled?,
      bulk_skill_status_message(skills, enabled?)
    )
  end

  defp save_availability(socket, [], _, message),
    do: {:noreply, put_flash(socket, :info, message)}

  defp save_availability(socket, skills, value, message) do
    {plugins, local} = Enum.split_with(skills, &(&1.source == :plugin))
    value = if socket.assigns.tab == :project and value == true, do: :inherit, else: value

    case RepoManager.set_availability(
           socket.assigns.workdir,
           Enum.map(local, & &1.name),
           Enum.map(plugins, & &1.component_key),
           value
         ) do
      {:ok, _repo} -> {:noreply, socket |> reload_skills() |> put_flash(:info, message)}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Could not update project skills.")}
    end
  end

  defp reload_skills(%{assigns: %{workdir: workdir}} = socket) do
    project = Skills.list_repository(workdir)

    socket
    |> assign(:project_skills, project)
    |> assign(:project_skill_count, count_enabled_skills(project))
    |> assign(:project_skill_total, count_skills(project))
    |> assign_skill_inventory(workdir)
  end

  defp maybe_assign_skill_inventory(socket, workdir) do
    case socket.assigns.skill_inventory do
      %AsyncResult{ok?: true} -> socket
      _ -> assign_skill_inventory(socket, workdir)
    end
  end

  defp assign_skill_inventory(socket, workdir) do
    assign_async(socket, :skill_inventory, fn ->
      {:ok, %{skill_inventory: load_skill_results(workdir)}}
    end)
  end

  defp skill_view_assigns(assigns) do
    inventory = assigns.skill_inventory
    project = assigns.project_skills || @empty_skills
    tab = assigns.tab

    {global, global_ready?} =
      case inventory do
        %AsyncResult{ok?: true, result: %{global: global}} -> {global, true}
        _ -> {@empty_skills, false}
      end

    skills_result = if tab == :global, do: global, else: project

    assigns
    |> assign(:skills_result, skills_result)
    |> assign(:global_skill_count, if(global_ready?, do: count_enabled_skills(global), else: 0))
    |> assign(:global_skill_total, if(global_ready?, do: count_skills(global), else: 0))
  end

  defp current_skills_result(socket) do
    skill_view_assigns(socket.assigns).skills_result
  end

  defp load_skill_results(workdir) do
    global = Skills.list_global_for_repository(workdir)
    plugin_inventory = PluginInventory.skills(workdir)

    %{
      project: Skills.list_repository(workdir),
      global: %{
        global
        | skills: global.skills ++ plugin_inventory.skills,
          diagnostics: global.diagnostics ++ plugin_inventory.diagnostics
      }
    }
  end

  defp count_skills(%{skills: skills}), do: length(skills)

  defp count_enabled_skills(%{skills: skills}), do: Enum.count(skills, & &1.enabled?)

  defp normalize_tab("global"), do: :global
  defp normalize_tab(_), do: :project

  defp fetch_registered_repo(encoded_repository) do
    with {:ok, workdir} <- Base.url_decode64(encoded_repository, padding: false),
         %{} = repo <- RepoManager.get_repo(workdir) do
      {:ok, Path.expand(repo["path"]), repo}
    else
      _ -> {:error, :unknown_repository}
    end
  end

  defp redirect_unknown_repository(socket) do
    socket
    |> put_flash(:error, "Repository is not registered.")
    |> redirect(to: ~p"/")
  end

  defp skill_grid_rows(skills, selected_skill_ids) do
    Enum.map(skills, fn skill ->
      from_plugin? = skill.source == :plugin

      %{
        id: SkillSelection.dom_key(skill),
        name: skill.name,
        source_id: skill.source_id,
        source_label: if(from_plugin?, do: "Plugin: #{skill.plugin_name}", else: skill.source_id),
        from_plugin: from_plugin?,
        skill_id: skill.skill_id,
        description: skill.description,
        enabled: if(skill.enabled?, do: "Enabled", else: "Disabled"),
        disable_model_invocation: to_string(skill.disable_model_invocation?),
        selectable: true,
        overridden: skill.overridden?,
        scope:
          cond do
            skill.source == :repository -> "Repository"
            skill.overridden? -> "Project"
            true -> "Global"
          end,
        selected: MapSet.member?(selected_skill_ids, Skills.identity(skill)),
        search_text: skill_search_text(skill)
      }
    end)
  end

  defp skill_grid_columns do
    [
      SettingsDataGrid.selection_column("project-skills-select-all"),
      SettingsDataGrid.column(:name, "Name", width: 210, renderer: "pluginName", wrap: true),
      SettingsDataGrid.enum_column(:enabled, "Status", ["Enabled", "Disabled", "Unavailable"],
        width: 120
      ),
      SettingsDataGrid.enum_column(:scope, "Setting", ["Global", "Project", "Repository"],
        width: 120
      ),
      SettingsDataGrid.disable_model_invocation_column(),
      SettingsDataGrid.column(:description, "Description",
        minWidth: 320,
        renderer: "skillDescription"
      ),
      SettingsDataGrid.column(:source_label, "Source",
        width: 200,
        renderer: "sourceBadge",
        wrap: true
      ),
      SettingsDataGrid.action_column("skillActions")
    ]
  end

  defp selectable_matches(skills, search) do
    skills
    |> skill_grid_rows(MapSet.new())
    |> SettingsDataGrid.matching_rows(skill_grid_columns(), search)
    |> Enum.filter(& &1.selectable)
    |> Enum.map(&{&1.source_id, &1.skill_id})
  end

  defp skill_search_text(skill) do
    [
      skill.name,
      skill.description,
      skill.source_id,
      if(skill.source == :plugin, do: "plugin #{skill.plugin_name}", else: nil),
      if(skill.enabled?, do: "enabled", else: "disabled"),
      to_string(skill.disable_model_invocation?),
      if(skill.disable_model_invocation?, do: "disable-model-invocation")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp skill_status_message(name, true), do: "#{name} enabled for this project"
  defp skill_status_message(name, false), do: "#{name} disabled for this project"
  defp skill_status_message(name, :inherit), do: "#{name} now follows global settings"

  defp bulk_skill_status_message([], _enabled?), do: "No matching skills"

  defp bulk_skill_status_message(names, true),
    do: "#{length(names)} skills enabled for this project"

  defp bulk_skill_status_message(names, false),
    do: "#{length(names)} skills disabled for this project"
end
