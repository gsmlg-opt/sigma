defmodule Sigma.Web.SessionTitlesSettingsTest do
  use Sigma.Web.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Sigma.Session.ConfigManager
  @moduletag :tmp_dir

  test "provider settings persist an explicit title connection and named endpoint without probing",
       %{conn: conn, tmp_dir: directory} do
    previous = Application.get_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, directory)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sigma_session, :agent_dir, previous),
        else: Application.delete_env(:sigma_session, :agent_dir)
    end)

    File.write!(
      Path.join(directory, "auth.json"),
      Formata.JSON.encode!(%{"title-key" => %{"type" => "api_key", "key" => "test-current"}})
    )

    File.write!(
      Path.join(directory, "models.json"),
      Formata.JSON.encode!(%{
        "providers" => %{
          "title-backplane" => %{
            "kind" => "backplane",
            "serviceOrigin" => "http://127.0.0.1:9",
            "credential_id" => "title-key",
            "name" => "Title Backplane"
          }
        }
      })
    )

    {:ok, view, _html} = live(conn, "/settings/providers")
    html = render_async(view)
    assert html =~ "Automatic session titles"
    assert has_element?(view, "#session-titles-settings")

    html =
      render_submit(view, "save_session_titles", %{
        "titles" => %{
          "enabled" => "true",
          "provider_id" => "title-backplane",
          "endpoint" => "agent-private"
        }
      })

    assert html =~ "Title settings saved."

    assert ConfigManager.get_config()["session_titles"] == %{
             "enabled" => true,
             "provider_id" => "title-backplane",
             "endpoint" => "agent-private"
           }

    assert {:titles, "Automatic session titles"} in ConfigManager.provider_references(
             "title-backplane"
           )

    render_submit(view, "save_session_titles", %{
      "titles" => %{
        "enabled" => "false",
        "provider_id" => "title-backplane",
        "endpoint" => "agent-private"
      }
    })

    assert ConfigManager.get_config()["session_titles"]["enabled"] == false
  end
end
