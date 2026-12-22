import DesignSystem
import PlaybackKit
import SwiftUI
import UniformTypeIdentifiers
import Workspace

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            OpenLocalVideoButton(model: model)
        }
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

/// 打开本地视频文件，不需要 Emby，方便测试播放。
private struct OpenLocalVideoButton: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("打开本地视频…") {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
            if let iso = UTType(filenameExtension: "iso") { panel.allowedContentTypes.append(iso) }
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = true
            panel.message = "选择视频、原盘 ISO，或包含 BDMV 的蓝光文件夹"
            if panel.runModal() == .OK, let url = panel.url {
                if url.hasDirectoryPath, LocalDiscFolder.root(of: url) == nil {
                    let alert = NSAlert()
                    alert.messageText = "这不是蓝光原盘文件夹"
                    alert.informativeText = "请选择包含 BDMV 的文件夹。"
                    alert.runModal()
                    return
                }
                model.showPlayer(.local(url), using: openWindow)
            }
        }
        .keyboardShortcut("o")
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
