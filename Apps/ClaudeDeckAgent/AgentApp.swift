import AppKit
import CoreImage.CIFilterBuiltins
import DeckAgentCore
import DeckProtocol
import SwiftUI

@main
struct ClaudeDeckAgentApp: App {
    @State private var model = AgentModel()

    var body: some Scene {
        MenuBarExtra {
            AgentMenuView(model: model)
        } label: {
            Image(systemName: model.attentionCount > 0 ? "rectangle.grid.2x2.fill" : "rectangle.grid.2x2")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
@Observable
final class AgentModel {
    var status: HubStatus?
    var runtime: AgentRuntime?
    var pairingLink: PairingLink?
    var startError: String?
    var problems: [String] = []
    var hasAccessibility = SystemButtonExecutor.hasAccessibility

    var attentionCount: Int { status?.sessions.filter { $0.status.needsAttention }.count ?? 0 }

    init() {
        Task { await start() }
    }

    func start() async {
        do {
            let rt = try AgentRuntime(
                options: .init(paths: .standard, defaultName: Host.current().localizedName ?? "Mac"),
                executor: SystemButtonExecutor()
            )
            try await rt.start()
            await rt.hub.setOnChange { [weak self] s in
                Task { @MainActor in
                    self?.status = s
                    self?.problems = rt.problems
                }
            }
            runtime = rt
            problems = rt.problems
        } catch {
            startError = "\(error)"
        }
    }

    func pair() async {
        guard let rt = runtime else { return }
        pairingLink = await rt.startPairing()
    }

    func cancelPairing() async {
        pairingLink = nil
        await runtime?.hub.cancelPairing()
    }

    func remove(_ device: PairedDevice) async {
        await runtime?.hub.removeDevice(device.id)
    }

    func copyWebhookURL() {
        guard let rt = runtime else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rt.config.webhookURL(port: rt.ports.webhook), forType: .string)
    }

    func openButtons() {
        NSWorkspace.shared.activateFileViewerSelecting([AgentPaths.standard.buttons])
    }

    func requestAccessibility() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        hasAccessibility = AXIsProcessTrustedWithOptions(opts)
    }
}

struct AgentMenuView: View {
    let model: AgentModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            if let link = model.pairingLink, let active = model.status?.pairing, active.code == link.code {
                PairingView(link: link, expiresAt: active.expiresAt) { Task { await model.cancelPairing() } }
            } else {
                sessions
                Divider()
                devices
            }
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 340)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.runtime?.config.agentName ?? "Claude Deck").font(.headline)
            if let err = model.startError {
                Label(err, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.caption)
            }
            if let rt = model.runtime {
                if let host = rt.tailscaleHost, let port = rt.ports.tailscale {
                    Label("Tailscale \(host):\(port)", systemImage: "network").font(.caption)
                }
                if let port = rt.ports.tunnel {
                    Label("터널 127.0.0.1:\(port) → \(rt.config.tunnel.hostname ?? "호스트 미설정")", systemImage: "cloud").font(.caption)
                }
                let last = model.status?.lastWebhookAt.map { $0.formatted(date: .omitted, time: .shortened) } ?? "아직 없음"
                Label("마지막 웹훅: \(last)", systemImage: "arrow.down.circle").font(.caption)
            }
            if let ignored = model.status?.ignoredSources, !ignored.isEmpty {
                Label("무시한 소스: \(ignored.joined(separator: ", ")) (config.json의 acceptSources)", systemImage: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.secondary).font(.caption)
            }
            ForEach(model.problems, id: \.self) { p in
                Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.caption)
            }
        }
    }

    private var sessions: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("세션").font(.subheadline.bold())
            let list = model.status?.sessions ?? []
            if list.isEmpty {
                Text("CodeIsland 웹훅을 기다리는 중").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(list.prefix(6)) { s in
                HStack {
                    Circle().fill(s.status.color).frame(width: 8, height: 8)
                    Text(s.project ?? s.sessionId.prefix(8).description).lineLimit(1)
                    Spacer()
                    Text(s.status.label).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("iPhone").font(.subheadline.bold())
                Spacer()
                Button("iPhone 연결…") { Task { await model.pair() } }
                    .disabled(model.runtime == nil)
            }
            ForEach(model.status?.devices ?? []) { d in
                HStack {
                    let route = model.status?.connectedDevices[d.id]
                    Image(systemName: route == nil ? "iphone" : "iphone.radiowaves.left.and.right")
                    Text(d.name).lineLimit(1)
                    if let route { Text(route.rawValue).font(.caption2).foregroundStyle(.secondary) }
                    Spacer()
                    Button(role: .destructive) { Task { await model.remove(d) } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("이 기기 페어링 해제")
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.hasAccessibility {
                Button("단축키 버튼용 손쉬운 사용 권한 요청…") { model.requestAccessibility() }
            }
            HStack {
                Button("웹훅 URL 복사") { model.copyWebhookURL() }.disabled(model.runtime == nil)
                Button("buttons.json 보기") { model.openButtons() }
                Spacer()
                Button("종료") { NSApplication.shared.terminate(nil) }
            }
        }
    }
}

struct PairingView: View {
    let link: PairingLink
    let expiresAt: Date
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text("iPhone의 Claude Deck 앱으로 스캔하세요").font(.subheadline)
            if let image = QRCode.image(for: link.url.absoluteString) {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
            }
            Text(timerInterval: Date()...expiresAt, countsDown: true).font(.caption.monospacedDigit())
            HStack {
                Button("링크 복사") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link.url.absoluteString, forType: .string)
                }
                Button("취소", action: cancel)
            }
            Text("한 번만 쓸 수 있고 5분 뒤 만료됩니다.").font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

enum QRCode {
    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

extension SessionStatus {
    var label: String {
        switch self {
        case .idle: "입력 대기"
        case .working: "작업 중"
        case .waitingPermission: "승인 요청"
        case .waitingQuestion: "질문"
        case .compacting: "압축 중"
        case .ended: "종료"
        }
    }

    var color: Color {
        switch self {
        case .idle: .gray
        case .working: .blue
        case .waitingPermission, .waitingQuestion: .orange
        case .compacting: .purple
        case .ended: .secondary
        }
    }
}
