defmodule OpenPayments.Test.Live do
  @moduledoc false
  # Configuration and shared assertions for the opt-in `:live` suite, which runs
  # complete payment flows against a real Open Payments provider such as the
  # Interledger Test Wallet. Values come only from environment variables; none
  # are printed, written to disk or included in failure messages.

  import ExUnit.Assertions

  alias OpenPayments.{Client, Error, Key}
  alias OpenPayments.Types.{Amount, JWKS}

  @manifest_path Path.expand("../integration/live/scenarios.json", __DIR__)
  @external_resource @manifest_path

  @groups %{
    signing: ~w(OP_SENDER_WALLET OP_RECEIVER_WALLET OP_KEY_ID),
    consent: ~w(OP_SENDER_LOGIN OP_SENDER_PASSWORD),
    currencies: ~w(OP_EUR_WALLET OP_GBP_WALLET)
  }
  @key_sources ~w(OP_PRIVATE_KEY OP_PRIVATE_KEY_FILE)

  @derive {Inspect, only: []}
  defstruct [
    :client,
    :key,
    :client_wallet,
    :sender_wallet,
    :receiver_wallet,
    :eur_wallet,
    :gbp_wallet,
    :login,
    :password
  ]

  @doc "The scenario manifest: scenario ID to recipe."
  def scenarios, do: @manifest_path |> File.read!() |> Jason.decode!() |> Map.fetch!("scenarios")

  def manifest_path, do: @manifest_path

  @doc """
  Returns nil when every variable in the requested groups is set, otherwise a skip
  reason naming the missing variables (never their values).
  """
  def skip_reason(groups, get_env \\ &System.get_env/1) do
    missing =
      Enum.flat_map(groups, fn group ->
        Enum.reject(Map.fetch!(@groups, group), &set?(get_env, &1))
      end)

    missing =
      if :signing in groups and not Enum.any?(@key_sources, &set?(get_env, &1)),
        do: missing ++ ["OP_PRIVATE_KEY or OP_PRIVATE_KEY_FILE"],
        else: missing

    if missing != [], do: "live test settings missing: " <> Enum.join(missing, ", ")
  end

  @doc "Builds the authenticated client and wallet settings from the environment."
  def config!(get_env \\ &System.get_env/1) do
    key = key!(get_env)

    client_wallet =
      optional(get_env, "OP_CLIENT_WALLET") || required!(get_env, "OP_SENDER_WALLET")

    %__MODULE__{
      client: ok!(Client.new_authenticated(wallet_address: client_wallet, key: key), "client"),
      key: key,
      client_wallet: client_wallet,
      sender_wallet: optional(get_env, "OP_SENDER_WALLET"),
      receiver_wallet: optional(get_env, "OP_RECEIVER_WALLET"),
      eur_wallet: optional(get_env, "OP_EUR_WALLET"),
      gbp_wallet: optional(get_env, "OP_GBP_WALLET"),
      login: optional(get_env, "OP_SENDER_LOGIN"),
      password: optional(get_env, "OP_SENDER_PASSWORD")
    }
  end

  @doc "True when the configured key's public material is published in the JWKS."
  def registered?(%Key{} = key, %JWKS{keys: keys}) do
    expected = Key.public_jwk(key)

    Enum.any?(keys, fn jwk ->
      {jwk.kid, jwk.alg, jwk.kty, jwk.crv, jwk.x} ==
        {expected.kid, expected.alg, expected.kty, expected.crv, expected.x}
    end)
  end

  @doc "Unwraps an SDK result, failing with a diagnostic free of provider payloads."
  def ok!({:ok, value}, _step), do: value
  def ok!(:ok, _step), do: :ok

  def ok!({:error, %Error{} = error}, step) do
    # Provider payloads, URLs, codes and descriptions can contain credentials.
    flunk(
      "Live step #{step} failed: kind=#{error.kind}, status=#{inspect(error.status)}, " <>
        "operation=#{inspect(error.operation)}"
    )
  end

  @doc "Builds a protocol amount map in a wallet's asset."
  def amount(wallet, value) do
    %{
      "value" => to_string(value),
      "assetCode" => wallet.asset_code,
      "assetScale" => wallet.asset_scale
    }
  end

  @doc "Compares a typed amount with a protocol amount map."
  def same_amount?(%Amount{} = actual, %{} = expected) do
    {actual.value, actual.asset_code, actual.asset_scale} ==
      {expected["value"], expected["assetCode"], expected["assetScale"]}
  end

  def same_amount?(_actual, _expected), do: false

  @doc "Metadata identifying this run's resources at the provider."
  def metadata(scenario, extra \\ %{}) do
    Map.merge(
      %{
        "description" => "Open Payments Elixir SDK live test #{scenario}",
        "testScenario" => "live-#{scenario}",
        "testRunId" => Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
      },
      extra
    )
  end

  defp key!(get_env) do
    key_id = required!(get_env, "OP_KEY_ID")

    source =
      case {optional(get_env, "OP_PRIVATE_KEY"), optional(get_env, "OP_PRIVATE_KEY_FILE")} do
        {nil, nil} -> flunk("Set OP_PRIVATE_KEY or OP_PRIVATE_KEY_FILE")
        {nil, path} -> Key.from_file(path, key_id)
        {"-----BEGIN" <> _ = pem, _path} -> Key.from_pem(pem, key_id)
        {encoded, _path} -> Key.from_base64_pem(encoded, key_id)
      end

    ok!(source, "private key")
  end

  defp set?(get_env, name), do: not is_nil(optional(get_env, name))

  defp optional(get_env, name) do
    case get_env.(name) do
      value when is_binary(value) ->
        value = String.trim(value)
        if value != "" and String.valid?(value), do: value

      _ ->
        nil
    end
  end

  defp required!(get_env, name), do: optional(get_env, name) || flunk("Set #{name}")
end
