defmodule OpenPayments.WalletAddress.URL do
  @moduledoc false

  alias OpenPayments.{Client, Error, PaymentPointer}
  alias OpenPayments.Request.URL, as: RequestURL
  alias OpenPayments.Types.Validation

  # Open Payments wallet addresses have no port
  # (https://openpayments.dev/concepts/wallet-addresses/). HTTP development URLs
  # (allow_http) and HTTPS URLs with allow_wallet_address_port are the opt-in
  # exceptions; RequestURL.prepare/2 still checks the scheme and port range.
  @spec prepare(String.t(), Client.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def prepare(address, client) do
    with {:ok, url} <- resolve(address), do: validate_url(url, client)
  end

  defp validate_url(url, client) do
    allow_http = Client.allow_http?(client)

    with true <- Validation.absolute_uri?(url),
         %{} = parts <- :uri_string.parse(url),
         false <- Map.has_key?(parts, :query),
         true <- not Map.has_key?(parts, :port) or port_allowed?(parts, client),
         {:ok, url} <- RequestURL.prepare(url, allow_http) do
      {:ok, url}
    else
      _other -> invalid()
    end
  end

  # An empty port (:undefined) means the scheme default; port 0 is not connectable.
  defp port_allowed?(%{scheme: scheme, port: port}, client)
       when port == :undefined or port in 1..65_535 do
    case String.downcase(scheme) do
      "http" -> Client.allow_http?(client)
      "https" -> Client.allow_wallet_address_port?(client)
      _other -> false
    end
  end

  defp port_allowed?(_parts, _client), do: false

  defp resolve("$" <> _address = pointer), do: PaymentPointer.to_url(pointer)
  defp resolve(address), do: {:ok, address}

  defp invalid,
    do:
      {:error,
       %Error{
         kind: :validation,
         description: "Invalid Open Payments wallet URL",
         validation_errors: [
           %{
             field: :wallet_address,
             message:
               "must be a wallet URL without user-info, query or fragment, and without a port unless allow_http (HTTP) or allow_wallet_address_port (HTTPS) is enabled; ports must be 1 to 65535"
           }
         ]
       }}
end
