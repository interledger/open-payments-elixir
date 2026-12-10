defmodule OpenPayments.Integration.Live.ScenariosTest do
  # Runs every scenario in `scenarios.json` against a live provider, one test per
  # scenario ID. Ported from the companion CLI's live runner
  # (adrianboros/open-payments-elixir-snippets, scripts/live_scenarios.py).
  use ExUnit.Case, async: false

  alias OpenPayments.{IncomingPayment, OutgoingPayment, Quote, WalletAddress}
  alias OpenPayments.Test.Live
  alias OpenPayments.Types.{AccessOutgoing, OutgoingLimits}

  @moduletag :live
  @moduletag timeout: 600_000
  @moduletag skip: Live.skip_reason([:signing, :consent, :currencies])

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
      Live.interactive_grant!(config, sender, [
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

    assert Live.same_amount?(quote.receive_amount, receive_amount)
    assert quote.debit_amount.asset_code == sender.asset_code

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

    assert sent.debit_amount == quote.debit_amount
    assert sent.metadata == metadata and received.metadata == metadata
    complete!(config, incoming.id, receiver_token, receive_amount)
    Live.retire!(config, sender_token, sender_grant.continue)
    Live.retire!(config, receiver_token, receiver_grant.continue)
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
      Live.interactive_grant!(config, sender, [
        %{
          "type" => "outgoing-payment",
          "actions" => ["create", "read"],
          "identifier" => sender.id,
          "limits" => %{"debitAmount" => budget, "interval" => interval}
        }
      ])

    sender_token = sender_grant.access_token

    assert [%AccessOutgoing{limits: %OutgoingLimits{} = limits}] = sender_token.access
    assert limits.interval == interval
    assert Live.same_amount?(limits.debit_amount, budget)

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

        assert Live.same_amount?(outgoing.debit_amount, debit)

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
           |> Enum.all?(fn [b, a] -> b - a >= spacing_ms end)

    total = contribution * recipe["count"]

    spent =
      client
      |> OutgoingPayment.get_grant_spent_amounts(sender.resource_server,
        access_token: sender_token
      )
      |> Live.ok!("grant spent amounts")

    assert Live.same_amount?(spent.spent_debit_amount, Live.amount(sender, total))
    complete!(config, incoming.id, receiver_token, Live.amount(receiver, total))
    Live.retire!(config, sender_token, sender_grant.continue)
    Live.retire!(config, receiver_token, receiver_grant.continue)
  end

  defp incoming!(config, receiver, incoming_amount, metadata) do
    grant =
      Live.grant!(config, receiver, [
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

  defp complete!(config, incoming_id, token, expected) do
    completed =
      config.client
      |> IncomingPayment.complete(incoming_id, access_token: token)
      |> Live.ok!("incoming complete")

    assert completed.completed == true
    assert Live.same_amount?(completed.received_amount, expected)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
