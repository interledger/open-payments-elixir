# Changelog

## Unreleased

## 1.0.1

### Added

- `Client.new_public/1` and `new_authenticated/1` accept
  `allow_wallet_address_port: true` (default `false`). It allows an explicit port
  in HTTPS wallet-address URLs for `WalletAddress.get/2`, `get_keys/2` and the
  authenticated client's `wallet_address`; `Grant.request/3` map payloads that
  omit `client` then get that identity, as before. The option serves development
  and staging servers off port 443, such as Dassie dev nodes. It is
  non-conforming: the
  [Open Payments wallet-address rules](https://openpayments.dev/concepts/wallet-addresses/)
  forbid a port. Default behavior is unchanged, and payment pointers still reject
  ports. Add `Client.allow_wallet_address_port?/1`.

### Changed

- Outgoing-payment grant limits (`Types.OutgoingLimits`) accept `debitAmount`
  and `receiveAmount` together, as the
  [1.5.1 `limits-outgoing` `anyOf`][limits-spec-1.5.1] allows. `Grant.request/3`
  sends such limits and the auth server decides. At the revisions checked,
  [Rafiki][limits-rafiki] rejects them with HTTP 400, and [Dassie][limits-dassie]
  accepts them and enforces both limits. Grant, grant-continuation and
  token-rotation responses that grant both no longer fail to decode. This differs
  from Node SDK 7.4.0, which refuses both in grant requests. Quote and
  outgoing-payment creation still accept at most one amount, never both.
- `OutgoingLimits.from_map/1` reports every invalid field (receiver, interval,
  extensions, then each amount), matching `validate/1`, instead of stopping at
  the first invalid amount.
- Bundle the Open Payments 1.5.1 specifications
  ([`e09424b`](https://github.com/interledger/open-payments-specifications/tree/v1.5.1)).
  Only examples and wording changed from 1.5.0: example domains, "financial
  service provider" terminology, and `completed` in one incoming-payment example.
  No schema changed. That example now decodes and round-trips; a payment without
  `completed` is still rejected.
- The wallet URL validation message now names the port opt-ins and the valid
  port range: "must be a wallet URL without user-info, query or fragment, and
  without a port unless allow_http (HTTP) or allow_wallet_address_port (HTTPS) is
  enabled; ports must be 1 to 65535".
- Wallet-address URLs reject port 0, including HTTP development URLs with
  `allow_http`.
- `Interaction.verify_hash/2` now defaults to `encoding: :auto`. It accepts a
  canonical padded Base64 or unpadded base64url (GNAP RFC 9635 §4.2.3) callback
  hash, selected by the received value's fixed length, and compares it with the
  digest encoded in that form. Callbacks from GNAP servers that use base64url,
  such as Dassie, now verify with default options. Every previously accepted
  value is still accepted. `hash/1` keeps its `:base64` default.
- Pinned `:base64` and `:base64url` verification now names the other encoding
  when the received hash is canonical in it, instead of a generic format error.
- `verify_hash/2` reports an invalid `encoding` as "must be auto, base64 or
  base64url"; `hash/1` keeps "must be base64 or base64url". Add the
  `Interaction.verify_options/0` and `Interaction.context_option/0` types.
- The README staged payment example follows the order of the
  [one-time payment guide](https://openpayments.dev/guides/accept-otp-online-purchase/):
  it creates the quote under its own quote grant, then limits the
  outgoing-payment grant by the quote's `debitAmount`, plus the incoming payment
  as `receiver`. The old example limited the grant by `receiver` and
  `receiveAmount` alone, which does not cap what the sender pays, and
  [Dassie refuses it][receive-limit-dassie].

[limits-spec-1.5.1]: https://github.com/interledger/open-payments-specifications/blob/v1.5.1/openapi/auth-server.yaml
[limits-rafiki]: https://github.com/interledger/rafiki/blob/6b2f9210d6b42a474a4a5114184864de6e02bc2c/packages/auth/src/access/service.ts
[limits-dassie]: https://github.com/justmoon/dassie/blob/387f48cd658e83c81b631221378f98cd5d71a513/crates/dassie-payments/src/gnap.rs
[receive-limit-dassie]: https://github.com/justmoon/dassie/blob/387f48cd658e83c81b631221378f98cd5d71a513/spec/decisions/receive-limit-alone.md

### Security

- Update the repository lockfile to HPAX 1.1.1 and test-only Plug 1.20.5,
  incorporating their upstream security fixes. SDK consumers maintain their own
  lockfiles; applications locked to HPAX 1.1.0 should update it with
  `mix deps.update hpax`.

### Testing

- Add an opt-in `:live` suite (`test/integration/live/`) that runs all 17 HTTP
  operations and five payment scenarios against the Interledger Test Wallet,
  approving interactive grants in headless Chrome. It replaces the companion
  CLI's live runner. Settings come from `OP_*` environment variables; without
  them the tests are skipped. CI runs it on `main`, nightly and on demand, with
  its secrets in a `live-testnet` environment meant to be limited to `main`.

## 1.0.0

Initial release.

### Client operations

- Add immutable public and authenticated clients with per-call credentials.
- Add unsigned wallet-address and JWKS discovery with URL/payment-pointer
  resolution, plus public incoming-payment reads.
- Add signed grant initiation, continuation and cancellation, including wallet
  and directed identities, display metadata, interactive and subject responses.
- Add explicit access-token rotation and revocation, with separate issued and
  continuation credential types and latest-token management endpoints.
- Add signed incoming-payment create/read/complete/list operations, quote
  create/read operations, outgoing-payment create/read/list operations and
  current outgoing-grant spent-amount reads.
- Support fixed-debit, fixed-receive and receiver-inferred quotes, plus outgoing
  creation from either a quote or an incoming payment and debit amount.

### Protocol data and validation

- Accept minimal public incoming-payment responses containing `authServer` and
  optional `receivedAmount`, matching the Node SDK and deployed servers, while
  retaining full validation for detailed responses.
- Add typed snake_case Elixir structs with explicit protocol JSON field names,
  nested validation, omission/null distinctions and schema-permitted extensions.
- Cover uint64 amount strings, asset scales, wallet/public keys, ILP methods,
  grants, interactions, subjects, access rights, outgoing limits, pagination and
  payment responses. Preserve amount spelling and opaque server identifiers.
- Add card-authorization and PIN working-key payload validation, including the
  PIN-block dependency; card processing and PIN cryptography remain outside the SDK.
- Apply Node-style incoming/outgoing payment consistency checks at operation
  boundaries. Keep quote and grant-spent responses schema-based, including
  required nullable grant-spent amounts and context-specific payment responses.

### Keys, signing and transport

- Add OTP Ed25519 generation, raw seed and private JWK imports, unencrypted
  PKCS#8 PEM/file/base64 imports, and public JWK/JWKS exports. Reject mismatched
  or unsupported keys without generating replacements or exposing private material.
- Add SHA-256 interaction callback hashing with canonical padded Base64 and
  explicit base64url profiles, constant-time verification and no automatic continuation.
- Sign exact request bytes using the reviewed Node profile: Ed25519, SHA-512
  body digests, covered method/target/authorization/content headers and
  `keyid`/`created` parameters. Serialize JSON once before signing/transmission.
- Add a low-level Req transport with HTTPS by default, explicit HTTP development
  opt-in, finite timeouts, constructor header options and a test adapter boundary.
  Disable automatic retries, redirects, re-encoding and decompression.
- Add structured configuration/validation/signing/transport/HTTP/decoding errors,
  operation/status context, safe validation paths and redacted credential inspection.

### Specifications and compatibility

- Bundle the Open Payments 1.5.0 specifications with their source revision,
  checksums, self-contained references and all 17 HTTP operation IDs.
- Add a reproducible specification sync/check task. Document schema/Node
  differences and require implementation/test review when changing the baseline.
- Support Elixir 1.17+ on compatible OTP versions, with CI pairs 1.17/26,
  1.19/28 and 1.20/29. Verify the signing dependency with RFC 9421 and Node vectors.
- The request-signing profile follows the reviewed sibling SDK; it does not
  implement the complete final GNAP profile. CLI-driven testnet checks exercise
  all 17 HTTP operations, interactive consent/callback verification, token and
  grant lifecycles, and completed quote-based/direct payments.

### Tests and documentation

- Add an offline ExUnit/property/doctest suite covering protocol codecs,
  validation, independent cryptographic vectors, transmitted HTTP bytes,
  failures, concurrency and credential isolation.
- Add complete simulated quote/direct payment flows, callback rejection and
  reconciliation after ambiguous creation without automatic mutation replay.
- Add archive-only production/test Mix consumers with fresh runtime dependency
  resolution, bundled-specification/JSON/signing checks and CI integration.
- Add opt-in HTTPS testnet discovery and existing-resource signed-read checks,
  excluded by default, using local credential files and safe failure diagnostics.
- Document Git/local installation, public APIs, staged payment and callback
  handling, token rotation, natural/recurring expiry, optional early cleanup,
  application responsibilities, contributor checks and official protocol references.
