defmodule Sigma.Ai.ModelDiscoveryTest do
  use ExUnit.Case, async: true

  alias Sigma.Ai.{ModelDiscovery, ProviderEndpoint}

  # Hermetic Sigma.Ai.HTTP transport: receives the normalized request.
  defp request_options(adapter), do: [transport: adapter]

  defp header(request, name),
    do: for({key, value} <- request.headers, String.downcase(key) == name, do: value)

  test "OpenAI discovery uses the saved connection and normalizes unique descriptors" do
    config = %{
      "api_type" => "openai-responses",
      "base_url" => "https://models.example/v1/",
      "resolved_key" => "test-key",
      "auth_type" => "custom_header",
      "auth_header_name" => "x-token"
    }

    adapter = fn request ->
      assert request.url == "https://models.example/v1/models"
      assert header(request, "x-token") == ["test-key"]
      assert header(request, "authorization") == []

      {:ok,
       %{
         status: 200,
         body: %{
           "data" => [
             %{"id" => " alpha ", "name" => "Alpha", "context_window" => 128_000},
             %{"id" => "alpha"},
             %{"id" => "beta"},
             %{"id" => ""},
             %{"bad" => true}
           ]
         }
       }}
    end

    assert {:ok, [alpha, %{"id" => "beta", "name" => "beta"}]} =
             ModelDiscovery.discover(config, request_options(adapter))

    assert alpha == %{"id" => "alpha", "name" => "Alpha", "contextWindow" => 128_000}
  end

  test "Anthropic discovery follows cursors without duplicating /v1" do
    config = %{
      "api_type" => "anthropic",
      "base_url" => "https://models.example/v1/",
      "resolved_key" => "secret"
    }

    adapter = fn request ->
      assert URI.parse(request.url).path == "/v1/models"
      assert header(request, "x-api-key") == ["secret"]
      assert header(request, "anthropic-version") == ["2023-06-01"]

      body =
        case URI.decode_query(URI.parse(request.url).query || "") do
          %{"after_id" => "a"} ->
            %{"data" => [%{"id" => "b", "display_name" => "Model B"}], "has_more" => false}

          _ ->
            %{"data" => [%{"id" => "a"}], "has_more" => true, "last_id" => "a"}
        end

      {:ok, %{status: 200, body: body}}
    end

    assert {:ok, [%{"id" => "a", "name" => "a"}, %{"id" => "b", "name" => "Model B"}]} =
             ModelDiscovery.discover(config, request_options(adapter))
  end

  test "Backplane connections use the Sigma catalog and retain importable capabilities" do
    config = %{
      "kind" => "backplane",
      "api_type" => "openai",
      "base_url" => "https://models.example/gateway/v1/",
      "service_origin" => "https://services.example",
      "resolved_key" => "catalog-key",
      "auth_type" => "bearer"
    }

    adapter = fn request ->
      assert request.url == "https://models.example/gateway/v1/model-catalog/sigma"
      assert header(request, "authorization") == ["Bearer catalog-key"]

      {:ok,
       %{
         status: 200,
         body: %{
           "models" => [
             %{
               "slug" => "provider/model",
               "display_name" => "Display",
               "context_window" => 128_000,
               "max_output_tokens" => 4096,
               "input_modalities" => ["text", "image"],
               "supports_reasoning" => true,
               "supported_reasoning_levels" => [
                 %{"effort" => "high", "description" => "High"}
               ],
               "default_reasoning_level" => "high",
               "base_instructions" => "Do not import this instruction",
               "shell_type" => "unified_exec"
             },
             %{"slug" => "unknown", "max_output_tokens" => 0, "input_modalities" => true},
             %{"slug" => "quiet", "supports_reasoning" => false}
           ]
         }
       }}
    end

    assert {:ok, [known, unknown, quiet]} =
             ModelDiscovery.discover(config, request_options(adapter))

    assert known == %{
             "id" => "provider/model",
             "name" => "Display",
             "contextWindow" => 128_000,
             "maxTokens" => 4096,
             "input" => ["text", "image"],
             "reasoning" => true,
             "reasoningEfforts" => ["high"],
             "default_reasoning_level" => "high"
           }

    assert unknown == %{"id" => "unknown", "name" => "unknown"}
    assert quiet == %{"id" => "quiet", "name" => "quiet", "reasoning" => false}

    assert Sigma.Ai.ReasoningEffort.levels(Sigma.Ai.Providers.OpenAIResponses, known) == ["high"]
    assert Sigma.Ai.ReasoningEffort.levels(Sigma.Ai.Providers.OpenAIResponses, quiet) == []
  end

  test "Backplane Anthropic discovery selects its matching protocol and preserves prefixes" do
    for base_url <- ["https://models.example/gateway", "https://models.example/gateway/v1/"] do
      config = %{
        "kind" => "backplane",
        "api_type" => "anthropic",
        "base_url" => base_url,
        "resolved_key" => "catalog-key"
      }

      adapter = fn request ->
        assert request.url ==
                 "https://models.example/gateway/v1/model-catalog/sigma?protocol=anthropic_messages"

        assert header(request, "x-api-key") == ["catalog-key"]
        assert header(request, "anthropic-version") == ["2023-06-01"]
        {:ok, %{status: 200, body: %{"models" => [%{"slug" => "provider/claude"}]}}}
      end

      assert {:ok, [%{"id" => "provider/claude", "name" => "provider/claude"}]} =
               ModelDiscovery.discover(config, request_options(adapter))
    end
  end

  test "named Backplane endpoints continue using their restricted model listing" do
    for api <- ["openai", "openai-responses", "anthropic"],
        prefix <- ["", "/gateway"],
        version <- ["", "/v1/"] do
      config = %{
        "kind" => "backplane",
        "api_type" => api,
        "base_url" => "https://models.example#{prefix}/endpoints/named#{version}"
      }

      adapter = fn request ->
        assert request.url == "https://models.example#{prefix}/endpoints/named/v1/models"
        {:ok, %{status: 200, body: %{"data" => []}}}
      end

      assert {:ok, []} = ModelDiscovery.discover(config, request_options(adapter))
      expected = "https://models.example#{prefix}/endpoints/named"
      base = ProviderEndpoint.invocation_base(config)
      assert base == if(api == "anthropic", do: expected, else: expected <> "/v1")

      assert ProviderEndpoint.invocation_base(%{config | "kind" => "custom"}) ==
               config["base_url"]
    end
  end

  test "an empty or failed Backplane catalog is authoritative without another request" do
    config = Map.put(openai_config(), "kind", "backplane")

    for {response, result} <- [
          {%{status: 200, body: %{"models" => []}}, {:ok, []}},
          {%{status: 404, body: %{}}, {:error, :unsupported}},
          {%{status: 503, body: %{}}, {:error, :unavailable}}
        ] do
      ref = make_ref()
      owner = self()

      adapter = fn request ->
        send(owner, ref)
        assert request.url == "https://models.example/v1/model-catalog/sigma"
        {:ok, response}
      end

      assert ModelDiscovery.discover(config, request_options(adapter)) == result
      assert_received ^ref
      refute_received ^ref
    end
  end

  test "catalogs reject malformed models and keep the models envelope authoritative" do
    config = Map.put(openai_config(), "kind", "backplane")

    for body <- [
          %{},
          %{"data" => []},
          %{"models" => "invalid"},
          %{"models" => [nil]},
          %{"models" => [%{"id" => "ordinary"}]},
          %{"models" => [%{"slug" => "valid"}, %{"slug" => " "}]}
        ] do
      adapter = fn _request -> {:ok, %{status: 200, body: body}} end

      assert {:error, :invalid_response} =
               ModelDiscovery.discover(config, request_options(adapter))
    end

    adapter = fn _request ->
      {:ok,
       %{
         status: 200,
         body: %{
           "models" => [
             %{"slug" => "route", "id" => "wrong", "display_name" => "First", "name" => "Wrong"},
             %{"slug" => "route", "display_name" => "Duplicate"},
             %{"slug" => "second"}
           ],
           "data" => [%{"id" => "ordinary"}]
         }
       }}
    end

    assert {:ok, [%{"id" => "route", "name" => "First"}, %{"id" => "second", "name" => "second"}]} =
             ModelDiscovery.discover(config, request_options(adapter))

    assert {:ok, [%{"id" => "ordinary", "name" => "ordinary"}]} =
             ModelDiscovery.discover(openai_config(), request_options(adapter))

    adapter = fn _request -> {:ok, %{status: 200, body: %{"models" => []}}} end

    assert {:error, :invalid_response} =
             ModelDiscovery.discover(openai_config(), request_options(adapter))
  end

  test "keyless connections send no credential header and empty discovery succeeds" do
    adapter = fn request ->
      assert header(request, "authorization") == []
      assert header(request, "x-api-key") == []
      {:ok, %{status: 200, body: %{"data" => []}}}
    end

    assert {:ok, []} = ModelDiscovery.discover(openai_config(), request_options(adapter))
  end

  test "does not expose credential-bearing error bodies or transport reasons" do
    for {status, error} <- [
          {401, :unauthorized},
          {403, :forbidden},
          {404, :unsupported},
          {503, :unavailable}
        ] do
      adapter = fn _request ->
        {:ok, %{status: status, body: %{"error" => "secret"}}}
      end

      assert {:error, ^error} = ModelDiscovery.discover(openai_config(), request_options(adapter))
    end

    adapter = fn _request -> {:error, :timeout} end
    assert {:error, :timeout} = ModelDiscovery.discover(openai_config(), request_options(adapter))
  end

  test "invalid payloads and incomplete pagination cannot masquerade as complete discovery" do
    for body <- [%{}, %{"data" => "bad"}, %{"data" => [%{"id" => "a"}], "has_more" => true}] do
      adapter = fn _request -> {:ok, %{status: 200, body: body}} end

      assert {:error, :invalid_response} =
               ModelDiscovery.discover(openai_config(), request_options(adapter))
    end

    adapter = fn _request ->
      {:ok,
       %{status: 200, body: %{"data" => [%{"id" => "a"}], "has_more" => true, "last_id" => "a"}}}
    end

    assert {:error, :invalid_response} =
             ModelDiscovery.discover(openai_config(), request_options(adapter))
  end

  test "invalid connection URLs fail before sending credentials" do
    adapter = fn _ -> flunk("must not make request") end

    for url <- [
          "",
          "file:///tmp/models",
          "https://user:password@example.com",
          "https://example.com/v1?key=secret"
        ] do
      config = Map.put(openai_config(), "base_url", url)
      assert {:error, :invalid_url} = ModelDiscovery.discover(config, request_options(adapter))
    end
  end

  defp openai_config, do: %{"api_type" => "openai", "base_url" => "https://models.example/v1"}
end
