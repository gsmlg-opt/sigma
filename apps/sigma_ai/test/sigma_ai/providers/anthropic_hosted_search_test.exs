defmodule Sigma.Ai.Providers.AnthropicHostedSearchTest do
  use ExUnit.Case, async: true

  alias Sigma.Ai.{Provider, ProviderRequest}
  alias Sigma.Ai.Providers.{Anthropic, OpenAIResponses}

  @model %{id: "claude-test", provider: "anthropic", api: "anthropic-messages"}
  @enabled %{
    supported: true,
    enabled: true,
    mode: :live,
    anthropic_version: "web_search_20250305"
  }
  @call %{
    "type" => "server_tool_use",
    "id" => "srv_search",
    "name" => "web_search",
    "input" => %{"query" => "Elixir release"}
  }
  @result %{
    "type" => "web_search_tool_result",
    "tool_use_id" => "srv_search",
    "content" => [
      %{
        "type" => "web_search_result",
        "url" => "https://elixir-lang.org/",
        "title" => "Elixir",
        "encrypted_content" => "opaque-source"
      }
    ]
  }
  @citation %{
    "type" => "web_search_result_location",
    "url" => "https://elixir-lang.org/",
    "title" => "Elixir",
    "encrypted_index" => "opaque-index",
    "cited_text" => "Elixir release"
  }

  test "Anthropic opt-in declares hosted search and streams results and citations without local calls" do
    with_capture_server(sse(frames(@result)), fn base_url, captured ->
      events = stream(Anthropic, base_url, [], true)

      assert %{"tools" => [%{"type" => "web_search_20250305", "name" => "web_search"}]} =
               Agent.get(captured, & &1)

      refute Enum.any?(events, &(&1.type in [:tool_call_started, :tool_call_completed]))

      assert done = Enum.find(events, &(&1.type == :response_completed)),
             inspect(events, limit: :infinity)

      assert [%{type: :text, text: "Found Elixir"}] = done.message.content

      assert %{
               "searches" => [%{"status" => "completed", "call" => @call, "result" => @result}],
               "citations" => [%{"citation" => @citation}]
             } = done.message.metadata["provider_hosted_search"]

      assert Enum.any?(
               events,
               &match?(%{type: :provider_hosted_event, event: %{"status" => "completed"}}, &1)
             )
    end)
  end

  test "hosted blocks do not displace native local call identities or text indices" do
    {:ok, request} =
      Backplane.AiProtocol.Request.new(%{
        model: "test",
        input: [],
        tools: [
          %{name: "clock::curr_time", input_schema: %{"type" => "object", "properties" => %{}}}
        ]
      })

    {:ok, %{body: %{"tools" => [declaration]}}} =
      Backplane.AiProtocol.Codec.Anthropic.prepare_request(request)

    local = %{
      "type" => "tool_use",
      "id" => "local_clock",
      "name" => declaration["name"],
      "input" => %{}
    }

    frames = frames(@result) |> List.insert_at(-3, start(3, local)) |> List.insert_at(-3, stop(3))

    with_capture_server(sse(frames), fn base_url, _captured ->
      request =
        ProviderRequest.new(%{
          model: @model,
          context: %{
            messages: [],
            tools: [
              %{name: "clock::curr_time", parameters: %{"type" => "object", "properties" => %{}}},
              %{type: "web_search", external_web_access: true}
            ]
          },
          options: [api_key: "test", base_url: base_url, hosted_web_search: @enabled]
        })

      events = Provider.stream(Anthropic, request) |> Enum.to_list()
      assert done = Enum.find(events, &(&1.type == :response_completed)), inspect(events)

      assert [
               %{type: :text, text: "Found Elixir"},
               %{type: :tool_call, id: "local_clock", name: "clock::curr_time", arguments: %{}}
             ] = done.message.content

      assert [%{index: 1, tool_call: %{id: "local_clock"}}] =
               Enum.filter(events, &(&1.type == :tool_call_completed))
    end)
  end

  test "settled Anthropic search and citations become ordinary Responses history" do
    message = captured_message(@result)

    with_capture_server(responses_sse(), fn base_url, captured ->
      events = stream(OpenAIResponses, base_url, [message], false)
      assert Enum.any?(events, &(&1.type == :response_completed))
      body = Agent.get(captured, & &1)
      encoded = Formata.JSON.encode!(body["input"])
      assert encoded =~ "Historical provider-hosted web search evidence"
      assert encoded =~ "https://elixir-lang.org/"
      assert encoded =~ "Elixir release"
      refute encoded =~ "opaque-source"
      refute encoded =~ "opaque-index"
      refute Enum.any?(body["input"], &(&1["type"] == "web_search_call"))
      assert body["tools"] == []
    end)
  end

  test "Responses search and citations become ordinary Anthropic history without repeating search" do
    call = %{
      "type" => "web_search_call",
      "id" => "ws_prior",
      "status" => "completed",
      "action" => %{"type" => "search", "query" => "Elixir release"}
    }

    citation = %{
      "type" => "url_citation",
      "url" => "https://elixir-lang.org/",
      "title" => "Elixir",
      "start_index" => 0,
      "end_index" => 5
    }

    answer = %{
      "type" => "message",
      "id" => "answer",
      "role" => "assistant",
      "content" => [
        %{"type" => "output_text", "text" => "Found Elixir", "annotations" => [citation]}
      ]
    }

    output = [call, answer]

    response =
      sse([
        %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_prior", "status" => "completed", "output" => output}
        }
      ])

    with_capture_server(response, fn base_url, _captured ->
      options = [
        api_key: "test",
        base_url: base_url,
        hosted_web_search: %{supported: true, enabled: true, mode: :live}
      ]

      request =
        ProviderRequest.new(%{
          model: %{@model | api: "openai-responses", provider: "openai"},
          context: %{messages: [], tools: [%{type: "web_search", external_web_access: true}]},
          options: options
        })

      events = Provider.stream(OpenAIResponses, request) |> Enum.to_list()
      assert done = Enum.find(events, &(&1.type == :response_completed))
      # Exercise the persisted JSON shape as well as the live provider message.
      metadata = done.message.metadata |> Formata.JSON.encode!() |> Formata.JSON.decode!()
      message = %{done.message | metadata: metadata}

      with_capture_server(sse([%{"type" => "message_stop"}]), fn anthropic_url, captured ->
        events = stream(Anthropic, anthropic_url, [message], false)
        assert Enum.any?(events, &(&1.type == :response_completed))
        body = Agent.get(captured, & &1)
        encoded = Formata.JSON.encode!(body["messages"])
        assert encoded =~ "Historical provider-hosted web search evidence"
        assert encoded =~ "Historical provider search citations"
        assert encoded =~ "https://elixir-lang.org/"
        assert encoded =~ "ws_prior"
        assert body["tools"] == []
        refute Enum.any?(events, &(&1.type in [:provider_hosted_event, :tool_call_started]))
      end)
    end)
  end

  test "Anthropic hosted errors retain their actual native error instead of local tool failure" do
    result = %{
      @result
      | "content" => %{
          "type" => "web_search_tool_result_error",
          "error_code" => "max_uses_exceeded"
        }
    }

    message = captured_message(result)

    assert %{"searches" => [%{"status" => "error", "result" => ^result}]} =
             message.metadata["provider_hosted_search"]
  end

  test "interrupted hosted stream exposes unresolved search without fabricating a result" do
    frames = Enum.take(frames(@result), 3)

    with_capture_server(sse(frames), fn base_url, _captured ->
      events = stream(Anthropic, base_url, [], true)
      refute Enum.any?(events, &(&1.type == :response_completed))
      assert Enum.any?(events, &(&1.type == :response_failed))

      assert event =
               Enum.find(
                 events,
                 &match?(%{type: :provider_hosted_event, event: %{"status" => "unresolved"}}, &1)
               )

      assert %{"searches" => [search]} = event.message.metadata["provider_hosted_search"]
      refute Map.has_key?(search, "result")
    end)
  end

  defp captured_message(result) do
    with_capture_server(sse(frames(result)), fn base_url, _captured ->
      events = stream(Anthropic, base_url, [], true)

      assert done = Enum.find(events, &(&1.type == :response_completed)),
             inspect(events, limit: :infinity)

      done.message
    end)
  end

  defp stream(provider, base_url, messages, enabled) do
    model =
      if provider == Anthropic,
        do: @model,
        else: %{@model | provider: "openai", api: "openai-responses"}

    options = [api_key: "test", base_url: base_url, receive_timeout: 1_000]
    options = if enabled, do: Keyword.put(options, :hosted_web_search, @enabled), else: options
    tools = if enabled, do: [%{type: "web_search", external_web_access: true}], else: []

    Provider.stream(
      provider,
      ProviderRequest.new(%{
        model: model,
        context: %{messages: messages, tools: tools},
        options: options
      })
    )
    |> Enum.to_list()
  end

  defp frames(result),
    do: [
      %{
        "type" => "message_start",
        "message" => %{
          "id" => "msg_search",
          "usage" => %{"input_tokens" => 1, "output_tokens" => 0}
        }
      },
      start(0, @call),
      stop(0),
      start(1, result),
      stop(1),
      start(2, %{"type" => "text", "text" => ""}),
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "text_delta", "text" => "Found Elixir"}
      },
      %{
        "type" => "content_block_delta",
        "index" => 2,
        "delta" => %{"type" => "citations_delta", "citation" => @citation}
      },
      stop(2),
      %{
        "type" => "message_delta",
        "delta" => %{"stop_reason" => "end_turn"},
        "usage" => %{"output_tokens" => 3}
      },
      %{"type" => "message_stop"}
    ]

  defp start(index, block),
    do: %{"type" => "content_block_start", "index" => index, "content_block" => block}

  defp stop(index), do: %{"type" => "content_block_stop", "index" => index}
  defp sse(frames), do: Enum.map(frames, &("data: " <> Formata.JSON.encode!(&1) <> "\n\n"))

  defp responses_sse,
    do:
      sse([
        %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_done",
            "status" => "completed",
            "output" => [],
            "usage" => %{"input_tokens" => 1, "output_tokens" => 0}
          }
        }
      ])

  defp with_capture_server(chunks, fun, opts \\ []) do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen_socket)
    {:ok, captured} = Agent.start_link(fn -> %{} end)
    test_pid = self()

    task =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen_socket)
        request = recv_request(socket, "")

        request
        |> request_body()
        |> Formata.JSON.decode!()
        |> then(&Agent.update(captured, fn _ -> &1 end))

        body = IO.iodata_to_binary(chunks)

        response = [
          "HTTP/1.1 200 OK\r\n",
          "content-type: text/event-stream\r\n",
          "content-length: #{byte_size(body)}\r\n",
          "connection: close\r\n",
          "\r\n",
          body
        ]

        case opts[:pause_after] do
          nil ->
            :ok = :gen_tcp.send(socket, response)

          pause_after ->
            <<prefix::binary-size(^pause_after), suffix::binary>> = body
            :ok = :gen_tcp.send(socket, [Enum.drop(response, -1), prefix])
            send(test_pid, {:sse_paused, self()})

            receive do
              :continue_sse -> :ok = :gen_tcp.send(socket, suffix)
            after
              5_000 -> raise "SSE continuation was not requested"
            end
        end

        :gen_tcp.close(socket)
        :gen_tcp.close(listen_socket)
      end)

    try do
      fun.("http://127.0.0.1:#{port}", captured)
    after
      Agent.stop(captured)
      Task.shutdown(task, 1_000)
      :gen_tcp.close(listen_socket)
    end
  end

  defp recv_request(socket, acc) do
    {:ok, chunk} = :gen_tcp.recv(socket, 0, 1_000)
    acc = acc <> chunk

    case String.split(acc, "\r\n\r\n", parts: 2) do
      [headers, body] ->
        content_length =
          headers
          |> String.split("\r\n")
          |> Enum.find_value(0, fn line ->
            case String.split(line, ":", parts: 2) do
              [name, value] ->
                if String.downcase(name) == "content-length" do
                  value |> String.trim() |> String.to_integer()
                end

              _ ->
                nil
            end
          end)

        if byte_size(body) >= content_length do
          acc
        else
          recv_request(socket, acc)
        end

      [_partial] ->
        recv_request(socket, acc)
    end
  end

  defp request_body(request) do
    [_headers, body] = String.split(request, "\r\n\r\n", parts: 2)
    body
  end
end
