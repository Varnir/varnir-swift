<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/readme-header-dark.png">
  <img alt="Varnir" src="assets/readme-header-light.png">
</picture>

# `Varnir` — the Varnir SDK for Swift

The Swift sibling of [`@varnir/chain-client`](https://www.npmjs.com/package/@varnir/chain-client) (the
reference) and its Python, Kotlin/JVM, .NET, Go, PHP and Rust ports. It
implements the same SDK core contract, so an amount, a network code, a
transaction's bytes and an error code mean the same thing in every language.
It is held to that by the shared golden vectors, which are generated from the
TypeScript client.

## Why it exists

A business that builds Varnir payments and settlement into its own product does
it through an SDK: send across chains, raise invoices, verify webhook
deliveries, with every transaction signed by a key that never leaves the
caller's process. This port lets an iOS or macOS app, or a Swift server, do
that natively.

## Install

Swift Package Manager, from a checkout of this repository (the package is not
published yet):

```swift
// Package.swift
dependencies: [
    .package(path: "path/to/varnir-swift"),
],
targets: [
    .target(name: "YourApp", dependencies: [.product(name: "Varnir", package: "varnir-swift")]),
]
```

The directory is `varnir-swift`, not `sdk-swift` like the other SDKs, on
purpose. SwiftPM names a package by the last part of its path or URL,
ignoring case, so `sdk-swift` would be the same package as Activeledger's
`SDK-Swift`, and a consumer's build would fail on the clash.

