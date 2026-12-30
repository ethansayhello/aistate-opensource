import AppKit
import SwiftUI

struct DesktopFeedbackForm: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var message: String
    @Binding var contact: String
    let sending: Bool
    let submitted: Bool
    let valid: Bool
    let failure: String?
    let submit: () -> Void
    @State private var editing = false
    @FocusState private var contactFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                DesktopLogo().frame(width: 44, height: 44)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                Text(tr("产品反馈")).font(.system(size: 20, weight: .bold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(DesktopActionStyle(appearance: .quiet))
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(tr("关闭反馈窗口")).help(tr("关闭（Esc）")).disabled(sending)
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
            .background(DesktopStyle.banner)

            if submitted {
                Label(tr("反馈已提交，谢谢你的建议！"), systemImage: "checkmark.circle.fill")
                    .font(.title3.weight(.medium)).foregroundStyle(DesktopStyle.success)
                    .padding(.vertical, 32)
            } else {
                form.disabled(sending)
            }
            Divider()
            HStack(spacing: 12) {
                if sending { ProgressView().controlSize(.small) }
                Spacer()
                if submitted {
                    Button(tr("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button(tr("取消")) { dismiss() }.buttonStyle(DesktopActionStyle()).disabled(sending)
                    Button(action: submit) {
                        Label(sending ? tr("提交中…") : tr("提交反馈"), systemImage: "paperplane.fill")
                            .padding(.horizontal, 6).padding(.vertical, 3)
                    }
                    .buttonStyle(.borderedProminent).disabled(!valid || sending)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
            .background(DesktopStyle.surface)
        }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
        .background(DesktopStyle.canvas)
        .tint(DesktopStyle.blue)
        .environment(\.colorScheme, .light)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(tr("问题或建议")).font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("\(message.utf16.count) / 2000").monospacedDigit()
                        .foregroundStyle(message.utf16.count > 2000 ? Color.red : Color.secondary)
                }
                FeedbackEditor(text: $message, editing: $editing)
                    .padding(.vertical, 7)
                    .frame(height: 146)
                    .overlay(alignment: .topLeading) {
                        if message.isEmpty && !editing {
                            Text(tr("描述遇到的问题，或分享你的改进建议…"))
                                .font(.system(size: 14)).foregroundStyle(.secondary)
                                .padding(13).allowsHitTesting(false)
                        }
                    }
                    .modifier(DesktopCard(selected: editing))
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(tr("联系方式")).font(.system(size: 14, weight: .semibold))
                    Text(tr("选填")).font(.caption).foregroundStyle(.secondary)
                    if contact.utf16.count > 120 {
                        Text(tr("最多 120 个字符")).font(.caption).foregroundStyle(.red)
                    }
                }
                TextField(tr("邮箱、微信号或手机号"), text: $contact)
                    .font(.system(size: 14)).textFieldStyle(.plain).focused($contactFocused)
                    .padding(.horizontal, 13).frame(height: 42)
                    .modifier(DesktopCard(selected: contactFocused))
            }
            if let failure { Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
    }
}

// Keep padding inside the scrolling document so the first line and IME marks
// have room even when the insertion point scrolls back to the top.
private struct FeedbackEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var editing: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 13, height: 5)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.isHorizontallyResizable = false
        editor.setAccessibilityLabel(tr("问题或建议"))
        editor.string = text
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.isEditable = context.environment.isEnabled
        if !editor.hasMarkedText(), editor.string != text { editor.string = text }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: FeedbackEditor
        init(_ parent: FeedbackEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { parent.text = editor.string }
        }
        func textDidBeginEditing(_ notification: Notification) { parent.editing = true }
        func textDidEndEditing(_ notification: Notification) { parent.editing = false }
    }
}
