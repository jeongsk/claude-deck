// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClaudeDeck",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "DeckProtocol", targets: ["DeckProtocol"]),
        .library(name: "DeckAgentCore", targets: ["DeckAgentCore"]),
        .library(name: "DeckClientCore", targets: ["DeckClientCore"]),
        .executable(name: "deck-agent", targets: ["deck-agent"]),
    ],
    targets: [
        .target(name: "DeckProtocol"),
        .target(name: "DeckAgentCore", dependencies: ["DeckProtocol"]),
        .target(name: "DeckClientCore", dependencies: ["DeckProtocol"]),
        .executableTarget(name: "deck-agent", dependencies: ["DeckAgentCore"]),
        .testTarget(name: "DeckProtocolTests", dependencies: ["DeckProtocol"]),
        .testTarget(
            name: "DeckAgentCoreTests",
            dependencies: ["DeckAgentCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "DeckClientCoreTests", dependencies: ["DeckClientCore"]),
        .testTarget(name: "IntegrationTests", dependencies: ["DeckAgentCore", "DeckClientCore"]),
    ]
)
