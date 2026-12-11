defmodule OpenPayments.Integration.Live.ScenariosTest do
  # Runs every scenario in `scenarios.json` against a live provider, one test per
  # scenario ID. Ported from the companion CLI's live runner
  # (adrianboros/open-payments-elixir-snippets, scripts/live_scenarios.py).
  #
  # Every assertion carries a message: ExUnit prints compared values otherwise,
  # and these include wallet and resource URLs.
  use ExUnit.Case, async: false

  alias OpenPayments.{IncomingPayment, OutgoingPayment, Quote, WalletAddress}
  alias OpenPayments.Test.Live
  alias OpenPayments.Types.{AccessOutgoing, OutgoingLimits}

  @moduletag :live
  @moduletag timeout: 600_000
  @moduletag skip: Live.module_skip(__MODULE__, [:signing, :consent, :currencies])

  setup_all do
    config = Live.config!()

    wallets =
      Map.new([{"EUR", config.eur_wallet}, {"GBP", config.gbp_wallet}], fn {code, url} ->
        wallet = Live.ok!(WalletAddress.get(config.client, url), "#{code} wallet")

        assert {wallet.asset_code, wallet.asset_scale} == {code, 2},
               "OP_#{code}_WALLET must be a #{code} wallet with asset scale 2"

        {code, wallet}
      end)

    %{config: config, wallets: wallets}
  end

  for {id, recipe} <- Live.scenarios() do
    @tag scenario: id
    @tag recipe: recipe
    test "#{id}: #{recipe["kind"]} from #{recipe["sender"]} to #{recipe["receiver"]}", context do
      run(context.recipe["kind"], context)
    end
  end

  # Quote-based payment: fixed receive amount, sender debit capped by the grant.
  defp run("quote-payment", %{config: config, wallets: wallets, recipe: recipe, scenario: id}) do
    client = config.client
    sender = wallets[recipe["sender"]]
    receiver = wallets[recipe["receiver"]]
    receive_amount = Live.amount(receiver, recipe["receiveValue"])
    max_debit = Live.amount(sender, recipe["maxDebitValue"])
    metadata = Live.metadata(id)
    {receiver_grant, incoming} = incoming!(config, receiver, receive_amount, metadata)
    receiver_token = receiver_grant.access_token

    sender_grant =
      Live.interactive_grant!(config, :sender, sender, [
        %{"type" => "quote", "actions" => ["create", "read"]},
        %{
          "type" => "outgoing-payment",
          "actions" => ["create", "read"],
          "identifier" => sender.id,
          "limits" => %{"debitAmount" => max_debit}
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

    assert Live.same_amount?(quote.receive_amount, receive_amount) and
             quote.debit_amount.asset_code == sender.asset_code,
           "The quote does not receive the scenario amount in the sender's asset"

    assert String.to_integer(quote.debit_amount.value) <= String.to_integer(max_debit["value"]),
           "The quote's debit amount exceeds the scenario's maximum debit"

    outgoing =
      client
      |> OutgoingPayment.create(
        sender.resource_server,
        %{"walletAddress" => sender.id, "quoteId" => quote.id, "metadata" => metadata},
        access_token: sender_token
      )
      |> Live.ok!("outgoing create")

    {sent, received} =
      Live.await_delivery!(
        config,
        outgoing.id,
        sender_token,
        incoming.id,
        receiver_token,
        receive_amount
      )

    assert sent.debit_amount == quote.debit_amount, "The payment did not debit the quote"

    assert sent.metadata == metadata and received.metadata == metadata,
           "Payment metadata changed in transit"

    # The provider completes an incoming payment once its incoming amount arrives.
    assert received.completed == true, "The paid incoming payment is not completed"
    Live.retire!(config, :sender, sender_token, sender_grant.continue)
    Live.retire!(config, :receiver, receiver_token, receiver_grant.continue)
  end

  # Web Monetization-style stream: one grant with an hourly debit budget and one
  # token pays fixed contributions into an open incoming payment.
  defp run("stream", %{config: config, wallets: wallets, recipe: recipe, scenario: id}) do
    client = config.client
    sender = wallets[recipe["sender"]]
    receiver = wallets[recipe["receiver"]]
    contribution = String.to_integer(recipe["contributionValue"])
    budget = Live.amount(sender, recipe["budgetValue"])
    spacing_ms = round(recipe["minimumSpacingSeconds"] * 1_000)
    metadata = Live.metadata(id)
    {receiver_grant, incoming} = incoming!(config, receiver, nil, metadata)
    receiver_token = receiver_grant.access_token

    start = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    interval = "R/#{start}/#{recipe["intervalDuration"]}"

    sender_grant =
      Live.interactive_grant!(config, :sender, sender, [
        %{
          "type" => "outgoing-payment",
          "actions" => ["create", "read"],
          "identifier" => sender.id,
          "limits" => %{"debitAmount" => budget, "interval" => interval}
        }
      ])

    sender_token = sender_grant.access_token

    assert match?(
             [%AccessOutgoing{limits: %OutgoingLimits{interval: ^interval}}],
             sender_token.access
           ) and Live.same_amount?(hd(sender_token.access).limits.debit_amount, budget),
           "The issued token does not carry the requested hourly budget"

    starts =
      Enum.reduce(1..recipe["count"], [], fn index, starts ->
        case starts do
          [last | _] -> Process.sleep(max(0, spacing_ms - (now() - last)))
          [] -> :ok
        end

        started = now()
        debit = Live.amount(sender, contribution)

        outgoing =
          client
          |> OutgoingPayment.create(
            sender.resource_server,
            %{
              "walletAddress" => sender.id,
              "incomingPayment" => incoming.id,
              "debitAmount" => debit,
              "metadata" => Map.put(metadata, "contribution", index)
            },
            access_token: sender_token
          )
          |> Live.ok!("contribution #{index}")

        assert Live.same_amount?(outgoing.debit_amount, debit),
               "Contribution #{index} debits a different amount"

        Live.await_delivery!(
          config,
          outgoing.id,
          sender_token,
          incoming.id,
          receiver_token,
          Live.amount(receiver, index * contribution)
        )

        [started | starts]
      end)

    assert starts
           |> Enum.chunk_every(2, 1, :discard)
           |> Enum.all?(fn [b, a] -> b - a >= spacing_ms end),
           "Contributions started closer than the minimum spacing"

    total = contribution * recipe["count"]

    spent =
      client
      |> OutgoingPayment.get_grant_spent_amounts(sender.resource_server,
        access_token: sender_token
      )
      |> Live.ok!("grant spent amounts")

    assert Live.same_amount?(spent.spent_debit_amount, Live.amount(sender, total)),
           "Grant spent amount differs from the contributions"

    # An incoming payment without an amount stays open until completed.
    completed =
      client
      |> IncomingPayment.complete(incoming.id, access_token: receiver_token)
      |> Live.ok!("incoming complete")

    assert completed.completed == true and
             Live.same_amount?(completed.received_amount, Live.amount(receiver, total)),
           "The completed stream did not receive every contribution"

    Live.retire!(config, :sender, sender_token, sender_grant.continue)
    Live.retire!(config, :receiver, receiver_token, receiver_grant.continue)
  end

  defp incoming!(config, receiver, incoming_amount, metadata) do
    grant =
      Live.grant!(config, :receiver, receiver, [
        %{
          "type" => "incoming-payment",
          "actions" => ["create", "read", "complete"],
          "identifier" => receiver.id
        }
      ])

    payload =
      %{"walletAddress" => receiver.id, "metadata" => metadata}
      |> then(&if incoming_amount, do: Map.put(&1, "incomingAmount", incoming_amount), else: &1)

    incoming =
      config.client
      |> IncomingPayment.create(receiver.resource_server, payload,
        access_token: grant.access_token
      )
      |> Live.ok!("incoming create")

    {grant, incoming}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
