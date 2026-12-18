import DeckClientCore
import DeckProtocol
import SwiftUI
import VisionKit

struct PairingView: View {
    let model: DeckModel
    let initialLink: PairingLink?
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var link: PairingLink?
    @State private var parseError: String?
    @State private var cfClientId = ""
    @State private var cfClientSecret = ""
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                if link == nil {
                    if QRScanner.isAvailable {
                        Section("QR 스캔") {
                            QRScanner { scanned in accept(scanned) }
                                .frame(height: 280)
                                .listRowInsets(EdgeInsets())
                        }
                    }
                    Section {
                        TextField("claudedeck://pair?…", text: $text, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())
                            .accessibilityIdentifier("pairLinkField")
                        Button("붙여 넣은 링크 사용") { accept(text) }.disabled(text.isEmpty)
                            .accessibilityIdentifier("usePairLink")
                    } header: {
                        Text("또는 링크 붙여 넣기")
                    } footer: {
                        if let parseError { Text(parseError).foregroundStyle(.red) }
                    }
                } else if let link {
                    Section("Mac") {
                        LabeledContent("이름", value: link.agentName)
                        if let ts = link.tailscale { LabeledContent("Tailscale", value: ts.description) }
                        if let cf = link.tunnelHost { LabeledContent("Cloudflare", value: cf) }
                    }
                    if link.tunnelHost != nil {
                        Section {
                            TextField("CF-Access-Client-Id", text: $cfClientId)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            SecureField("CF-Access-Client-Secret", text: $cfClientSecret)
                        } header: {
                            Text("Cloudflare Access 서비스 토큰 (선택)")
                        } footer: {
                            Text("터널 경로에만 씁니다. 이 iPhone의 Keychain에만 저장됩니다.")
                        }
                    }
                    Section {
                        Button {
                            Task { await pair(link) }
                        } label: {
                            HStack {
                                Text("페어링")
                                if busy { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("pairButton")
                    } footer: {
                        if let failure { Text(failure).foregroundStyle(.red) }
                    }
                }
            }
            .navigationTitle("Mac 추가")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
            }
            .onAppear { if let initialLink { link = initialLink } }
        }
    }

    private func accept(_ s: String) {
        do {
            link = try PairingLink(parsing: s)
            parseError = nil
        } catch {
            parseError = "Claude Deck 페어링 링크가 아닙니다."
        }
    }

    private func pair(_ link: PairingLink) async {
        busy = true
        failure = nil
        defer { busy = false }
        let token = cfClientId.isEmpty || cfClientSecret.isEmpty
            ? nil : AccessToken(clientId: cfClientId.trimmingCharacters(in: .whitespaces),
                                clientSecret: cfClientSecret.trimmingCharacters(in: .whitespaces))
        do {
            _ = try await model.pair(link, deviceName: UIDevice.current.name, accessToken: token)
            dismiss()
        } catch {
            failure = "\(error)"
        }
    }
}

/// VisionKit QR scanner. Unavailable on the simulator: the paste field covers that.
struct QRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    @MainActor static var isAvailable: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighlightingEnabled: true
        )
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        private var done = false

        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for item in items {
                if case .barcode(let b) = item, let s = b.payloadStringValue, s.hasPrefix("claudedeck://") {
                    done = true
                    scanner.stopScanning()
                    onCode(s)
                    return
                }
            }
        }
    }
}

struct MacSettingsView: View {
    let model: DeckModel
    let record: MacRecord
    @Environment(\.dismiss) private var dismiss
    @State private var cfClientId = ""
    @State private var cfClientSecret = ""
    @State private var confirmRemove = false

    var body: some View {
        NavigationStack {
            Form {
                Section("연결") {
                    LabeledContent("Tailscale", value: record.tailscale?.description ?? "없음")
                    LabeledContent("Cloudflare", value: record.tunnelHost ?? "없음")
                }
                if record.tunnelHost != nil {
                    Section {
                        TextField("CF-Access-Client-Id", text: $cfClientId)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("CF-Access-Client-Secret", text: $cfClientSecret)
                        Button("저장") {
                            let token = cfClientId.isEmpty || cfClientSecret.isEmpty
                                ? nil : AccessToken(clientId: cfClientId, clientSecret: cfClientSecret)
                            try? model.setAccessToken(token, for: record.agentId)
                            dismiss()
                        }
                    } header: {
                        Text("Cloudflare Access 서비스 토큰")
                    } footer: {
                        Text("비워 두고 저장하면 지웁니다.")
                    }
                }
                Section {
                    Button("이 Mac 삭제", role: .destructive) { confirmRemove = true }
                } footer: {
                    Text("이 iPhone의 키를 지웁니다. Mac 메뉴 막대에서도 기기를 해제하세요.")
                }
            }
            .navigationTitle(record.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { dismiss() } } }
            .onAppear {
                if let t = model.accessToken(for: record.agentId) {
                    cfClientId = t.clientId
                    cfClientSecret = t.clientSecret
                }
            }
            .confirmationDialog("이 Mac을 삭제할까요?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("삭제", role: .destructive) {
                    model.remove(record.agentId)
                    dismiss()
                }
            }
        }
    }
}
