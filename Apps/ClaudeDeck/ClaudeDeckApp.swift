import DeckClientCore
import DeckProtocol
import SwiftUI

@main
struct ClaudeDeckApp: App {
    @State private var model = DeckModel(
        store: .standard,
        transport: URLSessionTransport(),
        keyStore: KeychainKeyStore(),
        secrets: KeychainSecretStore()
    )
    @State private var incomingLink: PairingLink?
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MacListView(model: model, incomingLink: $incomingLink)
                // Scanning the QR with the system Camera opens claudedeck://pair…
                .onOpenURL { url in incomingLink = try? PairingLink(parsing: url.absoluteString) }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.setActive(phase == .active)
        }
    }
}

// MARK: - Mac list

struct MacListView: View {
    let model: DeckModel
    @Binding var incomingLink: PairingLink?
    @State private var showPairing = false

    var body: some View {
        NavigationStack {
            List {
                if model.macs.isEmpty {
                    ContentUnavailableView(
                        "등록된 Mac이 없습니다",
                        systemImage: "desktopcomputer",
                        description: Text("Mac 메뉴 막대의 Claude Deck에서 ‘iPhone 연결…’을 누르고 QR을 스캔하세요.")
                    )
                }
                ForEach(model.macs) { mac in
                    if let conn = model.connection(mac.agentId) {
                        NavigationLink(value: mac.agentId) { MacRow(connection: conn) }
                            .accessibilityIdentifier("macRow")
                    }
                }
            }
            .navigationTitle("Claude Deck")
            .navigationDestination(for: String.self) { id in
                if let conn = model.connection(id) { MacDetailView(model: model, connection: conn) }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showPairing = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Mac 추가")
                        .accessibilityIdentifier("addMac")
                }
            }
            .sheet(isPresented: $showPairing) { PairingView(model: model, initialLink: nil) }
            .sheet(item: $incomingLink) { link in PairingView(model: model, initialLink: link) }
        }
    }
}

extension PairingLink: @retroactive Identifiable {
    public var id: String { code }
}

struct MacRow: View {
    let connection: MacConnection

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.record.name).font(.headline)
                HStack(spacing: 6) {
                    RouteBadge(state: connection.state)
                    if connection.state.isConnected {
                        Text("세션 \(connection.sessions.filter { $0.status != .ended }.count)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if connection.attentionCount > 0 {
                Text("\(connection.attentionCount)")
                    .font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.orange, in: Capsule()).foregroundStyle(.white)
                    .accessibilityLabel("대기 \(connection.attentionCount)건")
            }
        }
        .padding(.vertical, 4)
    }
}

struct RouteBadge: View {
    let state: ConnectionState

    var body: some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private var text: String {
        switch state {
        case .connected(.tailscale): "Tailscale"
        case .connected(.cloudflare): "Cloudflare"
        case .connecting(let r): "\(r == .tailscale ? "Tailscale" : "Cloudflare") 연결 중"
        case .offline: "오프라인"
        case .unpaired: "다시 페어링 필요"
        }
    }

    private var icon: String {
        switch state {
        case .connected(.tailscale): "network"
        case .connected(.cloudflare): "cloud"
        case .connecting: "arrow.triangle.2.circlepath"
        case .offline: "wifi.slash"
        case .unpaired: "key.slash"
        }
    }

    private var color: Color {
        switch state {
        case .connected: .green
        case .connecting: .blue
        case .offline: .gray
        case .unpaired: .red
        }
    }
}
