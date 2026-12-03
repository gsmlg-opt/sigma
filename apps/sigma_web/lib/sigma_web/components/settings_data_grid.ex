defmodule Sigma.Web.SettingsDataGrid do
  @moduledoc false
  use Sigma.Web, :live_component

  alias DuskmoonPhoenix.Component.DataDisplay.DataGrid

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

  def search(query), do: Map.take(query, ["keyword", "filters"])

  def selection_column(id) do
    selection_column(id, "skillSelection", "toggle_visible_skill_selection")
  end

  def plugin_selection_column(id) do
    selection_column(id, "pluginSelection", "toggle_matching_selection")
  end

  defp selection_column(id, renderer, event) do
    column(:selected, "Select",
      width: 68,
      searchable: false,
      hideable: false,
      movable: false,
      renderer: renderer,
      selectionHeader: %{id: id, event: event}
    )
  end

  @impl true
  def mount(socket) do
    {:ok, assign(socket, query: @default_query, token: nil, revision: 0)}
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
      |> assign(:track_search, assigns[:track_search] || false)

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
        show_total={true}
        query={@query}
        mode="server"
        density="compact"
        selectable={false}
        row_actions={false}
        target={@myself}
      />
    </div>
    """
  end

  @impl true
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
        if socket.assigns.track_search && search(previous) != search(query) do
          send(self(), {:settings_grid_search, id, socket.assigns.reset_key, search(query)})
        end

        {:noreply, socket |> assign(:query, query) |> refresh()}

      :error ->
        {:noreply, push_snapshot(socket, %{error: "Invalid search or page."})}
    end
  end

  def handle_event("data_grid.event", _params, socket), do: {:noreply, socket}

  def handle_event(
        "toggle_matching_selection",
        %{"selected" => selected},
        %{assigns: %{selection_target: %Phoenix.LiveComponent.CID{} = target} = assigns} = socket
      )
      when selected in ["true", "false"] do
    matches = matching_rows(assigns.rows, assigns.columns, assigns.query)
    ids = for row <- matches, row.selectable, do: row.id
    send_update(target, matching_selection: {ids, selected == "true"})
    {:noreply, socket}
  end

  def handle_event("toggle_matching_selection", _params, socket), do: {:noreply, socket}

  defp validate_query(
         %{
           "keyword" => keyword,
           "filters" => filters,
           "sorting" => [],
           "pageIndex" => page,
           "pageSize" => size
         } = query,
         columns
       )
       when is_binary(keyword) and byte_size(keyword) <= 4096 and is_list(filters) and
              length(filters) <= 32 and is_integer(page) and page >= 0 and
              is_integer(size) and size in 1..100 do
    allowed = filter_columns(columns)

    if Enum.all?(filters, &valid_filter?(&1, allowed)) do
      {:ok, %{Map.take(query, Map.keys(@default_query)) | "keyword" => String.trim(keyword)}}
    else
      :error
    end
  end

  defp validate_query(_, _), do: :error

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

  defp refresh(%{assigns: %{rows: rows, columns: columns, query: query}} = socket) do
    results = matching_rows(rows, columns, query)
    count = length(results)
    size = query["pageSize"]
    page = min(query["pageIndex"], div(max(count - 1, 0), size))

    socket
    |> assign(
      query: %{query | "pageIndex" => page},
      page_columns: selection_headers(columns, results, socket.assigns),
      page_rows:
        results |> Enum.slice(page * size, size) |> Enum.map(&Map.delete(&1, :search_text)),
      row_count: count
    )
    |> push_snapshot(%{error: nil})
  end

  defp selection_headers(columns, rows, assigns) do
    Enum.map(columns, fn
      %{selectionHeader: header} = column ->
        selectable = Enum.filter(rows, & &1.selectable)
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
