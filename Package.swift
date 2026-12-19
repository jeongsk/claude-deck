// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClaudeDeck",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "DeckProtocol", targets: ["DeckProtocol"]),
        .library(name: "DeckAgentCore", targets: ["DeckAgentCore"]),
        .executable(name: "deck-agent", targets: ["deck-agent"]),
    ],
    targets: [
        .target(name: "DeckProtocol"),
        .target(name: "DeckAgentCore", dependencies: ["DeckProtocol"]),
        .executableTarget(name: "deck-agent", dependencies: ["DeckAgentCore"]),
        .testTarget(name: "DeckProtocolTests", dependencies: ["DeckProtocol"]),
        .testTarget(
            name: "DeckAgentCoreTests",
            dependencies: ["DeckAgentCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
