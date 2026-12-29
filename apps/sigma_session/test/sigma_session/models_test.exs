defmodule Sigma.Session.ModelsTest do
  use ExUnit.Case, async: false
  alias Sigma.Session.{ConfigEvents, ConfigManager, Models}

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    previous = Application.get_env(:sigma_session, :agent_dir)
    Application.put_env(:sigma_session, :agent_dir, dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sigma_session, :agent_dir, previous),
        else: Application.delete_env(:sigma_session, :agent_dir)
    end)

    File.write!(
      Path.join(dir, "models.json"),
      Formata.JSON.encode!(%{
        "extra" => true,
        "providers" => %{
          "p" => %{
            "name" => "Provider",
            "api" => "openai-responses",
            "vendor" => %{"keep" => true},
            "models" => ["legacy", %{"id" => "known", "contextWindow" => 1000, "vendor" => true}]
          }
        }
      })
    )

    :ok
  end

  test "only explicit collection operations add models and preserve metadata" do
    File.write!(
      Path.join(ConfigManager.agent_dir(), "settings.json"),
      Formata.JSON.encode!(%{"defaultProvider" => "p", "defaultModel" => "ghost"})
    )

    assert ConfigManager.get_config()["providers"]["p"]["model"] == ""
    assert {:error, :model_unavailable} = Models.resolve("p", "ghost")

    assert {:ok, _} =
             ConfigManager.update_provider("p", %{
               "model" => "ghost",
               "models" => [%{"id" => "ghost"}],
               "name" => "Renamed"
             })

    assert Enum.map(Models.list(), & &1.model_id) == ["legacy", "known"]

    assert {:ok, _} =
             Models.add("p", [
               %{"id" => " known ", "vendor" => false},
               %{"id" => " new ", "defaultContextLimit" => "131072"},
               %{"id" => "new"}
             ])

    assert Enum.map(Models.list(), & &1.model_id) == ["legacy", "known", "new"]
    assert Enum.find(Models.list(), &(&1.model_id == "known")).metadata["vendor"]
    assert {:ok, provider} = Models.resolve("p", "new")
    assert provider["model"] == "new"
    assert Enum.find(Models.list(), &(&1.model_id == "new")).default_context_limit == 131_072

    assert {:ok, _} =
             Models.update("p", "known", %{"name" => "Named", "defaultContextLimit" => "512"})

    assert Enum.find(Models.list(), &(&1.model_id == "known")).metadata["contextWindow"] == 1000
    assert {:ok, _} = Models.set_default("p", "new")
    assert {:ok, _} = Models.remove("p", "new")
    assert ConfigManager.get_config()["active_provider_id"] == ""
    assert {:error, :model_unavailable} = ConfigManager.set_active_provider("p")

    saved =
      Path.join(ConfigManager.agent_dir(), "models.json")
      |> File.read!()
      |> Formata.JSON.decode!()

    assert saved["providers"]["p"]["vendor"] == %{"keep" => true}
    assert saved["extra"]
  end

  test "reviewed capabilities update the exact route and preserve local values" do
    {:ok, _} =
      Models.update("p", "known", %{
        "name" => "My model",
        "defaultContextLimit" => 512,
        "customToolFormat" => "none"
      })

    {:ok, _} = Models.set_default("p", "known")
    [_, row] = Models.list()

    declaration = %{"format" => "text", "endpointSha256" => "endpoint"}

    candidate = %{
      "id" => "known",
      "name" => "Catalog name",
      "defaultContextLimit" => 2048,
      "contextWindow" => 4096,
      "customToolFormat" => "grammar",
      "catalogCustomToolFormat" => declaration,
      "toolMode" => "code_mode_only",
      "vendor" => false
    }

    assert Models.capability_changes(row.metadata, candidate) == %{
             "contextWindow" => 4096,
             "catalogCustomToolFormat" => declaration,
             "toolMode" => "code_mode_only"
           }

    assert {:error, :stale_model} =
             Models.refresh_capabilities(row, %{candidate | "id" => "provider/known"})

    assert [_, ^row] = Models.list()
    assert {:ok, _} = Models.refresh_capabilities(row, candidate)
    assert [%{model_id: "legacy"}, updated] = Models.list()
    assert updated.name == "My model"
    assert updated.default_context_limit == 512
    assert updated.metadata["customToolFormat"] == "none"
    assert updated.metadata["vendor"]
    assert updated.metadata["catalogCustomToolFormat"] == declaration
    assert updated.metadata["contextWindow"] == 4096
    assert Models.capability_changes(updated.metadata, candidate) == %{}
    assert ConfigManager.get_config()["default_model_id"] == "known"

    assert {:ok, _} = Models.refresh_capabilities(updated, %{"id" => "known"})
    assert {:ok, _} = Models.update("p", "known", %{"customToolFormat" => nil})
    [_, reset] = Models.list()
    refute Map.has_key?(reset.metadata, "catalogCustomToolFormat")
    refute Map.has_key?(reset.metadata, "toolMode")
    refute Map.has_key?(reset.metadata, "customToolFormat")
    assert reset.metadata["contextWindow"] == 4096
  end

  test "a new list of reasoning levels retires its old default and withdrawn catalog hints" do
    {:ok, _} =
      Models.update("p", "known", %{
        "reasoningEfforts" => ["high", "xhigh"],
        "default_reasoning_level" => "xhigh",
        "multiAgentReasoningEffort" => "xhigh",
        "multiAgentVersion" => "v2",
        "customToolFormat" => "text"
      })

    [_, row] = Models.list()
    candidate = %{"id" => "known", "reasoningEfforts" => ["low", "high"]}

    assert Models.capability_changes(row.metadata, candidate) == %{
             "reasoningEfforts" => ["low", "high"],
             "default_reasoning_level" => nil,
             "multiAgentReasoningEffort" => nil,
             "multiAgentVersion" => nil
           }

    assert {:ok, _} = Models.refresh_capabilities(row, candidate)
    [_, updated] = Models.list()
    assert updated.metadata["customToolFormat"] == "text"
    refute Map.has_key?(updated.metadata, "multiAgentReasoningEffort")
    refute Map.has_key?(updated.metadata, "default_reasoning_level")
    assert Models.capability_changes(updated.metadata, candidate) == %{}
  end

  test "a stale capability preview never overwrites edits or re-adds a removed model" do
    [_, row] = Models.list()
    candidate = %{"id" => "known", "contextWindow" => 9999}
    {:ok, _} = Models.update("p", "known", %{"contextWindow" => 3000})
    assert {:error, :stale_model} = Models.refresh_capabilities(row, candidate)
    assert [_, %{metadata: %{"contextWindow" => 3000}}] = Models.list()
    {:ok, _} = Models.remove("p", "known")
    assert {:error, :model_unavailable} = Models.refresh_capabilities(row, candidate)
    assert [%{model_id: "legacy"}] = Models.list()
  end

  test "a saved Chat Completions model is unavailable for sessions and can be removed" do
    path = Path.join(ConfigManager.agent_dir(), "models.json")
    config = path |> File.read!() |> Formata.JSON.decode!()

    config =
      put_in(config, ["providers", "retired"], %{
        "api" => "openai-completions",
        "models" => [%{"id" => "old-model"}]
      })

    File.write!(path, Formata.JSON.encode!(config))

    assert {:error, :model_unavailable} = Models.resolve("retired", "old-model")
    assert {:error, :model_unavailable} = Models.set_default("retired", "old-model")
    assert {:error, :provider_unavailable} = Models.add("retired", [%{"id" => "new-model"}])

    assert Enum.map(Models.available(ConfigManager.get_config()), & &1.model_id) == [
             "legacy",
             "known"
           ]

    assert Enum.any?(Models.list(), &(&1.provider_id == "retired"))
    assert {:ok, _} = Models.remove("retired", "old-model")
    assert {:ok, _} = ConfigManager.delete_provider("retired")
  end

  test "positive strict budgets and IDs are validated without side effects" do
    for value <- [0, -1, "1x", "1.5", 1.5] do
      assert {:error, :invalid_context_limit} =
               Models.add("p", [%{"id" => "new", "defaultContextLimit" => value}])
    end

    assert {:error, :invalid_model_id} = Models.add("p", [%{"id" => " "}])
    assert {:error, :provider_unavailable} = Models.add("missing", [%{"id" => "ok"}])
    assert {:ok, _} = Models.update("p", "known", %{"defaultContextLimit" => " "})
    assert Enum.find(Models.list(), &(&1.model_id == "known")).default_context_limit == nil
  end

  test "events are isolated by agent directory and reads do not notify" do
    unless Process.whereis(ConfigEvents),
      do: start_supervised!(%{id: ConfigEvents, start: {:pg, :start_link, [ConfigEvents]}})

    assert :ok = ConfigEvents.subscribe()
    ConfigManager.get_config()
    refute_receive {:models_changed, _}
    original_dir = ConfigManager.agent_dir()
    Application.put_env(:sigma_session, :agent_dir, Path.join(original_dir, "other"))
    assert :ok = ConfigEvents.broadcast()
    refute_receive {:models_changed, _}
    Application.put_env(:sigma_session, :agent_dir, original_dir)
    assert {:ok, _} = Models.add("p", [%{"id" => "added"}])
    assert_receive {:models_changed, dir}
    assert dir == ConfigManager.agent_dir()
  end
end
