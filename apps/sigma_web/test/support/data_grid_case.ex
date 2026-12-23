defmodule Sigma.Web.DataGridCase do
  @moduledoc false
  import Phoenix.LiveViewTest

  def grid_snapshot(view, id) when is_struct(view, Phoenix.LiveViewTest.View),
    do: grid_snapshot(render(view), id)

  def grid_snapshot(html, id) when is_binary(html) do
    grid =
      html
      |> Floki.parse_document!()
      |> Floki.find(~s(##{id}[phx-hook="DuskmoonDataGrid"]))

    case Floki.attribute(grid, "data-initial") do
      [json] -> Formata.JSON.decode!(json)
      [] -> nil
    end
  end

  def grid_rows(view_or_html, id) do
    case grid_snapshot(view_or_html, id) do
      %{"rows" => rows} -> rows
      nil -> []
    end
  end

  def grid_query(view, id, changes) do
    query = Map.merge(grid_snapshot(view, id)["query"], changes)
    request = System.unique_integer([:monotonic, :positive])

    grid_event(view, id, "query", query, request)

    request
  end

  def grid_toolbar_action(view, id, action) do
    grid_event(view, id, "toolbar", %{"action" => action}, 1)
  end

  def grid_request_status(view, row, value) do
    view
    |> with_target(to_string(Map.fetch!(row, "confirm_target")))
    |> render_click("request_status", %{"id" => row["id"], "enabled" => to_string(value)})
  end

  def grid_confirm_status(view, id, row, value) do
    grid_request_status(view, row, value)
    view |> element("##{id}-confirm-status") |> render_click()
  end

  defp grid_event(view, id, type, value, request) do
    [target] =
      view
      |> element("#" <> id)
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("data-target")

    view
    |> with_target(target)
    |> render_hook("data_grid.event", %{
      "id" => id,
      "type" => type,
      "instanceId" => "test-grid",
      "requestId" => request,
      "value" => value
    })
  end
end
