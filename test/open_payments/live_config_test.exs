defmodule OpenPayments.LiveConfigTest do
  use ExUnit.Case, async: true

  alias OpenPayments.{Client, Key}
  alias OpenPayments.Test.Live

  @fixture_path Path.expand("../fixtures/keys/node-pem.json", __DIR__)
  @external_resource @fixture_path

  setup do
    pem = @fixture_path |> File.read!() |> Jason.decode!() |> Map.fetch!("ed25519")

    env = %{
      "OP_SENDER_WALLET" => "https://wallet.example.com/sender",
      "OP_RECEIVER_WALLET" => "https://wallet.example.com/receiver",
      "OP_KEY_ID" => "public-fixture-key",
      "OP_PRIVATE_KEY" => Base.encode64(pem),
      "OP_SENDER_LOGIN" => "sender@example.com",
      "OP_SENDER_PASSWORD" => "fixture-password",
      "OP_EUR_WALLET" => "https://wallet.example.com/eur",
      "OP_GBP_WALLET" => "https://wallet.example.com/gbp"
    }

    %{env: env, pem: pem}
  end

  test "complete settings run every group", %{env: env} do
    assert is_nil(Live.skip_reason([:signing, :wallets, :consent, :currencies], getter(env)))
  end

  test "scenarios need no receiver wallet, and an explicit client wallet replaces the sender", %{
    env: env
  } do
    env = Map.drop(env, ["OP_RECEIVER_WALLET", "OP_SENDER_WALLET"])
    reason = Live.skip_reason([:signing, :consent, :currencies], getter(env))
    assert reason =~ "OP_CLIENT_WALLET or OP_SENDER_WALLET"
    refute reason =~ "OP_RECEIVER_WALLET"

    env = Map.put(env, "OP_CLIENT_WALLET", "https://wallet.example.com/client")
    assert is_nil(Live.skip_reason([:signing, :consent, :currencies], getter(env)))
    assert Live.skip_reason([:wallets], getter(env)) =~ "OP_RECEIVER_WALLET"
  end

  test "missing or blank settings skip with variable names only", %{env: env} do
    env = env |> Map.delete("OP_KEY_ID") |> Map.put("OP_SENDER_PASSWORD", " \n")
    reason = Live.skip_reason([:signing, :consent], getter(env))

    assert reason =~ "OP_KEY_ID"
    assert reason =~ "OP_SENDER_PASSWORD"
    refute reason =~ "OP_SENDER_LOGIN"
    refute reason =~ "sender@example.com"
    assert is_nil(Live.skip_reason([:currencies], getter(env)))
  end

  test "signing needs one private-key source", %{env: env} do
    reason = Live.skip_reason([:signing], getter(Map.delete(env, "OP_PRIVATE_KEY")))
    assert reason =~ "OP_PRIVATE_KEY or OP_PRIVATE_KEY_FILE"
  end

  test "an empty environment skips every group" do
    for groups <- [[:signing], [:wallets], [:consent], [:currencies]] do
      assert is_binary(Live.skip_reason(groups, getter(%{})))
    end
  end

  test "module skips print missing names only when live tests were requested", %{env: env} do
    test = self()

    skip = fn env, config ->
      Live.module_skip(SomeLiveTest, [:consent],
        get_env: getter(env),
        config: config,
        notify: &send(test, {:notice, &1})
      )
    end

    for include <- [[:live], [live: "true"], [location: {"live_test.exs", 37}]] do
      assert skip.(%{}, include: include) =~ "OP_SENDER_LOGIN"

      assert_received {:notice,
                       "SomeLiveTest skipped, live test settings missing: OP_SENDER_LOGIN" <> _}
    end

    assert is_binary(skip.(%{}, include: []))
    assert is_binary(skip.(%{}, []))
    assert is_nil(skip.(env, include: [:live]))
    refute_received {:notice, _}
  end

  test "builds a client from base64, PEM or file keys without exposing settings", %{
    env: env,
    pem: pem
  } do
    path = Path.join(System.tmp_dir!(), "op-live-#{System.unique_integer([:positive])}.pem")
    File.write!(path, pem)
    on_exit(fn -> File.rm(path) end)

    variants = [
      env,
      Map.put(env, "OP_PRIVATE_KEY", pem),
      env |> Map.delete("OP_PRIVATE_KEY") |> Map.put("OP_PRIVATE_KEY_FILE", path)
    ]

    for variant <- variants do
      config = Live.config!(getter(variant))

      assert Client.authenticated?(config.client)
      assert Client.wallet_address(config.client) == "https://wallet.example.com/sender"
      assert Key.key_id(config.key) == "public-fixture-key"
      assert config.eur_wallet == "https://wallet.example.com/eur"

      inspected = inspect(config)
      refute inspected =~ "fixture-password"
      refute inspected =~ "sender@example.com"
      refute inspected =~ "wallet.example.com"
    end
  end

  test "an explicit client wallet identifies the signing client", %{env: env} do
    env = Map.put(env, "OP_CLIENT_WALLET", "https://wallet.example.com/client")

    assert Client.wallet_address(Live.config!(getter(env)).client) ==
             "https://wallet.example.com/client"
  end

  test "the password keeps surrounding spaces, while a blank one still counts as unset", %{
    env: env
  } do
    assert Live.config!(getter(Map.put(env, "OP_SENDER_PASSWORD", " pass word "))).password ==
             " pass word "

    assert is_nil(Live.config!(getter(Map.put(env, "OP_SENDER_PASSWORD", "   "))).password)

    assert Live.skip_reason([:consent], getter(Map.put(env, "OP_SENDER_PASSWORD", "  "))) =~
             "OP_SENDER_PASSWORD"
  end

  test "an invalid key fails without echoing it", %{env: env} do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        Live.config!(getter(Map.put(env, "OP_PRIVATE_KEY", "bm90LWEta2V5")))
      end

    refute Exception.message(error) =~ "bm90LWEta2V5"
  end

  test "the manifest defines the companion's five scenarios with supported kinds" do
    scenarios = Live.scenarios()

    assert Enum.sort(Map.keys(scenarios)) ==
             ~w(eur-to-eur eur-to-gbp gbp-to-eur gbp-to-gbp hourly-stream)

    for {_id, recipe} <- scenarios do
      assert recipe["kind"] in ["quote-payment", "stream"]
      assert recipe["sender"] in ["EUR", "GBP"]
      assert recipe["receiver"] in ["EUR", "GBP"]
    end
  end

  defp getter(env), do: &Map.get(env, &1)
end