**Swift 6.1 or later (Xcode 16.3+)**; iOS 16 / macOS 13 or later; Linux
works too. The floor is upstream's: Activeledger's SDK pins swift-secp256k1
0.23.2, which needs Swift 6.1 tools. Every network call is `async`. HTTP is `URLSession` on Apple platforms and
[AsyncHTTPClient](https://github.com/swift-server/async-http-client) on
Linux, as in Activeledger's SDK: Linux's `URLSession` refuses the status
line Varnir's gateways send.

## Use it

```swift
import Varnir

var options = VarnirClient.Options(identity: identity, privateKey: privateKey)
options.gateways = ["https://gate1-testnet.varnir.site"]
options.apiBaseURL = "https://scanner.varnir.site"
options.transferContract = cryptoTransferId
options.tokenRegistryStream = registryStreamId
let client = try VarnirClient(options)

// A send can SUCCEED WITHOUT MOVING MONEY: over the signing key's co-sign
// threshold the ledger records a proposal instead, and nothing is thrown.
let result = try await client.send(chain: "niles", to: "TSC9KBw...", amount: "1.5")
if result.held {
    // waiting for a second key - no money has moved
}
```

The contract ids and the registry stream have no defaults on purpose: they are
per-deployment addresses, and a guessed one is a transaction sent to the wrong
code. A method that needs one it was not given fails naming the option to set.

Starting from nothing:

```swift
let key = try Keys.generateKey()            // falcon-512 by default
var options = VarnirClient.Options(identity: "", privateKey: key.privateKey)
options.gateways = ["https://gate1-testnet.varnir.site"]
options.onboardContract = onboardContractId
// The identity is computed from the key, so the empty one is replaced.
// Idempotent: a key already on the ledger submits nothing.
let client = try await VarnirClient.onboard(options)
```

Keep `key.privateKey`; nothing can hand it back. Or keep a recovery phrase
instead: `Keys.generateRecoveryPhrase()` makes a standard 12-word BIP-39
phrase, and `Keys.deriveKeyPair(fromPhrase:type:)` recovers an `ml-dsa-65` or
`falcon-512`, `ml-dsa-65` or `secp256k1` key from it, byte for byte what
the other SDKs derive.

**Store keys in the Keychain** (or your platform's equivalent). The SDK takes
a key string and never persists or transmits it; where it lives is the app's
decision.

The rest of the surface follows the reference method for method:
`getIdentityStream`, `getBalances` (one `Balance` per asset, with what your
own open orders reserve and approved orders hold), `identityExists`,
`listTokens`, `getToken`, `listTransactions`, `getTransfer`,
`waitForTransfer`, `getTransferProposal`, `listPendingApprovals`,
`watchPendingApprovals`, `listLedgerKeys`, `getDeposit`, `listWallets`,
`getWallet`, `createWallet`, `getWalletL1Balances`, `send`,
`transferOnLedger`, `addKey` (every role, scopes, a spend
policy, a lifetime), `removeKey`, `setApprovalThreshold`, `confirmTransfer`,
`voidTransfer`, `useApiKey` / `useOwnKey`, the exchange (`getOrderBook`,
`createOrder`, `postOrder`, `pruneOrder`, `fillOrder`, `matchOrders`,
`cancelOrder`, `buildSwap`, `signSwap`, `submitSwap`, `marketOrder`), order
proposals (`placeOrder`, `proposeOrder`, `getOrderProposal`,
`listPendingOrderApprovals`, `approveOrder`, `voidOrderProposal`,
`releaseOrderHold`), commerce (`createInvoice`, `cancelInvoice`, `payInvoice`, `registerInvoice`,
`createScannerInvoice`, `listInvoices`, `getInvoice`,
`getWebhookSettings`, `setWebhookURL`, `deleteWebhookURL`), new-recipient
holds (`getTransferHold`, `speedUpTransfer`, `cancelHeldTransfer`,
`getWithdrawalHoldSetting`, `setWithdrawalHold`, `learnKnownAddresses`), the
wallet check (`checkWallet`, `quoteWalletCheck`, `listWalletChecks`,
`getWalletCheck`, `shareWalletCheck`, `revokeWalletCheckShare`), social
recovery with guardian identities (below) and `leaveTenant`. A webhook
receiver needs no client: `Webhooks.verifyRequest(secret:body:headers:)`.

### When to call again: `retryable`

`retryable` on an error means the same call may be made again without checking
anything. It is true on `NODE_UNREACHABLE` from a read, or before anything was
sent. It is false when a write was submitted and nobody answered: a node may
have committed it, and calling again signs a new transaction, which can pay
twice. Check your balance or the ledger first. Three writes stay `true`,
because repeating them is safe: `onboard`, `leaveTenant`, and
`createInvoice` with a retry token (`fixedExpireAt`). An error raised after the
call claimed a wallet is never retryable and names it in `walletId`: use that
wallet, do not claim another.

### Social recovery

Guardians are Varnir identities that sign with their own owner key, never
email addresses. The owner sets up 3 to 10 guardians and a threshold from 2
to the guardian count minus 1 (`setupRecovery`); a change (`updateRecovery`,
`disableRecovery`) applies 48 hours later and `revertRecoveryUpdate` drops
it. Each guardian confirms with `acknowledgeGuardian`; the identity counts as
protected once `threshold` of them have (`isRecoveryProtected`).

To recover, a payer identity holds the bond for the new key
(`getRecoveryBond`, `bondRecovery`, `releaseRecoveryBond`), the new key
starts the recovery (`VarnirClient.startRecovery(options, target:, payer:)`,
which returns the session client), guardians approve
(`approveRecovery`), and after the 48-hour wait
the session client calls `finalizeRecovery` (`expireRecovery` closes one
that ran out of time). The owner can stop it at any point with
`cancelRecovery`. Reads: `getRecoveryConfig`, `getRecovery`, `recoveryIds`.
Pure helpers: the `recovery*Input` builders, `recoveryTxBody`,
`effectiveRecoveryConfig`, `acknowledgedGuardians`, `recoveryEpochOf`,
`recoveryBondSplit` and `recoveryRefusal` (a contract refusal in plain
words).

Recovery needs `recoveryContract` and `ledgerNodes`: every request goes
straight to the ledger nodes and every read needs 2 agreeing nodes (never a
gateway; `allowSingleNodeRecoveryReads` is for a private dev ledger only). A
read the nodes cannot agree on throws a retryable `NODE_UNREACHABLE`; it is
never reported as "no recovery". The emailed-code recovery
(`submitRecoveryCodes`, `resendRecoveryCode`, `RecoveryGuardian`) is gone.

Pure helpers, the same answers as every other SDK: `SignedMessage.sign` /
`verify` (EIP-191 style, prefix `\x19Varnir Signed Message:\n`),
`AddressLookalike.find` (address poisoning), `PayoutStatus.view`,
`PlanLimits.parse` / `advancedOfferedOn`, `MarketsAccess.message`,
`TenantMembership.masterOf`, `OrderApproval.needsApproval`, and the
`WithdrawalHold` parsers.

### A payment can be held for 24 hours

The first payment to a new recipient can be held by the identity's
new-recipient protection (off until the owner turns it on with
`setWithdrawalHold(true)`). The send SUCCEEDS and is debited, but
`SendResult.hold` is set and nothing has reached the recipient: `settled` is
false. The owner is told in the wallet's Inbox and by any alerts they have set
up; only while Varnir's email is switched on (it is off by default) are they
also emailed a cancel link and a speed-up code.

```swift
let result = try await client.send(chain: "niles", to: address, amount: "1.5")
if let hold = result.hold {
    // speedUpTransfer(hold.id, code:) with the OWNER key, or cancelHeldTransfer(hold.id)
}
let receipt = try await client.waitForTransfer(result)  // throws WITHDRAWAL_HELD for a held payment
```

### Wallet check

`checkWallet(address:)` reads a TRON wallet's recent history from this host
(TronGrid, keyless and paced; Varnir's signed proxy when TronGrid
rate-limits), pays with a Varnir.Plans credit hold signed by this identity's
own key, and returns the report with its Safety Score. It needs
`plansContract` and `plansConfig`. Every error after the quote carries
`VarnirError.checkRef`; `checkWallet(address:, ref:)` resumes that check and
is never charged twice. The Safety Score is an internal indicator, not a
regulated risk rating or financial advice: show `result.disclaimer` with it.

### Tenant members: `transferOnLedger(tenant:)`

An identity that joined a tenant (a Varnir tenant, or a sub-tenant) can send a
tagged transfer that charges the tenant's fee, with no tenant gateway in the
way: the SDK reads the tenant's state from the public ledger nodes, builds the
tagged transfer exactly as the tenant gateway would, signs it with this
identity's key alone and sends it to the nodes itself.

```swift
options.ledgerNodes = (1...4).map { "https://node\($0)-testnet.varnir.site" }  // in gateway order
let client = try VarnirClient(options)

let result = try await client.transferOnLedger(
    chain: "sep", toIdentity: recipient, amount: "0.01",
    tenant: TransferTenant(id: tenantMasterId))
// result.tenant.shardId, result.tenant.quote (fee, total, and base/overlay for a sub-tenant)
```

- The fee is charged on top of the amount, in the same asset (`quote.total`).
- The tenant master, a sub-tenant's parent and this identity's own `tm`
  membership record are read with `POST /a/stream` on every node in
  `ledgerNodes`. By default (`nodeReadQuorum` 1) one node is asked, in the
  configured order, and its answer is used; the next node is asked only when
  a node gives no usable answer. Set `nodeReadQuorum` to 2 or more for strict
  mode: every node at once, and that many must return the same state. The
  ledger re-checks the tenant, shard, fee and membership, so a wrong
  single-node read costs a refusal, never funds. No gateway is contacted on that path unless `nodeReadGatewayFallback` is true.
- `ledgerNodes` must list the nodes in the same order the gateways do
  (node1 ... node4): the transfer enters at the tenant family's node, chosen
  by rendezvous hashing over those positions, the same node the tenant gateway
  and the minigates use. A lock refusal is re-sent (the identical bytes, up to
  four sends).
- Refusals, all before anything is signed: `TENANT_NOT_MEMBER` (no record, or
  a revoked one; no membership lease), `TENANT_NEEDS_GATEWAY` (a `live` tenant signs
  every transfer with its own key, so it must go through its gateway),
  `TENANT_READ_FAILED` (the nodes disagreed, timed out or lacked the stream;
  never reported as "not a member"), plus `VALIDATION`, `NOT_FOUND` and
  `CONTRACT_REJECTED` (a suspended tenant).
- A custom `Transport` must implement `sendToNode(_:_:)` for this path; the
  default refuses by name.
- `leaveTenant(tenantId:)` ends the membership (it needs `tenantsContract`);
  holding no record is `alreadyLeft: true`, not an error.

### Invoices on the ledger

`createInvoice` creates the invoice ON THE LEDGER (`Varnir.Invoices`): this
identity signs the `create` with its own owner key, and the ledger alone then
decides which payment pays it. The scanner only keeps the display copy (name,
description, reference, webhook URL), registered afterwards. It needs
`invoicesContract` (testnet
`6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e`),
`ledgerNodes`, `tokenRegistryStream` (for a token) and `apiBaseURL`.

```swift
options.invoicesContract = "6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e"
options.ledgerNodes = ["https://node1-testnet.varnir.site", "https://node2-testnet.varnir.site"]
// A call with a retry token never claims a wallet, so name one that exists
// (getWallet returns the account's wallet on the chain, claiming one first
// only if there is none).
let wallet = try await client.getWallet(chain: "niles")
// The retry token: a few minutes ahead, random milliseconds so it is unique.
let token = Int64(Date().timeIntervalSince1970 * 1000) + 120_000 + Int64.random(in: 0..<1000)
let invoice = try await client.createInvoice(
    NewLedgerInvoice(name: "Order 1042", amount: "25.50", walletId: wallet.id, currency: "USDT",
                     reference: "order-1042", fixedExpireAt: token))
// Keep `token` with the order: a retry passes the same one.
// invoice.address is what the payer pays, invoice.url the hosted page.
try await client.cancelInvoice(invoice.id)
```

- **Wallet.** One wallet per invoice, reused across invoices: the account's
  first usable wallet on the chain that is not full, else one claimed once.
  `walletId` names one; `newWallet` always claims. The pay-to address comes
  from the wallet's agreed ledger state, never from a gateway's listing.
- **Same amount twice.** `onAmountTaken: .refuse` (the default) throws with
  `VarnirError.nextFreeAmount`; `.nextFree` takes it and sets
  `amountAdjusted`, and the payer must pay the returned `amount`. The free
  amount is computed here from an agreed read, never taken from a node's text.
- **Retry token.** `fixedExpireAt` (ms, at most 30 minutes ahead, unique per
  logical request) is the transaction's `$expire` and the invoice's expiry
  derives from it. After `NODE_UNREACHABLE` or `OUTCOME_UNKNOWN`, call again
  with the same arguments and token: every candidate wallet's open entries are
  scanned for this identity's own invoice first, and nothing is signed if it
  is there. A call with a token never claims a wallet: it needs one that
  already exists (claim one with `createWallet` or `getWallet` first, or pass
  `walletId`); with none listed it fails `VALIDATION` before signing. A call
  WITHOUT a token that claimed a wallet and then failed names it in
  `error.walletId`: pass that as `walletId` on the retry. A token in the past is lookup only: a miss is
  `OUTCOME_UNKNOWN` until 25 minutes and 60 s after it (a node that timed out
  may still commit), then `NOT_FOUND`, which means only that no OPEN invoice
  exists under it: check `listInvoices` before creating another. Without a
  token there is no lookup, so pass it from the start on any call that may need
  a retry.
- **Reads.** The wallet, the clash recompute, the retry lookup and the token
  registry (whose address and decimals are signed into the invoice) are read
  straight from `ledgerNodes`, never through the gateway fallback, with 2
  agreeing nodes unless `invoicesContract` is the testnet's id or
  `allowSingleNodeInvoiceReads` is set.
- **Registration.** A refused display copy does not throw: the invoice exists
  and comes back with `registered == false` and `registrationError`; fix it and
  call `registerInvoice(id, name:...)`, never `createInvoice` again.
- **Transaction Exists.** A retry with the same token rebuilds the identical
  `create`, which the ledger refuses as "Transaction Exists". That is never a
  plain refusal: when the fresh wallet lookup misses, the entry's umid (sha256
  of the `$tx` bytes this call sent, and of the whole entry, for nodes below
  build 51103) names the invoice, read with the agreed read. This identity's
  open invoice on that wallet is returned (and registered); one that is paid,
  cancelled or expired since is `ALREADY_SETTLED` with its id on
  `VarnirError.invoiceId` (a new order needs a new `fixedExpireAt`); anything
  else, and any Transaction Exists without a token, is `OUTCOME_UNKNOWN`. A
  retry token makes no second invoice when the rebuilt create is identical (same token, wallet and amount; classical keys at any build, every key at Activeledger build 51103 or more); below 51103 with a post-quantum key, or when the retry picks another wallet or amount, a second invoice is possible. Not yet proven live.
- **Member-signed tenancy invoices.** A tenancy member whose tenancy is in
  membership signing and whose current invoice fee rule has
  `memberSigned: true` signs a tenancy invoice itself: the tag
  `owner.tenant = {id, version, maxFee: "0", invoiceFee}` with the fee terms
  that apply now (clamped to Varnir's ceiling), its shard as an unsigned
  `$o.tenant`, `$r.tenant`, and a `$expire` within the hour; it is sent through
  the tenancy family's entry node and the result carries `Invoice.tenant`
  (id, shard, fees). A wallet carrying the member's own tenancy's deposit fee
  takes it; another tenancy's does not. Any other member gets `VALIDATION`
  before signing (the tenancy does not allow member-signed invoices; every
  invoice is member-signed, there is no gateway path), and the ledger's own
  refusal of one is `CONTRACT_REJECTED`; a revoked membership is
  `TENANT_NOT_MEMBER` (there is no membership lease). Without a token the
  tenancy is read before any wallet is claimed; with one only after the retry
  scan missed. Not yet proven live.
- **Deposit minimum.** An amount below the asset's deposit minimum is
  `VALIDATION` before a wallet is listed or claimed and before anything is signed (a named wallet id and the token registry are read first) ("The minimum
  payment on Tron Nile is 0.1 TRX. ..."): a smaller deposit is never
  credited, so the invoice could never be paid. The published defaults of
  `@varnir/network-codes`: testnet natives by network, other natives about
  US$1, USDT/Tether/USDC/VUSDC one whole unit; other tokens, Bitcoin and
  Solana are not gated, and a gateway's own overrides are not seen here. Not
  yet proven live.
- A scoped key gets `NOT_OWNER`.

`createScannerInvoice(NewInvoice(...))` is the old scanner-only invoice (a row
in the scanner's database, nothing on the ledger), kept for a network with no
invoices contract; a scanner that has switched invoices
onto the ledger refuses it with `INVOICE_ON_LEDGER`.
`NewInvoice(newWallets: NewInvoiceWallets(chains: ["sep", "niles"]), ...)`
gives such an invoice brand-new wallets of its own (returned on
`Invoice.wallets`). A `"native"` invoice takes one chain.

`createInvoice` is the **scanner-only** invoice (`POST /api/invoices`). The
testnet scanner moved invoices onto the ledger on 2026-11-26 and refuses it
with `409` and code `INVOICE_ON_LEDGER`; it still works against a scanner with
no invoices contract. This SDK does not create invoices on
the ledger yet; the Python, Go, Rust, JVM, .NET, Dart and PHP SDKs do.

A token may be named by a Tron base58 address (`T...`) on a Tron network
(`getToken`, `send`, `transferOnLedger`, order legs, `marketOrder`): it is
decoded to the registry's hex form; on any other network it is refused with
`VALIDATION`.

Errors are `VarnirError`, with the shared `ErrorCode` taxonomy.
`OUTCOME_UNKNOWN` means a transaction COMMITTED but its result could not be
read back: do not resend it; `committedUmid` says what to check.

## It implements no cryptography

Signing, key generation, BIP-39 phrase recovery and canonical JSON all come
from Activeledger's own Swift SDK, [`SDK-Swift`](https://github.com/activeledger/SDK-Swift)
(pinned to 1.2.0), with its `ActiveledgerFalcon` add-on for Falcon-512.
SHA-256 (the identity hash) and HMAC-SHA256 (webhooks) come from
[swift-crypto](https://github.com/apple/swift-crypto). What is here is the
Varnir half: amounts, networks, the error taxonomy, the identity hash, the key
string encoding, the transaction shapes and the client over them, plus an
order-keeping JSON parser (upstream serialises JSON but does not parse it).

Standards it follows rather than inventing:

| What | Standard |
|---|---|
| secp256k1 signatures | RFC 6979 deterministic ECDSA, low-S, DER - byte-identical to the reference |
| Post-quantum signatures | Falcon-512 (the default, as in the reference) and ML-DSA-65 (FIPS 204) |
| Recovery phrases | BIP-39, with checksum validation |
| Canonical JSON | `JSON.stringify`'s output, key order kept (upstream's `canonicalJSON`) |
| Webhook signatures | HMAC-SHA256, `v1=` hex, timestamped against replay |
| Errors | one `VarnirError` with a stable `code` |

`JSONValue` and `KeyType` are upstream's types, re-exported, so a value moves
between this SDK and Activeledger's without conversion.

Falcon-512 works with no setup call: the SDK registers the add-on itself
before its first key operation. Legacy RSA, which Activeledger also knows, is
refused by name; no Varnir identity uses it.

Post-quantum signing is hedged, as in the reference: two signatures over the
same message differ and both verify. Never byte-compare one.

## Bitcoin addresses

Check a Bitcoin address before paying it. Networks are `btc`, `btc-testnet4` and `btc-regtest`; anything else, an address for the other network, a bad checksum or a witness version we do not pay is refused with `VALIDATION`. Bech32 comes back lower-case. Amounts need nothing new: Bitcoin is 8 decimal places, so `"0.0001"` is `"10000"` satoshis, and `send()` returns the ledger `umid` as on every chain (core contract section 5.1). `send()` itself refuses a destination that is not valid for the requested network (EVM with its EIP-55 checksum, Tron, Bitcoin) with `VALIDATION`, before the Varnir-known lookup and before anything is signed (section 5.2). The cases are generated from the TypeScript reference.

```swift
Bitcoin.isValid(network: "btc-testnet4", address: "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx")  // true
try Bitcoin.normalise(network: "btc-testnet4", address: "TB1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KXPJZSX")  // lower-case
Networks.family("btc-testnet4")  // "bitcoin", even while the network is disabled
```

## Where it differs from the reference

Deliberate, and small:

- A client always holds its onboarding key. The reference's API-key-only
  client (and `useOwnKey` refusing on one) does not exist here; `useApiKey`
  attaches a separate key for Varnir's API on an ordinary client.
- Errors the reference throws as a plain `Error` are typed here:
  `waitForTransfer`'s timeout is `WaitTimeoutError` (still not a
  `VarnirError`).
- `checkWallet` is cancelled by cancelling the calling `Task` (it throws
  `WalletCheckCancelled`, carrying the `ref` once quoted) rather than by an
  `AbortSignal`; its TronGrid reader is a `WalletCheckFetch` closure.
- `updateRecovery({revert: true})` is `revertRecoveryUpdate()`.

## Tests

```sh
swift test
```

What they pin:

- `core.json`: amounts, chains, identities, secp256k1 signatures, transaction
  shapes, rejection classification, repeat-payment parsing.
- `requests.json`: every recorded client method's verb, host, path, body
  bytes and header names (and, for `useApiKey` / `useOwnKey`, which key
  signed), driven through a recording transport. A recorded method nobody
  drives fails the test; none is left undriven.
- `results.json`: what its methods return or throw for scripted gateway and
  ledger answers (balances, holds, wallet checks, `leaveTenant`,
  `waitForTransfer`), and every request on the way, counted, through the
  real `HTTPTransport` failover over four gateways. Its emailed-code
  recovery cases (and those in `requests.json`) are skipped by name: that
  recovery is gone.
- `recovery-guardian.json`: social recovery. Every input builder, tx body and request
  body byte for byte (signatures included) against the reference, which the
  generator also checks against the live drill's builders; the client flows
  over a faked ledger (agreed reads, a lying or silent node, the bond
  majority); the refusal table and the config helpers.
- The `core.json` helper sections (signed messages, lookalikes, payout
  status, plan limits, Advanced availability, markets access, membership,
  order approval, recovery ids, withdrawal holds); a section nobody reads
  fails.
- `failover.json`: node failover on submit, over real localhost sockets.
- `tenant-tag.json`: the tagged-transfer builder (unsigned `$tx` bytes in
  signing order, `canonicalTx`, shard, fee quote, entry label, or the refusal
  code) and the 69 node-read cases (49 strict, 20 single-node), run through a stubbed transport;
  plus the entry-node order vectors and the tagged-transfer client flow.
- `readback.json`: reading back a created stream through lagging gateways.
- `fixtures/`: ML-DSA and recovery-phrase values from the reference's own
  libraries, regenerated by `fixtures/generate.mjs`. They check what
  upstream produces at Varnir's boundary; upstream's own tests check it
  against Activeledger's cross-language vectors.
- Webhook verification against independent HMAC vectors, send routing, the
  payout-speed record, and the client's guard rails.
- What no vector can see, transcribed from the reference and marked `NOT
  PINNED` in the source: the client's memory of holds, the owner-key gate's
  no-read path, `setWithdrawalHold`'s `effectiveAt` fallbacks,
  `learnKnownAddresses` / `addKey` / `leaveTenant` validation,
  `waitForTransfer`'s timeout, `watchPendingApprovals`' timing,
  and the wallet check past its quote
  (TronGrid read, proxy fallback, hold, run, `hold_missing` retries).

## What has not been checked

- **Only built and tested on Linux** (Swift 6.1, the `swift:6.1-noble`
  image, with upstream's exact pins), both by `swift test` and as a
  dependency of a separate consumer package.
- It has not been built with Xcode or run on macOS or iOS.
- Nothing has been sent to a live gateway; every network test uses a
  recording transport or localhost sockets.
- The wallet check has not been run against TronGrid or the live check
  API; its flow is tested against scripted answers only.
- No Falcon-512 key pair or signature made by the TypeScript reference is pinned here (only a Falcon identity hash is);
  Falcon is checked by round trips (generate, sign, verify, recover) and by
  upstream's own cross-language vectors.

## Tenancy members: the shard and the optional fee cap

When this identity's own membership record names a tenancy that is live, not
stopped, signs in `membership` mode and still counts it a member (the ledger's
own rule), `transferOnLedger` and `send` name that tenancy's one valid shard for it, so the ledger
can take the tenancy's fee in the same transaction. Anyone else (no record, a
record without the tenancy id, a revoked membership, a stopped or `live`
tenancy) sends exactly as before. A tenancy you name yourself (`tenant: TransferTenant(...)`) works
as before.

The fee cap `maxTenantFee` is **optional and highly recommended**: pass the fee you
showed the user, in the asset's smallest unit.

- No cap: the send processes, unless the fee is above 3% of the amount or the
  tenancy raised its fee a few minutes ago (then it is refused until a cap is
  signed).
- Fee at or below the cap: the send processes.
- Fee above the cap: the send fails. A cap below the fee the SDK quotes is
  refused before anything is signed.

While the ledger's tag-free fee switch is off, a send the SDK tagged on its own
that the ledger refuses only for that reason is sent once more untagged, as
before (never after a transport failure, when the first send may have
committed), and the client then sends untagged for a few minutes without
reading the tenancy (in memory only; a change in the membership record ends
it). A tenancy whose fee config the SDK cannot use is sent untagged too: the
ledger decides.

## Related docs

- [SDK core contract](https://docs.varnir.site/sdk/core-contract): the language-agnostic spec every port implements
- [Swift guide](https://docs.varnir.site/sdk/swift): the public guide for this SDK
- [SDK overview and backends](https://docs.varnir.site/sdk/backends)
- [`CHANGELOG.md`](CHANGELOG.md)

## Licence

Licensed under the MIT licence; see [`LICENSE`](LICENSE).

