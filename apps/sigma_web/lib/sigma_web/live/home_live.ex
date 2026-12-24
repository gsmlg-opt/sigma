defmodule Sigma.Web.HomeLive do
  use Sigma.Web, :live_view

  alias Sigma.Session.RepoManager

  @impl true
  def mount(_params, _session, socket) do
    repos = RepoManager.list_repos()
    initial_browsing_path = System.user_home!()

    socket =
      socket
      |> assign(:active_tab, :home)
      |> assign(:repos, repos)
      |> assign(:show_add_modal, false)
      |> assign(:workdir, "")
      |> assign(:error, nil)
      |> assign(:browsing_path, initial_browsing_path)
      |> assign(:browser_entries, [])
      |> assign(:show_browser, true)
      |> assign(:repo_name, Path.basename(initial_browsing_path))
      |> assign(:name_touched, false)

    socket =
      if socket.assigns.live_action == :add do
        socket |> update_browser()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="w-full py-12 px-4 text-on-surface md:px-6">
      <div :if={@live_action == :index} class="mb-12 flex flex-wrap items-end justify-between gap-4">
        <div>
          <h1 class="font-display text-5xl font-bold mb-2 tracking-tight text-primary">Repositories</h1>
          <p class="text-on-surface-variant text-lg">Select a project directory to start an agent session.</p>
        </div>
        <.dm_link navigate={~p"/repository/new"} class="btn btn-primary btn-lg" id="add-repo-btn">
          <.dm_icon name="ui:add" class="w-5 h-5" />
          <span>Add Repository</span>
        </.dm_link>
      </div>

      <div :if={@live_action == :index && Enum.empty?(@repos)} class="text-center py-24 bg-surface-container-low rounded-3xl border-2 border-dashed border-outline-variant">
        <.dm_icon name="ui:folder-open" class="w-16 h-12 mx-auto text-on-surface-variant mb-4 opacity-40" />
        <h3 class="text-2xl font-semibold text-on-surface">No repositories added</h3>
        <p class="text-on-surface-variant mt-2 max-w-sm mx-auto">
          Add your first project directory to begin collaborating with ∑.
        </p>
        <.dm_link navigate={~p"/repository/new"} class="btn btn-primary btn-lg mt-8" id="add-first-repo-btn">
          <.dm_icon name="ui:add" class="w-5 h-5" />
          <span>Add First Repository</span>
        </.dm_link>
      </div>

      <div :if={@live_action == :index && !Enum.empty?(@repos)} class="grid grid-cols-[repeat(auto-fill,minmax(0,20rem))] gap-5">
        <.dm_card
          :for={repo <- @repos}
          variant="bordered"
          padding="sm"
          class="h-full group interactive transition-all duration-300 hover:border-primary/50 hover:shadow-xl bg-surface-container-low"
        >
          <:title>
            <div class="flex items-center gap-3 py-1">
              <div class="shrink-0 p-3 bg-primary/10 rounded-xl text-primary group-hover:bg-primary group-hover:text-primary-content transition-colors duration-300">
                <.dm_icon name={if is_git_repo?(repo["path"]), do: "ui:git-branch", else: "ui:folder"} class="w-6 h-6" />
              </div>
              <span class="truncate font-bold text-xl tracking-tight" title={repo["name"]}>{repo["name"]}</span>
            </div>
          </:title>

          <div class="py-3">
            <div class="flex items-center gap-2 text-on-surface-variant opacity-40 mb-1">
               <.dm_icon name="ui:map-pin" class="w-3 h-3" />
               <span class="text-[10px] font-bold uppercase tracking-widest">Local Path</span>
            </div>
            <code class="block rounded-lg border border-outline-variant bg-surface-container p-2 font-mono text-[11px] leading-4 opacity-70" title={repo["path"]}>
              <span class="line-clamp-2 min-h-8 break-all">{repo["path"]}</span>
            </code>
          </div>

          <:action>
            <.dm_link
              navigate={~p"/repository/#{Base.url_encode64(repo["path"], padding: false)}"}
              class="btn btn-primary w-full"
            >
              <span>Open Project</span>
              <.dm_icon name="ui:arrow-right" class="w-4 h-4" />
            </.dm_link>
          </:action>
        </.dm_card>
      </div>

      <!-- Add Project View (New Page) -->
      <div :if={@live_action == :add} class="w-full">
        <div class="mb-8 flex items-center gap-4 text-on-surface">
           <.dm_link navigate={~p"/"} class="btn btn-ghost btn-sm btn-circle">
             <.dm_icon name="ui:arrow-left" class="w-5 h-5" />
           </.dm_link>
           <h1 class="text-3xl font-bold font-display">Add Project Repository</h1>
        </div>

        <.dm_card variant="bordered" shadow="md" class="p-6">
          <div class="flex flex-col h-[600px]">
            <form id="repository-name-form" phx-change="name_change" class="mb-4">
              <.dm_input
                name="name"
                value={@repo_name}
                label="Repository Name"
                placeholder="e.g. my-project"
                helper="Defaults to the directory name. You can rename it later."
                class="w-full"
                size="sm"
              />
            </form>

            <div class="flex items-center gap-2 mb-4 p-2 bg-surface-container-high rounded-lg border border-outline-variant">
              <.dm_btn id="browser-up-btn" phx-click="browser_up" variant="ghost" size="xs">
                <.dm_icon name="ui:arrow-up" class="w-4 h-4" />
              </.dm_btn>
              <div class="text-xs font-mono truncate flex-1 text-on-surface-variant">{@browsing_path}</div>
              <.dm_chip :if={is_git_repo?(@browsing_path)} id="is-git-badge" color="success" size="sm">
                <.dm_icon name="ui:git-branch" class="w-4 h-4" />
              </.dm_chip>
            </div>

            <div class="flex-1 overflow-y-auto border border-outline-variant rounded-xl divide-y divide-outline-variant bg-surface-container-low">
              <div :for={entry <- @browser_entries} 
                   id={"entry-#{Base.encode16(:crypto.hash(:md5, entry.name), case: :lower)}"}
                   phx-click="browser_select" 
                   phx-value-name={entry.name}
                   class="flex items-center gap-3 p-3 hover:bg-primary/5 cursor-pointer group transition-colors text-on-surface">
                <.dm_icon name={if entry.is_dir, do: "ui:folder", else: "ui:file"}
                         class={["w-5 h-5 shrink-0", if(entry.is_dir, do: "text-secondary", else: "text-on-surface-variant opacity-40")]} />
                <span class={"text-sm truncate flex-1 #{if !entry.is_dir, do: "opacity-60"}"}>{entry.name}</span>
                <.dm_icon :if={entry.is_dir} name="ui:chevron-right" class="w-4 h-4 opacity-0 group-hover:opacity-40 transition-opacity" />
              </div>
            </div>

            <div class="mt-6 pt-4 border-t border-outline-variant text-on-surface">
              <p class="text-[10px] opacity-40 mb-2 uppercase tracking-widest font-bold">Selected Path</p>
              <div class="p-3 bg-surface-container rounded-xl border border-outline-variant text-xs font-mono break-all">
                 {@browsing_path}
              </div>
              <div :if={@error} class="text-error text-sm mt-2 flex items-center gap-1 font-medium">
                <.dm_icon name="ui:error-circle" class="w-4 h-4" />
                {@error}
              </div>
            </div>

            <div class="mt-6 flex justify-end gap-3">
               <.dm_link navigate={~p"/"} class="btn btn-ghost">Cancel</.dm_link>
               <.dm_btn id="confirm-add-btn" phx-click="browser_confirm" variant="primary">
                 Add This Directory
               </.dm_btn>
            </div>
          </div>
        </.dm_card>
      </div>

      <div :if={@live_action == :index} class="mt-16 grid grid-cols-1 md:grid-cols-3 gap-8 border-t border-outline-variant pt-12">
        <.dm_card class="h-full">
          <div class="flex flex-col items-center text-center p-6">
            <%!-- TODO(upstream): duskmoon-dev/design#7. Use the lightbulb when published. --%>
            <%!-- WORKAROUND(upstream): duskmoon-dev/design#7. Brain identifies the reasoner meanwhile. --%>
            <.dm_icon name="ui:brain" class="w-8 h-8 text-warning mb-4" />
            <h3 class="font-bold text-lg mb-2">Multi-Turn Reasoner</h3>
            <p class="text-on-surface-variant text-sm leading-relaxed">
              ∑ thinks in steps, explains its plan, and iterates until the task is complete.
            </p>
          </div>
        </.dm_card>
        <.dm_card class="h-full">
          <div class="flex flex-col items-center text-center p-6">
            <.dm_icon name="ui:shield-check" class="w-8 h-8 text-success mb-4" />
            <h3 class="font-bold text-lg mb-2">Human-in-the-Loop</h3>
            <p class="text-on-surface-variant text-sm leading-relaxed">
              Restricted operations like bash commands or file edits require your explicit approval.
            </p>
          </div>
        </.dm_card>
        <.dm_card class="h-full">
          <div class="flex flex-col items-center text-center p-6">
            <.dm_icon name="ui:git-branch" class="w-8 h-8 text-primary mb-4" />
            <h3 class="font-bold text-lg mb-2">Time-Travel Debugging</h3>
            <p class="text-on-surface-variant text-sm leading-relaxed">
              Fork any session at any point to explore multiple solutions simultaneously.
            </p>
          </div>
        </.dm_card>
      </div>
    </div>
    """
  end

  @impl true
  def handle_event("theme_changed", _, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("show_add_modal", _, socket) do
    {:noreply, push_navigate(socket, to: ~p"/repository/new")}
  end

  @impl true
  def handle_event("hide_add_modal", _, socket) do
    {:noreply, push_navigate(socket, to: ~p"/")}
  end

  @impl true
  def handle_event("browser_up", _, socket) do
    parent = Path.dirname(socket.assigns.browsing_path)

    {:noreply,
     socket
     |> assign(browsing_path: parent)
     |> sync_name_with_path()
     |> update_browser()}
  end

  @impl true
  def handle_event("browser_select", %{"name" => name}, socket) do
    new_path = Path.join(socket.assigns.browsing_path, name)

    if File.dir?(new_path) do
      {:noreply,
       socket
       |> assign(browsing_path: new_path)
       |> sync_name_with_path()
       |> update_browser()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("name_change", %{"name" => name}, socket) do
    {:noreply, assign(socket, repo_name: name, name_touched: true)}
  end

  @impl true
  def handle_event("browser_confirm", _, socket) do
    path = socket.assigns.browsing_path
    name = String.trim(socket.assigns.repo_name)

    if name == "" do
      {:noreply, assign(socket, error: "Repository name cannot be empty.")}
    else
      {:ok, _entry} = RepoManager.add_repo(path, name: name)

      {:noreply,
       socket
       |> put_flash(:info, "Repository added successfully.")
       |> push_navigate(to: ~p"/")}
    end
  end

  defp sync_name_with_path(socket) do
    if socket.assigns.name_touched do
      socket
    else
      assign(socket, repo_name: Path.basename(socket.assigns.browsing_path))
    end
  end

  defp update_browser(socket) do
    path = socket.assigns.browsing_path

    entries =
      case File.ls(path) do
        {:ok, files} ->
          files
          # Hide hidden files by default for cleaner UI
          |> Enum.reject(&String.starts_with?(&1, "."))
          |> Enum.map(fn f ->
            %{name: f, is_dir: File.dir?(Path.join(path, f))}
          end)
          |> Enum.sort_by(fn e -> {!e.is_dir, e.name} end)

        _ ->
          []
      end

    assign(socket, browser_entries: entries)
  end

  defp is_git_repo?(path) do
    File.dir?(Path.join(path, ".git"))
  end
end
