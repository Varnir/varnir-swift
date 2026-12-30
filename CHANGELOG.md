# Changelog

## Unreleased

### Fixed: `addKey` refuses the identity's own owner key (2026-12-30)

Adding a key that is already attached replaces it on the ledger, so adding the owner's own key, in any role, would have
left the identity with no owner and nothing able to re-key it. It is now a `VALIDATION` error for every role, not only
when `expire` is set, and nothing is sent.

### Fixed: a write that nobody answered no longer says it is safe to call again (2026-12-29)

`NODE_UNREACHABLE` had `retryable` true for reads and writes alike. After a write, a node may have committed it and lost the reply,
and calling again signs a new transaction, so an app that trusted the flag could pay twice. The code is the same, but
`retryable` is now false when a transaction, an order or a scanner invoice was sent and nobody answered. **If you retry on
`retryable`, check your balance or the ledger before you send a write again.**

- Still true: reads, failures before anything was sent, `onboard`, `leaveTenant`, and `createInvoice` with a retry token
  (`fixedExpireAt`). Repeating those is safe.
- An error raised after the call claimed a wallet is never retryable, and `walletId` names the wallet. Use it: the same call
  again claims another. This now covers `createScannerInvoice` with new wallets.
- `postOrder`: when none accepts and any gateway does not answer, the error is `NODE_UNREACHABLE`, `retryable` false, because that
  gateway may have booked the order. It was `PLAN_LIMIT` or `TREASURY_GATED` if another gateway answered that.
  - The message says that the order may be resting and to check your open orders first. The refusal of another gateway, `PLAN_LIMIT` or `TREASURY_GATED`, is its `underlying`.
  - Only an answer with status `ok` counts as booked. A proxy's page, or any other answer, is no answer. It counted as an accepted order.
- `placeOrder`: when one gateway asks for approval and another does not answer, the same signed order is raised for approval, as when all of
  them ask. If the proposal is refused, you get the `postOrder` error, because the order may still be resting.
- `fillOrder`: when the ledger accepts the fill but returns no transaction id, the error is `OUTCOME_UNKNOWN`. It was
  an empty id.

### Fixed: `marketOrder` could fill a second order after a lost reply (2026-12-29)

If a node took the fill and its reply was lost, the next node can refuse the same fill as already filled. `marketOrder`
read that as someone else's fill and filled the next order too, so the buyer could pay twice. It now stops with that
`VarnirError`, `afterTransportFailure` set to `true`. **Check your balance or the ledger before you try again.** A clean "already
filled" still moves on to the next order.

### Fixed: answers that do not say a transaction failed are now an unknown outcome (2026-12-29)

`readLedgerResponse`, and every client method that sends through it, now gives a `VarnirError` with
`afterTransportFailure` set to true for these answers. They looked like clean refusals, so an app could send a payment twice.

- `Result not confirmed, check <umid> before sending this transaction again`, which a coming Activeledger release adds as the
  last error. Every error is read now, not only the first.
- `Transaction Expired`: a node can answer it after an attempt that committed.
- `Transaction Exists` and `Could not check whether <umid> was already accepted`: the same bytes were accepted before, or the
  node could not tell.
- No commits and no errors, or a reply with no `$summary` (an HTTP 500 `{error}`).

`umid` is the transaction to look up when the answer names one, and `errors` is every error the node gave. When an
answer is undecided, the message is the undecided error, and the code follows it. The SDK never sends the transaction again
after such an answer. **Check the ledger before you do:** not finding the umid does not prove that nothing committed.

### Changed: the bundled network registry (2026-12-29)

`Sources/Varnir/Resources/networks.json` is regenerated from `@varnir/network-codes`. Base Sepolia: `https://base-sepolia.drpc.org` (slow and
rate-limited) is dropped from `publicRpcUrls`.

### Changed: `SDK-Swift` 1.2.0 (2026-12-26)

Up from 1.0.2. A JSON object with the same key twice is refused before signing. Signatures and key strings are
unchanged.

### Removed (breaking): a guardian's withdraw is no longer offered (2026-12-07)

`withdrawRecoveryApproval` and the `recoveryWithdrawInput` builder are removed from the public surface (port of the chain-client change). Varnir.Recovery keeps its
`withdraw` entry unchanged; the SDK just does not offer it. The owner's cancel stays the way to stop a recovery.

### Changed (breaking): invoice creation never sends a tenancy member to a gateway (2026-12-06)

