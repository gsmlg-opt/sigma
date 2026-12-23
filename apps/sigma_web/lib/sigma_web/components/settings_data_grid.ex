defmodule Sigma.Web.SettingsDataGrid do
  @moduledoc false
  use Sigma.Web, :live_component

  alias DuskmoonPhoenix.Component.DataDisplay.DataGrid
  alias Phoenix.LiveView.JS

  @default_query %{
    "keyword" => "",
    "filters" => [],
    "sorting" => [],
    "pageIndex" => 0,
    "pageSize" => 20
  }

  def column(field, label, opts \\ []) do
    column =
      Map.merge(
        %{id: field, field: field, label: label, valueType: "text", searchable: true},
        Map.new(opts)
      )

    if column.searchable do
      Map.put_new(column, :filter, %{control: "text", operators: ["contains", "eq"]})
    else
      column
    end
  end

  def enum_column(field, label, values, opts) do
    filter = %{
      control: "enum",
      operators: ["eq"],
      options: Enum.map(values, &%{value: &1, label: &1})
    }

    column(field, label, Keyword.merge(opts, valueType: "enum", filter: filter))
  end

  def action_column(renderer, width \\ 96) do
    column(:actions, "Actions", renderer: renderer, width: width, pin: "right", searchable: false)
  end

  def action_icons(assigns) do
    ~H"""
    <svg width="0" height="0" aria-hidden="true" class="absolute pointer-events-none">
      <defs>
        <.dm_mdi
          :for={icon <- ~w(plus pencil-outline delete-outline download check-circle-outline close-circle-outline earth)}
          id={"settings-grid-icon-#{icon}"}
          name={icon}
          width="24"
          height="24"
        />
      </defs>
    </svg>
    """
  end

  def disable_model_invocation_column do
    enum_column(:disable_model_invocation, "disable-model-invocation", ["true", "false", "—"],
      width: 200,
      renderer: "code"
    )
  end

  def search(query), do: Map.take(query, ["keyword", "filters"])

  def selection_column(id) do
    selection_column(id, "skillSelection", "toggle_visible_skill_selection", [])
  end

  def plugin_selection_column(id) do
    selection_column(id, "pluginSelection", "toggle_page_selection",
      scope: :page,
      label: "Select all on this page"
    )
  end

  defp selection_column(id, renderer, event, header_opts) do
    column(:selected, "Select",
      width: 68,
      searchable: false,
      hideable: false,
      movable: false,
      renderer: renderer,
      selectionHeader: Map.merge(%{id: id, event: event}, Map.new(header_opts))
    )
  end

  @impl true
  def mount(socket) do
    {:ok, assign(socket, query: @default_query, token: nil, revision: 0, confirmation: nil)}
  end

  @impl true
  def update(assigns, socket) do
    previous = socket.assigns
    reset? = previous[:reset_key] != assigns[:reset_key]
    changed? = reset? or previous[:rows] != assigns.rows or previous[:columns] != assigns.columns

    socket =
      socket
      |> assign(assigns)
      |> assign(:reset_key, assigns[:reset_key])
      |> assign(:selection_target, assigns[:selection_target])
      |> assign(:status_event, assigns[:status_event])
      |> assign(:track_search, assigns[:track_search] || false)
      |> assign(:toolbar_action, assigns[:toolbar_action])
      |> assign(:empty_message, assigns[:empty_message])

    socket =
      cond do
        !Map.has_key?(previous, :rows) or reset? ->
          assign(socket, :query, Map.merge(@default_query, assigns[:search] || %{}))

        true ->
          socket
      end

    {:ok, if(changed?, do: refresh(socket), else: socket)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-w-0">
      <.dm_data_grid
        id={@id}
        columns={@page_columns}
        rows={@page_rows}
        row_count={@row_count}
        show_total="range"
        query={@query}
        mode="server"
        density="compact"
        font_size={13}
        empty_message={empty_message(@rows, @empty_message)}
        toolbar_actions={if @toolbar_action, do: [@toolbar_action]}
        selectable={false}
        row_actions={false}
        target={@myself}
      />
      <.dm_modal
        :if={@confirmation}
        id={"#{@id}-status-dialog"}
        phx-hook="ModalHook"
        hide_close
        size="sm"
        phx-window-keydown="cancel_status"
        phx-key="Escape"
        phx-target={@myself}
      >
        <:title>{@confirmation.action}</:title>
        <:body><p class="break-words">{@confirmation.question}</p></:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" phx-click="cancel_status" phx-target={@myself}>Cancel</.dm_btn>
          <.dm_btn
            id={"#{@id}-confirm-status"}
            type="button"
            variant="primary"
            phx-click={JS.push(@status_event) |> JS.push("cancel_status", target: @myself)}
            phx-target={@confirmation.target}
            phx-value-id={@confirmation.id}
            phx-value-key={@confirmation.id}
            phx-value-enabled={@confirmation.enabled}
          >
            {@confirmation.action}
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp empty_message([], message), do: message
  defp empty_message(_rows, _message), do: nil

  @impl true
  def handle_event("request_status", %{"id" => id, "enabled" => enabled}, socket) do
    row = Enum.find(socket.assigns.page_rows, &(&1.id == id))

    action =
      case {row, enabled} do
        {%{enabled: "Disabled"}, "true"} -> "Enable"
        {%{enabled: "Enabled"}, "false"} -> "Disable"
        {%{overridden: true}, "inherit"} -> "Use global"
        _ -> nil
      end

    if action && socket.assigns.status_event && !row[:busy] do
      prompt = if enabled == "inherit", do: "Use global settings for", else: action

      confirmation = %{
        id: id,
        enabled: enabled,
        action: action,
        question: "#{prompt} #{status_subject(row)}?",
        target: row[:target]
      }

      {:noreply, assign(socket, :confirmation, confirmation)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_status", _, socket), do: {:noreply, assign(socket, :confirmation, nil)}

  def handle_event(
        "data_grid.event",
        %{"id" => id, "type" => "toolbar", "value" => %{"action" => action}},
        %{assigns: %{id: id, toolbar_action: %{name: action}}} = socket
      ) do
    send(self(), {:settings_grid_action, id, action})
    {:noreply, socket}
  end

  def handle_event(
        "data_grid.event",
        %{"id" => id, "instanceId" => instance, "requestId" => request, "type" => type} = token,
        %{assigns: %{id: id}} = socket
      )
      when type in ["sync", "query", "retry"] and is_binary(instance) and is_integer(request) and
             request > 0 do
    previous = socket.assigns.query
    proposed = if type == "sync", do: previous, else: token["value"]

    socket = assign(socket, token: token, revision: 0)

    case validate_query(proposed, socket.assigns.columns) do
      {:ok, query} ->
        search_changed? = type != "sync" and search(previous) != search(query)
        query = if search_changed?, do: %{query | "pageIndex" => 0}, else: query

        if socket.assigns.track_search && search_changed? do
          send(self(), {:settings_grid_search, id, socket.assigns.reset_key, search(query)})
        end

        socket =
          if search_changed? and
               match?(%Phoenix.LiveComponent.CID{}, socket.assigns.selection_target) do
            send_update(socket.assigns.selection_target, clear_selection: true)
            update(socket, :rows, fn rows -> Enum.map(rows, &Map.put(&1, :selected, false)) end)
          else
            socket
          end

        {:noreply, socket |> assign(:query, query) |> refresh()}

      :error ->
        {:noreply, push_snapshot(socket, %{error: "Invalid search or page."})}
    end
  end

  def handle_event("data_grid.event", _params, socket), do: {:noreply, socket}

  def handle_event(
        event,
        %{"selected" => selected},
        %{assigns: %{selection_target: %Phoenix.LiveComponent.CID{} = target} = assigns} = socket
      )
      when event in ["toggle_page_selection", "toggle_matching_selection"] and
             selected in ["true", "false"] do
    ids = for row <- assigns.page_rows, row.selectable, do: row.id
    send_update(target, page_selection: {ids, selected == "true"})
    {:noreply, socket}
  end

  def handle_event(event, _params, socket)
      when event in ["toggle_page_selection", "toggle_matching_selection"],
      do: {:noreply, socket}

  defp status_subject(%{server_count: count, plugin_name: name}) when count > 1,
    do: "all #{count} MCP servers from #{name}"

  defp status_subject(%{name: name, marketplace: url}), do: "#{name} from #{url}"
  defp status_subject(%{name: name, source_label: source}), do: "#{name} (#{source})"
  defp status_subject(%{url: url}), do: url

  defp validate_query(
         %{
           "keyword" => keyword,
           "filters" => filters,
           "sorting" => sorting,
           "pageIndex" => page,
           "pageSize" => size
         } = query,
         columns
       )
       when is_binary(keyword) and byte_size(keyword) <= 4096 and is_list(filters) and
              length(filters) <= 32 and is_list(sorting) and length(sorting) <= 8 and
              is_integer(page) and page >= 0 and is_integer(size) and size in 1..100 do
    allowed_filters = filter_columns(columns)
    allowed_sorts = sort_columns(columns)

    if Enum.all?(filters, &valid_filter?(&1, allowed_filters)) and
         valid_sorting?(sorting, allowed_sorts) do
      {:ok, %{Map.take(query, Map.keys(@default_query)) | "keyword" => String.trim(keyword)}}
    else
      :error
    end
  end

  defp validate_query(_, _), do: :error

  defp valid_sorting?(sorting, allowed) do
    Enum.all?(sorting, fn
      %{"columnId" => id, "direction" => direction} ->
        case Map.get(allowed, id) do
          %{directions: directions} -> direction in directions
          nil -> false
        end

      _ ->
        false
    end) and length(Enum.uniq_by(sorting, & &1["columnId"])) == length(sorting)
  end

  defp sort_columns(columns) do
    columns
    |> Enum.filter(&Map.get(&1, :sort))
    |> Map.new(fn column ->
      directions =
        case column.sort do
          %{directions: dirs} when is_list(dirs) -> dirs
          true -> ["asc", "desc"]
          _ -> []
        end

      {to_string(column.id), %{field: column.field, directions: directions}}
    end)
  end

  defp valid_filter?(%{"columnId" => id, "operator" => operator, "value" => value}, allowed)
       when is_binary(value) and byte_size(value) <= 4096 do
    case Map.get(allowed, id) do
      %{filter: %{operators: operators, options: options}} ->
        operator in operators and Enum.any?(options, &(&1.value == value))

      %{filter: %{operators: operators}} ->
        operator in operators

      nil ->
        false
    end
  end

  defp valid_filter?(_, _), do: false

  defp filter_columns(columns) do
    Map.new(Enum.filter(columns, &Map.has_key?(&1, :filter)), &{to_string(&1.id), &1})
  end

  def matching_rows(rows, columns, search) do
    keyword = normalize(Map.get(search, "keyword", ""))
    allowed = filter_columns(columns)
    fields = for %{field: field, searchable: true} <- columns, do: field

    predicates =
      for %{"columnId" => id, "operator" => op, "value" => value} <-
            Map.get(search, "filters", []) do
        column = Map.fetch!(allowed, id)

        {column.field, column.valueType, op,
         if(column.valueType == "text", do: normalize(value), else: value)}
      end

    Enum.filter(rows, fn row ->
      matches_keyword?(row, keyword, fields) and Enum.all?(predicates, &matches_filter?(row, &1))
    end)
  end

  defp matches_keyword?(_row, "", _fields), do: true

  defp matches_keyword?(%{search_text: text}, keyword, _fields),
    do: contains_normalized?(text, keyword)

  defp matches_keyword?(row, keyword, fields),
    do: Enum.any?(fields, &contains_normalized?(Map.get(row, &1), keyword))

  defp matches_filter?(row, {field, "text", "contains", value}),
    do: contains_normalized?(Map.get(row, field), value)

  defp matches_filter?(row, {field, "text", "eq", value}) do
    case Map.get(row, field) do
      text when is_binary(text) -> normalize(text) == value
      _ -> false
    end
  end

  defp matches_filter?(row, {field, "enum", "eq", value}), do: Map.get(row, field) == value

  defp sort_rows(rows, _columns, %{"sorting" => []}), do: rows

  defp sort_rows(rows, columns, %{"sorting" => sorting}) when is_list(sorting) do
    allowed = sort_columns(columns)

    rules =
      for %{"columnId" => id, "direction" => direction} <- sorting,
          %{field: field} <- [Map.get(allowed, id)] do
        {field, direction}
      end

    if rules == [] do
      rows
    else
      rows
      |> Enum.with_index()
      |> Enum.sort(fn {left, left_index}, {right, right_index} ->
        compare_rows(left, right, rules, left_index, right_index)
      end)
      |> Enum.map(&elem(&1, 0))
    end
  end

  defp sort_rows(rows, _columns, _query), do: rows

  defp compare_rows(_left, _right, [], left_index, right_index), do: left_index <= right_index

  defp compare_rows(left, right, [{field, direction} | rest], left_index, right_index) do
    l = sort_key(Map.get(left, field))
    r = sort_key(Map.get(right, field))

    cond do
      l == r -> compare_rows(left, right, rest, left_index, right_index)
      direction == "desc" -> l > r
      true -> l < r
    end
  end

  defp sort_key(value) when is_binary(value), do: {0, normalize(value)}
  defp sort_key(value) when is_number(value), do: {0, value}
  defp sort_key(nil), do: {1, ""}
  defp sort_key(value), do: {0, to_string(value)}

  defp refresh(%{assigns: %{rows: rows, columns: columns, query: query}} = socket) do
    results = rows |> matching_rows(columns, query) |> sort_rows(columns, query)
    count = length(results)
    size = query["pageSize"]
    page = min(query["pageIndex"], div(max(count - 1, 0), size))

    page_rows =
      results
      |> Enum.slice(page * size, size)
      |> Enum.map(fn row ->
        row = Map.delete(row, :search_text)

        if socket.assigns.status_event,
          do: Map.put(row, :confirm_target, socket.assigns.myself.cid),
          else: row
      end)

    socket
    |> assign(
      confirmation: nil,
      query: %{query | "pageIndex" => page},
      page_columns: selection_headers(columns, page_rows, results, socket.assigns),
      page_rows: page_rows,
      row_count: count
    )
    |> push_snapshot(%{error: nil})
  end

  defp selection_headers(columns, page_rows, all_rows, assigns) do
    Enum.map(columns, fn
      %{selectionHeader: header} = column ->
        scoped_rows = if header[:scope] == :page, do: page_rows, else: all_rows
        selectable = Enum.filter(scoped_rows, & &1.selectable)
        count = Enum.count(selectable, & &1.selected)
        checked? = selectable != [] and count == length(selectable)

        %{
          column
          | selectionHeader:
              Map.merge(header, %{
                target: if(assigns.selection_target, do: assigns.myself.cid),
                checked: checked?,
                indeterminate: count > 0 and !checked?,
                disabled: selectable == []
              })
        }

      column ->
        column
    end)
  end

  defp push_snapshot(%{assigns: %{token: nil}} = socket, _props), do: socket

  defp push_snapshot(%{assigns: assigns} = socket, props) do
    props =
      Map.merge(
        %{
          columns: assigns.page_columns,
          query: assigns.query,
          rows: assigns.page_rows,
          rowCount: assigns.row_count,
          emptyMessage: empty_message(assigns.rows, assigns.empty_message),
          loading: false
        },
        props
      )

    socket
    |> DataGrid.push_snapshot(assigns.token, assigns.revision, props)
    |> update(:revision, &(&1 + 1))
  end

  defp contains_normalized?(text, keyword) when is_binary(text),
    do: String.contains?(normalize(text), keyword)

  defp contains_normalized?(_text, _keyword), do: false

  defp normalize(text),
    do: text |> String.normalize(:nfkc) |> String.downcase() |> String.normalize(:nfkc)
end
