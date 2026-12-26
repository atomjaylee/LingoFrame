import DesignSystem
import MediaServerKit
import SwiftUI

/// 只有一个命中时给出直接续播入口。剧集始终把单集编号交给现有播放会话。
struct SearchResultCard: View {
    let source: LibraryMatch
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout

    var body: some View {
        let parent = browse.index.parent(of: source)
        let resume = browse.resumed(source) ?? source
        HStack(spacing: 32) {
            Button { browse.detail(source) } label: {
                MediaArtwork(url: source.image(in: model, width: 960), pixels: 960)
                    .frame(width: min(layout.content * 0.36, 398))
            }.buttonStyle(ClickablePlainButtonStyle()).accessibilityLabel(source.item.displayName)
            VStack(alignment: .leading, spacing: 16) {
                Text(source.item.displayName).font(.system(size: 29, weight: .bold)).lineLimit(2)
                HStack(spacing: 12) {
                    Text(source.item.metadata).lineLimit(1)
                    if browse.scope == nil, let server = model.server(parent.serverID) { SourceLink(server: server) }
                }.font(.system(size: 14)).foregroundStyle(Pixon.muted)
                HStack(spacing: 12) {
                    if resume.item.isPlayable { HeroPlayButton(source: resume, height: 40) }
                    Button("影片详情") { browse.detail(source) }.buttonStyle(PixonButton(height: 40, radius: 20))
                }
            }
            Spacer(minLength: 0)
        }
    }
}
