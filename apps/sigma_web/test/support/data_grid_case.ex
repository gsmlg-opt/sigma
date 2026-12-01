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
      "type" => "query",
      "instanceId" => "test-grid",
      "requestId" => request,
      "value" => query
    })

    request
  end
end
