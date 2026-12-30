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
