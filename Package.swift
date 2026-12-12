// swift-tools-version:5.10
import PackageDescription

// Activeledger's own Swift SDK does the signing, key generation, recovery
// phrases and canonical JSON; this package is the Varnir half. Upstream pins
// swift-secp256k1 0.23.2, which needs Swift 6.1 tools (Xcode 16.3+) to build.
let package = Package(
    name: "Varnir",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "Varnir", targets: ["Varnir"]),
    ],
    dependencies: [
        // Exact pin: the golden vectors are re-checked on every upstream
        // bump, so the version cannot move under them.
        .package(url: "https://github.com/activeledger/SDK-Swift.git", exact: "1.0.2"),
        // SHA-256 for the identity hash and HMAC-SHA256 for webhooks.
        // Calling a hash is not implementing cryptography.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.8.0"),
        // Linux HTTP (see Transport.swift), as upstream uses it there.
        // Already in the graph through SDK-Swift; Apple builds never link it.
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.21.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.63.0"),
    ],
    targets: [
        .target(
            name: "Varnir",
            dependencies: [
                .product(name: "Activeledger", package: "SDK-Swift"),
                // Falcon-512 is Varnir's default key type (the wallet's too).
                .product(name: "ActiveledgerFalcon", package: "SDK-Swift"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(
                    name: "AsyncHTTPClient", package: "async-http-client", condition: .when(platforms: [.linux])),
                .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: [.linux])),
                .product(name: "NIOFoundationCompat", package: "swift-nio", condition: .when(platforms: [.linux])),
                .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: [.linux])),
            ],
            resources: [.copy("Resources/networks.json")]
        ),
        .testTarget(
            name: "VarnirTests",
            dependencies: ["Varnir"],
            // Read from disk by path (see Support.swift), not bundled.
            exclude: ["fixtures", "vectors"]
        ),
    ]
)
