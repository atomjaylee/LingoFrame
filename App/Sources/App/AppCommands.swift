import DesignSystem
import SwiftUI
import Workspace

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("面板") {
            PanelsMenuContent()
                .environment(model.layoutStore)
                .environment(model.panels)
        }
        CommandGroup(after: .toolbar) {
            ThemeMenu(store: model.themeStore)
        }
    }
}

private struct ThemeMenu: View {
    @Bindable var store: ThemeStore

    var body: some View {
        Picker("外观", selection: $store.appearance) {
            ForEach(ThemeAppearance.allCases, id: \.self) { appearance in
                Text(appearance.title).tag(appearance)
            }
        }
    }
}
