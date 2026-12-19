#if os(macOS)
import DeckProtocol
import Foundation

/// Wires config, hub and listeners together. Used by the menu bar app and `deck-agent`.
public final class AgentRuntime: @unchecked Sendable {
    public struct Options: Sendable {
        public var paths: AgentPaths
        public var defaultName: String
        /// Bind address for the Tailscale listener. Nil = detect; if none, the listener stays off.
        public var tailscaleBind: String?
        /// Accept loopback peers on the Tailscale listener (dev/tests only).
        public var allowLoopbackOnTailscale: Bool
        public var portOverride: (ws: Int?, webhook: Int?, tunnel: Int?)
        /// Finds the tailnet address when `tailscaleBind` is nil. Re-run periodically,
        /// so an agent started before Tailscale (login item) still comes up.
        public var detectTailscale: @Sendable () -> String?

        public init(paths: AgentPaths, defaultName: String, tailscaleBind: String? = nil,
                    allowLoopbackOnTailscale: Bool = false, portOverride: (ws: Int?, webhook: Int?, tunnel: Int?) = (nil, nil, nil),
                    detectTailscale: @escaping @Sendable () -> String? = { TailscaleAddress.detect() }) {
            self.paths = paths
            self.defaultName = defaultName
            self.tailscaleBind = tailscaleBind
            self.allowLoopbackOnTailscale = allowLoopbackOnTailscale
            self.portOverride = portOverride
            self.detectTailscale = detectTailscale
        }
    }

    public struct Ports: Sendable, Equatable {
        public var webhook: Int
        public var tailscale: Int?
        public var tunnel: Int?
    }

    public let config: AgentConfig
    public let hub: AgentHub
    public private(set) var ports = Ports(webhook: 0)
    public private(set) var tailscaleHost: String?
    public private(set) var problems: [String] = []
    private let options: Options
    private var webhook: WebhookHTTPListener?
    private var wsTailscale: DeckWebSocketListener?
    private var wsTunnel: DeckWebSocketListener?
    private var timer: Task<Void, Never>?
    private var buttonsStamp: Date?
    private var tailscaleChecked = false

    public init(options: Options, executor: ButtonExecutor) throws {
        self.options = options
        config = try AgentConfigStore.loadOrCreate(options.paths, defaultName: options.defaultName)
        let devices = try DeviceRegistry(file: options.paths.devices)
        var buttons = ButtonConfig.empty
        do {
            buttons = try ButtonConfigStore.loadOrCreate(options.paths.buttons)
        } catch {
            problems.append("buttons.json: \(error)")
        }
        buttonsStamp = Self.modDate(options.paths.buttons)
        hub = AgentHub(config: config, devices: devices, buttons: buttons, executor: executor)
    }

    public func start() async throws {
        let webhook = try WebhookHTTPListener(hub: hub, port: options.portOverride.webhook ?? config.webhookPort)
        ports.webhook = try await webhook.start()
        self.webhook = webhook

        await refreshTailscaleListener()

        if config.tunnel.enabled {
            let ws = try DeckWebSocketListener(
                hub: hub, route: .cloudflare, bindHost: "127.0.0.1", port: options.portOverride.tunnel ?? config.tunnel.port,
                filter: .loopbackOnly
            )
            ports.tunnel = try await ws.start()
            wsTunnel = ws
        }

        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                await self?.periodic()
            }
        }
    }

    public func stop() {
        timer?.cancel()
        webhook?.stop()
        wsTailscale?.stop()
        wsTunnel?.stop()
    }

    private func periodic() async {
        await refreshTailscaleListener()
        await hub.tick()
        await reloadButtonsIfChanged()
    }

    static let noTailscale = "Tailscale 주소가 없어 Tailscale 리스너를 열지 않았습니다(15초마다 다시 확인)."

    /// Opens, moves or closes the Tailscale listener to match the current tailnet address.
    public func refreshTailscaleListener() async {
        let want = options.tailscaleBind ?? options.detectTailscale()
        if tailscaleChecked, want == tailscaleHost, (want == nil) == (wsTailscale == nil) { return }
        tailscaleChecked = true
        wsTailscale?.stop()
        wsTailscale = nil
        ports.tailscale = nil
        tailscaleHost = want
        problems.removeAll { $0.hasPrefix("Tailscale") }
        guard let want else {
            problems.append(Self.noTailscale)
            return
        }
        do {
            let ws = try DeckWebSocketListener(
                hub: hub, route: .tailscale, bindHost: want, port: options.portOverride.ws ?? config.wsPort,
                filter: .tailnet(allowLoopback: options.allowLoopbackOnTailscale)
            )
            ports.tailscale = try await ws.start()
            wsTailscale = ws
        } catch {
            problems.append("Tailscale 리스너를 열지 못했습니다: \(error)")
        }
    }

    /// Re-reads buttons.json when it changed on disk.
    public func reloadButtonsIfChanged() async {
        let stamp = Self.modDate(options.paths.buttons)
        guard stamp != buttonsStamp else { return }
        buttonsStamp = stamp
        do {
            let cfg = try ButtonConfigStore.loadOrCreate(options.paths.buttons)
            await hub.updateButtons(cfg)
            problems.removeAll { $0.hasPrefix("buttons.json") }
        } catch {
            problems.append("buttons.json: \(error)")
        }
    }

    /// The link to show as a QR code.
    public func startPairing() async -> PairingLink {
        let ts: HostPort? = {
            guard let port = ports.tailscale else { return nil }
            if let adv = config.advertiseHost { return HostPort(host: adv, port: port) }
            return tailscaleHost.map { HostPort(host: $0, port: port) }
        }()
        let cf = config.tunnel.enabled ? config.tunnel.hostname : nil
        return await hub.startPairing(tailscale: ts, tunnelHost: cf)
    }

    static func modDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
#endif
