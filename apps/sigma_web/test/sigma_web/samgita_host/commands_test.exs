defmodule Sigma.Web.SamgitaHost.CommandsTest do
  use ExUnit.Case, async: true

  alias Sigma.Web.SamgitaHost.Commands

  setup do
    {:ok, pid} = Commands.start_link(name: nil, max: 3)
    %{s: pid}
  end

  test "new, complete, done", %{s: s} do
    assert :new = Commands.reserve(s, "c1", {"m", %{}})
    assert :ok = Commands.complete(s, "c1", :r)
    assert {:done, :r} = Commands.reserve(s, "c1", {"m", %{}})
  end

  test "different fingerprint conflicts", %{s: s} do
    :new = Commands.reserve(s, "c1", {"m", %{}})
    Commands.complete(s, "c1", :r)
    assert :conflict = Commands.reserve(s, "c1", {"m", %{"a" => 1}})
  end

  test "a snapshot returns the latest matching turn receipts for its thread", %{s: s} do
    for {id, thread} <- [{"first", "one"}, {"second", "one"}, {"other", "two"}] do
      fingerprint =
        Commands.fingerprint("turn/start", %{"thread_id" => thread, "input" => [%{"text" => id}]})

      :new = Commands.reserve(s, id, fingerprint)
      :ok = Commands.complete(s, id, %{"thread_id" => thread, "turn_id" => id <> "-turn"})
    end

    digest = Commands.input_digest([%{"text" => "second"}])

    assert Commands.turn_commands(s, "one", 1) ==
             %{"second" => %{"turn_id" => "second-turn", "input_digest" => digest}}
  end

  test "in-flight reentry conflicts", %{s: s} do
    :new = Commands.reserve(s, "c1", {"m", %{}})
    assert :conflict = Commands.reserve(s, "c1", {"m", %{}})
  end

  test "release allows retry", %{s: s} do
    :new = Commands.reserve(s, "c1", {"m", %{}})
    assert :ok = Commands.release(s, "c1")
    assert :new = Commands.reserve(s, "c1", {"m", %{}})
  end

  test "oldest entry is evicted past the bound", %{s: s} do
    for id <- ~w(a b c d), do: :new = Commands.reserve(s, id, {"m", id})
    assert :new = Commands.reserve(s, "a", {"m", "a"})
    assert :conflict = Commands.reserve(s, "d", {"m", "d"})
  end

  test "a late reply after eviction cannot settle a different client's reservation", %{s: s} do
    parent = self()

    first =
      Task.async(fn ->
        :new = Commands.reserve(s, "id", {"turn/start", :first})
        send(parent, :reserved)

        receive do
          :finish -> :ok
        end

        :ok = Commands.complete(s, "id", :first_turn)
        Commands.release_pending(s, "id")
      end)

    assert_receive :reserved
    for id <- ~w(a b c), do: :new = Commands.reserve(s, id, {"m", id})
    :new = Commands.reserve(s, "id", {"turn/start", :second})
    send(first.pid, :finish)
    assert :ok = Task.await(first)
    assert :conflict = Commands.reserve(s, "id", {"turn/start", :second})
    :ok = Commands.complete(s, "id", :second_turn)
    assert {:done, :second_turn} = Commands.reserve(s, "id", {"turn/start", :second})
  end
end
