defmodule OpenPayments.Integration.Live.OperationsTest do
  # Exercises all 17 HTTP operations of the bundled specification against a live
  # provider. Each test lists the operation IDs it covers in an `operations` tag;
  # `OpenPayments.LiveCoverageTest` fails offline if an operation has no test.
  #
  # Every assertion carries a message: ExUnit prints compared values otherwise,
  # and these include wallet and resource URLs.
  use ExUnit.Case, async: false

  alias OpenPayments.{
    Client,
    Grant,
    IncomingPayment,
    OutgoingPayment,
    Quote,
    Token,
    WalletAddress
  }

  alias OpenPayments.Test.Live

  @moduletag :live
  @moduletag timeout: 300_000
  @moduletag skip: Live.module_skip(__MODULE__, [:signing, :wallets, :consent])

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

    assert String.starts_with?(client_wallet.auth_server, "https://") and
             String.starts_with?(client_wallet.resource_server, "https://"),
           "Expected HTTPS auth and resource servers"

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
    amount = Live.amount(receiver, 100)

    grant =
      Live.grant!(config, :receiver, receiver, [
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
        %{"walletAddress" => receiver.id, "incomingAmount" => amount, "metadata" => metadata},
        access_token: token
      )
      |> Live.ok!("incoming create")

    assert incoming.completed == false and incoming.metadata == metadata,
           "Expected an open incoming payment with the sent metadata"

    read =
      Live.ok!(IncomingPayment.get(client, incoming.id, access_token: token), "incoming read")

    assert read.id == incoming.id and Live.same_amount?(read.incoming_amount, amount),
           "Signed read returned a different incoming payment"

    {:ok, public} = Client.new_public()
    unsigned = Live.ok!(IncomingPayment.get_public(public, incoming.id), "public incoming read")

    assert String.starts_with?(unsigned.auth_server, "https://"),
           "Public read lacks the auth server"

    page =
      client
      |> IncomingPayment.list(receiver.resource_server, receiver.id,
        access_token: token,
        pagination: %{"first" => 10}
      )
      |> Live.ok!("incoming list")

    assert Enum.any?(page.result, &(&1.id == incoming.id)),
           "The new incoming payment is not on the first list page"

    rotated = Live.ok!(Token.rotate(client, token), "token rotate").access_token
    # Cleanup covers both tokens until the provider is shown to deny the old one.
    Live.track(config, :rotated, rotated, nil)
    assert rotated.value != token.value, "Rotation returned the same token value"

    assert match?(
             {:error, %{kind: :http, status: status}} when status in [401, 403],
             IncomingPayment.get(client, incoming.id, access_token: token)
           ),
           "The provider accepted a rotated-out token"

    Live.track(config, :receiver, rotated, grant.continue)
    Live.track(config, :rotated, nil, nil)

    completed =
      client
      |> IncomingPayment.complete(incoming.id, access_token: rotated)
      |> Live.ok!("incoming complete")

    assert completed.completed == true, "Completion did not mark the payment completed"

    Live.ok!(
      IncomingPayment.get(client, incoming.id, access_token: rotated),
      "incoming read before revoke"
    )

    # Check the denial before cancelling the grant, so a cancel that also ends the
    # grant's tokens cannot hide a revoke that did nothing. Cleanup still cancels.
    Live.ok!(Token.revoke(client, rotated), "token revoke")

    # Only an authorization denial shows revocation; a 5xx or 429 must fail the test.
    # Until it is shown, cleanup still revokes the token.
    assert match?(
             {:error, %{kind: :http, status: status}} when status in [401, 403],
             IncomingPayment.get(client, incoming.id, access_token: rotated)
           ),
           "The provider did not deny a revoked token with 401 or 403"

    Live.track(config, :receiver, nil, grant.continue)

    Live.ok!(Grant.cancel(client, grant.continue), "grant cancel")
    Live.track(config, :receiver, nil, nil)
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
      Live.grant!(config, :receiver, receiver, [
        %{
          "type" => "incoming-payment",
          "actions" => ["create", "read"],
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
      Live.interactive_grant!(config, :sender, sender, [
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

    assert Live.same_amount?(quote.receive_amount, receive_amount),
           "The quote does not receive the incoming amount"

    read_quote = Live.ok!(Quote.get(client, quote.id, access_token: sender_token), "quote read")
    assert read_quote.id == quote.id, "Quote read returned a different quote"

    outgoing =
      client
      |> OutgoingPayment.create(
        sender.resource_server,
        %{"walletAddress" => sender.id, "quoteId" => quote.id, "metadata" => metadata},
        access_token: sender_token
      )
      |> Live.ok!("outgoing create")

    assert outgoing.debit_amount == quote.debit_amount,
           "The outgoing payment does not debit the quoted amount"

    {sent, received} =
      Live.await_delivery!(
        config,
        outgoing.id,
        sender_token,
        incoming.id,
        receiver_token,
        receive_amount
      )

    assert sent.metadata == metadata and received.metadata == metadata,
           "Payment metadata changed in transit"

    # The provider completes an incoming payment once its incoming amount arrives.
    assert received.completed == true, "The paid incoming payment is not completed"

    page =
      client
      |> OutgoingPayment.list(sender.resource_server, sender.id,
        access_token: sender_token,
        pagination: %{"first" => 10}
      )
      |> Live.ok!("outgoing list")

    assert Enum.any?(page.result, &(&1.id == outgoing.id)),
           "The new outgoing payment is not on the first list page"

    spent =
      client
      |> OutgoingPayment.get_grant_spent_amounts(sender.resource_server,
        access_token: sender_token
      )
      |> Live.ok!("grant spent amounts")

    assert spent.spent_debit_amount == outgoing.debit_amount,
           "Grant spent amount differs from the payment's debit"

    Live.retire!(config, :sender, sender_token, sender_grant.continue)
    Live.retire!(config, :receiver, receiver_token, receiver_grant.continue)
  end
end
