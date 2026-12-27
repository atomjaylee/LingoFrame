import DesignSystem
import MediaServerKit
import SwiftUI

/// 只有一个命中时给出直接续播入口。剧集始终把单集编号交给现有播放会话。
struct SearchResultCard: View {
    let source: LibraryMatch
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @State private var showsVersions = false

    var body: some View {
        let parent = browse.index.parent(of: source)
        let resume = browse.resumed(source) ?? source
        let versions = browse.scope == nil ? browse.versions(for: source) : []
        let spoken = source.item.spokenTitle(server: model.server(source.serverID)?.name)
        HStack(spacing: 32) {
            Button { browse.detail(source) } label: {
                MediaArtwork(url: source.image(in: model, width: 960), pixels: 960)
                    .frame(width: min(layout.content * 0.36, 398))
            }.buttonStyle(ClickablePlainButtonStyle()).accessibilityLabel(spoken + "，查看详情")
            VStack(alignment: .leading, spacing: 16) {
                Text(source.item.displayName).font(.system(size: 29, weight: .bold)).lineLimit(2)
                HStack(spacing: 12) {
                    Text(source.item.metadata).lineLimit(1)
                    if browse.scope == nil, let server = model.server(parent.serverID) { SourceLink(server: server) }
                }.font(.system(size: 14)).foregroundStyle(Pixon.muted)
                HStack(spacing: 12) {
                    if resume.item.isPlayable { HeroPlayButton(source: resume, height: 40) }
                    Button("影片详情") { browse.detail(source) }.buttonStyle(PixonButton(height: 40, radius: 20))
                        .accessibilityLabel(spoken + "，影片详情")
                    if versions.count > 1 {
                        Button { showsVersions = true } label: {
                            HStack(spacing: 6) {
                                Text("\(versions.count) 个片源")
                                Image(systemName: "chevron.down").font(.caption)
                            }
                        }
                        .buttonStyle(PixonButton(height: 40, padding: 14, radius: 20))
                        .accessibilityLabel("比较\(source.item.cardTitle)的 \(versions.count) 个片源")
                        .help("比较观看进度，选择片源查看详情")
                        .popover(isPresented: $showsVersions, arrowEdge: .bottom) {
                            EditionPicker(choices: versions, current: parent, title: "选择要查看的片源") { version in
                                showsVersions = false
                                browse.detail(version)
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }
}
