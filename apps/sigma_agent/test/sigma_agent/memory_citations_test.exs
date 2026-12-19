defmodule Sigma.Agent.MemoryCitationsTest do
  use ExUnit.Case, async: true

  alias Sigma.Agent.{ContextBuilder, MemoryCitations, Message}

  @origin %{message_id: "lookup", tool_call_id: "call-1"}

  test "the provider's shared example resolves after substituting an observed record ID" do
    record = %{
      "id" => "record-1",
      "content" => "Build path",
      "provenance" => %{"agent" => "codex"}
    }

    observed = MemoryCitations.sources("memory::get", %{"record" => record}, @origin)

    for names <- [~w(memory::get), ~w(memories::read memory::get)] do
      prompt = memory_prompt(names)
      assert prompt =~ "memory::get"
      assert String.contains?(prompt, "MEMORY.md:8-10|note=[") == "memories::read" in names
      example = citation_example(prompt)
      assert example =~ "memory:RECORD_ID|note=["
      assert %{citations: [], unresolved_count: 1} = MemoryCitations.project(example, observed)

      answer = "Answer\n\n" <> String.replace(example, "RECORD_ID", record["id"])

      assert %{
               text: "Answer",
               citations: [%{recordId: "record-1", agent: "codex"}],
               unresolved_count: 0
             } =
               MemoryCitations.project(answer, observed)

      assert %{citations: [], unresolved_count: 1} = MemoryCitations.project(answer, [])
    end
  end

  test "local-only prompts show a local example and turns without lookups omit references" do
    prompt = memory_prompt(["memories::read"])
    refute prompt =~ "memory::get"
    refute prompt =~ "RECORD_ID"
    example = citation_example(prompt)
    assert example =~ "MEMORY.md:8-10|note=["

    observed =
      MemoryCitations.sources(
        "memories::read",
        %{path: "MEMORY.md", start_line_number: 8, content: "one\ntwo\nthree\n"},
        @origin
      )

    assert %{
             citations: [%{path: "MEMORY.md", startLine: 8, endLine: 10}],
             unresolved_count: 0
           } = MemoryCitations.project(example, observed)

    refute memory_prompt([]) =~ "<oai-mem-citation>"
  end

  test "a known shared ID still requires the memory prefix and bracketed note" do
    record = %{id: "record-1", content: "Build path", provenance: %{agent: "codex"}}
    observed = MemoryCitations.sources("memory::get", %{record: record}, @origin)
    malformed = citation("record-1|note=[source]\nmemory:record-1|note=source")
    assert %{citations: [], unresolved_count: 2} = MemoryCitations.project(malformed, observed)
  end

  test "local references resolve only within line ranges returned by read and search" do
    read = %{
      "path" => "MEMORY.md",
      "start_line_number" => 8,
      "content" => "one\r\ntwo\r\n",
      "truncated" => false
    }

    search = %{
      matches: [
        %{path: "rollout_summaries/work.md", content_start_line_number: 4, content: "four\nfive"}
      ]
    }

    observed =
      MemoryCitations.sources("memories::read", Formata.JSON.encode!(read), @origin) ++
        MemoryCitations.sources("memories::search", search, @origin)

    projection =
      MemoryCitations.project(
        citation(
          "MEMORY.md:8-9|note=[earlier decision]\nrollout_summaries/work.md:5|note=[procedure]"
        ),
        observed
      )

    assert projection.text == "Answer"
    assert projection.unresolved_count == 0

    assert Enum.map(projection.citations, &{&1.path, &1.startLine, &1.endLine}) == [
             {"MEMORY.md", 8, 9},
             {"rollout_summaries/work.md", 5, 5}
           ]

    assert Enum.all?(projection.citations, &(&1.anchor == MemoryCitations.anchor(@origin)))

    unresolved =
      MemoryCitations.project(
        citation("MEMORY.md:7-9|note=[outside read]\nMEMORY.md:9-10|note=[outside read]"),
        observed
      )

    assert unresolved.citations == []
    assert unresolved.unresolved_count == 2
  end

  test "shared references retain the actual record identity and provenance" do
    record = %{
      "id" => "record-1",
      "title" => "Build procedure",
      "kind" => "procedure",
      "observed_at" => "2026-12-16T00:00:00Z",
      "content" => "Use mix test",
      "provenance" => %{"host" => "workstation", "agent" => "codex"}
    }

    for {name, result} <- [
          {"memory::search", %{"results" => [record]}},
          {"memory::recent", %{"results" => [record]}},
          {"memory::get", %{"record" => record, "history" => []}}
        ] do
      observed = MemoryCitations.sources(name, result, @origin)

      assert %{citations: [source], unresolved_count: 0} =
               MemoryCitations.project(
                 citation("memory:record-1|note=[build procedure]"),
                 observed
               )

      assert source.recordId == "record-1"
      assert source.host == "workstation"
      assert source.agent == "codex"
      assert source.recordKind == "procedure"
      assert source.observedAt == record["observed_at"]
      assert source.label == "Build procedure"
    end
  end

  test "unknown, malformed and truncated references do not gain links" do
    assert MemoryCitations.sources(
             "memories::read",
             %{
               path: "a.md",
               content: "prefix\n...\nsuffix",
               start_line_number: 1,
               truncated: true
             },
             @origin
           ) == []

    assert MemoryCitations.sources("memory::remember", %{"id" => "new"}, @origin) == []

    assert MemoryCitations.sources(
             "memory::search",
             %{"results" => [%{"id" => "no-provenance"}]},
             @origin
           ) == []

    assert MemoryCitations.sources("memory::get", "not-json", @origin) == []

    assert %{text: "Answer", citations: [], unresolved_count: 3} =
             MemoryCitations.project(
               citation("memory:unobserved|note=[missing]\na.md:0-1|note=[missing]\ninvalid"),
               []
             )
  end

  test "incomplete streamed blocks remain text and ordinary answer whitespace is retained" do
    text = "Answer\n<oai-mem-citation>\n<citation_entries>"
    assert MemoryCitations.project(text, []).text == text
    assert MemoryCitations.project("Answer\n\n", []).text == "Answer\n\n"
    example = citation("memory:example|note=[example]") <> "\nThis demonstrates the syntax."
    assert MemoryCitations.project(example, []).text == example

    assert MemoryCitations.project("<oai-mem-citation>empty</oai-mem-citation>", []).unresolved_count ==
             1
  end

  test "the full transcript projection ignores duplicate settlements and other turns" do
    call = %Message{
      id: "lookup",
      role: :assistant,
      metadata: %{turn_id: "turn"},
      content: [%{type: :tool_call, id: "call-1", name: "memories::read", arguments: %{}}]
    }

    result = %Message{
      id: "result",
      role: :tool_result,
      tool_call_id: "call-1",
      tool_name: "memories::read",
      is_error: false,
      metadata: %{turn_id: "turn"},
      content: [
        %{
          type: :text,
          text:
            Formata.JSON.encode!(%{
              path: "MEMORY.md",
              content: "one\ntwo",
              start_line_number: 1,
              truncated: false
            })
        }
      ]
    }

    duplicate = %{
      result
      | id: "duplicate",
        content: [
          %{
            type: :text,
            text:
              Formata.JSON.encode!(%{path: "invented.md", content: "other", start_line_number: 1})
          }
        ]
    }

    answer = %Message{
      id: "answer",
      role: :assistant,
      metadata: %{turn_id: "turn"},
      content: [
        %{
          type: :text,
          text: citation("MEMORY.md:1-2|note=[used]\ninvented.md:1|note=[duplicate]")
        }
      ]
    }

    messages = [call, result, duplicate, answer]

    assert %{citations: [%{path: "MEMORY.md"}], unresolved_count: 1} =
             MemoryCitations.project_message(answer, messages)

    later = %{answer | id: "later", metadata: %{turn_id: "next"}}

    assert %{citations: [], unresolved_count: 2} =
             MemoryCitations.project_message(later, messages ++ [later])

    assert result.content == Enum.at(messages, 1).content
  end

  test "failed tool results are not citation evidence" do
    call = %Message{
      id: "lookup",
      role: :assistant,
      content: [%{type: :tool_call, id: "call", name: "memories::read"}]
    }

    result = %Message{
      id: "result",
      role: :tool_result,
      tool_call_id: "call",
      is_error: true,
      content: Formata.JSON.encode!(%{path: "MEMORY.md", content: "one", start_line_number: 1})
    }

    answer = %Message{
      id: "answer",
      role: :assistant,
      content: citation("MEMORY.md:1|note=[failed]")
    }

    assert MemoryCitations.project_message(answer, [call, result, answer]).citations == []
  end

  defp memory_prompt(names) do
    ContextBuilder.build(system: "Custom", tools: Enum.map(names, &%{name: &1})).system_prompt
  end

  defp citation_example(prompt) do
    assert [[example]] = Regex.scan(~r/^<oai-mem-citation>\n.*?^<\/oai-mem-citation>$/ms, prompt)
    example
  end

  defp citation(entries),
    do:
      "Answer\n\n<oai-mem-citation>\n<citation_entries>\n#{entries}\n</citation_entries>\n</oai-mem-citation>"
end
