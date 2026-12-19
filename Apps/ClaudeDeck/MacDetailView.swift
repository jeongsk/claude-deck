import DeckClientCore
import DeckProtocol
import SwiftUI

struct MacDetailView: View {
    let model: DeckModel
    let connection: MacConnection
    @State private var tab = Tab.sessions
    @State private var showSettings = false

    enum Tab: String, CaseIterable {
        case sessions = "세션"
        case buttons = "버튼"
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("보기", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .padding([.horizontal, .top])

            statusBar

            switch tab {
            case .sessions: SessionList(connection: connection)
            case .buttons: ButtonGrid(connection: connection)
            }
        }
        .navigationTitle(connection.record.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Mac 설정")
            }
        }
        .sheet(isPresented: $showSettings) { MacSettingsView(model: model, record: connection.record) }
    }

    private var statusBar: some View {
        HStack {
            RouteBadge(state: connection.state)
            if case .offline(let why?) = connection.state {
                Text(why).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("다시 연결") { connection.reconnect() }
                .font(.caption)
                .disabled(connection.state == .unpaired)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}

// MARK: - Sessions

struct SessionList: View {
    let connection: MacConnection

    var body: some View {
        let groups = connection.sessionsByHost
        ScrollView {
            if groups.isEmpty {
                ContentUnavailableView(
                    "세션 없음",
                    systemImage: "text.bubble",
                    description: Text(connection.state.isConnected
                        ? "이 Mac에 CodeIsland 웹훅이 켜져 있으면 Claude Code 세션이 여기에 나타납니다."
                        : "Mac에 연결되면 세션이 보입니다.")
                )
                .padding(.top, 40)
            }
            LazyVStack(alignment: .leading, spacing: 12, pinnedViews: .sectionHeaders) {
                ForEach(groups, id: \.host.id) { group in
                    Section {
                        ForEach(group.sessions) { s in SessionCard(session: s, route: connection.state.route) }
                    } header: {
                        if groups.count > 1 {
                            Text(group.host.name).font(.footnote.bold()).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                                .background(.background)
                        }
                    }
                }
            }
            .padding()
        }
    }
}

struct SessionCard: View {
    let session: SessionInfo
    let route: Route?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(session.project ?? String(session.sessionId.prefix(8))).font(.headline).lineLimit(1)
                Spacer()
                StatusPill(status: session.status)
            }
            if let title = session.title {
                Text(title).font(.subheadline).lineLimit(2)
            }
            if let pending = session.pending {
                PendingBox(pending: pending)
            }
            if let prompt = session.lastPrompt {
                Label { Text(prompt).lineLimit(3) } icon: { Image(systemName: "person") }
                    .font(.footnote)
            }
            if let reply = session.lastAssistant, session.status == .idle {
                Label { Text(reply).lineLimit(3) } icon: { Image(systemName: "sparkle") }
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Text(session.updatedAt, style: .relative).monospacedDigit()
                if let route { Text("· \(route == .tailscale ? "Tailscale" : "Cloudflare")") }
                if session.source != "claude" { Text("· \(session.source)") }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding()
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(session.status.needsAttention ? Color.orange : .clear, lineWidth: 2)
        )
        .opacity(session.status == .ended ? 0.55 : 1)
        .accessibilityElement(children: .combine)
    }
}

struct PendingBox: View {
    let pending: PendingInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: pending.kind == .question ? "questionmark.bubble" : "hand.raised")
                Text(pending.kind == .question ? "질문 대기" : "승인 요청\(pending.tool.map { " · \($0)" } ?? "")")
                    .font(.footnote.bold())
                Spacer()
                Text(pending.since, style: .timer).font(.caption2.monospacedDigit())
            }
            if let summary = pending.summary {
                Text(summary).font(.caption.monospaced()).lineLimit(3)
            }
            if pending.stale {
                Text("오래된 요청일 수 있습니다(터미널에서 이미 처리했을 수 있음).")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(pending.stale ? 0.06 : 0.14), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct StatusPill: View {
    let status: SessionStatus

    var body: some View {
        Text(label)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch status {
        case .idle: "입력 대기"
        case .working: "작업 중"
        case .waitingPermission: "승인 요청"
        case .waitingQuestion: "질문"
        case .compacting: "압축 중"
        case .ended: "종료"
        }
    }

    private var color: Color {
        switch status {
        case .idle: .gray
        case .working: .blue
        case .waitingPermission, .waitingQuestion: .orange
        case .compacting: .purple
        case .ended: .secondary
        }
    }
}

// MARK: - Buttons

struct ButtonGrid: View {
    let connection: MacConnection
    @State private var running: Set<String> = []
    @State private var toast: (text: String, ok: Bool)?

    var body: some View {
        ScrollView {
            if connection.buttons.isEmpty {
                ContentUnavailableView(
                    "버튼 없음",
                    systemImage: "square.grid.3x3",
                    description: Text("Mac의 ~/Library/Application Support/ClaudeDeck/buttons.json에 버튼을 등록하세요.")
                )
                .padding(.top, 40)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: connection.columns), spacing: 12) {
                ForEach(connection.buttons) { b in
                    DeckKey(button: b, running: running.contains(b.id)) { press(b) }
                        .accessibilityIdentifier("deckKey.\(b.id)")
                        .disabled(!connection.state.isConnected || running.contains(b.id))
                }
            }
            .padding()
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Label(toast.text, systemImage: toast.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .foregroundStyle(toast.ok ? Color.green : Color.red)
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("buttonToast")
            }
        }
        .animation(.default, value: toast?.text)
        .sensoryFeedback(.impact, trigger: running)
    }

    private func press(_ b: ButtonInfo) {
        running.insert(b.id)
        Task {
            let r = await connection.press(b.id)
            running.remove(b.id)
            toast = (r.ok ? "\(b.title) 완료" : "\(b.title): \(r.message ?? "실패")", r.ok)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            toast = nil
        }
    }
}

struct DeckKey: View {
    let button: ButtonInfo
    let running: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 18)
                .fill(Color(hex: button.color) ?? .accentColor)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    VStack(spacing: 8) {
                        if running {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: button.symbol ?? "square.fill").font(.title)
                        }
                        Text(button.title)
                            .font(.caption.weight(.semibold))
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .multilineTextAlignment(.center)
                    }
                    .padding(8)
                    .foregroundStyle(.white)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(button.title)
    }
}

extension Color {
    /// `#RRGGBB`
    init?(hex: String?) {
        guard var s = hex?.trimmingCharacters(in: .whitespaces) else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}
