import Foundation
import Testing
@testable import Workspace

private let registered: Set<String> = [PanelIDs.mediaInfo, PanelIDs.episodes, PanelIDs.playbackDebug]

private let desktop = CGRect(x: 65, y: 0, width: 1855, height: 1055)
private let uhd = CGSize(width: 3840, height: 2160)

@Test func playerWidthDoesNotDependOnResolution() {
    for width in [1280.0, 1920, 3840] {
        let video = CGSize(width: width, height: width * 9 / 16)
        let frame = VideoWindowSizing.frame(for: video, in: desktop)
        #expect(frame.size == CGSize(width: 1206, height: 678))
        #expect(abs(frame.midX - desktop.midX) <= 0.5)
    }
    #expect(VideoWindowSizing.frame(for: CGSize(width: 1920, height: 804), in: desktop).size
            == CGSize(width: 1206, height: 505))
}

@Test func cornerDragNeverReversesOrDependsOnIntermediateFrames() {
    let start = CGSize(width: 1094, height: 615)
    for corner in [CGPoint.zero, CGPoint(x: 1094, y: 0), CGPoint(x: 0, y: 615), CGPoint(x: 1094, y: 615)] {
        var drag = VideoWindowSizing.Drag(start: start, pointer: corner)
        for slope in [0.0, 0.25, 0.75, 1.0, 1.4] {
            var previous = start
            for i in 1...120 {
                let requested = CGSize(width: start.width + Double(i), height: start.height + Double(i) * slope)
                let next = drag.size(for: requested, video: uhd, screen: desktop.size)
                #expect(next.width >= previous.width && next.width - previous.width <= 2)
                #expect(abs(next.height - next.width * 9 / 16) <= 0.5)
                previous = next
            }
            #expect(drag.size(for: start, video: uhd, screen: desktop.size) == start)
        }
    }
}

@Test func playerResizeHonorsStraightEdgesAndLimits() {
    let start = CGSize(width: 960, height: 540)
    var right = VideoWindowSizing.Drag(start: start, pointer: CGPoint(x: 960, y: 200))
    var bottom = VideoWindowSizing.Drag(start: start, pointer: CGPoint(x: 480, y: 0))
    #expect(right.size(for: CGSize(width: 1280, height: 540), video: uhd, screen: desktop.size) == CGSize(width: 1280, height: 720))
    #expect(bottom.size(for: CGSize(width: 960, height: 450), video: uhd, screen: desktop.size) == CGSize(width: 800, height: 450))
    #expect(right.size(for: CGSize(width: 550, height: 520), video: uhd, screen: desktop.size) == CGSize(width: 720, height: 405))
    let portrait = CGSize(width: 1080, height: 1920)
    #expect(right.size(for: start, video: portrait, screen: desktop.size) == start)
}

@Test func systemDragInfersTheHandleOnlyOnce() {
    let start = CGSize(width: 960, height: 540)
    var bottom = VideoWindowSizing.Drag(start: start, pointer: nil)
    _ = bottom.size(for: start, video: uhd, screen: desktop.size)
    _ = bottom.size(for: CGSize(width: 960, height: 552), video: uhd, screen: desktop.size)
    #expect(bottom.size(for: CGSize(width: 981, height: 630), video: uhd, screen: desktop.size) == CGSize(width: 1120, height: 630))
    var corner = VideoWindowSizing.Drag(start: start, pointer: nil)
    let end = CGSize(width: 1040, height: 600)
    #expect(corner.size(for: end, video: uhd, screen: desktop.size).width == 1046)
    _ = corner.size(for: CGSize(width: 980, height: 540), video: uhd, screen: desktop.size)
    #expect(corner.size(for: end, video: uhd, screen: desktop.size).width == 1046)
}

@Test func playerRemembersManualWidthAndFitsSmallerDisplays() {
    #expect(VideoWindowSizing.frame(for: uhd, in: desktop, preferredWidth: 992).size == CGSize(width: 992, height: 558))
    let small = CGRect(x: -1280, y: 25, width: 1280, height: 695)
    let frame = VideoWindowSizing.frame(for: uhd, in: small, preferredWidth: 2000, previous: desktop)
    #expect(small.contains(frame))
    #expect(abs(frame.width / frame.height - 16 / 9) < 0.01)
    #expect(VideoWindowSizing.frame(for: .zero, in: desktop) == .zero)
    #expect(VideoWindowSizing.frame(for: uhd, in: .zero) == .zero)
    let portrait = VideoWindowSizing.frame(for: CGSize(width: 1080, height: 1920), in: desktop)
    #expect(desktop.contains(portrait))
    #expect(portrait.width == 720)
}

