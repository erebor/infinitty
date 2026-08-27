// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "infinitty",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "infinitty", targets: ["infinitty"]),
        // Match the app's displayed name as well as the conventional lowercase
        // CLI spelling, so `swift run Infinitty` is not a casing trap.
        .executable(name: "Infinitty", targets: ["infinitty"]),
        .executable(name: "infinitty-mcp", targets: ["infinitty-mcp"]),
        .executable(name: "infinitty-agent", targets: ["infinitty-agent"]),
    ],
    dependencies: [
        // ShadKit — SwiftUI port of shadcn/ui + Vercel AI Elements.
        // https://github.com/jasonkneen/ShadKit
        //
        // A sibling checkout rather than a version pin, so edits over there are
        // picked up here without a tag and push each time. Swap to
        // `.package(url: …, from: "0.1.0")` once it settles.
        .package(path: "../ShadKit"),

        // BlobatarKit — native SwiftUI port of Blobatar, the deterministic
        // avatar character set. https://github.com/jasonkneen/blobatarKit
        //
        // Sibling checkout for the same reason as ShadKit above. Draws with
        // SwiftUI paths only: no WebView, JavaScript runtime, SVG parser, or
        // third-party dependency rides along with it.
        .package(path: "../blobatarKit"),
    ],
    targets: [
        .target(name: "CPty"),
        .target(name: "InfinittyCommandCore"),
        .target(
            name: "InfinittyKit",
            dependencies: [
                "CPty",
                "InfinittyCommandCore",
                .product(name: "ShadcnUI", package: "ShadKit"),
                .product(name: "AIElementsUI", package: "ShadKit"),
                .product(name: "AIElementsGallery", package: "ShadKit"),
                .product(name: "BlobatarSwiftUI", package: "blobatarKit"),
            ],
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "infinitty",
            dependencies: ["InfinittyKit"]
        ),
        .executableTarget(
            name: "infinitty-mcp",
            dependencies: ["InfinittyCommandCore"]
        ),
        .executableTarget(
            name: "infinitty-agent"
        ),
        .testTarget(
            name: "InfinittyCommandCoreTests",
            dependencies: ["InfinittyCommandCore"]
        ),
        .testTarget(
            name: "InfinittyKitTests",
            dependencies: [
                "InfinittyKit",
                "InfinittyCommandCore",
                // Named directly so avatar tests can generate a character and
                // assert on it, rather than only on the seed string.
                .product(name: "BlobatarSwiftUI", package: "blobatarKit"),
            ]
        ),
    ]
)