Breaking for a caller that matched on the code: on invoice CREATION, `TENANT_NEEDS_GATEWAY` becomes `.validation` (refused
before signing: a tenancy that does not allow member-signed invoices) or `.contractRejected` (the ledger's own refusal). A ledger
refusal that only says the identity "belongs to a tenancy" (a hub create the ledger counts as a member's) is a generic
`.contractRejected`: "The ledger counts this identity as a tenancy member, so it refused the invoice: try again."

Port of the chain-client change. Every invoice is created on the ledger and signed by the member alone; the tenancy
gateway's `/v1/prepare-invoice` and `/v1/submit-invoice` are gone, so no invoice error points at them any more.

- A member whose tenancy does not allow member-signed invoices (no `memberSigned`, `live` signing, or an older
  membership record that names no tenancy) is `.validation` before anything is signed, not `TENANT_NEEDS_GATEWAY`: "this
  tenancy does not allow member-signed invoices".
- The ledger's own refusal of a member's create for that reason ("this tenancy approves each invoice" or "needs a live tenancy key's signature") is `.contractRejected`, in the same words.
- `TENANT_NEEDS_GATEWAY` is unchanged for a `live` tenancy's transfers, withdrawals and invoice payments.

### Changed: social recovery with guardian identities (no back-compat)

Port of chain-client's guardian-key recovery (Varnir.Recovery, scheme `identity-v1`). Not proven live from this SDK.

- Removed: the emailed-code recovery: `submitRecoveryCodes`, `resendRecoveryCode`, `RecoveryGuardian`, `ownerEmail`
  and the gateway recovery reads. The contract no longer accepts them.
- Owner: `setupRecovery(guardians, threshold)`, `updateRecovery` (and its revert), `disableRecovery`, `cancelRecovery`.
  Guardian: `acknowledgeGuardian` (optionally pinned to the version shown), `approveRecovery`,
  `withdrawRecoveryApproval`. Payer: `getRecoveryBond`, `bondRecovery`, `releaseRecoveryBond`. New key:
  `startRecovery(options, target, payer, carryKeys)` (self-signed, returns the session client and the umid), then
  `finalizeRecovery` / `expireRecovery`. Reads: `getRecoveryConfig`, `getRecovery`, `recoveryIds`.
- Pure helpers: the `recovery*Input` builders, `recoveryTxBody`, `recoveryCarryKeysHash`, `effectiveRecoveryConfig`,
  `isRecoveryConfigured`, `acknowledgedGuardians`, `isRecoveryProtected`, `recoveryEpochOf`, `recoveryBondSplit`, the
  `recoveryRefusals` table and `recoveryRefusal`.
- Every write goes straight to `ledgerNodes` (VALIDATION when none are set); every read needs 2 agreeing nodes, never a
  gateway (`allowSingleNodeRecoveryReads` is for a private dev ledger). A read that fails or disagrees is a retryable
  NODE_UNREACHABLE, never "no recovery". Bond amount, guardian set, ids and payer != target are checked before signing.
- Pinned byte for byte, signatures included, by the new shared `recovery-guardian.json` (`copy-vectors.sh` copies it; `RecoveryTests.swift`).
  The emailed-code cases still recorded in `requests.json` / `results.json` are skipped by name.

## 0.10.0 - 2026-12-04

Version 0.10.0 in the release tag only (`Package.swift` carries no version). A GitHub-only release: tag `sdk-swift-v0.10.0`; nothing is on any registry. It covers everything since 0.9.0. The tag-free tenancy fee switch (`tenantFeeFromIdentity`) is OFF on testnet on 2026-12-04, so the tag-free withdrawal (W2), the fee bounds that use it and M-B on invoice payments change what this SDK signs only once it is switched ON; with it OFF a member's payment ends as before (a self-added tag the ledger refuses as switched off is sent once more untagged; an M-B payment is refused before signing). None of it is proven live yet.

### Changed: member invoice payments from policy keys and over approval thresholds (M-B, 2026-12-04)

Port of the chain-client change. Not yet proven live; the tag-free switch is OFF on
testnet.

- `payInvoice`: a tenancy member's TAGGED payment from a key with a spending policy, or one that needs co-sign or
  treasury approval, is no longer refused before signing once tag-free tenancy fees are on (`readTagFreeFeesOn`, read
  fresh just before signing; any failure reads OFF). The ledger enforces the policy and raises the approval with the
  payer's tenancy fee in escrow (`proposal.tenantFee`). Switch OFF: refused exactly as before. An untagged payment of
  a tenancy invoice that needs approval is still refused. The owner key's direct payment never reads the switch.
- Internal `PayInvoiceTenancy.approvalProblem(..., tagFreeOn: false)`, as chain-client's `o.tagFreeOn`.
- New `VarnirClient.readTagFreeFeesOn(fresh:)` and `TagFreeFeesSwitch` (`readFromNodes`, `clearCache`), ported from
  chain-client `tag-free-switch.ts`: ON only when more than half of the distinct configured ledger nodes serve
  `<CryptoTransfer id>:data` with `tenantFeeFromIdentity.enabled` exactly `true`; cached 2 minutes (a read no node
  answered, 30 s); never throws.
- `TransferProposal.tenantFee` (the escrowed fee as stored) and `TransferProposal.invoice` (`ProposalInvoice {id,
  wallet}`): what an invoice-payment proposal pays, as the ledger stored it.
- `confirmTransfer` confirms an invoice-payment proposal: it names `$o.to`, the escrow shard (`$o.tenant`),
  `$o.invoice`, `$o.wallet` and, for a tenancy invoice, the creator's shard (`$o.invoiceTenant`, from the agreed node
  read at the confirm). One that records no invoice or recipient is refused before signing (VALIDATION).
- `copy-vectors.sh` copies the new shared `pay-invoice-mb.json` (driven by `PayInvoiceMBTests.swift`);
  `pay-invoice-tenancy.json` and its key-set guard are unchanged.

### Added: tag-free withdrawals (W2) and `quoteTenantFee` (2026-12-03)

- An L1 withdrawal (`send` with `settlement: .l1`, the `.auto` fallback and the recovered-identity fallback) now
  reads this identity's own stream first (`POST /a/stream` to the ledger nodes, before the advisory
  `GET /book/orders`). A member of a live tenancy in `membership` signing names its shard UNSIGNED in `$o.tenant`
  with the fee bound `$i.owner.tenant = {version[, parentVersion][, maxFee]}` (never an `id`, never `$r.tenant`; a
  sub adds `$r.parent`), signs it alone and enters it at the tenant family's node; `SendResult.tenant` carries the
  shard and the quote (the tenancy's `withdrawal` rate). Anyone else sends the plain withdrawal as before. Reference: chain-client `buildMemberWithdrawal`.
- `send(maxTenantFee:)` now reaches the L1 path and bounds the `withdrawal` fee there (signed as `maxFee`; one below
  the quote is refused before signing). The `transfer` and `withdrawal` fees differ: quote both and pass the one for
  the route, or the larger when the route is not known. A non-member's cap is ignored on L1.
- With tag-free fees off the shard is refused and the plain withdrawal is sent once more, remembered for 5 minutes
  per client as for a transfer (with a cap too: the capped withdrawal names no id). A remembered plain withdrawal
  refused "name its shard" clears the memory and is rebuilt naming the shard in the same call (no second send when
  the fresh read finds no tenancy). A refusal after a transport failure is never retried; a builder error that is
  not the caller's (unusable fee config, `live` signing, not a member) sends the plain withdrawal.
- New: `quoteTenantFee(amountRaw:) -> TenantFeeQuote?` (`tenantId`, `shardId`, `transfer` and `withdrawal` as
  `TenantFee {fee, base?, overlay?}`), read-only, nil for an identity that sends as the hub; internal
  `TenantTag.quoteMemberFee` and `TenantTag.buildMemberWithdrawal`. The own-tenancy read takes `useMemory` and
  `kind`; the TENANT_READ_FAILED message names the operation (`transfer`, `withdrawal` or `send`).
- `requests.json` (four L1 send methods) and `results.json` (case 5) gain the own-stream read.

### Added: tag-free tenancy fees, client side (2026-11-30)

- An on-ledger transfer with no named tenancy now reads this identity's own stream and, for a member of a live tenancy
  in `membership` signing (the ledger's `tenantOfIdentity` rule: `tm.m`, the hash, not revoked, not stopped, a sub's
  parent not stopped), names its one valid shard.
  Anyone else sends exactly as before. With the optional, highly recommended fee cap (`maxTenantFee`) the transfer is the
  tagged form with the cap as `maxFee` (and `$r.tenant` while the shard copies are not all current, M3); a cap below
  the quoted fee is refused before signing. With no cap it is the tag-free form (`{version[, parentVersion]}`, no id,
  no bound; the ledger refuses a fee above 3% of the amount). A self-added tag the ledger refuses only because tag-free fees are off
  (a shard named without an id, a co-sign raise, a spending-policy key, a shard out of credits) is sent once more
  untagged. New pure functions mirror the reference: `TenantTag.membershipTenancyId`, `identityTenancy`, `isSwitchOffTagRefusal`, `proposalEscrowShard`, `feeBoundShape` (internal).
- R2: confirming a co-sign proposal whose tenancy fee is held in escrow (`tenantFee.state` "held") names that shard as
  `$o.tenant`; the proposal carries it (`TransferProposal.tenantFeeShard`).
- Vectors: `tenant-tag.json` gains `identityTenancy` (28), `switchOffRefusals` (8), `escrowShards` (7) and
  `feeShapes` (13).
- Review follow-ups: a switch-off refusal that arrives after a transport failure is never retried untagged (the first
  send may have committed); after a switch-off retry the client sends untagged for 5 minutes without reading the
  tenancy (in memory, per client, never persisted; a change in the membership record ends it; an untagged send under that memory refused "name its shard", the switch now on, clears it and is sent once more, tagged, in the same call, and when that fresh read finds no usable tenancy the refusal is thrown with no second send, in every port alike; a send with a fee cap skips the memory, since the capped form names the tenancy id and the ledger accepts it with the switch off); a tenancy whose fee
  config the builder cannot use is sent untagged (the ledger decides) instead of blocking the send. `requests.json` and
  `results.json` are regenerated with the own-stream node read (`POST /a/stream`), which every harness now answers.

### Changed: no membership lease (2026-11-30)

- A tenancy membership has no lease any more (testnet contracts 1.0.168). The client no longer reads `tm.expires`: a member is judged on the record's hash and the
  tenancy's `revokedBefore` only, for a tagged transfer, a member-signed invoice, and paying an invoice as a member.
  A record past `expires` is still a member (it used to be refused with `TENANT_MEMBERSHIP_EXPIRED` or paid untagged).
  `TENANT_MEMBERSHIP_EXPIRED` is kept but no longer raised. The shared `tenant-tag.json` and
  `pay-invoice-tenancy.json` vectors gained the lease-less cases. The client assumes the lease-less ledger contracts that testnet runs.

### Added: `payInvoice` pays tenancy invoices and pays as a tenancy member

- `payInvoice(_:fixedExpireAt:tenant:asMember:)` now pays a tenancy invoice (the creator's shard is worked out as the ledger proves it and named as `$o.invoiceTenant`, last) and pays as a tenancy member. A member always pays tagged (`$entry: payinvoice` built on the tagged transfer, `$i.owner.invoiceId` and `ref`, `$o.invoice`, `$o.wallet`, `$o.invoiceTenant`), automatically for a member of the invoice's own tenancy, otherwise only with `tenant: TransferTenant(id:)` (`VALIDATION` without it); a record the tenancy revoked pays untagged, a suspended tenancy is `CONTRACT_REJECTED`. Refused before signing: a tenancy that signs every transfer itself (`TENANT_NEEDS_GATEWAY`), a payment that names a tenancy and would need a co-signer's or the treasury's approval, a tagged payment from a key with a spending policy, a balance below the amount plus the member's fee, and (retryable `NODE_UNREACHABLE`) a creator's shard that cannot be worked out or a tenancy that cannot price the payment. `asMember: .refuse` refuses a member before signing, for a surface that cannot name a tenancy. `InvoicePayment` gains `serviceFee`, `payerFee`, `invoiceShardId` and `payerShardId`. Pinned by the new shared `pay-invoice-tenancy.json` vectors (`copy-vectors.sh` copies them); `pay-invoice.json` is unchanged. Not yet proven live.

### Added: `payInvoice` pays an open hub invoice from the payer's balance

- `payInvoice(_ invoiceId:fixedExpireAt:)` signs `Varnir.CryptoTransfer` `payinvoice` (one ledger transaction, no L1 transfer) with this identity's key and returns `InvoicePayment` (`invoiceId`, `umid`, `held`/`hold`, `proposal`). Everything signed is read from agreed ledger nodes (no gateway fallback) and refused before signing when it cannot be paid: `NOT_FOUND`, `ALREADY_SETTLED`, `VALIDATION` (own invoice, a held payment reserving it, a tenancy invoice: pay that on L1), `INSUFFICIENT_BALANCE`. A lost reply re-reads the invoice: paid by this identity is `ALREADY_SETTLED`, else `OUTCOME_UNKNOWN`. New `Transactions.payInvoice` and pure `Invoices.payInvoiceDocProblem` / `payInvoiceFundsProblem`, pinned by the shared `pay-invoice.json` vectors (`copy-vectors.sh` copies them). `send()` never routes here. The ledger switch `payInvoice.enabled` is off, so the ledger refuses it today. Not yet proven live.

### Changed: open-invoice helpers keep a reserved entry

- `Invoices.nextFreeAmount` and the open-invoice listing keep a wallet index entry that carries `reserved` (a held `payinvoice` payment) past its expiry, and an entry without a string `invoiceId` is not taken, as `Varnir.Invoices` `openIndexOf` and `@varnir/chain-client` do. A listed entry names its hold. Five new shared `nextFree` vectors pin the rule.

### Changed: the cancel of a held invoice payment names its wallet

- `cancelHeldTransfer` names the invoice's wallet as `$o.wallet` when the hold is a held ledger payment of an invoice (`Varnir.CryptoTransfer` `payinvoice`: the hold stream's `invoice.wallet`), which the contract requires so the invoice's reservation is cleared; any other hold's cancel is unchanged. New helper `WithdrawalHold.heldInvoiceWallet`. Ported from `@varnir/chain-client`. Speed-up of such a hold is refused (next entry). Paying an invoice from a balance is not live (contract switch off). Not yet proven live.
- `speedUpTransfer` of a held ledger payment of an invoice (`Varnir.CryptoTransfer` `payinvoice`: the hold stream records `invoice`) is refused with `VALIDATION` before anything is signed or any code attempt is spent: its release needs the invoice's streams (`$o.wallet`, `$o.invoice`, and `$o.invoiceTenant` for a tenancy invoice), which this call does not name. Wait for the hold to end, or cancel it with `cancelHeldTransfer`. Any other hold's speed-up is unchanged. Not yet proven live.

### Added: ledger-invoice follow-ups (Transaction Exists, member-signed tenancy invoices, deposit minimum)

- A "Transaction Exists" refusal of a `createInvoice` create (clean, or after a transport failure once the fresh lookup missed) is never `CONTRACT_REJECTED`. With `fixedExpireAt` the entry's two umids (sha256 of the sent `$tx`, and of the whole sent entry) name the invoice, read with the agreed invoice read: this identity's open invoice on that wallet is returned and registered; a paid, cancelled or expired one is `ALREADY_SETTLED` with the new `VarnirError.invoiceId`; anything else, and any Transaction Exists without a token, is `OUTCOME_UNKNOWN`. A retry with the same token makes no second invoice when the rebuilt create is identical (same token, wallet and amount; classical keys at any build, every key at Activeledger build 51103 or more); below 51103 with a post-quantum key, or when the retry picks another wallet or amount, a second invoice is possible. Not yet proven live.
- Member-signed tenancy invoices: a member of a tenancy in membership signing whose current invoice fee rule has `memberSigned: true` signs the tenancy `create` itself (`owner.tenant` with the fee terms of `Invoices.termsFor`, the shard as `$o.tenant`, `$r.tenant`), sent through the tenancy family's entry node; `Invoice.tenant` (new `InvoiceTenant`, `InvoiceFees`, `InvoiceFeeTerms`) carries the tenancy, shard and fees. A wallet with the member's own tenancy's deposit fee rule is usable. Any other member of a tenancy that is not in membership signing, or whose fee rule is not member-signed, is `TENANT_NEEDS_GATEWAY` before signing; the ledger's own refusal arrives after signing and is `TENANT_NEEDS_GATEWAY` too. A sub-tenancy is `VALIDATION` and a suspended tenancy is `CONTRACT_REJECTED`, both before signing. `Transactions.invoiceCreate` takes an optional `tenant: InvoiceCreateTenant`. Not yet proven live.
- Deposit minimum on `createInvoice`: an amount below the asset's default deposit minimum (the `@varnir/network-codes` table: testnet natives by network, other natives about US$1, USDT/Tether/USDC/VUSDC one whole unit) is `VALIDATION` before a wallet is listed or claimed and before anything is signed (a named wallet id and the token registry are read first). Not yet proven live.
- Pinned by the shared `invoices-followups.json` vectors (`copy-vectors.sh` copies them; `InvoiceFollowupVectorTests`). `InvoiceWorld` now derives the umid from the `$tx` bytes and refuses a duplicate as "Transaction Exists", as the ledger does; the old test that let the same token make a second invoice is replaced by the `ALREADY_SETTLED` one.

### Changed (breaking): `createInvoice` creates the invoice on the ledger

- `createInvoice(NewLedgerInvoice)` now creates the invoice ON THE LEDGER (`Varnir.Invoices` `create`, signed with this identity's own owner key) and then registers the scanner's display copy (`registerInvoice`). It returns the `Invoice` with `address` (from the wallet's agreed ledger state), `chain`, `token`, `amount`, `rawAmount`, `amountAdjusted`, `walletId`, `expiresAt`, `umid`, `registered` and `registrationError`. New options: `invoicesContract` (testnet `6957783681f591c5c85421bc778c483d9ffbdfb6cd4e8150adf3f61a0606a32e`) and `allowSingleNodeInvoiceReads`. Port of the Python reference, with the same retry-safety rules: wallet reuse read lazily from the ledger, `onAmountTaken` (`.refuse` default, `.nextFree` opt-in) with the next free amount always computed locally from an agreed read (never a node's number), `fixedExpireAt` as retry token and expiry (at most 30 minutes ahead; a scan of every candidate wallet's open entries before anything is signed; a past token is lookup only, `OUTCOME_UNKNOWN` until token + 25 min + 60 s, then `NOT_FOUND`), no wallet claim with a token, `OUTCOME_UNKNOWN` for any refusal after a transport failure and for a no-token submit no node answered, the token's address and decimals from the registry stream read from the nodes, and invoice reads that never use the gateway fallback and need 2 agreeing nodes outside the testnet contract.
- `cancelInvoice(_:)` (`Varnir.Invoices` `cancel`) and `registerInvoice(_:name:...)` are new. `VarnirError.nextFreeAmount` and `VarnirError.walletId` are new (set only by `createInvoice`).
- The old scanner-only call is `createScannerInvoice(NewInvoice)`, unchanged otherwise (its `requests.json` vector still pins the body). The testnet scanner refuses it with `INVOICE_ON_LEDGER`; use it only where no invoices contract is deployed.
- `Invoices` (index key, invoice id, next free amount) and `Transactions.invoiceCreate` / `invoiceCancel` are pinned by the shared `invoices.json` vectors (`copy-vectors.sh` copies them); `LedgerInvoiceTests` ports the Python test matrix over a faithful fake ledger (`InvoiceWorld`).

### Fixed: a Tron base58 token address resolves against the registry

- `getToken`, `send`, `transferOnLedger`, order legs and `marketOrder`'s want side now resolve a Tron base58 `T…` token address. The registry keys every token by 40 lowercase hex characters, so on a Tron network the address is decoded (base58check, 21 bytes, version `0x41`) to that form; before, it was only lowercased and was refused as "not in the token registry". A bad checksum, version or length is a validation error ("not a valid Tron address"), and a Tron address on any other network is a validation error ("a Tron address is not a token on <network>"); both come before the registry is read and before anything is signed. Hex, `0x`, upper-case and `41`-prefixed spellings, and every EVM network, are unchanged; `normaliseTokenAddress` itself is unchanged. Pinned by `RegistryBase58Tests` against a trimmed copy of the live testnet registry.

### Added: the tenant deposit fee

- `TenantTag.quoteDepositFee`, `TenantTag.depositFeeCharged` and `TenantTag.parseDepositFeeRule` (internal, like `quoteFee`): the tenant deposit fee on one credited amount (max(floor(amount x bps / 10000), min), plus the activation on a wallet's first credited deposit, never more than half the amount), what the ledger charges (the lower of the wallet's `depositFeeRule` snapshot and the tenant's current rule clamped to Varnir's ceiling; the snapshot only on a wallet of the rule's tenant, the activation derived from the wallet: its snapshot row has one and `depositFeeActivated` is unset; a hex token looked up in lower case; a malformed row is no row), and reading the snapshot off a wallet's state. Pinned by the shared `deposit-fee.json` vectors.

### Added: payout status "Awaiting refund" (2026-11-23)

- `PayoutStatus.view(..., refundAt:)`: a payout the network refused at the gas estimate reads "Awaiting refund" (`PayoutStatus.awaitingRefundLabel`) until its refund time, then "Failed — refunded" with the same reason; one that went through after all reads "Confirmed". Shared `core.json` vectors.

### Changed: the bundled network registry (2026-11-18)

- `Sources/Varnir/Resources/networks.json` is regenerated from `@varnir/network-codes`. Ethereum Sepolia: `https://0xrpc.io/sep` (it stopped at the 2026-11-18 fork) is dropped from both lists; `publicRpcUrls` is now publicnode, nodies, `https://ethereum-sepolia-rpc.blockreq.com` (added), and `scanner.rpcUrls` is publicnode, `https://ethereum-sepolia-rpc.blockreq.com` (added), `https://11155111.rpc.thirdweb.com` (added). Arbitrum Sepolia and Polygon Amoy gain a third, last `scanner.rpcUrls` entry: `https://421614.rpc.thirdweb.com` and `https://80002.rpc.thirdweb.com`.

### Removed (breaking)

- Removed: `consolidate()` (the gateway route was removed; consolidation runs inside the gateway)

### Added

- `VarnirError.underlying`: the error a `VarnirError` was built from, when there was one. Set on the `NODE_UNREACHABLE` the recovery session methods throw for a record they could not read. Additive; `==` ignores it.

### Fixed

- The client's memory of held transfers no longer grows without bound in a long-running process, as in the reference. `waitForTransfer` drops an entry when it sees the hold released, and `speedUpTransfer` (on release) and `cancelHeldTransfer` drop the one they act on; entries older than a hold lasts (24 h) are evicted on the next insert; at most 1,000 are kept, oldest first. Forgetting a hold is a direct lookup, not a scan. A hold that `waitForTransfer` sees cancelled elsewhere is still remembered (until it ages out), so a repeat `waitForTransfer` still rejects at once. No public API change.
- The recovery record read (`getRecovery`, `getRecoveryConfig`, and the record `submitRecoveryCodes`, `finalizeRecovery` and `expireRecovery` read first) moves on to the next gateway on ANY non-2xx, as the reference and the other SDKs do. It stopped at the first gateway's 403, 404 or 429 (a proxy or WAF answering for a gateway), so one such gateway hid a record the next would have returned. It fails only when every gateway did. Pinned by new `results.json` cases (a record after a 404, after a 500, after a 403 and a 429; all four 404).
- A cancelled task in a recovery session method throws `CancellationError`, not a retryable `NODE_UNREACHABLE`. `HTTPTransport.getChecked` stops its gateway walk on cancellation too.
- A recovery record whose `target` is an empty string is no record, as the reference now reads it: `getRecovery` answers `nil` and the session methods throw `NOT_FOUND`. Pinned by two new `results.json` cases.
- `submitRecoveryCodes`, `finalizeRecovery` and `expireRecovery` no longer read an unreadable recovery record as a missing one. A missing record stays `NOT_FOUND` (a plain-text gateway answer already counted as missing; only the internal read path changed); a read that failed is `NODE_UNREACHABLE`, retryable, with the read error's text in the message. Nothing is signed or sent in either case. `getRecovery` itself is unchanged: it still answers `nil` for any failure. Pinned by nine new `results.json` cases.

## 0.9.0 - 2026-11-12

### SDK parity wave 1 (brought to the TypeScript reference)

Every method `requests.json` records is now driven (the `notDriven` list is
empty), and the new `results.json` (what a method returns or throws for
scripted answers, every request counted) is read by `ResultsVectorTests`.

#### Changed (breaking)

- **`getBalances()` returns `[Balance]`, not the identity stream.** One entry
  per asset: `chain`, `token` (nil for the native coin), `symbol`, `raw`,
  `amount`/`decimals` (nil when the registry does not describe the token),
  `reserved`, `available`, `reservedKnown` (false when the order book could
  not be read) and `held` (what approved orders hold). Use
  `getIdentityStream()` for the raw stream.
- **The order book is read from `GET /book/orders` first**, falling back to
  `GET /orders` when that is not a list (the reference since 2026-10-20).
  This is the same read the advisory reserved-balance guard makes, so it
  changes `send`, `transferOnLedger`, `createOrder`, `buildSwap`,
  `marketOrder` and `proposeOrder` too. The guard also no longer counts an
  approved order's give twice.
- `SendResult.settled` is false while a new-recipient hold holds the
  payment (`hold`), as well as for a co-sign proposal.
- `Response` gains `headers` (lower-cased names; defaults to empty), so a
  custom `Transport` keeps compiling.
- `NodeReader.read` and `NodeReadResult` are public, as the reference
  exports `readStreamsFromNodes`.

#### Added

- **Order proposals** (treasury trading): `placeOrder`, `proposeOrder`,
  `getOrderProposal`, `listPendingOrderApprovals`, `approveOrder`,
  `voidOrderProposal`, `releaseOrderHold`; `postOrder` now reports a
  gateway's approval gate as `TREASURY_GATED` and its open-orders cap as
  `PLAN_LIMIT` (with `VarnirError.planLimit`).
- **New-recipient withdrawal holds**: `SendResult.hold` on `send` and
  `transferOnLedger`; `getTransferHold`, `speedUpTransfer`,
  `cancelHeldTransfer`, `getWithdrawalHoldSetting`, `setWithdrawalHold`,
  `learnKnownAddresses`; `waitForTransfer` (refuses a held payment with
  `WITHDRAWAL_HELD`, carrying `holdId`/`holdUntil`, and a refunded one with
  `CONTRACT_REJECTED`; the client remembers holds its own sends reported);
  the pure `WithdrawalHold` helpers.
- **Wallet check**: `checkWallet` (the whole flow, including the paced
  TronGrid read, its signed-proxy fallback and the Varnir.Plans credit
  hold), `quoteWalletCheck`, `listWalletChecks`, `getWalletCheck`,
  `shareWalletCheck`, `revokeWalletCheckShare`. New error codes
  `CHECK_NOT_ENABLED`, `INSUFFICIENT_CREDITS`, `QUOTE_EXPIRED`,
  `HOLD_REJECTED`, `PRICE_TOO_HIGH`, `UPLOAD_REJECTED`, `RATE_LIMITED`,
  `CHARGE_PENDING`, `CHECK_UNAVAILABLE`, with `VarnirError.retry`,
  `serverCode`, `checkRef`, `retryAfterMs`, `reasons` and
  `walletCheckResult`. Options `plansContract`, `plansConfig`.
- **Social recovery**: `setupRecovery`, `updateRecovery`,
  `revertRecoveryUpdate`, `disableRecovery`, `cancelRecovery`,
  `getRecoveryConfig`, `VarnirClient.recoveryIds`,
  `VarnirClient.startRecovery`, `submitRecoveryCodes`, `resendRecoveryCode`,
  `finalizeRecovery`, `expireRecovery`, `getRecovery`. Option
  `recoveryContract`.
- **`leaveTenant(tenantId:)`**. Option `tenantsContract`.
- **Keys**: `addKey(publicKey:role:keyType:scopes:policy:approvalThreshold:expire:)`
  with every role (`offledger`, `proposer`, `verifier`, `dual`, `readonly`),
  scopes, a `SpendPolicy`, a per-asset `ApprovalThreshold` and a key
  lifetime; `useApiKey` / `useOwnKey`; `watchPendingApprovals`.
- Options `strictReservedGuard` (default false; true refuses a debit with
  `NODE_UNREACHABLE` when the open orders cannot be read) and
  `advisoryWarning` (where a best-effort order-book read failure is reported
  by the reserved guard and `getBalances`; default standard error, as the
  reference's `console.warn`).
- **Helpers** (pinned by `core.json`): `SignedMessage` (sign, verify, the
  `\x19Varnir Signed Message:\n` prefix), `AddressLookalike.find`,
  `PayoutStatus.view`, `PlanLimits.parse` / `message` /
  `advancedOfferedOn`, `MarketsAccess.message`, `TenantMembership.masterOf`,
  `OrderApproval.needsApproval`.
- The `requests.json` guard list also fails on a stale entry (a method not
  recorded, or one that is driven), with a test proving it can fail.
- Tests: `ResultsVectorTests` (all 60 `results.json` cases, through the real
  `HTTPTransport` failover with only each host's exchange scripted),
  `HelperVectorTests` (every new `core.json` section, and a check that no
  section goes unread), `WaveOneBehaviourTests` (what no vector can see).

### Changed

- Node reads default to ONE node: `nodeReadQuorum` now defaults to 1 and
  accepts any whole number of at least 1 (was 2). Nodes in `ledgerNodes` are
  asked one at a time, in order; a node's usable answer (including "not
  found") is believed, and the next node is asked, for the ids still
  unanswered, only when a node gives no usable answer. All failing is
  `TENANT_READ_FAILED`. `nodeReadQuorum` 2 or more is strict mode, unchanged.
  Matches the TypeScript reference and the regenerated `tenant-tag.json`
  vectors (69 node-read cases, 20 of them single-node).

### Added

- Tenant-tagged transfers: `transferOnLedger(..., tenant: TransferTenant(id:))`
  for an identity that joined a tenant (or sub-tenant) in `membership`
  signing. The SDK reads the tenant master, a sub-tenant's parent and the
  member's own `tm` straight from the public ledger nodes (`POST /a/stream`,
  2-of-4 agreement when `nodeReadQuorum` is 2 or more), builds the tagged transfer byte for byte as
  the tenant gateway does, signs it with the sender's key only, and sends it
  to the nodes itself through the tenant family's entry node (rendezvous
  hashing over node positions, with the lock-refusal resend). No tenant
  gateway is involved. `SendResult.tenant` carries the `shardId` and the fee
  `quote`. New options: `ledgerNodes`, `nodeReadQuorum` (see Changed), `nodeReadGatewayFallback` (default false), `nodeReadTimeout`. New error
  codes `TENANT_NOT_MEMBER`, `TENANT_MEMBERSHIP_EXPIRED`,
  `TENANT_NEEDS_GATEWAY`, `TENANT_READ_FAILED`. `Transport` gains
  `sendToNode(_:_:)` (the default refuses; `HTTPTransport` implements it and
  sends a named `User-Agent`, as Cloudflare refuses a library's default).
  Pinned by the shared `tenant-tag.json` vectors, which `copy-vectors.sh` now
  copies. `leaveTenant` is not ported.
- Bitcoin Signet (`btc-signet`), beside `btc-testnet4`: the Bitcoin address
  table knows it (the same format as testnet4: `tb1...`, P2PKH 0x6f, P2SH
  0xc4; mainnet and regtest addresses are refused on it), and it is on the
  testnet chain list, from the regenerated `networks.json` and vectors.
- A new wallet for each invoice: `NewInvoice(newWallets:
  NewInvoiceWallets(chains: [...], keyMethod: "standard"), ...)` claims one
  wallet per distinct chain and assigns them all in ONE AssignOwner
  transaction (`$o` is `wallet`, `wallet2`, ... in chain order), then raises
  the invoice on exactly those wallets and returns them on
  `Invoice.wallets`. The request body gains `"newWallets": true` as its last
  key; without `newWallets` it is byte-for-byte unchanged. Giving both
  `walletIds` and `newWallets` is refused, and so is a `native` invoice with
  more than one chain - before any wallet is created. Mirrors the TypeScript
  SDK's `createInvoice({newWallets})`. While the API's wallet index catches up
  with the new wallets, a refusal matching "every wallet must belong to this
  identity" is retried (re-signed) every 1.5 s, up to 10 times; invoices on
  existing wallets are never retried.
- `createWallet` and `createInvoice` with `newWallets` retry an AssignOwner
  the ledger refuses with "Key already assigned" (a parallel caller took the
  claimed pool wallet first): every wallet is claimed afresh and the
  transaction re-sent, up to three attempts in all. Any other refusal, or the
  third, is thrown as before.

### Changed

- `createWallet(chain:)` sends `?identity=` on the pool claim, so the gateway
  can refuse an account already over its plan's wallet allowance. That refusal
  (`code: plan_limit`) now throws `.planLimit` with the gateway's message
  instead of trying the next gateway's answer.
- `send()` now checks the destination for the requested network before the
  by-address lookup and before signing, and refuses with `VALIDATION` (nothing
  is looked up, signed or sent). Inputs now refused that were passed through
  before: a mixed-case EVM address with a bad EIP-55 checksum; an address with
  surrounding whitespace; an EVM address without `0x`; a Tron address in its
  42-hex `41...` form (only the `T...` base58check form is a destination);
  an upper-case 64-hex identity id (identity ids are lower-case); an identity
  id under `settlement` `l1` (it is a ledger target, not an L1 address); an
  address of the wrong family for the network (a Tron address on an EVM
  network, an EVM address on Tron or Bitcoin, a mainnet Bitcoin address on
  testnet4); and any network whose family has no destination rules (Solana
  today), which fails closed. A send with no destination is refused too where
  the type allows it. Core contract section 5.2.

### Changed (scanner API, no SDK code change)

- `createInvoice` with a native coin (`currency: "native"`), or a token that
  is not a USD stablecoin, now needs every wallet on ONE network: wallets on
  more than one network are refused with HTTP 400 ("An invoice in a native coin
  or a non-stablecoin token accepts wallets on that coin's network only.").
  Stablecoin invoices may still span networks. The scanner also accepts a
  `currencies` list (several USD stablecoins, each payable as the full amount),
  which this SDK does not send yet.

### Fixed

- On Linux every gateway read as unreachable ("Failed writing header").
  Varnir's gateways write a status line with no reason phrase
  (`HTTP/1.1 200`), which swift-corelibs-foundation's URLSession refuses.
  Linux HTTP now goes through AsyncHTTPClient, as upstream Activeledger's
  SDK does there, with connection retries off so a dead gateway fails over
  at once. Apple platforms still use URLSession.

### Changed

- Built on Activeledger's own Swift SDK (`SDK-Swift` 1.0.2, exact pin) for
  signing, key generation, recovery phrases and canonical JSON. The vendored
  ML-DSA, the BIP-39 wordlist and the JSON serialiser are gone. `JSONValue`
  and `KeyType` are now upstream's types, re-exported (`.int`/`.double`
  became `.integer`/`.number`, and `canonicalString` throws for a value
  JavaScript cannot represent).
- Falcon-512 is supported, through upstream's `ActiveledgerFalcon` add-on,
  and is now the default key type, as in the reference.
- Needs Swift 6.1 (Xcode 16.3+), upstream's floor.
- Moved from the `sdk-swift` folder to `varnir-swift`: SwiftPM
  names a package by its last path component, ignoring case, so `sdk-swift`
  collided with upstream `SDK-Swift` in any consumer's build.

### Added

- The Swift SDK: a port of `@varnir/chain-client` covering keys and recovery
  phrases, signing, transaction shapes, the client (reads, wallets, send with
  ledger/L1 routing and payout speed, transfers, consolidation, keys,
  proposals), the exchange, commerce, and webhook verification. Pinned to the
  shared `core`, `requests`, `failover` and `readback` vectors.
