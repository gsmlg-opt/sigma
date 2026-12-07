defmodule Sigma.Coding.TurnDiffTest do
  use ExUnit.Case, async: true

  alias Sigma.Coding.TurnDiff

  test "collapses repeated edits, renames, add-then-delete, and reverts to net diff" do
    diff =
      TurnDiff.new("turn-1", "/repo")
      # Repeated edits to same file: v0 -> v1 -> v2 collapses to v0 -> v2
      |> TurnDiff.record_confirmed("c1", [
        %{
          kind: :update,
          path: "a.ex",
          destination: nil,
          before_bytes: "v0\n",
          after_bytes: "v1\n"
        }
      ])
      |> TurnDiff.record_confirmed("c2", [
        %{
          kind: :update,
          path: "a.ex",
          destination: nil,
          before_bytes: "v1\n",
          after_bytes: "v2\n"
        }
      ])
      # Add then delete cancels out
      |> TurnDiff.record_confirmed("c3", [
        %{
          kind: :add,
          path: "tmp.ex",
          destination: nil,
          before_bytes: :absent,
          after_bytes: "hi\n"
        }
      ])
      |> TurnDiff.record_confirmed("c4", [
        %{
          kind: :delete,
          path: "tmp.ex",
          destination: nil,
          before_bytes: "hi\n",
          after_bytes: :absent
        }
      ])
      # Update then revert cancels out
      |> TurnDiff.record_confirmed("c5", [
        %{
          kind: :update,
          path: "rev.ex",
          destination: nil,
          before_bytes: "orig\n",
          after_bytes: "temp\n"
        }
      ])
      |> TurnDiff.record_confirmed("c6", [
        %{
          kind: :update,
          path: "rev.ex",
          destination: nil,
          before_bytes: "temp\n",
          after_bytes: "orig\n"
        }
      ])
      # Rename + edit collapses to net rename from old.ex -> new.ex
      |> TurnDiff.record_confirmed("c7", [
        %{
          kind: :move,
          path: "old.ex",
          destination: "new.ex",
          before_bytes: "one\n",
          after_bytes: "one\n"
        }
      ])
      |> TurnDiff.record_confirmed("c8", [
        %{
          kind: :update,
          path: "new.ex",
          destination: nil,
          before_bytes: "one\n",
          after_bytes: "two\n"
        }
      ])

    snap = TurnDiff.snapshot(diff)
    assert Enum.map(snap["files"], & &1["path"]) == ["a.ex", "new.ex"]

    a = Enum.find(snap["files"], &(&1["path"] == "a.ex"))
    assert a["action"] == "update"
    assert a["patch"] =~ "-v0"
    assert a["patch"] =~ "+v2"
    refute a["patch"] =~ "v1"

    renamed = Enum.find(snap["files"], &(&1["path"] == "new.ex"))
    assert renamed["action"] == "rename"
    assert renamed["old_path"] == "old.ex"
    assert renamed["patch"] =~ "-one"
    assert renamed["patch"] =~ "+two"
  end

  test "keeps interleaved external edits separate so foreign changes are not attributed" do
    diff =
      TurnDiff.new("turn-interleaved", "/repo")
      |> TurnDiff.record_confirmed("c1", [
        %{
          kind: :update,
          path: "shared.ex",
          destination: nil,
          before_bytes: "a\nb\n",
          after_bytes: "a1\nb\n"
        }
      ])
      # Another session modified line 2 to "FOREIGN" between c1 and c2!
      |> TurnDiff.record_confirmed("c2", [
        %{
          kind: :update,
          path: "shared.ex",
          destination: nil,
          before_bytes: "a1\nFOREIGN\n",
          after_bytes: "a2\nFOREIGN\n"
        }
      ])

    snap = TurnDiff.snapshot(diff)
    [shared] = snap["files"]
    assert shared["interleaved"] == true
    assert shared["patch"] =~ "+a1"
    assert shared["patch"] =~ "+a2"
    refute shared["patch"] =~ "+FOREIGN"
    refute shared["patch"] =~ "-FOREIGN"
  end
end
