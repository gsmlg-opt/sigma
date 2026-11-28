defmodule Sigma.Web.HostedCitations do
  @moduledoc false

  def sources(%{role: :assistant, metadata: metadata}) when is_map(metadata) do
    sources =
      case metadata["openai_responses_hosted"] do
        %{"version" => 1, "items" => items} when is_list(items) ->
          Enum.flat_map(items, &item_sources/1)

        _ ->
          []
      end

    Enum.uniq_by(sources ++ anthropic_sources(metadata["provider_hosted_search"]), & &1.url)
  end

  def sources(_), do: []

  defp item_sources(%{"item" => %{"type" => "message", "content" => content}})
       when is_list(content) do
    Enum.flat_map(content, fn
      %{"type" => "output_text", "annotations" => annotations} when is_list(annotations) ->
        Enum.flat_map(annotations, &source/1)

      _ ->
        []
    end)
  end

  defp item_sources(_), do: []

  defp anthropic_sources(%{"version" => 1, "citations" => citations}) when is_list(citations) do
    Enum.flat_map(citations, fn
      %{
        "source_protocol" => "anthropic",
        "citation" => %{"type" => "web_search_result_location"} = citation
      } ->
        source(Map.put(citation, "type", "url_citation"))

      _ ->
        []
    end)
  end

  defp anthropic_sources(_), do: []

  defp source(%{"type" => "url_citation", "url" => url, "title" => title})
       when is_binary(url) and is_binary(title) do
    uri = URI.parse(url)

    if String.valid?(url) and String.valid?(title) and
         not String.match?(url, ~r/[\x00-\x20\x7f]/u) and
         uri.scheme in ["https", "http"] and is_binary(uri.host) and uri.host != "" and
         is_nil(uri.userinfo) do
      [%{url: url, title: if(String.trim(title) == "", do: uri.host, else: title)}]
    else
      []
    end
  end

  defp source(_), do: []
end