@Test func studyPanelHasRoomBesidePlayerWithoutChangingDefaultWidth() {
    let original = VideoWindowSizing.frame(for: uhd, in: desktop)
    let frame = VideoWindowSizing.frame(for: uhd, in: desktop, previous: original, panelWidth: 340)
    #expect(frame.width == original.width)
    #expect(frame.maxX + 348 <= desktop.maxX)
    for visible in [desktop, CGRect(x: -1280, y: 25, width: 1280, height: 700)] {
        let limited = VideoWindowSizing.frame(for: uhd, in: visible, preferredWidth: 1550, panelWidth: 340)
        #expect(visible.contains(limited))
        #expect(limited.maxX + 348 <= visible.maxX)
    }
}

@Test func showMoveHideKeepsPanelsInOnePlace() {
    var layout = WorkspaceLayout()
    layout.show(PanelIDs.mediaInfo, defaultPlacement: .trailing)
    #expect(layout.placement(of: PanelIDs.mediaInfo) == .trailing)
    #expect(layout.isShown(PanelIDs.mediaInfo, registered: registered))

    layout.move(PanelIDs.mediaInfo, to: .bottom)
    #expect(layout.placement(of: PanelIDs.mediaInfo) == .bottom)
    #expect(layout.dock(.trailing).panels.isEmpty)
    #expect(layout.dock(.bottom).selected == PanelIDs.mediaInfo)

    layout.move(PanelIDs.mediaInfo, to: .floating)
    #expect(layout.floating == [PanelIDs.mediaInfo])
    #expect(layout.dock(.bottom).panels.isEmpty)

    layout.hide(PanelIDs.mediaInfo)
    #expect(layout.placement(of: PanelIDs.mediaInfo) == nil)
}

@Test func hiddenDockAndUnregisteredPanelsAreNotShown() {
    var layout = LayoutPreset.study.layout
    // 剧本面板还没注册，不显示，但保留在布局里。
    #expect(layout.visiblePanels(in: .trailing, registered: registered) == [PanelIDs.episodes])
    #expect(layout.dock(.trailing).panels.contains(PanelIDs.transcript))

    layout.setDockVisible(false, .trailing)
    #expect(layout.visiblePanels(in: .trailing, registered: registered).isEmpty)
    #expect(!layout.isShown(PanelIDs.episodes, registered: registered))

    layout.toggle(PanelIDs.episodes, defaultPlacement: .leading, registered: registered)
    #expect(layout.dock(.trailing).isVisible)
    #expect(layout.dock(.trailing).selected == PanelIDs.episodes)
}

@Test func sizesAreClamped() {
    var layout = WorkspaceLayout()
    layout.setSize(5_000, for: .trailing)
    #expect(layout.dock(.trailing).size == 700)
    layout.setSize(10, for: .bottom)
    #expect(layout.dock(.bottom).size == 120)
}

@Test func layoutJSONIsReadable() throws {
    let data = try JSONEncoder().encode(LayoutPreset.debug.layout)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let docks = try #require(object["docks"] as? [String: Any])
    #expect(Set(docks.keys) == ["trailing", "bottom"])
}

@MainActor
@Test func storePersistsLayoutAndPresets() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = LayoutStore(directory: dir)
    #expect(store.layout == LayoutStore.defaultPreset.layout)

    store.apply(.debug)
    store.layout.setSize(250, for: .bottom)
    let preset = store.saveCurrentAsPreset(named: "我的")
    store.flush()

    let reloaded = LayoutStore(directory: dir)
    #expect(reloaded.layout.dock(.bottom).size == 250)
    #expect(reloaded.userPresets.map(\.name) == ["我的"])

    reloaded.deletePreset(preset.id)
    #expect(LayoutStore(directory: dir).userPresets.isEmpty)
}
