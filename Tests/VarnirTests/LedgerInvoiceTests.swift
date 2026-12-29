import Foundation
import XCTest

@testable import Varnir

/// `createInvoice` / `cancelInvoice` / `registerInvoice` on the ledger: the
/// port of the Python SDK's tests/test_ledger_invoices.py (the plan's case
/// list), over `InvoiceWorld`.
final class LedgerInvoiceTests: XCTestCase {
    var world: InvoiceWorld!
    var client: VarnirClient!

    override func setUp() async throws {
        world = InvoiceWorld()
        client = try world.client()
    }

    func create(
        chain: String? = "niles", walletId: String? = nil, amount: String = "1", currency: String = "native",
        newWallet: Bool = false, expiresAt: Int64? = nil, expiresIn: Int64? = nil, mode: AmountTakenMode = .refuse,
        name: String = "x", reference: String? = nil, fixed: Int64? = nil
    ) async throws -> Invoice {
        try await client.createInvoice(
            NewLedgerInvoice(
                name: name, amount: amount, chain: walletId == nil ? chain : nil, walletId: walletId, currency: currency,
                newWallet: newWallet, expiresAt: expiresAt, expiresIn: expiresIn, onAmountTaken: mode, reference: reference,
                fixedExpireAt: fixed))
    }

    func reuse(_ ids: String...) {
        for id in ids {
            world.wallets.append(listed(id))
            world.streams[id] = walletDoc(id)
        }
    }

    func retryEnv() -> Int64 {
        reuse(W1)
        return nowMs() + 120_000
    }

    func at(_ ms: Int64) { client.invoiceClock = { ms } }

    /// The expiry a token derives by default.
    func derived(_ fixed: Int64) -> Int64 { fixed - 180_000 + Invoices.defaultTTLMs }

    // MARK: - The happy path

    func testReusesTheAccountsWalletAndSignsTheLedgerCreate() async throws {
        reuse(W1)
        world.apiResponse = #"{"id":"x","url":"/pay/abc"}"#
        let before = nowMs()
        let inv = try await client.createInvoice(
            NewLedgerInvoice(
                name: "Order 1042", amount: "25.5", chain: "niles", description: "Two coffees", reference: "order-1042",
                callbackURL: "https://shop.example/hook"))
        XCTAssertEqual(world.claimed, [], "an existing wallet is reused, none is reserved")
        XCTAssertEqual(world.sent.count, 1)
        let tx = world.tx()
        XCTAssertEqual(tx.objectValue?.keys, ["$namespace", "$contract", "$entry", "$i", "$o", "$expire"])
        XCTAssertEqual(tx["$contract"].stringValue, INVOICES + "@1")
        XCTAssertEqual(tx["$entry"].stringValue, "create")
        let owner = tx["$i"]["owner"]
        XCTAssertEqual(owner["$stream"].stringValue, invID)
        XCTAssertEqual(owner["invoice"].objectValue?.keys, ["network", "token", "amount", "expires"])
        XCTAssertEqual(owner["invoice"]["network"].stringValue, "TRX-NILE")
        XCTAssertEqual(owner["invoice"]["token"].stringValue, "#native")
        XCTAssertEqual(owner["invoice"]["amount"].stringValue, "25500000")
        let expires = try XCTUnwrap(owner["invoice"]["expires"].intValue)
        XCTAssertTrue(before + 29 * 86_400_000 < expires && expires <= before + 30 * 86_400_000)
        XCTAssertEqual(tx["$o"], ["wallet": ["$stream": .string(W1)]])
        XCTAssertEqual(world.sent[0]["$sigs"].objectValue?.keys, [invID], "$sigs is keyed by the stream id")
        let signature = try XCTUnwrap(world.sent[0]["$sigs"][invID].stringValue)
        XCTAssertTrue(Signing.verifyPayload(try tx.canonicalString, signature: signature, publicKey: client.publicKey))

        // The display copy: only what the ledger does not hold.
        XCTAssertEqual(world.api.count, 1)
        XCTAssertEqual(
            try world.api[0].canonicalString,
            #"{"owner":"\#(invID)","ledgerInvoiceId":"\#(Invoices.id(ofUmid: world.umid(1)))","name":"Order 1042","description":"Two coffees","reference":"order-1042","callbackUrl":"https://shop.example/hook"}"#
        )
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(inv.url, "https://scanner.varnir.site/pay/abc")
        XCTAssertEqual(inv.path, "/pay/abc")
        XCTAssertEqual(inv.address, "addr-a1")
        XCTAssertEqual(inv.chain, "niles")
        XCTAssertEqual(inv.token, "#native")
        XCTAssertEqual(inv.amount, "25.5")
        XCTAssertEqual(inv.rawAmount, "25500000")
        XCTAssertFalse(inv.amountAdjusted)
        XCTAssertEqual(inv.walletId, W1)
        XCTAssertEqual(inv.umid, world.umid(1))
        XCTAssertTrue(inv.registered)
        XCTAssertEqual(inv.wallets?.map(\.id), [W1])
        XCTAssertEqual(inv.expiresAt, expires)
    }

    // MARK: - The token registry (read from the ledger nodes)

    func testATokenIsFoundBySymbolAndScaledAtItsDecimals() async throws {
        reuse(W1)
        world.registry([usdt(), ("SEP", "1c7d", ["symbol": "USDT", "decimals": 6, "enabled": true])])
        let inv = try await create(amount: "2.5", currency: "usdt")
        XCTAssertEqual(world.tx()["$i"]["owner"]["invoice"]["token"].stringValue, USDT)
        XCTAssertEqual(world.tx()["$i"]["owner"]["invoice"]["amount"].stringValue, "2500000")
        XCTAssertEqual(inv.token, USDT)
    }

