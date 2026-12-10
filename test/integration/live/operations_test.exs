defmodule OpenPayments.Integration.Live.OperationsTest do
  # Exercises all 17 HTTP operations of the bundled specification against a live
  # provider. Each test lists the operation IDs it covers in an `operations` tag;
  # `OpenPayments.LiveCoverageTest` fails offline if an operation has no test.
  use ExUnit.Case, async: false

  alias OpenPayments.{
    Client,
    IncomingPayment,
    OutgoingPayment,
    Quote,
    Token,
    WalletAddress
  }

  alias OpenPayments.Test.Live

  @moduletag :live
  @moduletag timeout: 300_000
  @moduletag skip: Live.skip_reason([:signing, :consent])

  setup_all do
    config = Live.config!()
    sender = Live.ok!(WalletAddress.get(config.client, config.sender_wallet), "sender wallet")

    receiver =
      Live.ok!(WalletAddress.get(config.client, config.receiver_wallet), "receiver wallet")

    %{config: config, sender: sender, receiver: receiver}
  end

  @tag scenario: "operations-discovery"
  @tag operations: ~w(get-wallet-address get-wallet-address-keys)
  test "discovers wallets and the client's registered key", %{config: config} do
    {:ok, public} = Client.new_public()
    client_wallet = Live.ok!(WalletAddress.get(public, config.client_wallet), "client wallet")
    assert client_wallet.auth_server =~ ~r/^https:/
    assert client_wallet.resource_server =~ ~r/^https:/

    keys = Live.ok!(WalletAddress.get_keys(public, config.client_wallet), "wallet keys")

    assert Live.registered?(config.key, keys),
           "OP_KEY_ID and the private key are not published in the client wallet's JWKS"
  end

  @tag scenario: "operations-incoming"
  @tag operations:
         ~w(post-request create-incoming-payment get-incoming-payment list-incoming-payments post-token complete-incoming-payment delete-token delete-continue)
  test "manages incoming payments, rotates and revokes the token, cancels the grant", %{
    config: config,
    receiver: receiver
  } do
    client = config.client

    grant =
      Live.grant!(config, receiver, [
        %{
          "type" => "incoming-payment",
          "actions" => ["create", "read", "list", "complete"],
          "identifier" => receiver.id
        }
      ])

    token = grant.access_token
    metadata = Live.metadata("operations-incoming")

    incoming =
      client
      |> IncomingPayment.create(
        receiver.resource_server,
        %{
          "walletAddress" => receiver.id,
          "incomingAmount" => Live.amount(receiver, 100),
          "metadata" => metadata
        },
        access_token: token
      )
      |> Live.ok!("incoming create")

    assert incoming.completed == false
    assert incoming.metadata == metadata

    read =
      Live.ok!(IncomingPayment.get(client, incoming.id, access_token: token), "incoming read")

    assert read.id == incoming.id
    assert Live.same_amount?(read.incoming_amount, Live.amount(receiver, 100))

    {:ok, public} = Client.new_public()
    unsigned = Live.ok!(IncomingPayment.get_public(public, incoming.id), "public incoming read")
    assert unsigned.auth_server =~ ~r/^https:/

    page =
      client
      |> IncomingPayment.list(receiver.resource_server, receiver.id,
        access_token: token,
        pagination: %{"first" => 10}
      )
      |> Live.ok!("incoming list")

    assert Enum.any?(page.result, &(&1.id == incoming.id))

    rotated = Live.ok!(Token.rotate(client, token), "token rotate").access_token
    assert rotated.value != token.value

    assert {:error, %{kind: :http, status: status}} =
             IncomingPayment.get(client, incoming.id, access_token: token)

    assert status in [401, 403], "The provider accepted a rotated-out token"

    completed =
      client
      |> IncomingPayment.complete(incoming.id, access_token: rotated)
      |> Live.ok!("incoming complete")

    assert completed.completed == true

    Live.retire!(config, rotated, grant.continue)

    assert {:error, %{kind: :http}} =
             IncomingPayment.get(client, incoming.id, access_token: rotated)
  end

  @tag scenario: "operations-outgoing"
  @tag operations:
         ~w(post-request post-continue create-quote get-quote create-outgoing-payment get-outgoing-payment list-outgoing-payments get-outgoing-payment-grant)
  test "pays a quote after browser consent and reads the grant's spent amounts", %{
    config: config,
    sender: sender,
    receiver: receiver
  } do
    client = config.client
    receive_amount = Live.amount(receiver, 100)
    metadata = Live.metadata("operations-outgoing")

    receiver_grant =
      Live.grant!(config, receiver, [
        %{
          "type" => "incoming-payment",
          "actions" => ["create", "read", "complete"],
          "identifier" => receiver.id
        }
      ])

    receiver_token = receiver_grant.access_token

    incoming =
      client
      |> IncomingPayment.create(
        receiver.resource_server,
        %{
          "walletAddress" => receiver.id,
          "incomingAmount" => receive_amount,
          "metadata" => metadata
        },
        access_token: receiver_token
      )
      |> Live.ok!("incoming create")

    sender_grant =
      Live.interactive_grant!(config, sender, [
        %{"type" => "quote", "actions" => ["create", "read"]},
        %{
          "type" => "outgoing-payment",
          "actions" => ["create", "read", "list"],
          "identifier" => sender.id,
          "limits" => %{"debitAmount" => Live.amount(sender, 1_000)}
        }
      ])

    sender_token = sender_grant.access_token

    quote =
      client
      |> Quote.create(
        sender.resource_server,
        %{"walletAddress" => sender.id, "receiver" => incoming.id, "method" => "ilp"},
        access_token: sender_token
      )
      |> Live.ok!("quote create")

    assert Live.same_amount?(quote.receive_amount, receive_amount)

    assert Live.ok!(Quote.get(client, quote.id, access_token: sender_token), "quote read").id ==
             quote.id

    outgoing =
      client
      |> OutgoingPayment.create(
        sender.resource_server,
        %{"walletAddress" => sender.id, "quoteId" => quote.id, "metadata" => metadata},
        access_token: sender_token
      )
      |> Live.ok!("outgoing create")

    assert outgoing.debit_amount == quote.debit_amount

    {sent, received} =
      Live.await_delivery!(
        config,
        outgoing.id,
        sender_token,
        incoming.id,
        receiver_token,
        receive_amount
      )

    assert sent.metadata == metadata
    assert received.metadata == metadata

    page =
      client
      |> OutgoingPayment.list(sender.resource_server, sender.id,
        access_token: sender_token,
        pagination: %{"first" => 10}
      )
      |> Live.ok!("outgoing list")

    assert Enum.any?(page.result, &(&1.id == outgoing.id))

    spent =
      client
      |> OutgoingPayment.get_grant_spent_amounts(sender.resource_server,
        access_token: sender_token
      )
      |> Live.ok!("grant spent amounts")

    assert spent.spent_debit_amount == outgoing.debit_amount

    completed =
      client
      |> IncomingPayment.complete(incoming.id, access_token: receiver_token)
      |> Live.ok!("incoming complete")

    assert completed.completed == true

    Live.retire!(config, sender_token, sender_grant.continue)
    Live.retire!(config, receiver_token, receiver_grant.continue)
  end
end
