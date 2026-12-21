defmodule Sigma.Agent.ProtocolMemoryCitationsTest do
  use ExUnit.Case, async: true

  alias Sigma.Agent.{Message, ProtocolEventMapper, ProtocolSubscription}

  defmodule TranscriptAgent do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def init(opts), do: {:ok, Map.merge(Map.new(opts), %{subscribers: []})}

    def handle_call({:subscribe_snapshot, subscriber}, _from, state) do
      {:reply, %{turn_id: "turn"}, %{state | subscribers: [subscriber | state.subscribers]}}
    end

    def handle_call({:unsubscribe, subscriber}, _from, state) do
      {:reply, :ok, %{state | subscribers: List.delete(state.subscribers, subscriber)}}
    end

    def handle_call(:messages, _from, state) do
      send(state.owner, :memory_transcript_read)
      {:reply, state.messages, state}
    end

    def handle_call({:emit, message}, _from, state) do
      Enum.each(state.subscribers, &send(&1, {:message_end, message}))
      {:reply, :ok, state}
    end
  end

  test "capable message and history projections resolve from actual recalled tool results" do
    messages = transcript()
    answer = List.last(messages)
    projected = ProtocolEventMapper.public_message(answer, ["memory.v1"], messages)
    assert projected["displayText"] == "Saved decision"

    assert [%{"path" => "MEMORY.md", "startLine" => 4, "endLine" => 5}] =
             projected["memoryCitations"]

    assert projected["unresolvedMemoryCitations"] == 0
    assert projected["unresolvedMemoryCitationReasons"] == %{}
    assert projected["content"] == ProtocolEventMapper.public_message(answer)["content"]

    {history, false} =
      ProtocolEventMapper.history(messages, limit: 20, capabilities: ["memory.v1"])

    assert List.last(history)["displayText"] == "Saved decision"
    assert List.last(history)["memoryCitations"] == projected["memoryCitations"]
    assert List.last(history)["text"] =~ "<oai-mem-citation>"

    {legacy, false} = ProtocolEventMapper.history(messages, limit: 20)
    refute Map.has_key?(List.last(legacy), "memoryCitations")
    refute Map.has_key?(List.last(legacy), "unresolvedMemoryCitationReasons")
  end

  test "capable history and reconnect explain missing evidence using the same counts" do
    [call, result, answer] = transcript()
    answer = %{answer | metadata: %{turn_id: "later"}}
    messages = [call, result, answer]
    snapshot = %Sigma.Session.Snapshot{session_id: "history", messages: messages}
    payload = ProtocolEventMapper.snapshot_payload(snapshot, "history", ["memory.v1"])
    {[item], true} = ProtocolEventMapper.history(messages, limit: 1, capabilities: ["memory.v1"])

    for entry <- [item, List.last(payload["messages"])] do
      assert entry["displayText"] == "Saved decision"
      assert entry["memoryCitations"] == []
      assert entry["unresolvedMemoryCitations"] == 1
      assert entry["unresolvedMemoryCitationReasons"] == %{"local_file_not_observed" => 1}
    end

    legacy = ProtocolEventMapper.snapshot_payload(snapshot, "history", [])
    refute Map.has_key?(List.last(legacy["messages"]), "unresolvedMemoryCitationReasons")
  end

  test "live capable completion reads the selected transcript only for citation markup" do
    messages = transcript()
    agent = start_supervised!({TranscriptAgent, messages: messages, owner: self()})

    assert {:ok, capable} =
             ProtocolSubscription.attach(agent, "memory-session", self(),
               capabilities: ["memory.v1"]
             )

    assert {:ok, legacy} = ProtocolSubscription.attach(agent, "memory-session", self())
    owner = self()

    on_exit(fn ->
      ProtocolSubscription.detach(capable, owner)
      ProtocolSubscription.detach(legacy, owner)
    end)

    answer = List.last(messages)
    assert :ok = GenServer.call(agent, {:emit, answer})
    assert_receive :memory_transcript_read
    assert_receive {:sigma_protocol, ^capable, capable_event}
    assert_receive {:sigma_protocol, ^legacy, legacy_event}
    assert capable_event.payload["message"]["displayText"] == "Saved decision"
    assert [%{"path" => "MEMORY.md"}] = capable_event.payload["message"]["memoryCitations"]
    assert capable_event.payload["message"]["unresolvedMemoryCitationReasons"] == %{}
    refute Map.has_key?(legacy_event.payload["message"], "memoryCitations")
    refute Map.has_key?(legacy_event.payload["message"], "unresolvedMemoryCitationReasons")
    refute_receive :memory_transcript_read

    plain = %{answer | id: "ordinary", content: [%{type: :text, text: "Ordinary answer"}]}
    assert :ok = GenServer.call(agent, {:emit, plain})
    assert_receive {:sigma_protocol, ^capable, _}
    assert_receive {:sigma_protocol, ^legacy, _}
    refute_receive :memory_transcript_read
  end

  test "reconnect snapshots resolve citations from sources outside the display tail" do
    [call, result, answer] = transcript()

    intervening =
      for index <- 1..6 do
        %Message{
          id: "intervening-#{index}",
          role: :assistant,
          timestamp: index + 2,
          metadata: %{turn_id: "turn"},
          content: [%{type: :text, text: "Working #{index}"}]
        }
      end

    messages = [call, result] ++ intervening ++ [answer]

    snapshot = %Sigma.Session.Snapshot{
      session_id: "memory-session",
      cwd: "/tmp/repo",
      messages: messages
    }

    payload = ProtocolEventMapper.snapshot_payload(snapshot, "memory-session", ["memory.v1"])
    assert payload["messagesTruncated"]
    refute Enum.any?(payload["messages"], &(&1["id"] == "result"))
    assert [%{"path" => "MEMORY.md"}] = List.last(payload["messages"])["memoryCitations"]
    assert List.last(payload["messages"])["displayText"] == "Saved decision"
    assert snapshot.messages == messages
  end

  test "a legacy tool result ID cannot hide a later answer with the same ID" do
    [call, result, answer] = transcript()
    messages = [call, %{result | id: answer.id}, answer]

    assert {[item], true} =
             ProtocolEventMapper.history(messages, limit: 1, capabilities: ["memory.v1"])

    assert item["id"] == answer.id
    assert [%{"path" => "MEMORY.md"}] = item["memoryCitations"]
  end

  defp transcript do
    call = %Message{
      id: "lookup",
      role: :assistant,
      timestamp: 1,
      metadata: %{turn_id: "turn"},
      content: [%{type: :tool_call, id: "read", name: "memories::read", arguments: %{}}]
    }

    result = %Message{
      id: "result",
      role: :tool_result,
      timestamp: 2,
      tool_call_id: "read",
      tool_name: "memories::read",
      is_error: false,
      metadata: %{turn_id: "turn"},
      content: [
        %{
          type: :text,
          text:
            Formata.JSON.encode!(%{
              path: "MEMORY.md",
              start_line_number: 4,
              content: "earlier\ndecision",
              truncated: false
            })
        }
      ]
    }

    answer = %Message{
      id: "answer",
      role: :assistant,
      timestamp: 3,
      metadata: %{turn_id: "turn"},
      content: [
        %{
          type: :text,
          text:
            "Saved decision\n\n<oai-mem-citation>\n<citation_entries>\nMEMORY.md:4-5|note=[prior decision]\n</citation_entries>\n</oai-mem-citation>"
        }
      ]
    }

    [call, result, answer]
  end
end