    func testAnUnknownSymbolIsRefusedBeforeAnythingIsSigned() async throws {
        world.registry([])
        let e = await assertThrowsVarnir(try await create(currency: "USDT"))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testASymbolMatchingSeveralTokensIsAmbiguousEvenWhenOneHasNoDecimals() async throws {
        world.registry([usdt(), ("TRX-NILE", "T" + String(repeating: "a", count: 33), ["symbol": "USDT", "enabled": true])])
        let e = await assertThrowsVarnir(try await create(currency: "USDT"))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("ambiguous") == true)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testATokenWithoutValidDecimalsIsRefused() async throws {
        for decimals: JSONValue in [.null, 37, -1, true, "6", 6.5] {
            world.registry([usdt([("decimals", decimals)])])
            let e = await assertThrowsVarnir(try await create(currency: USDT))
            XCTAssertEqual(e?.code, .validation, "\(decimals)")
            XCTAssertTrue(e?.message.contains("decimals") == true, "\(decimals)")
        }
        XCTAssertTrue(world.sent.isEmpty)
    }

    /// The testnet registry stream as the nodes served it on 2026-11-27, trimmed.
    func liveRegistry() -> JSONObject {
        func meta(_ symbol: String, _ decimals: Int64) -> JSONValue {
            .object(
                JSONObject([
                    ("addedAt", "2026-09-29T06:18:27.161Z"), ("chargeable", true), ("decimals", .integer(decimals)),
                    ("enabled", true), ("symbol", .string(symbol)),
                ]))
        }
        return JSONObject([
            (
                "tokens",
                .object(
                    JSONObject([
                        ("POLYGON-AMOY", .object(JSONObject([(AMOY_USDC, meta("USDC", 6))]))),
                        ("TBNB", .object(JSONObject([(TBNB_USDT, meta("USDT", 18))]))),
                        ("TRX-NILE", .object(JSONObject([(USDT, meta("USDT", 6))]))),
                    ]))
            )
        ])
    }

    func testTheLiveRegistryShapeResolvesATronTokenBySymbolHexAndBase58() async throws {
        world.streams[REGISTRY] = liveRegistry()
        let niles = Networks.chainConfig("niles")!
        for currency in ["USDT", USDT, "0x" + USDT.uppercased(), "41" + USDT, "TQ7bomqSmsETUNA38cy6knZUAbLfHQUWsL"] {
            let (token, decimals, _) = try await client.invoiceAsset(niles, currency)
            XCTAssertEqual(token, USDT, currency)
            XCTAssertEqual(decimals, 6, currency)
        }
        let (token, decimals, _) = try await client.invoiceAsset(Networks.chainConfig("tbnb")!, "USDT")
        XCTAssertEqual(token, TBNB_USDT)
        XCTAssertEqual(decimals, 18)
    }

    func testAnEvmAddressStarting41IsNotStripped() async throws {
        world.streams[REGISTRY] = liveRegistry()
        for currency in ["0x" + AMOY_USDC, AMOY_USDC] {
            let (token, decimals, _) = try await client.invoiceAsset(Networks.chainConfig("polygon-amoy")!, currency)
            XCTAssertEqual(token, AMOY_USDC)
            XCTAssertEqual(decimals, 6)
        }
    }

    func testABadOrMisplacedTronAddressIsRefusedBeforeTheRegistryIsRead() async throws {
        world.streams[REGISTRY] = liveRegistry()
        world.unreadable.insert(REGISTRY)
        let cases = [
            ("niles", "TQ7bomqSmsETUNA38cy6knZUAbLfHQUWsM", "not a valid Tron address"),
            ("niles", "ToTCnt8jV3hLHoJ8A3JREuqFo6bbvvn4sF", "not a valid Tron address"),
            ("tbnb", "TH94ppRvVP2PobHDUrxB3xiLMMptKCbCd8", "a Tron address is not a token on tbnb"),
        ]
        for (chain, currency, why) in cases {
            let e = await assertThrowsVarnir(try await client.invoiceAsset(Networks.chainConfig(chain)!, currency))
            XCTAssertEqual(e?.code, .validation, currency)
            XCTAssertTrue(e?.message.contains(why) == true, "\(e?.message ?? "")")
        }
        XCTAssertTrue(world.reads.isEmpty, "the registry is not read")
    }

    func testADisabledTokenIsRefusedBySymbolAndAddress() async throws {
        world.registry([usdt([("enabled", false)])])
        for currency in ["USDT", USDT] {
            let e = await assertThrowsVarnir(try await create(currency: currency))
            XCTAssertEqual(e?.code, .validation)
            XCTAssertTrue(e?.message.contains("disabled") == true)
        }
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testADisabledTwinDoesNotMakeASymbolAmbiguous() async throws {
        reuse(W1)
        world.registry([
            usdt(), ("TRX-NILE", "T" + String(repeating: "a", count: 33), ["symbol": "USDT", "decimals": 18, "enabled": false]),
        ])
        let inv = try await create(currency: "USDT")
        XCTAssertEqual(inv.token, USDT)
    }

    func testAnUnreadableRegistryIsARetryableNodeUnreachableAndSignsNothing() async throws {
        world.registry([usdt()])
        world.unreadable.insert(REGISTRY)
        let e = await assertThrowsVarnir(try await create(currency: USDT))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertEqual(e?.retryable, true)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testARegistryDocumentWithoutTokensIsNodeUnreachableAndSignsNothing() async throws {
        world.streams[REGISTRY] = JSONObject()
        let e = await assertThrowsVarnir(try await create(currency: USDT))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testARegistryTheNodesAgreeIsAbsentIsValidationAndSignsNothing() async throws {
        let e = await assertThrowsVarnir(try await create(currency: USDT))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertEqual(e?.retryable, false)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testARegistryEntryWithoutEnabledReadsAsEnabled() async throws {
        reuse(W1)
        world.registry([("TRX-NILE", USDT, ["symbol": "USDT", "decimals": 6])])
        let inv = try await create(currency: "USDT")
        XCTAssertEqual(inv.token, USDT)
    }

    func testALyingGatewayCannotChangeTheDecimalsOrTheTokenAddress() async throws {
        reuse(W1)
        world.registry([usdt()])
        let lie: JSONValue = ["symbol": "USDT", "decimals": 18, "enabled": true]
        let lying = JSONObject([(USDT, lie), (String(repeating: "ff", count: 20), lie)])
        world.gatewayRegistry = ["tokens": ["TRX-NILE": .object(lying)]]
        client = try world.client { $0.nodeReadGatewayFallback = true }
        for currency in ["USDT", USDT] {
            let inv = try await create(currency: currency)
            XCTAssertEqual(world.tx()["$i"]["owner"]["invoice"]["token"].stringValue, USDT)
            XCTAssertEqual(world.tx()["$i"]["owner"]["invoice"]["amount"].stringValue, "1000000")
            XCTAssertEqual(inv.rawAmount, "1000000")
            world.set(W1, "openInvoices", .object(JSONObject()))
        }
        XCTAssertEqual(world.gatewayStreamReads, 0)
    }

    // MARK: - Wallets

    func testAnExplicitWalletIsReadFromTheLedgerAndMustBeTheAccounts() async throws {
        world.streams[W2] = walletDoc(W2, [("owner", .string(String(repeating: "f", count: 64)))])
        let e = await assertThrowsVarnir(try await create(walletId: W2))
        XCTAssertEqual(e?.code, .notOwner)
        XCTAssertTrue(world.sent.isEmpty)

        world.streams[W2] = walletDoc(W2)
        let inv = try await create(walletId: W2)
        XCTAssertEqual(inv.chain, "niles")
        XCTAssertEqual(world.tx()["$o"]["wallet"]["$stream"].stringValue, W2)
    }

    func testAnExplicitWalletOnAnotherChainThanAskedIsRefused() async throws {
        world.streams[W2] = walletDoc(W2)
        let e = await assertThrowsVarnir(
            try await client.createInvoice(NewLedgerInvoice(name: "x", amount: "1", chain: "sep", walletId: W2)))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testWithNoWalletOneIsClaimedOnceAndThenReused() async throws {
        _ = try await create()
        XCTAssertEqual(world.claimed, ["niles"])
        XCTAssertEqual(world.tx()["$o"]["wallet"]["$stream"].stringValue, W3)
        _ = try await create(amount: "2")
        XCTAssertEqual(world.claimed, ["niles"], "the claimed wallet is reused")
        XCTAssertEqual(world.sentWallets, [W3, W3])
    }

    func testNewWalletAlwaysClaims() async throws {
        reuse(W1)
        _ = try await create(newWallet: true)
        XCTAssertEqual(world.claimed, ["niles"])
        XCTAssertEqual(world.sentWallets, [W3])
    }

    func testWalletStateIsReadOneWalletAtATime() async throws {
        reuse(W1, W2, W3)
        _ = try await create()
        XCTAssertFalse(world.reads.contains(W2))
        XCTAssertFalse(world.reads.contains(W3))
    }

    func testAPresentFieldCountsEvenWhenNullAsTheContractReadsIt() async throws {
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W1] = walletDoc(W1, [("retired", .null)])
        world.streams[W2] = walletDoc(W2, [("depositFeeRule", .null)])  // null is allowed here, as in the contract
        _ = try await create()
        XCTAssertEqual(world.sentWallets, [W2])
    }

    func testAWalletThatCannotTakeInvoicesIsSkippedWithoutARequest() async throws {
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W1] = walletDoc(W1, [("retired", true)])
        world.streams[W2] = walletDoc(W2, [("depositFeeRule", ["tenantId": "t"])])
        _ = try await create()
        XCTAssertEqual(world.sentWallets, [W3])
    }

    func testOtherUnusableWalletsAreSkipped() async throws {
        let extras: [(String, JSONValue)] = [
            ("role", "gas"), ("type", "utxo"), ("utxoBook", [:]), ("signed", 1), ("mpcProtocol", "mpc2"),
            ("mpcFrozen", true), ("replacedBy", "w"),
        ]
        for extra in extras {
            world = InvoiceWorld()
            client = try world.client()
            world.wallets = [listed(W1), listed(W2)]
            world.streams[W1] = walletDoc(W1, [extra])
            world.streams[W2] = walletDoc(W2)
            _ = try await create()
            XCTAssertEqual(world.sentWallets, [W2], extra.0)
        }
    }

    func testAnAdvancedWalletWithASignedProofIsUsable() {
        let state: JSONValue = .object(walletDoc(W1, [("mpcProtocol", "mpc2"), ("diffConfirmed", ["sig": "s"])]))
        XCTAssertNil(VarnirClient.invoiceWalletProblem(state))
    }

    func testALedgerLifecycleRefusalOnTheReusePathTriesTheNextWallet() async throws {
        reuse(W1, W2)
        world.refusals = [
            "Invoices - the wallet cannot take an invoice: the Advanced wallet has no canary signature or signed DiffConsensus proof yet"
        ]
        let inv = try await create()
        XCTAssertEqual(inv.walletId, W2)
        XCTAssertEqual(world.sent.count, 2)
    }

    func testAFullWalletMovesToTheNextThenClaimsOne() async throws {
        reuse(W1, W2)
        let full = "Invoices - INVOICE_WALLET_FULL: this wallet already has 20 open invoices; use another wallet, or cancel one"
        world.refusals = [full, full]
        let inv = try await create()
        XCTAssertEqual(world.sentWallets, [W1, W2, W3])
        XCTAssertEqual(world.claimed, ["niles"])
        XCTAssertEqual(inv.walletId, W3)
    }

    func testAFullExplicitWalletIsAnErrorNotANewWallet() async throws {
        world.streams[W1] = walletDoc(W1)
        world.refusals = ["Invoices - INVOICE_WALLET_FULL: x"]
        let e = await assertThrowsVarnir(try await create(walletId: W1))
        XCTAssertTrue(e?.message.contains("INVOICE_WALLET_FULL") == true)
        XCTAssertEqual(world.claimed, [])
    }

    func testAListedWalletWhoseAddressDiffersFromTheLedgersIsSkipped() async throws {
        world.wallets = [listed(W1, address: "GATEWAY-LIE"), listed(W2)]
        world.streams[W1] = walletDoc(W1, [("address", "LEDGER-ADDR")])
        world.streams[W2] = walletDoc(W2)
        let inv = try await create()
        XCTAssertEqual(inv.walletId, W2)
        XCTAssertEqual(inv.address, "addr-b2")
        XCTAssertEqual(inv.wallets?.first?.address, "addr-b2")
        XCTAssertEqual(world.sentWallets, [W2])
    }

    func testTheReturnedAddressIsTheLedgers() async throws {
        world.wallets = [listed(W1, address: "LEDGER-ADDR")]
        world.streams[W1] = walletDoc(W1, [("address", "LEDGER-ADDR")])
        let inv = try await create()
        XCTAssertEqual(inv.address, "LEDGER-ADDR")
        XCTAssertEqual(inv.wallets?.first?.address, "LEDGER-ADDR")
    }

    func testAListedWalletTheNodesAgreeDoesNotExistIsUnusableNotAnOutage() async throws {
        world.wallets = [listed(W1)]
        let inv = try await create()
        XCTAssertEqual(inv.walletId, W3)
        XCTAssertEqual(world.claimed, ["niles"])
    }

    func testAListedWalletTheLedgerDoesNotBindIsNeverSignedFor() async throws {
        let changes: [(String, JSONValue)] = [
            ("owner", .string(String(repeating: "f", count: 64))), ("network", "sep"), ("address", .null), ("address", ""),
        ]
        for change in changes {
            world = InvoiceWorld()
            client = try world.client()
            world.wallets = [listed(W1), listed(W2)]
            world.streams[W1] = walletDoc(W1, [change])
            world.streams[W2] = walletDoc(W2)
            let inv = try await create()
            XCTAssertEqual(inv.walletId, W2, change.0)
            XCTAssertEqual(world.sentWallets, [W2], change.0)
        }
    }

    func testAnUnreadableListedWalletIsNeverSignedForNorReplacedByAClaim() async throws {
        world.wallets = [listed(W1)]
        world.unreadable.insert(W1)
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertEqual(world.claimed, [])
    }

    func testAnUnreadableListedWalletNeverTriggersAClaim() async throws {
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W1] = walletDoc(W1, [("retired", true)])
        world.streams[W2] = walletDoc(W2)
        world.unreadable.insert(W2)
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertEqual(world.claimed, [])
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAClaimHappensOnlyWhenEveryListedWalletWasReadAndFoundUnusable() async throws {
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W1] = walletDoc(W1, [("retired", true)])
        world.streams[W2] = walletDoc(W2, [("mpcFrozen", true)])
        let inv = try await create()
        XCTAssertEqual(world.claimed, ["niles"])
        XCTAssertEqual(inv.walletId, W3)
    }

    func testAClaimAnswerNamingAnotherAddressThanTheLedgerIsRefused() async throws {
        world.claimAnswerAddress = { _ in "GATEWAY-LIE" }
        world.assignedDoc = { walletDoc($0, [("address", "LEDGER-NEW")]) }
        let e = await assertThrowsVarnir(try await create())
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertEqual(e?.walletId, W3)
    }

    func testTheClaimedWalletsAddressIsTheLedgersWhenTheyAgree() async throws {
        world.claimAnswerAddress = { _ in "LEDGER-NEW" }
        world.assignedDoc = { walletDoc($0, [("address", "LEDGER-NEW")]) }
        let inv = try await create()
        XCTAssertEqual(inv.address, "LEDGER-NEW")
    }

    func testAClaimedWalletTheLedgerDoesNotShowAsOursIsRefusedAndNamed() async throws {
        world.assignedDoc = { walletDoc($0, [("owner", .string(String(repeating: "f", count: 64)))]) }
        let e = await assertThrowsVarnir(try await create())
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertEqual(e?.walletId, W3)
    }

    func testAClaimedWalletANodeHasNotAppliedYetIsReadAgain() async throws {
        world.lagOwner[W3] = 3  // three reads show no owner (within the backoff)
        let inv = try await create(newWallet: true)
        XCTAssertEqual(inv.walletId, W3)
        XCTAssertEqual(world.claimed, ["niles"])
        XCTAssertEqual(world.sent.count, 1)
    }

    func testAClaimedWalletThatStaysInvisibleIsNotRetryableAndNamesTheWallet() async throws {
        world.lagOwner[W3] = 99
        let e = await assertThrowsVarnir(try await create(newWallet: true))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertEqual(e?.retryable, false)
        XCTAssertEqual(e?.walletId, W3)
        XCTAssertTrue(world.sent.isEmpty)
        world.lagOwner = [:]
        let inv = try await create(walletId: W3)
        XCTAssertEqual(inv.walletId, W3)
        XCTAssertEqual(world.claimed, ["niles"])
    }

    func testTheWalletIdPathRefusesAnEmptyAddress() async throws {
        world.streams[W2] = walletDoc(W2, [("address", "")])
        let e = await assertThrowsVarnir(try await create(walletId: W2))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testWithoutATokenAnUnreadableNamedWalletIsARetryableReadError() async throws {
        world.streams[W1] = walletDoc(W1)
        world.unreadable.insert(W1)
        let e = await assertThrowsVarnir(try await create(walletId: W1))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertEqual(e?.retryable, true)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAnAgreedAbsenceOfTheNamedWalletIsNotFound() async throws {
        let e = await assertThrowsVarnir(try await create(walletId: W2))
        XCTAssertEqual(e?.code, .notFound)
    }

    // MARK: - The same amount twice

    func testATakenAmountMovesToTheNextFreeOneAndSaysSo() async throws {
        world.wallets = [listed(W1)]
        world.open(W1, ["1000000", "1000001"])
        let inv = try await create(mode: .nextFree)
        XCTAssertEqual(world.sentAmounts, ["1000002"])
        XCTAssertEqual(inv.amount, "1.000002")
        XCTAssertEqual(inv.rawAmount, "1000002")
        XCTAssertTrue(inv.amountAdjusted)
    }

    func testATakenAmountIsDeclinedByDefaultWithTheFreeAmountAndSignsNothing() async throws {
        world.wallets = [listed(W1)]
        world.open(W1, ["1000000"])
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.nextFreeAmount, "1000001")
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAnExpiredEntryDoesNotClash() async throws {
        world.wallets = [listed(W1)]
        world.open(W1, ["1000000"], expires: nowMs() - 1)
        let inv = try await create()
        XCTAssertEqual(inv.rawAmount, "1000000")
        XCTAssertFalse(inv.amountAdjusted)
    }

    /// The wallet read before signing was stale: by the refusal the amounts
    /// are open, and ONE node's refusal names `named` (true or not).
    func nodeSaysTaken(_ wid: String, named: String, taken: [String] = ["1000000"]) {
        var once = false
        world.beforeSubmit = { [weak world] _ in
            guard let world, !once else { return }
            once = true
            for a in taken { world.foreignOpen(wid, a) }
            world.refusals = [
                "Invoices - INVOICE_AMOUNT_TAKEN \(named): an open invoice on this wallet already asks for 1000000"
            ]
        }
    }

    func testAClashTheLedgerNamesIsFollowedByLocalRecompute() async throws {
        reuse(W1)
        nodeSaysTaken(W1, named: "1000001")
        let inv = try await create(mode: .nextFree)
        XCTAssertEqual(world.sentAmounts, ["1000000", "1000001"])
        XCTAssertTrue(inv.amountAdjusted)
        XCTAssertEqual(inv.rawAmount, "1000001")
    }

    func testANodeNamingAnInflatedAmountIsNotFollowed() async throws {
        reuse(W1)
        nodeSaysTaken(W1, named: "1001000")
        let inv = try await create(mode: .nextFree)
        XCTAssertEqual(inv.rawAmount, "1000001", "the locally computed amount, not the node's figure")
        XCTAssertEqual(world.sentAmounts, ["1000000", "1000001"])
    }

    func testANodeNamingAWildlyInflatedAmountInRefuseModeGetsTheLocalOneBack() async throws {
        reuse(W1)
        nodeSaysTaken(W1, named: "2000000")
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.nextFreeAmount, "1000001", "computed locally, not parsed from the node's message")
        XCTAssertFalse(e?.message.contains("2000000") == true)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testANodeNamingALowerAmountIsNotFollowed() async throws {
        reuse(W1)
        nodeSaysTaken(W1, named: "500", taken: ["1000000", "1000001"])
        let inv = try await create(mode: .nextFree)
        XCTAssertEqual(inv.rawAmount, "1000002")
        XCTAssertEqual(world.sent.count, 2)
    }

    func testARunBeyondTheBoundFollowsNothing() async throws {
        reuse(W1)
        nodeSaysTaken(W1, named: "1000001", taken: (0..<52).map { String(1_000_000 + $0) })
        let e = await assertThrowsVarnir(try await create(mode: .nextFree))
        XCTAssertEqual(e?.code, .contractRejected)
        XCTAssertNil(e?.nextFreeAmount)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testTheNextFreeBoundIsFiftyAboveTheAskedAmount() async throws {
        let terms = VarnirClient.InvoiceTerms(
            contract: INVOICES, cfg: Networks.chainConfig("niles")!, tokenKey: "#native", decimals: 6, askedRaw: "1000000",
            expires: nowMs() + 3_600_000, mode: .nextFree, fixedExpireAt: nil, name: "x", description: nil, reference: nil,
            callbackURL: nil)
        for (taken, ok) in [(50, true), (51, false)] {
            world.open(W1, (0..<taken).map { String(1_000_000 + $0) })
            if ok {
                let free = try await client.localNextFree(W1, terms, current: "1000000", cause: VarnirError.validation("x"))
                XCTAssertEqual(free, "1000050")
            } else {
                let e = await assertThrowsVarnir(
                    try await client.localNextFree(W1, terms, current: "1000000", cause: VarnirError.validation("x")))
                XCTAssertNil(e?.nextFreeAmount)
            }
        }
    }

    func testTheRefusalKindIsAnchoredAStrayMentionIsNoClash() async throws {
        reuse(W1)
        world.refusals = ["something mentioning INVOICE_AMOUNT_TAKEN 7 in passing"]
        let e = await assertThrowsVarnir(try await create(mode: .nextFree))
        XCTAssertNil(e?.nextFreeAmount)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testANodeSayingTakenWhileTheAgreedReadSaysFreeIsNotFollowed() async throws {
        reuse(W1)
        world.refusals = ["Invoices - INVOICE_AMOUNT_TAKEN 1000001: x"]
        let e = await assertThrowsVarnir(try await create(mode: .nextFree))
        XCTAssertNil(e?.nextFreeAmount)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testTheAmountLimitIs30Digits() async throws {
        reuse(W1)
        _ = try await create(amount: String(repeating: "9", count: 24))  // 30 digits raw
        let e = await assertThrowsVarnir(try await create(amount: "1" + String(repeating: "0", count: 24)))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testANextFreeAmountPast30DigitsIsRefusedLocallyBeforeSigning() async throws {
        world.wallets = [listed(W1)]
        world.open(W1, [String(repeating: "9", count: 30)])
        for mode in [AmountTakenMode.refuse, .nextFree] {
            let e = await assertThrowsVarnir(try await create(amount: String(repeating: "9", count: 24) + ".999999", mode: mode))
            XCTAssertEqual(e?.code, .validation)
            XCTAssertNil(e?.nextFreeAmount)
            XCTAssertTrue(e?.message.contains("Nothing was signed") == true)
        }
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testWithoutAFixedExpiryASameAmountCallIsAClashNotAMatch() async throws {
        _ = retryEnv()
        _ = try await create()
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.nextFreeAmount, "1000001")
        XCTAssertEqual(world.sent.count, 1)
    }

    func testTwoUnrelatedCallsWithTheSameExpiryNeverShareAnInvoice() async throws {
        _ = retryEnv()
        let at = nowMs() + 3_600_000
        let alice = try await create(expiresAt: at, name: "alice")
        let e = await assertThrowsVarnir(try await create(expiresAt: at, name: "bob"))
        XCTAssertEqual(e?.nextFreeAmount, "1000001")
        XCTAssertEqual(world.api.map { $0["name"].stringValue ?? "" }, ["alice"])
        let bob = try await create(expiresAt: at, mode: .nextFree, name: "bob")
        XCTAssertNotEqual(bob.id, alice.id)
        XCTAssertEqual(bob.rawAmount, "1000001")
    }

    // MARK: - Other refusals

    func testATenancyMemberRefusedByTheLedgerIsNeverSentToAGateway() async throws {
        reuse(W1)
        world.refusals = [
            "Invoices - this identity belongs to a tenancy: its invoices belong to that tenancy and carry its fees, so create them through the tenancy's gateway."
        ]
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .contractRejected)
        XCTAssertTrue(e?.message.hasPrefix("The ledger counts this identity as a tenancy member") == true)
        XCTAssertFalse(e?.message.contains("prepare-invoice") == true)
        XCTAssertNil(e?.nextFreeAmount)
        XCTAssertTrue(world.api.isEmpty)
    }

    func testARefusalForWantOfALiveTenancyKeySaysMemberSignedInvoicesAreNotAllowed() async throws {
        reuse(W1)
        world.refusals = ["Invoices - a tenancy invoice needs a live tenancy key's signature on the shard ($i.tenant): create it through the tenancy's gateway, or, if the tenancy allows member-signed invoices, name the shard in $o.tenant"]
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .contractRejected)
        XCTAssertTrue(e?.message.hasPrefix("This identity belongs to a tenancy that does not allow member-signed invoices") == true)
    }

    func testANonOwnerKeyIsNotOwner() async throws {
        reuse(W1)
        world.refusals = ["Invoices - only the identity's own owner key may create an invoice"]
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .notOwner)
    }

    func testNoInvoicesContractConfiguredPointsAtTheScannerFallback() async throws {
        client = try world.client { $0.invoicesContract = nil }
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("createScannerInvoice") == true)
        let c = await assertThrowsVarnir(try await client.cancelInvoice(String(repeating: "d4", count: 32)))
        XCTAssertEqual(c?.code, .validation)
        XCTAssertTrue(world.reads.isEmpty)
    }

    func testBadInputIsRefusedBeforeAnyRequest() async throws {
        let bad: [NewLedgerInvoice] = [
            NewLedgerInvoice(name: "", amount: "1", chain: "niles"),
            NewLedgerInvoice(name: "x", amount: "1"),
            NewLedgerInvoice(name: "x", amount: "0", chain: "niles"),
            NewLedgerInvoice(name: "x", amount: "1.0000001", chain: "niles"),
            NewLedgerInvoice(name: "x", amount: "1", chain: "niles", expiresIn: -5),
            NewLedgerInvoice(name: "x", amount: "1", chain: "niles", expiresIn: 91 * 86400),
            NewLedgerInvoice(name: "x", amount: "1", chain: "niles", expiresAt: 1, expiresIn: 5),
            NewLedgerInvoice(name: "x", amount: "1", chain: "nowhere"),
            NewLedgerInvoice(name: "x", amount: "1", walletId: "W1"),
            NewLedgerInvoice(name: "x", amount: "1", walletId: W1, newWallet: true),
        ]
        for request in bad {
            let e = await assertThrowsVarnir(try await client.createInvoice(request))
            XCTAssertEqual(e?.code, .validation, "\(request)")
        }
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertTrue(world.api.isEmpty)
        XCTAssertTrue(world.claimed.isEmpty)
    }

    func testExpiresInSetsTheInvoicesExpiry() async throws {
        reuse(W1)
        let now = nowMs()
        let inv = try await create(expiresIn: 3600)
        XCTAssertLessThan(abs(inv.expiresAt! - (now + 3_600_000)), 5_000)
        XCTAssertEqual(world.tx()["$i"]["owner"]["invoice"]["expires"].intValue, inv.expiresAt)
    }

    func testWithoutATokenAPastExpiryIsStillAValidation() async throws {
        _ = retryEnv()
        let e = await assertThrowsVarnir(try await create(expiresAt: nowMs() - 1000))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testACommittedCreateWithNoUmidIsAnUnknownOutcome() async throws {
        reuse(W1)
        world.noUmid = true
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(world.api.isEmpty)
    }

    // MARK: - The display copy

    func testARefusedRegistrationStillReturnsTheInvoiceThatExists() async throws {
        reuse(W1)
        world.apiRefusals = ["This reference id is already in use by another invoice."]
        let inv = try await create(reference: "dup")
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertFalse(inv.registered)
        XCTAssertTrue(inv.registrationError?.contains("already in use") == true)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        // Fix the reference and register again: the ledger invoice is not created twice.
        let shown = try await client.registerInvoice(inv.id, name: "x", reference: "other")
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(world.api.last?["ledgerInvoiceId"].stringValue, inv.id)
        XCTAssertEqual(shown["url"].stringValue, "/pay/x")
    }

    func testRegistrationWaitsForTheScannerToSeeTheInvoice() async throws {
        reuse(W1)
        world.apiRefusals = [
            "No such invoice on the ledger. If you have just created it, it may not have reached every node yet; try again.",
            "The ledger could not be read just now; try again.",
            "The invoice's wallet is not one of this identity's wallets here.",
            "The transaction that created that stream is not on the ledger.",
        ]
        let inv = try await create()
        XCTAssertTrue(inv.registered)
        XCTAssertEqual(world.api.count, 1)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testRegistrationGivesUpAfterTheBoundedRetry() async throws {
        reuse(W1)
        world.apiRefusals = Array(repeating: "No such invoice on the ledger.", count: 9)
        let inv = try await create()
        XCTAssertFalse(inv.registered)
        XCTAssertTrue(world.apiRefusals.isEmpty, "1 + 8 retries")
    }

    // MARK: - Cancel

    let INV = String(repeating: "d4", count: 32)

    func invoiceDoc(_ extra: [(String, JSONValue)] = []) -> JSONObject {
        var doc = JSONObject([("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(invID)), ("wallet", .string(W1))])
        for (key, value) in extra { doc[key] = value }
        return doc
    }

    func testCancelBuildsAndSignsTheLedgerCancel() async throws {
        world.streams[INV] = invoiceDoc()
        let result = try await client.cancelInvoice(INV)
        let tx = world.tx()
        XCTAssertEqual(tx.objectValue?.keys, ["$namespace", "$contract", "$entry", "$i", "$o", "$expire"])
        XCTAssertEqual(tx["$entry"].stringValue, "cancel")
        XCTAssertEqual(tx["$contract"].stringValue, INVOICES + "@1")
        XCTAssertEqual(tx["$i"], ["owner": ["$stream": .string(invID)]])
        XCTAssertEqual(tx["$o"], ["invoice": ["$stream": .string(INV)], "wallet": ["$stream": .string(W1)]])
        XCTAssertEqual(world.sent[0]["$sigs"].objectValue?.keys, [invID])
        XCTAssertEqual(result, InvoiceCancel(id: INV, umid: world.umid(1)))
        XCTAssertTrue(world.api.isEmpty)
    }

    func testCancelRefusesBeforeSigning() async throws {
        let cases: [(JSONObject?, ErrorCode)] = [
            (nil, .notFound), (JSONObject([("kind", "varnir.wallet")]), .notFound),
            (invoiceDoc([("creator", .string(String(repeating: "f", count: 64)))]), .notOwner),
            (invoiceDoc([("state", "paid")]), .alreadySettled), (invoiceDoc([("state", "cancelled")]), .alreadySettled),
        ]
        for (doc, code) in cases {
            world.streams[INV] = doc
            let e = await assertThrowsVarnir(try await client.cancelInvoice(INV))
            XCTAssertEqual(e?.code, code)
        }
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testCancelWantsA64HexId() async throws {
        let e = await assertThrowsVarnir(try await client.cancelInvoice("INV123"))
        XCTAssertEqual(e?.code, .validation)
    }

    func testCancelWithAFailedReadIsARetryableErrorNeverNotFound() async throws {
        world.streams[INV] = invoiceDoc()
        world.unreadable.insert(INV)
        let e = await assertThrowsVarnir(try await client.cancelInvoice(INV))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertEqual(e?.retryable, true)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testCancelAfterATransportFailureIsDoneOrUnknown() async throws {
        world.streams[INV] = invoiceDoc()
        world.refusals = ["Invoices - this invoice is cancelled, not open"]
        world.refusalsAfterTransportFailure = true
        let e = await assertThrowsVarnir(try await client.cancelInvoice(INV))
        XCTAssertEqual(e?.code, .outcomeUnknown)

        // The first node did commit the cancel: the fresh read says so.
        world.refusals = ["Invoices - this invoice is cancelled, not open"]
        world.beforeSubmit = { [weak world] _ in
            world?.streams[self.INV] = self.invoiceDoc([("state", "cancelled"), ("closedUmid", "umid-c")])
        }
        let done = try await client.cancelInvoice(INV)
        XCTAssertEqual(done, InvoiceCancel(id: INV, umid: "umid-c"))
    }

    func testACancelRefusedAfterATransportFailureOnAPaidInvoiceIsAlreadySettled() async throws {
        world.streams[INV] = invoiceDoc()
        world.beforeSubmit = { [weak world] _ in world?.streams[self.INV] = self.invoiceDoc([("state", "paid")]) }
        world.refusals = ["Invoices - this invoice is paid, not open"]
        world.refusalsAfterTransportFailure = true
        let e = await assertThrowsVarnir(try await client.cancelInvoice(INV))
        XCTAssertEqual(e?.code, .alreadySettled)
    }

    // MARK: - Retry safety

    func testARetryAfterALostReplyReturnsTheCommittedInvoice() async throws {
        for mode in [AmountTakenMode.refuse, .nextFree] {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            world.loseReply = 1
            let first = await assertThrowsVarnir(try await create(mode: mode, fixed: fixed))
            XCTAssertEqual(first?.code, .nodeUnreachable)
            XCTAssertEqual(first?.retryable, true)
            XCTAssertEqual(world.sent.count, 1)
            XCTAssertEqual(world.openIndex(W1).count, 1)

            let inv = try await create(mode: mode, fixed: fixed)
            XCTAssertEqual(world.sent.count, 1, "no second create was signed")
            XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
            XCTAssertEqual(inv.rawAmount, "1000000")
            XCTAssertFalse(inv.amountAdjusted)
            XCTAssertEqual(world.api.last?["ledgerInvoiceId"].stringValue, inv.id, "registered on the retry")
            XCTAssertEqual(world.tx()["$expire"].intValue, fixed, "the token is the transaction's $expire")
        }
    }

    func testADifferentInvoiceAtTheAmountIsNeverTakenForTheRetry() async throws {
        let fixed = retryEnv()
        _ = try await create(expiresIn: 3600)
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.nextFreeAmount, "1000001")
    }

    func testARefusalAfterATransportFailureIsAnUnknownOutcomeNotAResign() async throws {
        let messages = [
            "Invoices - INVOICE_AMOUNT_TAKEN 1000001: x", "Invoices - INVOICE_WALLET_FULL: x",
            "Invoices - the wallet cannot take an invoice: the wallet is retired",
        ]
        for message in messages {
            for mode in [AmountTakenMode.refuse, .nextFree] {
                world = InvoiceWorld()
                client = try world.client()
                reuse(W1, W2)
                world.refusals = [message]
                world.refusalsAfterTransportFailure = true
                let e = await assertThrowsVarnir(try await create(mode: mode))
                XCTAssertEqual(e?.code, .outcomeUnknown, message)
                XCTAssertNil(e?.nextFreeAmount)
                XCTAssertEqual(world.sent.count, 1, "nothing was signed again, no other wallet was tried")
            }
        }
    }

    func testARefusalAfterATransportFailureFindsOurOwnCommit() async throws {
        let fixed = retryEnv()
        world.submitOverride = { [weak world] tx in
            // What the first node did before its reply was lost:
            world!.commit(tx, "umid-9")
            return (world!.reject("Invoices - INVOICE_AMOUNT_TAKEN 1000001: x"), true)
        }
        let inv = try await create(mode: .nextFree, fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: "umid-9"))
        XCTAssertFalse(inv.amountAdjusted)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testAnyRefusalAfterATransportFailureIsUnknownWithoutOurCommit() async throws {
        for message in ["Transaction Exists", "Stream position stale", "Invoices - something else entirely"] {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            world.refusals = [message]
            world.refusalsAfterTransportFailure = true
            let e = await assertThrowsVarnir(try await create(fixed: fixed))
            XCTAssertEqual(e?.code, .outcomeUnknown, message)
            XCTAssertEqual(world.sent.count, 1)
        }
    }

    func testAnyRefusalAfterATransportFailureReturnsOurCommitWhenItIsThere() async throws {
        let fixed = retryEnv()
        world.commitThen = "Transaction Exists"
        world.commitThenAfter = true
        let inv = try await create(fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(world.sent.count, 1)
    }

    func testWithoutTheRetryTokenThereIsNoLookupOnlyUnknown() async throws {
        _ = retryEnv()
        world.commitThen = "Transaction Exists"
        world.commitThenAfter = true
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testACleanClashOnARetryIsCheckedAgainstAFreshRead() async throws {
        for mode in [AmountTakenMode.refuse, .nextFree] {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            world.commitThen = "Invoices - INVOICE_AMOUNT_TAKEN 1000001: x"
            let inv = try await create(mode: mode, fixed: fixed)
            XCTAssertEqual(world.sent.count, 1)
            XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
            XCTAssertFalse(inv.amountAdjusted)
        }
    }

    func testACleanClashOnARetryWithAnUnreadableWalletIsUnknown() async throws {
        let fixed = retryEnv()
        world.submitOverride = { [weak world] _ in
            world!.unreadable.insert(W1)
            return (world!.reject("Invoices - INVOICE_AMOUNT_TAKEN 1000001: x"), false)
        }
        let e = await assertThrowsVarnir(try await create(mode: .nextFree, fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
    }

    func testARetryThatCannotReadTheWalletSignsNothing() async throws {
        let fixed = retryEnv()
        world.unreadable.insert(W1)
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAListedWalletTheNodesAgreeDoesNotExistIsAnUnknownOutcomeOnARetry() async throws {
        let fixed = retryEnv()
        world.streams[W1] = nil
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W2] = walletDoc(W2)
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAPastTokenWithAShortExpiresInIsALookupMissNotValidation() async throws {
        let fixed = retryEnv()
        at(fixed + 5_000)
        var e = await assertThrowsVarnir(try await create(expiresIn: 100, fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        at(fixed + 25 * 60_000 + 60_000)
        e = await assertThrowsVarnir(try await create(expiresIn: 100, fixed: fixed))
        XCTAssertEqual(e?.code, .notFound)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testNoTokenAndEveryNodeFailingOnSubmitIsAnUnknownOutcomeNotABlindRetry() async throws {
        for mode in [AmountTakenMode.refuse, .nextFree] {
            world = InvoiceWorld()
            client = try world.client()
            _ = retryEnv()
            world.submitOverride = { _ in throw VarnirError.unreachable("none of the 4 nodes answered /") }
            let e = await assertThrowsVarnir(try await create(mode: mode))
            XCTAssertEqual(e?.code, .outcomeUnknown)
            XCTAssertEqual(e?.retryable, false)
            let message = e?.message ?? ""
            XCTAssertTrue(message.lowercased().contains("do not retry blindly"))
            XCTAssertTrue(message.contains("listInvoices") && message.contains("fixedExpireAt"))
            XCTAssertEqual(world.sent.count, 1)
        }
    }

    func testALostReplyWithoutATokenIsAnUnknownOutcomeToo() async throws {
        _ = retryEnv()
        world.loseReply = 1
        let e = await assertThrowsVarnir(try await create(mode: .nextFree))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testWithATokenAllNodesFailingStaysRetryable() async throws {
        let fixed = retryEnv()
        world.loseReply = 1
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertEqual(e?.retryable, true)
    }

    func testARetryIsRefusedTogetherWithNewWallet() async throws {
        let e = await assertThrowsVarnir(try await create(newWallet: true, fixed: nowMs() + 60_000))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertTrue(world.claimed.isEmpty)
    }

    func testARetryWhoseFirstWalletIsNowFullStillFindsItsInvoice() async throws {
        let fixed = retryEnv()
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W2] = walletDoc(W2)
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(fixed: fixed))
        let far = nowMs() + 3_600_000
        for n in 0..<19 { world.setOpen(W1, "niles:#native:\(n)", invoiceId: "i\(n)", expires: far) }
        world.refusals = ["Invoices - INVOICE_WALLET_FULL: x"]  // a create at W1 would now be refused clean
        let inv = try await create(fixed: fixed)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
    }

    func testARetryFindsTheInvoiceOnALaterWallet() async throws {
        let fixed = retryEnv()
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W2] = walletDoc(W2)
        world.refusals = ["Invoices - INVOICE_WALLET_FULL: x"]
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(world.sentWallets, [W1, W2])
        let inv = try await create(fixed: fixed)
        XCTAssertEqual(world.sent.count, 2)
        XCTAssertEqual(inv.walletId, W2)
    }

    func testARetryFindsOurInvoiceAtAnAdjustedAmount() async throws {
        let fixed = retryEnv()
        world.foreignOpen(W1, "1000000")
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(mode: .nextFree, fixed: fixed))
        XCTAssertEqual(world.sentAmounts, ["1000001"])
        let inv = try await create(mode: .nextFree, fixed: fixed)
        XCTAssertEqual(world.sent.count, 1, "no second invoice at 1000002")
        XCTAssertEqual(inv.rawAmount, "1000001")
        XCTAssertTrue(inv.amountAdjusted)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
    }

    func testAMatchingLookingInvoiceWithOtherTermsIsNotOurs() async throws {
        let changes: [(String, JSONValue)] = [
            ("creator", .string(String(repeating: "e", count: 64))), ("state", "paid"), ("state", "cancelled"),
            ("wallet", .string(W2)), ("expires", 5), ("kind", "varnir.wallet"), ("network", "SEP"), ("token", "ff"),
        ]
        for change in changes {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            _ = try await create(fixed: fixed)
            world.set(Invoices.id(ofUmid: world.umid(1)), change.0, change.1)
            let e = await assertThrowsVarnir(try await create(fixed: fixed))
            XCTAssertEqual(e?.nextFreeAmount, "1000001", change.0)
            XCTAssertEqual(world.sent.count, 1)
        }
    }

    func testANeighbourFreedBeforeTheRetryDoesNotHideOurInvoice() async throws {
        let fixed = retryEnv()
        world.foreignOpen(W1, "1000000")
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(mode: .nextFree, fixed: fixed))
        world.removeOpen(W1, Invoices.indexKey(network: "TRX-NILE", token: "#native", amount: "1000000"))
        let inv = try await create(mode: .nextFree, fixed: fixed)
        XCTAssertEqual(world.sent.count, 1, "no second invoice at 1000000")
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(inv.rawAmount, "1000001")
        XCTAssertTrue(inv.amountAdjusted)
    }

    func testOurInvoiceIsFoundWhateverAmountItWasSignedAt() async throws {
        let fixed = retryEnv()
        for a in ["1000000", "1000001", "1000002"] { world.foreignOpen(W1, a) }
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(mode: .nextFree, fixed: fixed))
        XCTAssertEqual(world.sentAmounts, ["1000003"])
        for a in ["1000000", "1000001", "1000002"] {
            world.removeOpen(W1, Invoices.indexKey(network: "TRX-NILE", token: "#native", amount: a))
        }
        let inv = try await create(mode: .nextFree, fixed: fixed)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(inv.rawAmount, "1000003")
    }

    func testARetryNeverClaimsAWalletAndTheFirstCallNamesTheOneItClaimed() async throws {
        world.listLag = true
        world.loseReply = 1
        let first = await assertThrowsVarnir(try await create())  // no token: may claim
        XCTAssertEqual(world.claimed, ["niles"])
        XCTAssertEqual(first?.walletId, W3)

        let retry = await assertThrowsVarnir(try await create(fixed: nowMs() + 120_000))
        XCTAssertEqual(retry?.code, .validation, "not retryable: an automated retry would loop")
        XCTAssertTrue(retry?.message.contains("walletId") == true)
        XCTAssertEqual(world.claimed, ["niles"], "a retry claims nothing")
        XCTAssertEqual(world.sent.count, 1)
    }

    func testARetryWithTheWalletIdReadsThatWalletEvenWhenTheIndexLags() async throws {
        world.listLag = true
        world.streams[W3] = walletDoc(W3)
        let fixed = nowMs() + 120_000
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(walletId: W3, fixed: fixed))
        let inv = try await create(walletId: W3, fixed: fixed)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
    }

    func testWithTheTokenAndEveryWalletFullNothingIsClaimed() async throws {
        let fixed = retryEnv()
        let far = nowMs() + 3_600_000
        for n in 0..<20 {
            world.setOpen(W1, "niles:#native:\(n)", invoiceId: "i\(n)", expires: far)
            world.streams["i\(n)"] = JSONObject([("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(String(repeating: "e", count: 64)))])
        }
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(world.claimed, [])
        XCTAssertEqual(e?.code, .validation)
    }

    func testAnExplicitExpiryAndTheRetryTokenAreRefusedTogether() async throws {
        _ = retryEnv()
        let now = nowMs()
        let e = await assertThrowsVarnir(try await create(expiresAt: now + 3_600_000, fixed: now + 60_000))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testARetryTokenTooFarAheadIsRefused() async throws {
        _ = retryEnv()
        let e = await assertThrowsVarnir(try await create(fixed: nowMs() + 31 * 60_000))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAMissJustAfterTheTokenIsUnknownAndNamesTheTimeToWait() async throws {
        let fixed = retryEnv()
        at(fixed + 5_000)
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertTrue(e?.message.contains(String(fixed + 25 * 60_000 + 60_000)) == true)
    }

    func testAMissIsDefiniteOnly25MinutesAndASkewMarginAfterTheToken() async throws {
        for (after, code) in [(Int64(25 * 60_000 + 59_999), ErrorCode.outcomeUnknown), (25 * 60_000 + 60_000, .notFound)] {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            at(fixed + after)
            let e = await assertThrowsVarnir(try await create(fixed: fixed))
            XCTAssertEqual(e?.code, code)
            XCTAssertTrue(world.sent.isEmpty)
        }
    }

    func testAMissNeverClaimsNothingWasCommittedForAnInvoiceThatIsNoLongerOpen() async throws {
        for after: Int64 in [10 * 60_000, 40 * 60_000] {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            world.loseReply = 1
            _ = await assertThrowsVarnir(try await create(expiresIn: 100, fixed: fixed))
            XCTAssertEqual(world.sent.count, 1)  // it WAS committed
            at(fixed + after)
            world.clock = { fixed + after }
            let e = await assertThrowsVarnir(try await create(expiresIn: 100, fixed: fixed))
            XCTAssertEqual(e?.code, after < 26 * 60_000 ? ErrorCode.outcomeUnknown : ErrorCode.notFound)
            XCTAssertEqual(world.sent.count, 1)
            let message = e?.message ?? ""
            XCTAssertTrue(message.contains("listInvoices"))
            XCTAssertFalse(message.lowercased().contains("nothing was committed"))
            XCTAssertFalse(message.lowercased().contains("is safe"))
            if after >= 26 * 60_000 {
                XCTAssertTrue(
                    message.hasPrefix(
                        "No OPEN invoice exists under this retry token. The invoice may never have been created, or it may have been created and since paid, cancelled or expired, which the open-invoice index cannot show. Check listInvoices (and your payments) before creating another with a new fixedExpireAt."
                    ))
            }
        }
    }

    func testATokenInThePastReturnsTheInvoiceALateCommitMade() async throws {
        let fixed = retryEnv()
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(fixed: fixed))
        at(fixed + 5_000)
        let inv = try await create(fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(world.sent.count, 1)
    }

    func testAPastTokenWithWalletIdAndAnUnreadableWalletIsUnknownNeverNotFound() async throws {
        let fixed = nowMs() + 120_000
        world.streams[W1] = walletDoc(W1)
        world.unreadable.insert(W1)
        at(fixed + 30 * 60_000)
        let e = await assertThrowsVarnir(try await create(walletId: W1, fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testTwoDifferentRequestsSharingATokenAreNotTakenForEachOther() async throws {
        let fixed = retryEnv()
        let alice = try await create(name: "alice", reference: "a", fixed: fixed)
        for mode in [AmountTakenMode.refuse, .nextFree] {
            let e = await assertThrowsVarnir(try await create(amount: "2", mode: mode, name: "bob", reference: "b", fixed: fixed))
            XCTAssertEqual(e?.code, .validation)
            XCTAssertTrue(e?.message.contains("unique per logical request") == true)
        }
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(world.api.map { $0["name"].stringValue ?? "" }, ["alice"], "alice's display copy is never overwritten")
        XCTAssertEqual(alice.id, world.api[0]["ledgerInvoiceId"].stringValue)
    }

    func testALowerAskedAmountIsAnotherRequestInRefuseModeToo() async throws {
        let fixed = retryEnv()
        _ = try await create(amount: "2", name: "alice", fixed: fixed)
        let e = await assertThrowsVarnir(try await create(name: "bob", fixed: fixed))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testATimeoutWithoutATokenDoesNotAdviseARetryThatCannotMatch() async throws {
        reuse(W1)
        world.refusals = ["Invoices - something"]
        world.refusalsAfterTransportFailure = true
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(e?.message.contains("listInvoices") == true)
        XCTAssertFalse(e?.message.contains("same fixedExpireAt") == true)
    }

    func testATimeoutWithATokenAdvisesTheSameToken() async throws {
        let fixed = retryEnv()
        world.refusals = ["Invoices - something"]
        world.refusalsAfterTransportFailure = true
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertTrue(e?.message.contains("same fixedExpireAt") == true)
    }

    func testAnUnreadableInvoiceStreamIsAnUnknownOutcomeNotNotOurs() async throws {
        let fixed = retryEnv()
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(mode: .nextFree, fixed: fixed))
        world.unreadable.insert(Invoices.id(ofUmid: world.umid(1)))
        let e = await assertThrowsVarnir(try await create(mode: .nextFree, fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testInRefuseModeATakenAmountThatIsOursIsReturnedNotRefused() async throws {
        let fixed = retryEnv()
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(fixed: fixed))
        let inv = try await create(mode: .refuse, fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(world.sent.count, 1)
    }

    func testARetryAfterOurInvoiceWasPaidIsAlreadySettledWithItsId() async throws {
        // The same token rebuilds the identical create: the ledger refuses it
        // as Transaction Exists, never a second invoice.
        let fixed = retryEnv()
        _ = try await create(fixed: fixed)
        let first = Invoices.id(ofUmid: world.umid(1))
        world.set(first, "state", "paid")
        world.removeOpen(W1, Invoices.indexKey(network: "TRX-NILE", token: "#native", amount: "1000000"))
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .alreadySettled)
        XCTAssertEqual(e?.invoiceId, first)
        XCTAssertTrue(e?.message.contains("new fixedExpireAt") == true)
        XCTAssertEqual(world.sent.count, 2, "the rebuilt create was sent and refused as Transaction Exists")
        XCTAssertEqual(world.committed.count, 1, "never a second invoice")
    }

    func testACancelledOrExpiredFirstInvoiceIsAlreadySettledToo() async throws {
        for state: JSONValue in ["cancelled", "expired"] {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            _ = try await create(fixed: fixed)
            world.set(Invoices.id(ofUmid: world.umid(1)), "state", state)
            world.removeOpen(W1, Invoices.indexKey(network: "TRX-NILE", token: "#native", amount: "1000000"))
            let e = await assertThrowsVarnir(try await create(fixed: fixed))
            XCTAssertEqual(e?.code, .alreadySettled, "\(state)")
            XCTAssertEqual(e?.invoiceId, Invoices.id(ofUmid: world.umid(1)))
        }
    }

    // MARK: - Transaction Exists (the identical create again)

    func testACleanTransactionExistsWithTheTokenReturnsTheOpenInvoiceItNames() async throws {
        let fixed = retryEnv()
        _ = try await create(fixed: fixed)
        // The wallet's index no longer shows it (a stale read), so only the umid finds it.
        world.set(W1, "openInvoices", .object(JSONObject()))
        world.api = []
        let inv = try await create(fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(inv.umid, world.umid(1))
        XCTAssertEqual(world.committed.count, 1)
        XCTAssertEqual(world.sent.count, 2)
        XCTAssertEqual(world.api.last?["ledgerInvoiceId"].stringValue, inv.id, "registered")
    }

    func testACleanTransactionExistsWithoutTheTokenIsUnknownNeverRejected() async throws {
        reuse(W1)
        world.refusals = ["Transaction Exists : abc"]
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(e?.message.contains("listInvoices") == true)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testACleanTransactionExistsWhoseInvoiceIsNotThereIsUnknown() async throws {
        let fixed = retryEnv()
        world.refusals = ["Transaction Exists : abc"]
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
    }

    func testATransactionExistsInvoiceThatIsNotOursIsUnknownNeverReturned() async throws {
        // The lookup's three checks: creator, wallet, and a usable state and amount.
        let changes: [(String, JSONValue)] = [
            ("creator", .string(String(repeating: "e", count: 64))), ("wallet", .string(W2)),
            ("kind", "varnir.wallet"), ("amount", "1e6"), ("state", "pending"),
        ]
        for change in changes {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            _ = try await create(fixed: fixed)
            world.set(Invoices.id(ofUmid: world.umid(1)), change.0, change.1)
            world.set(W1, "openInvoices", .object(JSONObject()))
            let e = await assertThrowsVarnir(try await create(fixed: fixed))
            XCTAssertEqual(e?.code, .outcomeUnknown, "\(change)")
            XCTAssertEqual(world.committed.count, 1)
        }
    }

    func testATransactionExistsAfterATransportFailureAlsoFindsTheInvoiceByItsUmid() async throws {
        let fixed = retryEnv()
        _ = try await create(fixed: fixed)
        world.set(W1, "openInvoices", .object(JSONObject()))
        world.refusals = ["Transaction Exists : \(world.umid(1))"]
        world.refusalsAfterTransportFailure = true
        let inv = try await create(fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
    }

    func testTheEntryUmidsAreTheTwoBuildRulesOfTheSentBytes() async throws {
        reuse(W1)
        _ = try await create()
        let sent = try world.sent[0].canonicalString
        let candidates = try Invoices.entryUmidCandidates(
            tx: try XCTUnwrap(world.sent[0]["$tx"].objectValue), envelope: sent)
        XCTAssertEqual(candidates[0], world.umid(1), "build 51103 or more: the $tx alone")
        XCTAssertEqual(candidates[1], Primitives.sha256Hex(sent), "below it: the whole entry as sent")
    }

    /// An open invoice of THIS identity with the same expiry but another request's amount.
    func otherRequestEntry(_ wid: String, _ amount: String, _ expires: Int64) -> String {
        let iid = String(repeating: "ab", count: 31) + "01"
        world.setOpen(wid, Invoices.indexKey(network: "TRX-NILE", token: "#native", amount: amount), invoiceId: iid, expires: expires)
        world.streams[iid] = JSONObject([
            ("kind", "varnir.invoice"), ("state", "open"), ("creator", .string(invID)), ("wallet", .string(wid)),
            ("network", "TRX-NILE"), ("token", "#native"), ("amount", .string(amount)), ("expires", .integer(expires)),
        ])
        return iid
    }

    func testAMismatchingEntryEarlierInTheScanDoesNotHideOurOwnInvoice() async throws {
        let fixed = retryEnv()
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(amount: "2", mode: .nextFree, fixed: fixed))
        _ = otherRequestEntry(W1, "1000000", derived(fixed))
        let inv = try await create(amount: "2", mode: .nextFree, fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(world.sent.count, 1)
    }

    func testAMismatchOnTheFirstWalletDoesNotHideOurInvoiceOnTheNext() async throws {
        let fixed = retryEnv()
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W2] = walletDoc(W2)
        world.refusals = ["Invoices - INVOICE_WALLET_FULL: x"]
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(amount: "2", fixed: fixed))
        _ = otherRequestEntry(W1, "1000000", derived(fixed))
        let inv = try await create(amount: "2", fixed: fixed)
        XCTAssertEqual(inv.walletId, W2)
        XCTAssertEqual(world.sent.count, 2)
    }

    func testTokenReuseIsReportedOnlyWhenNothingAcceptableWasFoundBeforeSigning() async throws {
        let fixed = retryEnv()
        _ = otherRequestEntry(W1, "1000000", derived(fixed))
        let e = await assertThrowsVarnir(try await create(amount: "2", mode: .refuse, fixed: fixed))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertTrue(e?.message.contains("Nothing was signed") == true)
    }

    func testAfterASubmitAMismatchingEntryIsNotOursAndTheOutcomeIsUnknown() async throws {
        let fixed = retryEnv()
        world.refusals = ["Invoices - something else entirely"]
        world.refusalsAfterTransportFailure = true
        world.beforeSubmit = { [unowned self] _ in _ = self.otherRequestEntry(W1, "3000000", self.derived(fixed)) }
        let e = await assertThrowsVarnir(try await create(amount: "2", fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertFalse(e?.message.contains("already used by another") == true)
        XCTAssertEqual(world.sent.count, 1)
    }

    func testAnUnreadableInvoiceAfterASubmitDoesNotSayNothingWasSigned() async throws {
        let fixed = retryEnv()
        world.refusals = ["Invoices - something else entirely"]
        world.refusalsAfterTransportFailure = true
        world.beforeSubmit = { [unowned self] _ in
            self.world.unreadable.insert(self.otherRequestEntry(W1, "3000000", self.derived(fixed)))
        }
        let e = await assertThrowsVarnir(try await create(amount: "2", fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertFalse(e?.message.contains("Nothing was signed.") == true)
        XCTAssertTrue(e?.message.contains("Do not create it again") == true)
    }

    func testTheNextFreeHitBoundaryIsAskedAndAbove() async throws {
        for (delta, accepted) in [(-1, false), (0, true), (1, true), (5, true)] {
            world = InvoiceWorld()
            client = try world.client()
            let fixed = retryEnv()
            let iid = otherRequestEntry(W1, String(2_000_000 + delta), derived(fixed))
            if accepted {
                let inv = try await create(amount: "2", mode: .nextFree, fixed: fixed)
                XCTAssertEqual(inv.id, iid)
                XCTAssertTrue(world.sent.isEmpty)
            } else {
                let e = await assertThrowsVarnir(try await create(amount: "2", mode: .nextFree, fixed: fixed))
                XCTAssertEqual(e?.code, .validation)
                XCTAssertTrue(world.sent.isEmpty)
            }
        }
    }

    func testARetryFoundInvoiceCarriesTheLedgersAddress() async throws {
        let fixed = retryEnv()
        world.wallets = [listed(W1, address: "LEDGER-ADDR")]
        world.streams[W1] = walletDoc(W1, [("address", "LEDGER-ADDR")])
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await create(fixed: fixed))
        let inv = try await create(fixed: fixed)
        XCTAssertEqual(inv.address, "LEDGER-ADDR")
        XCTAssertEqual(world.sent.count, 1)
    }

    // MARK: - next free amounts are only ever the SDK's own

    func testErrorsBuiltFromNodeTextNeverCarryANextFreeAmount() {
        let text = "Invoices - INVOICE_AMOUNT_TAKEN 1000001: an open invoice"
        XCTAssertNil(VarnirError.fromRejection(text).nextFreeAmount)
        XCTAssertNil(VarnirError.fromRejection(text, afterTransportFailure: true).nextFreeAmount)
    }

    func testTheUnknownOutcomeAndTenancyWrappersCarryNone() async throws {
        reuse(W1)
        world.refusals = ["Invoices - INVOICE_AMOUNT_TAKEN 1000001: x"]
        world.refusalsAfterTransportFailure = true
        let e = await assertThrowsVarnir(try await create(mode: .nextFree))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertTrue(e?.message.contains("1000001") == true)
        XCTAssertNil(e?.nextFreeAmount)

        world.refusals = ["Invoices - this identity belongs to a tenancy ... INVOICE_AMOUNT_TAKEN 7"]
        world.refusalsAfterTransportFailure = false
        let e2 = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e2?.code, .contractRejected)
        XCTAssertNil(e2?.nextFreeAmount)
    }

    // MARK: - Node reads: quorum, never the gateway

    func testTheReadsNeverUseTheGatewayFallbackAndTheTestnetContractKeepsTheSetting() async throws {
        client = try world.client { $0.nodeReadGatewayFallback = true }
        world.wallets = [listed(W1)]
        world.unreadable.insert(W1)
        _ = await assertThrowsVarnir(try await create())
        XCTAssertEqual(world.gatewayStreamReads, 0, "no gateway read on an invoice read")
        XCTAssertEqual(client.invoiceQuorum(), 1)
    }

    func testTheSingleNodeQuorumFollowsTheContractIdNeverTheNameOrTheHosts() throws {
        let nodes = ["http://k8s-node-0.svc:5260", "http://k8s-node-1.svc:5260"]
        XCTAssertEqual(try world.client { $0.ledgerNodes = ["http://localhost:5260"] }.invoiceQuorum(), 1)
        XCTAssertEqual(try world.client { $0.ledgerNodes = nodes }.invoiceQuorum(), 1)
        XCTAssertEqual(try world.client { $0.ledgerNodes = nodes; $0.invoicesContract = OTHER_CONTRACT }.invoiceQuorum(), 2)
        XCTAssertEqual(try world.client { $0.invoicesContract = OTHER_CONTRACT }.invoiceQuorum(), 2)
    }

    func testTheExplicitOptInAllowsOneNodeAndAHigherSettingStillApplies() throws {
        func quorum(_ allow: Bool, _ q: Int) throws -> Int {
            try world.client {
                $0.invoicesContract = OTHER_CONTRACT
                $0.allowSingleNodeInvoiceReads = allow
                $0.nodeReadQuorum = q
            }.invoiceQuorum()
        }
        XCTAssertEqual(try quorum(true, 1), 1)
        XCTAssertEqual(try quorum(true, 3), 3)
        XCTAssertEqual(try quorum(false, 3), 3)
    }

    func testTooFewNodesIsAValidationUpFrontNamingTheNumberNeeded() async throws {
        client = try world.client { $0.invoicesContract = OTHER_CONTRACT }
        let create = await assertThrowsVarnir(try await self.create())
        let cancel = await assertThrowsVarnir(try await client.cancelInvoice(String(repeating: "a", count: 64)))
        for e in [create, cancel] {
            XCTAssertEqual(e?.code, .validation)
            XCTAssertEqual(e?.retryable, false)
            XCTAssertTrue(e?.message.contains("at least 2 ledger nodes") == true)
            XCTAssertTrue(e?.message.contains("Got 1") == true)
        }
        XCTAssertEqual(world.nodeRequests, 0, "no read may be made")
        client = try world.client { $0.ledgerNodes = [] }
        let none = await assertThrowsVarnir(try await self.create())
        XCTAssertTrue(none?.message.contains("ledgerNodes") == true)
    }

    func testTwoConfiguredNodesOutsideTheTestnetContractAreEnoughAndBothAreAsked() async throws {
        client = try world.client {
            $0.invoicesContract = OTHER_CONTRACT
            $0.ledgerNodes = ["https://node1.test", "https://node2.test"]
        }
        reuse(W1)
        _ = try await create()
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(world.tx()["$contract"].stringValue, OTHER_CONTRACT + "@1")
        XCTAssertEqual(world.nodeRequests % 2, 0, "every read went to both nodes")
        XCTAssertEqual(world.reads.filter { $0 == W1 }.count, 2)
    }

    func testCreateNeedsTheScannerBaseUrlBeforeAnythingIsSigned() async throws {
        client = try world.client { $0.apiBaseURL = nil }
        reuse(W1)
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    // MARK: - "Nothing was signed" only where true

    let full = "Invoices - INVOICE_WALLET_FULL: this wallet already has 20 open invoices"
    let signedNote = "Every create this call signed was refused, so nothing was committed."

    func testAFullWalletThenNoUsableWalletOnARetrySaysNothingWasCommitted() async throws {
        let fixed = retryEnv()
        world.refusals = [full]
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertEqual(world.sent.count, 1, "the first wallet WAS signed for")
        XCTAssertTrue(e?.message.contains(signedNote) == true)
        XCTAssertFalse(e?.message.contains("Nothing was signed") == true)
    }

    func testAFullWalletThenAnUnreadableOneSaysNothingWasCommitted() async throws {
        reuse(W1)
        world.wallets.append(listed(W2))
        world.streams[W2] = walletDoc(W2)
        world.unreadable.insert(W2)
        world.refusals = [full]
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .nodeUnreachable)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(world.claimed, [])
        XCTAssertTrue(e?.message.contains(signedNote) == true)
        XCTAssertFalse(e?.message.contains("Nothing was signed") == true)
    }

    func testAFullWalletThenAnInvisibleClaimSaysNothingWasCommitted() async throws {
        reuse(W1)
        world.refusals = [full]
        world.lagOwner[W3] = 99
        let e = await assertThrowsVarnir(try await create())
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertEqual(e?.walletId, W3)
        XCTAssertTrue(e?.message.contains(signedNote) == true)
        XCTAssertFalse(e?.message.contains("Nothing was signed") == true)
    }

    func testAFullWalletThenATooLongNextAmountOnTheNextSaysNothingWasCommitted() async throws {
        reuse(W1)
        world.wallets.append(listed(W2))
        world.open(W2, [String(repeating: "9", count: 30)])
        world.refusals = [full]
        let e = await assertThrowsVarnir(try await create(amount: String(repeating: "9", count: 24) + ".999999"))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertTrue(e?.message.contains(signedNote) == true)
    }

    // MARK: - An answer with no commits and no errors

    func testANoReasonAnswerIsAnUnknownOutcomeWithOrWithoutATransportFailure() {
        let body = #"{"$summary":{"commit":0}}"#
        for after in [false, true] {
            do {
                _ = try readLedgerResponse(body, hadTransportFailure: after)
                XCTFail("expected a refusal")
            } catch let error as VarnirError {
                XCTAssertEqual(error.code, .contractRejected)
                XCTAssertTrue(error.afterTransportFailure)
            } catch { XCTFail("\(error)") }
        }
    }

    func testANoReasonRefusalAfterATransportFailureIsLookedUpThenUnknown() async throws {
        let fixed = retryEnv()
        world.submitOverride = { _ in (#"{"$summary":{"commit":0}}"#, true) }
        let e = await assertThrowsVarnir(try await create(fixed: fixed))
        XCTAssertEqual(e?.code, .outcomeUnknown)
        XCTAssertGreaterThanOrEqual(world.reads.filter { $0 == W1 }.count, 2, "a fresh read for the lookup")
        XCTAssertEqual(world.sent.count, 1)

        // Our own commit is there: the lookup finds it.
        world = InvoiceWorld()
        client = try world.client()
        let token = retryEnv()
        world.submitOverride = { [weak world] tx in
            world!.commit(tx, "umid-7")
            return (#"{"$summary":{"commit":0}}"#, true)
        }
        let inv = try await create(fixed: token)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: "umid-7"))

        // Without a token: unknown at once.
        world = InvoiceWorld()
        client = try world.client()
        reuse(W1)
        world.submitOverride = { _ in (#"{"$summary":{"commit":0}}"#, true) }
        let none = await assertThrowsVarnir(try await create())
        XCTAssertEqual(none?.code, .outcomeUnknown)
    }

    // MARK: - The deposit minimum

    func testAnAmountBelowTheNativeDepositMinimumIsRefusedBeforeAnyWalletIsRead() async throws {
        reuse(W1)
        // Tron Nile's testnet native minimum is 0.1 TRX (network-codes TESTNET_NATIVE_DEPOSIT_MINIMUMS).
        let e = await assertThrowsVarnir(try await create(amount: "0.099999"))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertEqual(
            e?.message,
            "The minimum payment on Tron Nile is 0.1 TRX. Smaller deposits are not registered, so this invoice could "
                + "never be paid. Nothing was signed.")
        XCTAssertTrue(world.sent.isEmpty)
        XCTAssertEqual(world.claimed, [])
        XCTAssertFalse(world.reads.contains(W1), "no wallet was read")
        XCTAssertFalse(world.reads.contains(invID), "no membership was read")
    }

    func testAnAmountExactlyAtTheDepositMinimumIsInvoiced() async throws {
        reuse(W1)
        _ = try await create(amount: "0.1")
        XCTAssertEqual(world.tx()["$i"]["owner"]["invoice"]["amount"].stringValue, "100000")
    }

    func testAStablecoinBelowOneWholeUnitIsRefusedAnUnpricedTokenIsNot() async throws {
        reuse(W1)
        let other = String(repeating: "77", count: 20)
        world.registry([usdt(), ("TRX-NILE", other, ["symbol": "ZZZ", "decimals": 6, "enabled": true])])
        let e = await assertThrowsVarnir(try await create(amount: "0.5", currency: "USDT"))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.hasPrefix("The minimum payment on Tron Nile is 1 USDT.") == true, e?.message ?? "")
        XCTAssertTrue(world.sent.isEmpty)
        _ = try await create(amount: "0.000001", currency: "ZZZ")
        XCTAssertEqual(world.tx()["$i"]["owner"]["invoice"]["amount"].stringValue, "1")
    }

    // MARK: - Member-signed tenancy invoices

    let TENANT = String(repeating: "7e", count: 32)
    var asset: String { "TRX-NILE:\(USDT)" }
    let day: Int64 = 86_400_000

    func tenantMaster(_ extra: [(String, JSONValue)] = [], rule: [(String, JSONValue)] = [("memberSigned", true)]) -> JSONValue {
        var invoiceFee = JSONObject(rule)
        invoiceFee["service"] = ["bps": 100, "assets": .object(JSONObject([(asset, .object(JSONObject([("min", "250000"), ("flat", "0")])))]))]
        invoiceFee["deposit"] = ["bps": 50, "assets": .object(JSONObject([(asset, .object(JSONObject([("min", "100000"), ("flat", "0")])))]))]
        var master = JSONObject([
            ("kind", "varnir.tenant"), ("tenantId", .string(TENANT)),
            ("signing", ["mode": "membership", "leaseMs": .integer(30 * day)]), ("suspended", false),
            ("feeConfig", .object(JSONObject([("version", 3), ("shards", 4), ("rates", [:]), ("invoiceFee", .object(invoiceFee))]))),
            ("invoiceFeeCeiling", .object(JSONObject([
                ("service", ["bps": 120, "assets": .object(JSONObject([(asset, .object(JSONObject([("min", "500000"), ("flat", "100000")])))]))]),
                ("deposit", ["bps": 100, "assets": .object(JSONObject([(asset, .object(JSONObject([("min", "500000"), ("flat", "0")])))]))]),
                ("version", 1),
            ]))),
        ])
        for (key, value) in extra { master[key] = value }
        return .object(master)
    }

    func member(_ master: JSONValue? = nil, tm: [(String, JSONValue?)] = []) {
        let m = master ?? tenantMaster()
        world.streams[TENANT] = m.objectValue
        var record = JSONObject([
            ("h", .string(TenantTag.memberHash(m, senderId: invID))), ("issued", 10),
            ("expires", .integer(nowMs() + 10 * day)), ("m", .string(TENANT)),
        ])
        for (key, value) in tm { record[key] = value }
        world.streams[invID] = JSONObject([("tm", .object(record))])
        world.registry([usdt()])
        reuse(W1)
    }

    func usdtInvoice(fixed: Int64? = nil, newWallet: Bool = false) async throws -> Invoice {
        try await create(amount: "100", currency: "USDT", newWallet: newWallet, fixed: fixed)
    }

    func testAMemberOfATenancyThatAllowsMemberSignedInvoicesSignsATenancyInvoiceItself() async throws {
        member()
        let inv = try await usdtInvoice()
        let tx = world.tx()
        XCTAssertEqual(tx.objectValue?.keys, ["$namespace", "$contract", "$entry", "$i", "$o", "$expire", "$r"])
        let fees = try Invoices.termsFor(master: tenantMaster(), version: 3, network: "TRX-NILE", token: USDT)
        let shard = TenantTag.shardStreamId(TENANT, try TenantTag.shardIndexFor(invID, feeConfig: tenantMaster()["feeConfig"]))
        XCTAssertEqual(tx["$i"].objectValue?.keys, ["owner"], "no $i.tenant: nothing for the tenancy to sign")
        XCTAssertEqual(tx["$i"]["owner"].objectValue?.keys, ["$stream", "invoice", "tenant"])
        XCTAssertEqual(
            tx["$i"]["owner"]["tenant"],
            .object(JSONObject([("id", .string(TENANT)), ("version", 3), ("maxFee", "0"), ("invoiceFee", fees.json)])))
        XCTAssertEqual(tx["$o"], .object(JSONObject([("wallet", ["$stream": .string(W1)]), ("tenant", ["$stream": .string(shard)])])))
        XCTAssertEqual(tx["$r"], ["tenant": .string(TENANT)])
        XCTAssertLessThanOrEqual(tx["$expire"].intValue ?? .max, nowMs() + 60 * 60_000, "$expire within the hour")
        XCTAssertEqual(world.sent[0]["$sigs"].objectValue?.keys, [invID], "the member alone signs")
        let signature = try XCTUnwrap(world.sent[0]["$sigs"][invID].stringValue)
        XCTAssertTrue(Signing.verifyPayload(try tx.canonicalString, signature: signature, publicKey: client.publicKey))
        XCTAssertEqual(world.nodeSubmits, 1, "sent through the tenancy family's entry node")
        XCTAssertEqual(inv.tenant, InvoiceTenant(id: TENANT, shardId: shard, fees: fees))
        XCTAssertEqual(inv.rawAmount, "100000000")
    }

    func testAMemberSignedRetryWithTheTokenIsLookedUpLikeAHubOne() async throws {
        member()
        let fixed = nowMs() + 120_000
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await usdtInvoice(fixed: fixed))
        let inv = try await usdtInvoice(fixed: fixed)
        XCTAssertEqual(world.sent.count, 1)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(world.sent[0]["$tx"]["$expire"].intValue, fixed)
    }

    func testAMemberWhoseTenancyDoesNotAllowMemberSignedInvoicesIsValidationBeforeSigning() async throws {
        let cases: [(String, JSONValue)] = [
            ("the rule has no memberSigned", tenantMaster(rule: [])),
            ("live signing", tenantMaster([("signing", ["mode": "live"])])),
            ("no signing (live)", tenantMaster([("signing", .null)])),
        ]
        for (label, master) in cases {
            world = InvoiceWorld()
            client = try world.client()
            member(master)
            let e = await assertThrowsVarnir(try await usdtInvoice())
            XCTAssertEqual(e?.code, .validation, label)
            XCTAssertTrue(e?.message.contains("does not allow member-signed invoices") == true, label)
            XCTAssertFalse(e?.message.contains("gateway") == true, label)
            XCTAssertTrue(world.sent.isEmpty, label)
        }
    }

    func testATenancyNotInMembershipSigningGetsItsOwnWording() async throws {
        member(tenantMaster([("signing", ["mode": "live"])]))
        let e = await assertThrowsVarnir(try await usdtInvoice())
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("signs every transaction itself") == true)
    }

    func testARevokedMembershipIsTenantNotMemberBeforeSigning() async throws {
        member(tenantMaster([("revokedBefore", 50)]))
        let e = await assertThrowsVarnir(try await usdtInvoice())
        XCTAssertEqual(e?.code, .tenantNotMember)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testNoMembershipLeaseARecordEndingBeforeExpireIsStillAMember() async throws {
        member(tm: [("expires", .integer(nowMs() + 60_000))])
        let inv = try await usdtInvoice()
        XCTAssertFalse(world.tx()["$i"]["owner"]["tenant"].isNull)
        XCTAssertNotNil(inv.tenant)
    }

    func testNoMembershipLeaseARecordPastExpiresIsStillAMemberATenancyInvoice() async throws {
        member(tm: [("expires", .integer(nowMs() - 1))])
        let inv = try await usdtInvoice()
        XCTAssertFalse(world.tx()["$i"]["owner"]["tenant"].isNull)
        XCTAssertNotNil(inv.tenant)
    }

    func testAnAssetTheTenancyDoesNotInvoiceIsValidationBeforeSigning() async throws {
        member()
        let e = await assertThrowsVarnir(try await create(amount: "1"))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(e?.message.contains("does not invoice TRX-NILE:#native") == true, e?.message ?? "")
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testASubTenancyMemberIsRefused() async throws {
        member(tenantMaster([("parentId", .string(String(repeating: "pp", count: 32)))]))
        let e = await assertThrowsVarnir(try await usdtInvoice())
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAnOlderMembershipRecordThatNamesNoTenancyIsValidation() async throws {
        member(tm: [("m", nil)])
        let e = await assertThrowsVarnir(try await usdtInvoice())
        XCTAssertEqual(e?.code, .validation)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAnUnreadableIdentityOrTenancySignsNothing() async throws {
        member()
        world.unreadable.insert(invID)
        let e1 = await assertThrowsVarnir(try await usdtInvoice())
        XCTAssertEqual(e1?.code, .nodeUnreachable)
        world.unreadable.remove(invID)
        world.unreadable.insert(TENANT)
        let e2 = await assertThrowsVarnir(try await usdtInvoice())
        XCTAssertEqual(e2?.code, .nodeUnreachable)
        XCTAssertTrue(world.sent.isEmpty)
    }

    func testAMembersWalletWithItsOwnTenancysDepositFeeTakesTheInvoiceAnotherTenancysDoesNot() async throws {
        member()
        world.wallets = [listed(W1), listed(W2)]
        world.streams[W1] = walletDoc(W1, [("depositFeeRule", ["tenantId": "other"])])
        world.streams[W2] = walletDoc(W2, [("depositFeeRule", ["tenantId": .string(TENANT)])])
        let inv = try await usdtInvoice()
        XCTAssertEqual(inv.walletId, W2)
        XCTAssertEqual(world.sentWallets, [W2])
    }

    func testTheLedgerRefusingAMemberSignedCreateIsContractRejected() async throws {
        member()
        world.refusals = [
            "Invoices - this tenancy approves each invoice: name your shard in $i.tenant, signed by the tenancy's key "
                + "(its gateway), or ask the tenancy to allow member-signed invoices"
        ]
        let e3 = await assertThrowsVarnir(try await usdtInvoice())
        XCTAssertEqual(e3?.code, .contractRejected)
        XCTAssertTrue(e3?.message.contains("This identity belongs to a tenancy that does not allow member-signed invoices") == true)
    }

    func testAMemberSignedRetryFindsItsFirstInvoiceEvenAfterTheTenancyTurnedMemberSignedOff() async throws {
        member()
        let fixed = nowMs() + 120_000
        world.loseReply = 1
        _ = await assertThrowsVarnir(try await usdtInvoice(fixed: fixed))
        world.streams[TENANT] = tenantMaster(rule: []).objectValue
        let inv = try await usdtInvoice(fixed: fixed)
        XCTAssertEqual(inv.id, Invoices.id(ofUmid: world.umid(1)))
        XCTAssertEqual(world.sent.count, 1)
    }

    func testWithoutATokenAMemberRefusalComesBeforeAnyWalletIsClaimed() async throws {
        member(tenantMaster(rule: []))
        world.wallets = []
        let e = await assertThrowsVarnir(try await usdtInvoice(newWallet: true))
        XCTAssertEqual(e?.code, .validation)
        XCTAssertEqual(world.claimed, [])
    }

    func testWithATokenTheTenancyIsReadOnlyAfterTheRetryScanMissed() async throws {
        // An unreadable identity stream: a lookup-only token (in the past) never reaches the tenancy read.
        member()
        world.unreadable.insert(invID)
        let past = nowMs() - 1000
        let e = await assertThrowsVarnir(try await usdtInvoice(fixed: past))
        XCTAssertEqual(e?.code, .outcomeUnknown, "the lookup answered, not the tenancy read")
        XCTAssertFalse(world.reads.contains(invID))
    }
}
