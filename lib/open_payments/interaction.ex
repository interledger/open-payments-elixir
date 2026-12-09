defmodule OpenPayments.Interaction do
  @moduledoc """
  Pure SHA-256 helpers for an interaction finish callback hash.

  Supply stored `client_nonce`, stored `server_nonce` (the initial response's
  `interact.finish`), callback `interact_ref` and the initial `grant_endpoint` as
  keyword options. The four ASCII values are joined in that order with single
  newline separators and no trailing newline. URI spelling is preserved: use the
  exact grant endpoint used for initiation, not a callback or continuation URI.

  Two encodings of the SHA-256 digest are in use. `:base64` is canonical padded
  Base64, matching the deployed Open Payments implementation and its JavaScript
  documentation example. `:base64url` is canonical unpadded base64url from GNAP
  RFC 9635 section 4.2.3, used by other GNAP servers. `hash/1` produces exactly
  one form and defaults to `:base64`.

  `verify_hash/2` defaults to `encoding: :auto`, recommended for clients that talk
  to more than one implementation. It selects the form from the received value's
  fixed length, never by trial decoding: a 32-byte digest is 44 characters ending
  in `=` as padded Base64 and 43 characters as unpadded base64url, so there is no
  ambiguity. The value must then be canonical in that form and equal the digest
  computed in that same form. Pass `:base64` or `:base64url` to pin a single
  profile from trusted configuration. A strict-mode error names the other
  encoding when the received value is well-formed in it; this is a diagnostic
  reported before digest comparison, not evidence that the callback is genuine
  or of which profile the server uses. Only SHA-256 is supported;
  do not negotiate another hash method for use with these helpers.

  Callback inputs are deliberately stricter than the general JSON data codecs:
  nonces/reference must be nonempty printable ASCII without leading/trailing
  whitespace. Internal spaces are preserved. Controls and non-ASCII values are
  rejected rather than converted. Endpoint must be an absolute HTTP(S) request
  URL without user-info/fragment; validation does not normalize its hash input.

  The caller binds these values to the correct session, generates fresh
  unpredictable client nonces, checks callback result/error fields and prevents
  replay. These helpers perform no HTTP requests, session management, entropy
  assessment, waiting or automatic continuation. A matching hash does not itself
  establish granted access. Errors retain safe field names, not input values.
  """

  alias OpenPayments.Error
  alias OpenPayments.Request.URL

  @fields ~w(client_nonce server_nonce interact_ref)a
  @options @fields ++ [:grant_endpoint, :encoding]
  @hash_encodings [:base64, :base64url]
  @verify_encodings [:auto | @hash_encodings]

  @type context_option ::
          {:client_nonce, String.t()}
          | {:server_nonce, String.t()}
          | {:interact_ref, String.t()}
          | {:grant_endpoint, String.t()}

  @type hash_options :: [context_option() | {:encoding, :base64 | :base64url}]
  @type verify_options :: [context_option() | {:encoding, :auto | :base64 | :base64url}]

  @doc """
  Calculates an interaction callback hash using SHA-256 and one encoding profile.

  `encoding` is `:base64` (default) or `:base64url`; `:auto` is accepted only by
  `verify_hash/2`.
  """
  @spec hash(hash_options()) :: {:ok, String.t()} | {:error, Error.t()}
  def hash(opts) do
    with {:ok, opts} <- options(opts, :base64, @hash_encodings) do
      {:ok, encode(digest(opts), opts[:encoding])}
    end
  end

  @doc """
  Verifies a canonical callback hash against the supplied stored interaction context.

  `encoding` defaults to `:auto`, which accepts canonical padded Base64 (44
  characters) or canonical unpadded base64url (43 characters) and compares
  against the digest encoded in that same form. `:base64` and `:base64url`
  accept only that form.

  Returns `:ok` on a match, otherwise a validation error with operation
  `:verify_interaction_hash`. Equal-length canonical hash strings are compared
  using [OTP's constant-time comparison](https://www.erlang.org/doc/apps/crypto/crypto.html#hash_equals/2).
  Received hash must already be extracted and URL-decoded once by the caller's
  callback handler; no decoding is performed here.
  Only submit `interact_ref` to continuation after verification succeeds.
  """
  @spec verify_hash(String.t(), verify_options()) :: :ok | {:error, Error.t()}
  def verify_hash(received, opts) do
    with {:ok, opts} <- options(opts, :auto, @verify_encodings),
         requested = opts[:encoding],
         {:ok, encoding} <- received_encoding(received, requested),
         :ok <- hash_format(received, encoding, requested) do
      if :crypto.hash_equals(encode(digest(opts), encoding), received),
        do: :ok,
        else:
          invalid(
            :verify_interaction_hash,
            [issue(:hash, "does not match the interaction context")],
            "invalid_interaction_hash"
          )
    else
      {:error, error} -> {:error, %{error | operation: :verify_interaction_hash}}
    end
  end

  defp digest(opts),
    do: :crypto.hash(:sha256, Enum.map_join(@fields ++ [:grant_endpoint], "\n", &opts[&1]))

  defp options(opts, default, encodings) when is_list(opts) do
    if Keyword.keyword?(opts) and length(Enum.uniq(Keyword.keys(opts))) == length(opts) and
         Enum.all?(Keyword.keys(opts), &(&1 in @options)) do
      opts |> Keyword.put_new(:encoding, default) |> validate_options(encodings)
    else
      invalid(:calculate_interaction_hash, [
        issue(:options, "must be a keyword list of unique supported options")
      ])
    end
  end

  defp options(_opts, _default, _encodings),
    do: invalid(:calculate_interaction_hash, [issue(:options, "must be a keyword list")])

  defp validate_options(opts, encodings) do
    errors =
      Enum.flat_map(@fields, fn field ->
        if component?(opts[field]),
          do: [],
          else: [
            issue(
              field,
              "must be nonempty printable ASCII without leading or trailing whitespace"
            )
          ]
      end)

    checks = [
      {match?({:ok, _}, URL.prepare(opts[:grant_endpoint], true)), :grant_endpoint,
       "must be an absolute HTTP(S) request URL without user-info or fragment and with a valid port"},
      {opts[:encoding] in encodings, :encoding, encoding_message(encodings)}
    ]

    errors =
      errors ++
        Enum.flat_map(checks, fn
          {true, _field, _message} -> []
          {false, field, message} -> [issue(field, message)]
        end)

    case errors do
      [] -> {:ok, opts}
      errors -> invalid(:calculate_interaction_hash, errors)
    end
  end

  defp encoding_message(encodings) do
    {last, rest} = List.pop_at(encodings, -1)
    "must be #{Enum.join(rest, ", ")} or #{last}"
  end

  defp component?(value) when is_binary(value),
    do: Regex.match?(~r/\A[\x20-\x7E]+\z/, value) and value == String.trim(value)

  defp component?(_value), do: false

  defp received_encoding(value, :auto) when is_binary(value) do
    case byte_size(value) do
      44 when binary_part(value, 43, 1) == "=" -> {:ok, :base64}
      43 -> {:ok, :base64url}
      _size -> format_error(:auto)
    end
  end

  defp received_encoding(_value, :auto), do: format_error(:auto)
  defp received_encoding(_value, encoding), do: {:ok, encoding}

  defp hash_format(value, encoding, requested) do
    other = other_encoding(encoding)

    cond do
      is_binary(value) and canonical_hash?(value, encoding) -> :ok
      requested == :auto -> format_error(:auto)
      is_binary(value) and canonical_hash?(value, other) -> format_error({:other, other})
      true -> format_error(:selected)
    end
  end

  # The length check precedes decoding so oversized input is never decoded.
  defp canonical_hash?(value, encoding) do
    byte_size(value) == encoded_size(encoding) and
      case decode(value, encoding) do
        {:ok, digest} -> byte_size(digest) == 32 and encode(digest, encoding) == value
        :error -> false
      end
  end

  defp encoded_size(:base64), do: 44
  defp encoded_size(:base64url), do: 43

  defp decode(value, :base64), do: Base.decode64(value)
  defp decode(value, :base64url), do: Base.url_decode64(value, padding: false)

  defp format_error(reason),
    do: invalid(:verify_interaction_hash, [issue(:hash, format_message(reason))])

  defp format_message(:auto),
    do: "must be a canonical SHA-256 hash in padded Base64 or unpadded base64url"

  defp format_message(:selected), do: "must be a canonical SHA-256 hash in the selected encoding"

  defp format_message({:other, encoding}),
    do:
      "is a canonical #{encoding_name(encoding)} SHA-256 hash; " <>
        "select encoding: :#{encoding} or :auto"

  defp other_encoding(:base64), do: :base64url
  defp other_encoding(:base64url), do: :base64

  defp encoding_name(:base64), do: "padded Base64"
  defp encoding_name(:base64url), do: "unpadded base64url"

  defp encode(digest, :base64), do: Base.encode64(digest)
  defp encode(digest, :base64url), do: Base.url_encode64(digest, padding: false)
  defp issue(field, message), do: %{field: field, message: message}

  defp invalid(operation, errors, code \\ nil),
    do:
      {:error,
       %Error{
         kind: :validation,
         operation: operation,
         code: code,
         description: "Invalid Open Payments interaction hash",
         validation_errors: errors
       }}
end
