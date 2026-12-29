defmodule Sigma.Web.ProtocolToken do
  @moduledoc "Shared Protocol V1 bearer token verification."

  @spec verify(term()) :: :ok | :error
  def verify(token) when is_binary(token) do
    expected = resolve()

    if is_binary(expected) and byte_size(expected) >= 32 and
         byte_size(token) == byte_size(expected) and
         Plug.Crypto.secure_compare(token, expected) do
      :ok
    else
      :error
    end
  end

  def verify(_token), do: :error

  # When a reference is configured an unavailable Agent cannot re-enable a
  # retired environment token. Use the same resolver on both protocol hosts.
  defp resolve do
    case System.get_env("SIGMA_PROTOCOL_TOKEN_SECRET") do
      nil ->
        Application.get_env(:sigma_web, :protocol_token) || System.get_env("SIGMA_PROTOCOL_TOKEN")

      reference ->
        with [path, field] when path != "" and field != "" <- String.split(reference, "#"),
             {:ok, %{data: %{^field => value}}} <- SecretHub.SDK.get_secret(path, timeout: 2500),
             true <- is_binary(value) and byte_size(value) <= 8192 do
          value
        else
          _ -> nil
        end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
