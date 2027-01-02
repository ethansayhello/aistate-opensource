import SwiftUI
#if !os(macOS)
import WidgetKit
#endif

struct LanguagePicker: View {
    @AppStorage(Language.key, store: Language.defaults) private var choice = "auto"

    var body: some View {
        Picker(selection: $choice) {
            Text(tr("跟随系统")).tag("auto")
            Text("简体中文").tag("zh")
            Text("English").tag("en")
        } label: {
            Label(tr("语言"), systemImage: "globe")
        }
        .accessibilityIdentifier("settings.language")
        #if os(watchOS)
        .pickerStyle(.navigationLink)
        #else
        .pickerStyle(.menu)
        #endif
        #if !os(macOS)
        .onChange(of: choice) { _, _ in WidgetCenter.shared.reloadAllTimelines() }
        #endif
    }
}

struct AppVersionLabel: View {
    @AppStorage(Language.key, store: Language.defaults) private var language = "auto"

    var body: some View {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        let title = Language.resolve(language) == "en" ? "Version" : "版本"
        Text(verbatim: "\(title) \(version) (\(build))")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("app.version")
    }
}
