defmodule Sigma.Protocol.MemoryTest do
  use ExUnit.Case, async: true

  alias Sigma.Protocol.{Codec, Envelope}

  test "memory commands have an explicit versioned capability and bounded DTOs" do
    assert "memory.v1" in Envelope.capabilities()

    for {type, fields} <- [
          {"memory.status", %{}},
          {"memory.read", %{}},
          {"memory.mode.set", %{"mode" => "inherit"}},
          {"memory.mode.set", %{"mode" => "read_only"}},
          {"memory.mode.set", %{"mode" => "disabled"}},
          {"memory.reset", %{"confirm" => true}}
        ] do
      payload = Map.put(fields, "requiredCapabilities", ["memory.v1"])
      assert {:ok, command} = Envelope.command(type, "session", payload)
      assert {:ok, encoded} = Codec.encode(command)
      assert {:ok, ^command} = Codec.decode(encoded)
    end
  end

  test "mode changes and reset require their exact values before dispatch" do
    for {type, payload} <- [
          {"memory.mode.set", %{}},
          {"memory.mode.set", %{"mode" => "write"}},
          {"memory.reset", %{}},
          {"memory.reset", %{"confirm" => false}}
        ] do
      assert {:ok, command} = Envelope.command(type, "session", payload)
      assert {:error, :invalid_memory_command} = Codec.encode(command)
    end
  end

  test "memory responses use their own event schemas" do
    for {type, payload} <- [
          {"memory.status.result", %{"useMemories" => true, "generateMemories" => false}},
          {"memory.summary", %{"summary" => "Saved preferences 中文"}},
          {"memory.mode.changed", %{"mode" => "read_only", "status" => "updated"}},
          {"memory.reset.complete", %{"scope" => "local", "status" => "reset"}}
        ] do
      assert {:ok, event} = Envelope.event(type, "session", payload)
      assert {:ok, encoded} = Codec.encode(event)
      assert {:ok, ^event} = Codec.decode(encoded)
    end
  end
end
