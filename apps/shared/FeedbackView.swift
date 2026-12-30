import SwiftUI

struct FeedbackView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var contact = ""
    @State private var sending = false
    @State private var submitted = false
    @State private var failure: String?
    @State private var requestID = UUID()
    @State private var address: String
    private let destinations: [String]

    init(peers: [PairedDevice] = []) {
        let addresses = Set(peers.map { $0.relay.absoluteString }).sorted()
        destinations = addresses.isEmpty ? [Relay.defaultAddress] : addresses
        _address = State(initialValue: destinations[0])
    }

    private var valid: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            message.utf16.count <= 2000 && contact.utf16.count <= 120
    }

    var body: some View {
        #if os(macOS)
        DesktopFeedbackForm(message: $message, contact: $contact,
                            sending: sending, submitted: submitted, valid: valid,
                            failure: failure, submit: { Task { await send() } })
            .interactiveDismissDisabled(sending)
            .onChange(of: message) { _ in edited() }
            .onChange(of: contact) { _ in edited() }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label(tr("产品反馈"), systemImage: "bubble.left.and.text.bubble.right")
                    .font(.title2.bold()).foregroundStyle(Color.accentColor)
                if submitted {
                    Label(tr("反馈已提交，谢谢你的建议！"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).padding(.vertical, 24)
                } else {
                    fields.disabled(sending)
                    if let failure {
                        Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                }
                HStack {
                    Button(submitted ? tr("完成") : tr("取消")) { dismiss() }
                        .buttonStyle(.bordered).disabled(sending)
                    Spacer()
                    if !submitted {
                        Button(sending ? tr("提交中…") : tr("提交反馈")) { Task { await send() } }
                            .buttonStyle(.borderedProminent).disabled(!valid || sending)
                            #if targetEnvironment(simulator)
                            .accessibilityIdentifier("feedback.submit." + address)
                            #endif
                    }
                }.controlSize(.large)
            }
            .padding(24)
        }
        .scrollDismissesKeyboard(.interactively)
        .presentationDetents([.large])
        .interactiveDismissDisabled(sending)
        .onChange(of: message) { edited() }
        .onChange(of: contact) { edited() }
        .onChange(of: address) { edited() }
        #endif
    }

    #if os(iOS)
    private var fields: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(tr("问题或建议")).font(.headline)
                    Spacer()
                    Text("\(message.utf16.count) / 2000").font(.caption)
                        .foregroundStyle(message.utf16.count > 2000 ? Color.red : Color.secondary)
                }
                TextEditor(text: $message)
                    .accessibilityLabel(tr("问题或建议"))
                    .scrollContentBackground(.hidden).padding(6).frame(height: 138)
                    .background(.background, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.35)))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(tr("联系方式（选填）")).font(.headline)
                TextField(tr("邮箱、微信号或手机号"), text: $contact)
                    .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                if contact.utf16.count > 120 {
                    Text(tr("联系方式最多 120 个字符")).font(.caption).foregroundStyle(.red)
                }
            }
            if destinations.count > 1 {
                Picker(tr("反馈目标"), selection: $address) {
                    ForEach(destinations, id: \.self) { Text($0).tag($0) }
                }
            }
        }
    }

    #endif

    private func edited() {
        failure = nil
        requestID = UUID()
    }

    @MainActor private func send() async {
        guard valid, !sending, !submitted else { return }
        sending = true
        failure = nil
        defer { sending = false }
        do {
            let relay = try Relay(address)
            #if os(macOS)
            let platform = "mac"
            #else
            let platform = "iphone"
            #endif
            let credential = try await relay.credential(platform: platform)
            let payload = ["message": message, "contact": contact, "requestId": requestID.uuidString]
            let result = try await relay.request(Relay.ResultFlag.self, "feedback", method: "POST",
                credential: credential, body: SyncCodec.encode(payload))
            submitted = result.ok
            if !result.ok { failure = tr("提交失败，请稍后重试。") }
        } catch {
            failure = tr("暂时无法提交，请检查网络或稍后重试。")
        }
    }
}
