defmodule Sigma.Session.Providers do
  @moduledoc "Resolve explicitly configured shared connections for each service."
  alias Sigma.Session.ConfigManager

  def resolve_service(provider_id, service, opts \\ [])

  def resolve_service(provider_id, service, opts) when service in [:mcp, :skills, :titles] do
    ConfigManager.transaction(fn ->
      case ConfigManager.get_config()["providers"][provider_id] do
        %{"kind" => "backplane"} = provider ->
          origin = String.trim_trailing(String.trim(provider["service_origin"] || ""), "/")
          credential_id = provider["credential_id"] || ""

          cond do
            not valid_origin?(origin) ->
              {:error, :invalid_service_origin}

            not valid_endpoint?(service, opts[:endpoint]) ->
              {:error, :invalid_endpoint}

            credential_required?(service, credential_id, opts[:endpoint]) and
                not ConfigManager.credential_available?(credential_id) ->
              {:error, :credential_unavailable}

            true ->
              {:ok,
               %{
                 provider_id: provider_id,
                 kind: "backplane",
                 service: service,
                 origin: origin,
                 url: service_url(origin, service, opts[:endpoint]),
                 credential_id: credential_id,
                 credential_supplier: ConfigManager.credential_supplier(credential_id),
                 auth_type: "bearer",
                 auth_header_name: "authorization"
               }}
          end

        nil ->
          {:error, :provider_unavailable}

        _ ->
          {:error, :service_unavailable}
      end
    end)
  end

  defp credential_required?(:skills, "", _endpoint), do: false
  defp credential_required?(:titles, "", endpoint) when endpoint in [nil, ""], do: false
  defp credential_required?(_service, _credential_id, _endpoint), do: true

  defp service_url(origin, :mcp, _endpoint), do: origin <> "/mcp"
  defp service_url(origin, :skills, _endpoint), do: origin

  defp service_url(origin, :titles, endpoint) when endpoint in [nil, ""],
    do: origin <> "/api/llm/titles"

  defp service_url(origin, :titles, endpoint),
    do: origin <> "/endpoints/" <> endpoint <> "/api/llm/titles"

  defp valid_endpoint?(:titles, endpoint) when endpoint not in [nil, ""],
    do: is_binary(endpoint) and Regex.match?(~r/^[a-z0-9][a-z0-9_-]{0,62}$/, endpoint)

  defp valid_endpoint?(_service, _endpoint), do: true

  def valid_http_url?(url) when is_binary(url) do
    uri = URI.parse(url)

    uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
      is_nil(uri.userinfo) and is_nil(uri.fragment)
  end

  def valid_http_url?(_), do: false

  defp valid_origin?(origin) do
    uri = URI.parse(origin)
    valid_http_url?(origin) and uri.path in [nil, "", "/"] and is_nil(uri.query)
  end

  def auth_headers(service) do
    case service.credential_supplier.() do
      key when is_binary(key) and key != "" -> %{"authorization" => "Bearer " <> key}
      _ -> %{}
    end
  end
end
