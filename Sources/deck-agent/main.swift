#if os(macOS)
import DeckAgentCore
import DeckProtocol
import Foundation

// Headless agent for development and integration checks.
//
//   deck-agent [--dir <path>] [--bind <addr>] [--allow-loopback] [--pair]
//
// --dir      config directory (default: ~/Library/Application Support/ClaudeDeck)
// --bind     address for the Tailscale listener (default: detected tailnet IPv4)
// --pair     print a pairing link on start
// --dry-run  log button presses instead of performing them

struct LoggingExecutor: ButtonExecutor {
    func perform(_ action: ButtonAction) async -> ButtonOutcome {
        print("[dry-run] would perform \(action)")
        return ButtonOutcome(ok: true, message: "dry-run")
    }
}

setvbuf(stdout, nil, _IOLBF, 0)  // line-buffered, so scripts can read the log live
var args = Array(CommandLine.arguments.dropFirst())
@MainActor func take(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}
@MainActor func flag(_ f: String) -> Bool {
    guard let i = args.firstIndex(of: f) else { return false }
    args.remove(at: i)
    return true
}

let paths = take("--dir").map { AgentPaths(directory: URL(fileURLWithPath: $0)) } ?? .standard
let bind = take("--bind")
let allowLoopback = flag("--allow-loopback")
let pair = flag("--pair")
let dryRun = flag("--dry-run")

let executor: ButtonExecutor = {
    #if canImport(AppKit)
    return dryRun ? LoggingExecutor() as ButtonExecutor : SystemButtonExecutor()
    #else
    return LoggingExecutor()
    #endif
}()

do {
    let runtime = try AgentRuntime(
        options: .init(paths: paths, defaultName: Host.current().localizedName ?? "Mac",
                       tailscaleBind: bind, allowLoopbackOnTailscale: allowLoopback),
        executor: executor
    )
    try await runtime.start()
    print("agent: \(runtime.config.agentName)")
    print("webhook: listening on 127.0.0.1:\(runtime.ports.webhook) (URL is in config.json, not printed)")
    if let p = runtime.ports.tailscale { print("tailscale ws: \(runtime.tailscaleHost ?? "?"):\(p)") }
    if let p = runtime.ports.tunnel { print("tunnel ws: 127.0.0.1:\(p)") }
    for problem in runtime.problems { print("warning: \(problem)") }
    if pair {
        let link = await runtime.startPairing()
        print("pairing link (5 min, one use):")
        print(link.url.absoluteString)
    }
    while true { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
} catch {
    FileHandle.standardError.write(Data("deck-agent: \(error)\n".utf8))
    exit(1)
}
#else
print("deck-agent runs on macOS only")
#endif
