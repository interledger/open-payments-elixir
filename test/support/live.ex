defmodule OpenPayments.Test.Live do
  @moduledoc false
  # Configuration and shared assertions for the opt-in `:live` suite, which runs
  # complete payment flows against a real Open Payments provider such as the
  # Interledger Test Wallet. Values come only from environment variables; none
  # are printed, written to disk or included in failure messages.

  import ExUnit.Assertions

  alias OpenPayments.{
    Client,
    Error,
    Grant,
    IncomingPayment,
    Interaction,
    Key,
    OutgoingPayment,
    Token
  }

  alias OpenPayments.Test.Live.Consent
  alias OpenPayments.Types.{AccessToken, Amount, Continuation, JWKS}

  @delivery_timeout 60_000
  # Upper bound on the provider's `continue.wait`: a larger value fails the test
  # rather than stalling the run or continuing early.
  @max_continue_wait 60_000

  @manifest_path Path.expand("../integration/live/scenarios.json", __DIR__)
  @external_resource @manifest_path

  @groups %{
    signing: ~w(OP_KEY_ID),
    wallets: ~w(OP_SENDER_WALLET OP_RECEIVER_WALLET),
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
      if :signing in groups,
        do:
          missing ++
            one_of(get_env, @key_sources) ++
            one_of(get_env, ~w(OP_CLIENT_WALLET OP_SENDER_WALLET)),
        else: missing

    if missing != [], do: "live test settings missing: " <> Enum.join(missing, ", ")
  end

  @doc """
  `skip_reason/2` for a live test module's `@moduletag skip:`. ExUnit reports a skipped
  test without its reason, so when live tests were requested (`--include live` or
  `--only live`) the missing variable names are also printed to stderr after the
  run, where trace output cannot bury them. Plain `mix test` prints nothing.

  Options `:get_env`, `:config` and `:notify` replace the environment, the ExUnit
  configuration and the deferred printing.
  """
  def module_skip(module, groups, opts \\ []) do
    reason = skip_reason(groups, Keyword.get(opts, :get_env, &System.get_env/1))
    config = Keyword.get_lazy(opts, :config, &ExUnit.configuration/0)
    notify = Keyword.get(opts, :notify, &print_after_suite/1)

    if reason && live_requested?(config), do: notify.("#{inspect(module)} skipped, #{reason}")

    reason
  end

  defp print_after_suite(message), do: ExUnit.after_suite(fn _ -> IO.puts(:stderr, message) end)

  # `--include live`, `--only live`, or a `path:line` run, which includes by location.
  defp live_requested?(config) do
    config
    |> Keyword.get(:include, [])
    |> Enum.any?(fn
      :live -> true
      {key, _} -> key in [:live, :location, :line]
      _ -> false
    end)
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
      # Kept verbatim: spaces at either end can be part of a password.
      password: optional(get_env, "OP_SENDER_PASSWORD") && get_env.("OP_SENDER_PASSWORD")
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

  @doc "Requests a grant that the provider issues without interaction; tracks it as `name`."
  def grant!(%__MODULE__{client: client} = config, name, wallet, access) do
    grant =
      ok!(
        Grant.request(client, wallet.auth_server, %{"access_token" => %{"access" => access}}),
        "grant request"
      )

    # Track before asserting, so an unexpected response still cancels the grant.
    track(config, name, grant.access_token, grant.continue)
    # match?/2, because a failed `assert pattern = expr` prints `expr`, not the message.
    assert match?(%AccessToken{}, grant.access_token), "Expected a non-interactive grant"
    grant
  end

  @doc """
  Requests an interactive grant, approves it in headless Chrome, verifies the
  callback hash and continues. Returns the continuation response (token and the
  latest continuation for cancellation), tracked as `name`.
  """
  def interactive_grant!(%__MODULE__{client: client} = config, name, wallet, access) do
    {finish_uri, stop} = Consent.listen()

    try do
      nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      endpoint = wallet.auth_server

      grant =
        client
        |> Grant.request(endpoint, %{
          "access_token" => %{"access" => access},
          "interact" => %{
            "start" => ["redirect"],
            "finish" => %{"method" => "redirect", "uri" => finish_uri, "nonce" => nonce}
          }
        })
        |> ok!("interactive grant request")

      received_at = System.monotonic_time(:millisecond)
      # Cancels the pending grant if consent, hash verification or continue fails.
      track(config, name, grant.access_token, grant.continue)

      assert is_nil(grant.access_token) and is_binary(grant.interact.redirect),
             "Expected a pending grant with an interaction redirect"

      %{"interact_ref" => ref, "hash" => hash} =
        Consent.approve!(grant.interact.redirect, finish_uri, config.login, config.password)

      hash
      |> Interaction.verify_hash(
        client_nonce: nonce,
        server_nonce: grant.interact.finish,
        interact_ref: ref,
        grant_endpoint: endpoint
      )
      |> ok!("callback hash verification")

      wait_ms =
        (grant.continue.wait || 0) * 1_000 - (System.monotonic_time(:millisecond) - received_at)

      # Continuing early could be refused after consent; stop instead, and cleanup
      # cancels the grant.
      if wait_ms > @max_continue_wait,
        do:
          flunk(
            "The provider's wait leaves #{div(wait_ms, 1_000)} s before continuing, " <>
              "over the #{div(@max_continue_wait, 1_000)} s limit"
          )

      if wait_ms > 0, do: Process.sleep(wait_ms)

      continued =
        ok!(Grant.continue(client, grant.continue, %{"interact_ref" => ref}), "grant continue")

      track(config, name, continued.access_token, continued.continue || grant.continue)
      assert match?(%AccessToken{}, continued.access_token), "Expected a token after consent"
      continued
    after
      stop.()
    end
  end

  @doc """
  Registers best-effort cleanup under `name`, so a failing test still revokes the
  token and cancels the grant. Either may be nil (a pending grant has no token yet).
  Call again with the same name after continuation or rotation.
  """
  def track(%__MODULE__{client: client}, name, token, continuation)
      when (is_nil(token) or is_struct(token, AccessToken)) and
             (is_nil(continuation) or is_struct(continuation, Continuation)) do
    ExUnit.Callbacks.on_exit({__MODULE__, name}, fn ->
      if token, do: _ = Token.revoke(client, token)
      if continuation, do: _ = Grant.cancel(client, continuation)
    end)
  end

  @doc "Revokes the token and cancels its grant, asserting both succeed."
  def retire!(
        %__MODULE__{client: client},
        name,
        %AccessToken{} = token,
        %Continuation{} = continuation
      ) do
    ok!(Token.revoke(client, token), "token revoke")
    ok!(Grant.cancel(client, continuation), "grant cancel")
    ExUnit.Callbacks.on_exit({__MODULE__, name}, fn -> :ok end)
  end

  @doc """
  Polls the outgoing and incoming payments until the outgoing payment has sent its
  full debit amount and the incoming payment has received `expected`.
  """
  def await_delivery!(
        %__MODULE__{client: client},
        outgoing,
        sender_token,
        incoming,
        receiver_token,
        expected
      ) do
    deadline = System.monotonic_time(:millisecond) + @delivery_timeout

    await_delivery(
      client,
      {outgoing, sender_token},
      {incoming, receiver_token},
      expected,
      deadline
    )
  end

  defp await_delivery(
         client,
         {outgoing_id, sender_token} = sent,
         {incoming_id, receiver_token} = received,
         expected,
         deadline
       ) do
    outgoing =
      ok!(OutgoingPayment.get(client, outgoing_id, access_token: sender_token), "outgoing read")

    incoming =
      ok!(IncomingPayment.get(client, incoming_id, access_token: receiver_token), "incoming read")

    refute outgoing.failed, "The provider reported a failed outgoing payment"

    cond do
      # `failed` may be omitted (nil); the refute above already rejects true.
      outgoing.sent_amount == outgoing.debit_amount and
          same_amount?(incoming.received_amount, expected) ->
        {outgoing, incoming}

      System.monotonic_time(:millisecond) > deadline ->
        flunk("Delivery was not confirmed within #{div(@delivery_timeout, 1_000)} seconds")

      true ->
        Process.sleep(1_000)
        await_delivery(client, sent, received, expected, deadline)
    end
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

  defp one_of(get_env, names) do
    if Enum.any?(names, &set?(get_env, &1)), do: [], else: [Enum.join(names, " or ")]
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
