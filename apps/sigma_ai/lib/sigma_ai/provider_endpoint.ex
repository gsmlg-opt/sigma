defmodule Sigma.Ai.ProviderEndpoint do
  @moduledoc "Resolves the saved LLM base for catalog discovery and model requests."

  def parse(%{"base_url" => value} = config) when is_binary(value) do
    uri = URI.parse(String.trim(value))

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
         is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) do
      path = String.trim_trailing(uri.path || "", "/")

      path =
        if config["kind"] == "backplane" and not String.ends_with?(path, "/v1"),
          do: path <> "/v1",
          else: path

      {:ok, %{uri | path: path}}
    else
      {:error, :invalid_url}
    end
  rescue
    ArgumentError -> {:error, :invalid_url}
  end

  def parse(_), do: {:error, :invalid_url}

  # Responses appends /responses, while Anthropic appends /v1/messages.
  # Resolve both against the same versioned path used to discover the model.
  def invocation_base(%{"kind" => "backplane"} = config) do
    case parse(config) do
      {:ok, uri} ->
        if config["api_type"] in ["openai", "openai-responses"],
          do: URI.to_string(uri),
          else: URI.to_string(%{uri | path: String.replace_suffix(uri.path, "/v1", "")})

      {:error, :invalid_url} ->
        config["base_url"] || ""
    end
  end

  def invocation_base(config), do: config["base_url"] || ""
end
