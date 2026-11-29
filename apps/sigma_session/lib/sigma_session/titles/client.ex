defmodule Sigma.Session.Titles.Client do
  @moduledoc "One bounded, non-retrying Backplane title request using the current LLM credential."
  alias Sigma.Ai.HTTP
  alias Sigma.Session.Providers

  def generate(service, input, generation_id, opts \\ []) do
    request = [
      method: :post,
      url: service.url,
      headers: Providers.auth_headers(service),
      json: %{"input" => input, "generation_id" => generation_id},
      receive_timeout: 20_000,
      cancellation_message: :title_cancel,
      http2_unprocessed_retry: false,
      decode_json: false
    ]

    result =
      case opts[:transport] do
        nil -> receive_response(request)
        transport -> HTTP.request(Keyword.put(request, :transport, transport))
      end

    with {:ok, %{status: 200, body: body}} when is_binary(body) and byte_size(body) <= 8_192 <-
           result,
         {:ok, decoded} <- Formata.JSON.decode(body),
         :ok <- validate(decoded, generation_id) do
      {:ok, decoded["title"]}
    else
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, _} = error -> error
      _ -> {:error, :invalid_title_response}
    end
  end

  def validate(response, generation_id) when is_map(response) do
    title = response["title"]

    if response["generation_id"] == generation_id and is_binary(title) and
         String.valid?(title) and String.trim(title) != "" and String.length(title) <= 80 and
         not Regex.match?(~r/[\x00-\x1F\x7F]/u, title) and
         opaque?(response["request_id"]) and opaque?(response["policy_version"]),
       do: :ok,
       else: {:error, :invalid_title_response}
  end

  def validate(_, _), do: {:error, :invalid_title_response}

  defp receive_response(request) do
    deadline = System.monotonic_time(:millisecond) + 20_000

    with {:ok, response} <- HTTP.stream(request) do
      try do
        read(response, "", deadline)
      after
        HTTP.cancel(response)
      end
    end
  end

  defp read(response, body, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      :title_cancel ->
        {:error, :cancelled}

      message ->
        case HTTP.parse_message(response, message) do
          {:ok, events} -> consume(events, response, body, deadline)
          {:error, _} = error -> error
          :unknown -> read(response, body, deadline)
        end
    after
      remaining -> {:error, :timeout}
    end
  end

  defp consume([], response, body, deadline), do: read(response, body, deadline)

  defp consume([:done | _], response, body, _deadline),
    do: {:ok, %{status: response.status, body: body}}

  defp consume([{:data, chunk} | rest], response, body, deadline) do
    if byte_size(body) + byte_size(chunk) <= 8_192,
      do: consume(rest, response, body <> chunk, deadline),
      else: {:error, :response_too_large}
  end

  defp opaque?(text) when is_binary(text),
    do: byte_size(text) in 1..128 and Enum.all?(:binary.bin_to_list(text), &(&1 in 32..126))

  defp opaque?(_), do: false
end
