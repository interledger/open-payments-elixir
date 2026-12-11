defmodule OpenPayments.Types.OutgoingLimits do
  @moduledoc """
  Limits under which a grant can authorize outgoing payments.

  Supports no amount, a typed `debit_amount`, a typed `receive_amount`, or both.

  Deviation: the pinned [1.5.1 `limits-outgoing` schema][spec] is an `anyOf` of
  open objects, so both amounts together are valid. Node SDK 7.4.0 refuses them
  in grant requests. This codec leaves the decision to the auth server, in grant
  requests and in decoded grant, grant-continuation and token-rotation responses.
  Server behavior varies: at the revisions checked, [Rafiki][rafiki] rejects the
  grant with HTTP 400 `invalid_request` and [Dassie][dassie] accepts it and
  enforces both limits. Quote and outgoing-payment creation still accept at most
  one amount, never both.

  [spec]: https://github.com/interledger/open-payments-specifications/blob/v1.5.1/openapi/auth-server.yaml
  [rafiki]: https://github.com/interledger/rafiki/blob/6b2f9210d6b42a474a4a5114184864de6e02bc2c/packages/auth/src/access/service.ts
  [dassie]: https://github.com/justmoon/dassie/blob/387f48cd658e83c81b631221378f98cd5d71a513/crates/dassie-payments/src/gnap.rs

  Optional `receiver` follows the schema's URI format and HTTP(S)
  incoming-payment URL pattern.
  Optional `interval` is a string: its ISO 8601 description supplies no pattern
  or format validator, so this codec preserves it without parsing recurrence.

  Omitted fields become nil; explicit JSON nulls are rejected. Empty limits are
  allowed. Additional JSON fields are retained in `extensions`. URI/interval
  spelling and amount strings are preserved. No network requests, budget tracking
  or interval calculations occur. Inspection omits amounts and extension metadata.

  Struct literals can bypass validation. Call `validate/1` after constructing or
  modifying a struct; `to_map/1` converts its shape without validating it.
  """

  alias OpenPayments.Error
  alias OpenPayments.Types.{Amount, Validation}

  @derive {Inspect, only: [:receiver, :interval]}
  defstruct [:receiver, :interval, :debit_amount, :receive_amount, extensions: %{}]

  @wire_fields ~w(receiver interval debitAmount receiveAmount)

  @type t :: %__MODULE__{
          receiver: String.t() | nil,
          interval: String.t() | nil,
          debit_amount: Amount.t() | nil,
          receive_amount: Amount.t() | nil,
          extensions: %{optional(String.t()) => term()}
        }

  @doc "Decodes limits with optional debit and/or receive amounts, keeping permitted JSON extensions."
  @spec from_map(map()) :: {:ok, t()} | {:error, Error.t()}
  def from_map(data) when is_map(data) and not is_struct(data) do
    # Decode both amounts before reporting, so every invalid field is listed in
    # the same order as validate/1 rather than stopping at the first amount.
    {debit, debit_errors} = decode_amount(data, "debitAmount", :debit_amount)
    {receive, receive_errors} = decode_amount(data, "receiveAmount", :receive_amount)

    limits = %__MODULE__{
      receiver: data["receiver"],
      interval: data["interval"],
      debit_amount: debit,
      receive_amount: receive,
      extensions: Map.drop(data, @wire_fields)
    }

    errors =
      field_errors(limits, Map.has_key?(data, "receiver"), Map.has_key?(data, "interval")) ++
        debit_errors ++ receive_errors

    result(limits, errors)
  end

  def from_map(_data), do: invalid([issue(:limits, "must be a JSON object")])

  @doc "Validates a struct, treating nil fields as omitted."
  @spec validate(t()) :: :ok | {:error, Error.t()}
  def validate(%__MODULE__{} = limits) do
    errors =
      field_errors(limits, not is_nil(limits.receiver), not is_nil(limits.interval)) ++
        amount_errors(limits.debit_amount, :debit_amount) ++
        amount_errors(limits.receive_amount, :receive_amount)

    with {:ok, _limits} <- result(limits, errors), do: :ok
  end

  @doc "Converts to protocol fields, omitting nil values, without validating."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = limits) do
    fields =
      %{}
      |> put_optional("receiver", limits.receiver)
      |> put_optional("interval", limits.interval)
      |> put_amount("debitAmount", limits.debit_amount)
      |> put_amount("receiveAmount", limits.receive_amount)

    limits.extensions |> Map.drop(@wire_fields) |> Map.merge(fields)
  end

  defp field_errors(limits, receiver_present?, interval_present?) do
    Enum.flat_map(
      [
        {not receiver_present? or Validation.incoming_payment_uri?(limits.receiver), :receiver,
         "must be an HTTP(S) incoming-payment URI when present"},
        {not interval_present? or Validation.string?(limits.interval), :interval,
         "must be a string when present"},
        {Validation.extensions?(limits.extensions, @wire_fields), :extensions,
         "must be a JSON object with string keys and no reserved limit fields"}
      ],
      fn
        {true, _field, _message} -> []
        {false, field, message} -> [issue(field, message)]
      end
    )
  end

  defp result(limits, []), do: {:ok, limits}
  defp result(_limits, errors), do: invalid(errors)

  defp decode_amount(data, wire_field, field) do
    case Map.fetch(data, wire_field) do
      :error ->
        {nil, []}

      {:ok, value} ->
        case Amount.from_map(value) do
          {:ok, amount} -> {amount, []}
          {:error, error} -> {nil, prefix(error.validation_errors, field)}
        end
    end
  end

  defp amount_errors(nil, _field), do: []

  defp amount_errors(%Amount{} = amount, field) do
    case Amount.validate(amount) do
      :ok -> []
      {:error, error} -> prefix(error.validation_errors, field)
    end
  end

  defp amount_errors(_value, field), do: [issue(field, "must be an Amount struct when present")]

  defp prefix(errors, parent) do
    Enum.map(errors, fn %{field: field} = error ->
      %{error | field: if(field == :amount, do: parent, else: "#{parent}.#{field}")}
    end)
  end

  defp put_optional(fields, _field, nil), do: fields
  defp put_optional(fields, field, value), do: Map.put(fields, field, value)
  defp put_amount(fields, _field, nil), do: fields
  defp put_amount(fields, field, amount), do: Map.put(fields, field, Amount.to_map(amount))
  defp issue(field, message), do: %{field: field, message: message}

  defp invalid(errors),
    do:
      {:error,
       %Error{
         kind: :validation,
         description: "Invalid Open Payments outgoing-payment limits",
         validation_errors: errors
       }}
end

defimpl Jason.Encoder, for: OpenPayments.Types.OutgoingLimits do
  def encode(limits, opts) do
    limits |> OpenPayments.Types.OutgoingLimits.to_map() |> Jason.Encode.map(opts)
  end
end
