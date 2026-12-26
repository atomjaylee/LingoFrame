import DesignSystem
import SwiftUI
import Workspace

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var terminating = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        model.activeSession?.close()
        guard let pending = PlaybackSession.pendingReport else { return .terminateNow }
        terminating = true
        Task {
            await pending.value
            finishTermination()
        }
        // 从主队列请求退出时，系统会进入嵌套的模态循环，不能依靠同一队列执行超时回调。
        let timeout = Timer(timeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishTermination() }
        }
        RunLoop.main.add(timeout, forMode: .modalPanel)
        RunLoop.main.add(timeout, forMode: .default)
        return .terminateLater
    }

    private func finishTermination() {
        guard terminating else { return }
        terminating = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}

@main
struct ELEnglishApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private var model: AppModel { delegate.model }

    var body: some Scene {
        WindowGroup("Pixon", id: "main") {
            RootView()
                .appEnvironment(model)
                // 隐藏的原生标题栏仍算 28 点，连同内容区最小高度共 640 点。
                .frame(minWidth: 1000, minHeight: 612)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands { AppCommands(model: model) }

        WindowGroup("面板", id: WorkspaceWindows.floatingPanel, for: String.self) { $panelID in
            FloatingPanelView(panelID: panelID)
                .environment(model.activeSession)
                .appEnvironment(model)
                .toolbar(.hidden, for: .windowToolbar)
                .ignoresSafeArea(.container, edges: panelID == PanelIDs.transcript ? .top : [])
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 360, height: 520)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView()
                .appEnvironment(model)
        }
    }
}

/// 所有窗口共用的环境：数据模型、主题、布局、面板注册中心。
struct AppEnvironment: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        let theme = model.themeStore.current
        content
            .environment(model)
            .environment(model.themeStore)
            .environment(model.layoutStore)
            .environment(model.panels)
            .environment(\.theme, theme)
            .tint(theme.colors.ink.color)
            .foregroundStyle(theme.colors.ink.color)
            .preferredColorScheme(theme.colorScheme)
            .modifier(ForcedColorScheme(scheme: theme.colorScheme))
            .onChange(of: theme.id, initial: true) { model.applyAppearance() }
    }
}

/// 主题指定了深色或浅色时，直接写进环境，保证令牌按主题的外观取值，不受窗口外观同步时机的影响。
private struct ForcedColorScheme: ViewModifier {
    let scheme: ColorScheme?

    func body(content: Content) -> some View {
        if let scheme { content.environment(\.colorScheme, scheme) } else { content }
    }
}

extension View {
    func appEnvironment(_ model: AppModel) -> some View {
        modifier(AppEnvironment(model: model))
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MainShell()
        .background(Theme.standard.colors.bgBase.color.ignoresSafeArea())
        .toolbar(.hidden, for: .windowToolbar)
        // 从访达打开的视频文件交给播放窗口，主窗口不重复打开。
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL { url in
            if url.isFileURL { model.showPlayer(.local(url), using: openWindow) }
        }
    }
}
