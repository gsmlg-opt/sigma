defmodule Sigma.Web.SkillInventoryTest do
  use ExUnit.Case, async: false

  alias Sigma.Session.Skills.Skill
  alias Sigma.Web.SkillInventory

  test "an unavailable catalog retains its remote rows and the latest plugin validation" do
    key = {make_ref(), :remote, "catalog"}
    remote = %{name: "remote"}

    old_plugin = %Skill{
      source: :plugin,
      name: "broken",
      description: "Old",
      path: "skills/broken/SKILL.md"
    }

    healthy_plugin = %Skill{
      source: :plugin,
      name: "healthy",
      description: "Current",
      path: "skills/healthy/SKILL.md"
    }

    initial = %{skills: [remote, old_plugin], diagnostics: [], catalog_complete?: true}

    assert {:ok, _} = SkillInventory.fetch(key, fn -> initial end, false)

    diagnostics = [
      %{plugin_name: "broken", path: "skills/broken/SKILL.md", message: "invalid name"}
    ]

    refreshed = %{skills: [healthy_plugin], diagnostics: diagnostics, catalog_complete?: false}

    assert {:ok,
            %{skills: [^remote, ^healthy_plugin], diagnostics: ^diagnostics, stale?: true} =
              result} =
             SkillInventory.fetch(key, fn -> refreshed end, true)

    assert SkillInventory.cached(key) == {:ok, result}
  end
end
