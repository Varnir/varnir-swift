import Foundation

// The deposit minimum for EVM and Tron (owner ruling 2026-11-10): a port of
// the DEFAULT table in the network-codes package's deposit-minimum.ts. A
// deposit below its asset's minimum is never credited (l1-relay and minigate
// drop it), and an invoice is paid by ONE deposit of the exact amount, so an
// invoice below the minimum could never be paid. The gateway's overrides
// (DEPOSIT_MINIMUMS) are server config this client cannot see: not ported.

enum DepositMinimum {
    /// Rough US$1 of each native coin, whole units, by the registry's `nativeSymbol`.
    static let native: [String: String] = ["ETH": "0.0003", "BNB": "0.0015", "TRX": "3", "POL": "4"]
    /// Testnet native minimums, whole units, by the registry's CANONICAL code
    /// (never by symbol: Sepolia ETH and mainnet ETH share one). Used only for
    /// a network the registry marks `environment: "testnet"`.
    static let testnetNative: [String: String] = [
        "sep": "0.00001", "base-sepolia": "0.00001", "arb-sepolia": "0.00001", "tbnb": "0.0001", "niles": "0.1",
        "shasta": "0.1", "polygon-amoy": "0.01",
    ]
    /// Dollar stablecoins, by upper-case registry symbol: one whole unit at the token's own decimals.
    static let stablecoins: Set<String> = ["USDT", "TETHER", "USDC", "VUSDC"]

    /// A whole-unit decimal string as raw smallest units, exactly; nil when
    /// malformed or finer than `decimals`.
    static func wholeToRaw(_ whole: String, decimals: Int) -> BigUInt? {
        guard decimals >= 0, firstMatch(#"^\d+(\.\d+)?$"#, in: whole) != nil else { return nil }
        let parts = whole.split(separator: ".", omittingEmptySubsequences: false)
        let int = String(parts[0])
        let frac = parts.count > 1 ? String(parts[1]) : ""
        if frac.count > decimals { return nil }
        return BigUInt(int + frac + String(repeating: "0", count: decimals - frac.count))
    }

    /// The minimum for one asset on one network as `(raw, whole)`, or nil
    /// when it is not gated (not EVM or Tron, or a token with no known value).
    static func minimum(network: String, native isNative: Bool, symbol: String, decimals: Int) -> (
        raw: BigUInt, whole: String
    )? {
        guard let facts = Networks.registryEntry(network),
            let family = facts["family"].stringValue, family == "evm" || family == "tron"
        else { return nil }
        let whole: String?
        if isNative {
            let testnet =
                facts["environment"].stringValue == "testnet"
                ? facts["canonical"].stringValue.flatMap { testnetNative[$0] } : nil
            whole = testnet ?? native[(facts["nativeSymbol"].stringValue ?? "").uppercased()]
        } else {
            let upper = symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            whole = stablecoins.contains(upper) ? "1" : nil
        }
        // A native coin is scaled at the registry's own decimals, a token at its registry entry's.
        let scale = isNative ? Int(facts["nativeDecimals"].intValue ?? -1) : decimals
        guard let whole, let raw = wholeToRaw(whole, decimals: scale) else { return nil }
        return (raw, whole)
    }
}

extension Invoices {
    /// Why an invoice of `amountRaw` cannot be paid on this chain, or nil
    /// (TS `ledgerInvoiceMinimumProblem`). `symbol` is the registry's for a
    /// token, the chain's native symbol for native; `label` the chain's.
    /// Bitcoin, Solana and a token with no known value have no minimum.
    /// Pinned by `invoices-followups.json` `depositMinimums`.
    static func depositMinimumProblem(
        ledgerCode: String, label: String, token: String, symbol: String, decimals: Int, amountRaw: String
    ) -> String? {
        guard
            let m = DepositMinimum.minimum(
                network: ledgerCode, native: token == nativeTokenKey, symbol: symbol, decimals: decimals),
            let amount = BigUInt(amountRaw), amount < m.raw
        else { return nil }
        return "The minimum payment on \(label) is \(m.whole) \(symbol). Smaller deposits are not registered, so "
            + "this invoice could never be paid. Nothing was signed."
    }
}
