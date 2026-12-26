import DesignSystem
import MediaServerKit
import SwiftUI

/// 单个媒体库仍使用原来的分页、磁盘快照和进度校验。
struct LibraryGridView: View {
    let library: EmbyItem
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.embyClient) private var client
    @Environment(\.embyServerID) private var serverID
    @Environment(\.libraryLayout) private var layout
    @AppStorage("library.sort") private var sort: EmbyClient.Sort = .dateAdded
    @AppStorage("library.descending") private var descending = true

    private var list: LibraryList? {
        guard let client, let serverID else { return nil }
        return model.libraryStore.list(for: LibraryListKey(serverID: serverID, libraryID: library.id,
                                                           sort: sort, descending: descending), client: client)
    }

    var body: some View {
        let list = self.list
        let items = list?.items ?? []
        let triggers = Set(items.suffix(10).map(\.id))
        VStack(alignment: .leading, spacing: 0) {
            if let server = model.server(serverID) {
                ServerHeader(server: server, ready: true, solid: true, insideLibrary: true,
                             refresh: { Task { await list?.refresh() } })
                    .padding(.horizontal, -layout.pad)
            }
            HStack(spacing: 11) {
                IconAction("chevron.left", "返回服务器首页") { browse.back() }
                Text(library.displayName).font(.system(size: 23, weight: .semibold))
                if let total = list?.total { Text("\(total) 部").foregroundStyle(Pixon.muted) }
                Spacer()
                Menu {
                    ForEach(EmbyClient.Sort.allCases, id: \.self) { s in
                        Button { sort = s } label: {
                            if sort == s { Label(s.title, systemImage: "checkmark") }
                            else { Text(s.title) }
                        }
                    }
                } label: { Text(sort.title).font(.system(size: 14)) }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help("所有单独媒体库共用此排序方式")
                IconAction(descending ? "arrow.down" : "arrow.up", descending ? "降序" : "升序") { descending.toggle() }
            }.frame(height: 86)
            ScrollView {
                LazyVGrid(columns: layout.columns(layout.posterCount), spacing: 26) {
                    if let serverID {
                        ForEach(items) { item in
                            let episode = model.server(serverID)?.inventory.updates.first { $0.episode.item.seriesId == item.id }
                            MediaPoster(source: LibraryMatch(serverID: serverID, item: item),
                                        subtitle: episode?.episode.item.updatedText, progress: true)
                                .onAppear { if triggers.contains(item.id) { Task { await list?.loadMore() } } }
                        }
                    }
                }
                .padding(.bottom, 28)
                if list?.isLoadingFirstPage == true || list?.isLoadingMore == true {
                    ProgressView().frame(maxWidth: .infinity).padding()
                } else if !items.isEmpty, let list, list.hasMore {
                    Button("加载更多") { Task { await list.loadMore() } }
                        .buttonStyle(PixonButton()).padding(.bottom, 24)
                }
            }
            .scrollIndicators(.never).id("\(sort.rawValue)-\(descending)")
            .overlay {
                if let error = list?.errorMessage {
                    ContentUnavailableView {
                        Label("加载失败", systemImage: "wifi.exclamationmark")
                    } description: { Text(error) } actions: {
                        Button("重试") { Task { await list?.refresh() } }.buttonStyle(PixonButton())
                    }
                } else if list?.isConfirmedEmpty == true {
                    ContentUnavailableView("这个媒体库是空的", systemImage: "film.stack")
                }
            }
        }
        .padding(.horizontal, layout.pad).background(Pixon.base)
        .task(id: "\(sort.rawValue)-\(descending)-\(model.watchProgressRevision)") {
            await list?.revalidate(progressRevision: model.watchProgressRevision)
        }
    }
}
