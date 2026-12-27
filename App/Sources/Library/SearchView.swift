import DesignSystem
import LearningCore
import MediaServerKit
import SwiftUI

struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @State private var results: [LibraryMatch] = []
    @State private var isSearching = false
    @State private var searchResults = LibrarySearchResults()
    @State private var retryRevision = 0
    @State private var reconnecting = false
    @State private var completed: Request?
    @State private var clip: StudyNote?
    @FocusState private var focused: Bool

    private struct Request: Hashable {
        let term: String
        let scope: String?
        let online: [String]
        let revision: Int
    }

    private var request: Request {
        Request(term: browse.searchTerm.trimmingCharacters(in: .whitespacesAndNewlines), scope: browse.searchScope,
                online: model.servers.filter { $0.state == .online }.map(\.id), revision: retryRevision)
    }

    var body: some View {
        let current = request
        let limited = model.server(current.scope)
        let targets = model.servers.filter { limited == nil || $0.id == limited?.id }
        let unavailable = targets.filter { $0.state == .offline || searchResults.failed.contains($0.id) }
        let connecting = reconnecting || targets.contains { $0.state == .idle }
        let sentences = matchingSentences(current)
        let emptyResult = !current.term.isEmpty && results.isEmpty && sentences.isEmpty && !isSearching && completed == current
        VStack(alignment: .leading, spacing: 0) {
            searchBar
            HStack(spacing: 8) {
                if let limited {
                    EmbySymbol(size: 16)
                    Text("只查 \(limited.name) 的影片与剧集")
                    Spacer()
                    if !emptyResult {
                        Button { browse.searchScope = nil } label: { Label("搜索全部服务器", systemImage: "arrow.up.right") }
                            .foregroundStyle(Pixon.accent)
                    }
                } else {
                    Image(systemName: "magnifyingglass")
                    Text("跨服搜索影片、剧集和收藏台词")
                    Spacer()
                }
                if connecting {
                    ProgressView().controlSize(.small)
                    Text("正在连接服务器…")
                } else if !unavailable.isEmpty && !emptyResult {
                    Button { retry(unavailable) } label: {
                        Label(unavailable.map(\.name).joined(separator: "、") + " 搜索失败，重试", systemImage: "arrow.clockwise")
                    }.foregroundStyle(Pixon.accent)
                }
            }
            .font(.system(size: 13)).foregroundStyle(Pixon.muted).lineLimit(1)
            .buttonStyle(ClickablePlainButtonStyle()).padding(.bottom, 16)
                .overlay(alignment: .bottom) { Divider() }.padding(.bottom, 20)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 23) {
                    if current.term.isEmpty {
                        let recent = browse.resume.filter { current.scope == nil || $0.serverID == current.scope }
                        if recent.isEmpty {
                            ContentUnavailableView("搜索影片与剧集", systemImage: "magnifyingglass",
                                                   description: Text("输入片名或英文名。")).frame(height: 350)
                        } else {
                            SectionTitle("最近观看")
                            LazyVGrid(columns: layout.columns(layout.landscapeCount), spacing: 22) {
                                ForEach(recent.prefix(layout.landscapeCount * 2)) { entry in
                                    ResumeTile(source: entry, showSource: current.scope == nil)
                                }
                            }
                        }
                    } else if emptyResult && !connecting {
                        empty(current, unavailable: unavailable, total: targets.count)
                    } else if results.isEmpty && sentences.isEmpty {
                        SearchWaitMessage(connecting: connecting).padding(.top, layout.height * 0.18)
                    } else {
                        matches("电影", kind: .movie)
                        matches("剧集", kind: .series)
                        if !sentences.isEmpty {
                            SectionTitle("收藏台词")
                            ForEach(sentences) { note in
                                NoteLine(note: note, replay: { clip = note })
                            }
                        }
                    }
                }.padding(.bottom, 42)
            }
            .id([current.term, current.scope]).scrollIndicators(.never)
        }
        .padding(.horizontal, layout.pad)
        .background(Pixon.base)
        .defaultFocus($focused, true)
        .onChange(of: browse.searchFocus) { focused = true }
        .onChange(of: browse.searchScope) { focused = true }
        .task(id: browse.path.last) {
            guard browse.path.last == .search else { return }
            await Task.yield()
            if !Task.isCancelled { focused = true }
        }
        .task(id: current) { await search(current) }
        .sheet(item: $clip) { note in NotePlayback(note: note) }
    }

    private func matchingSentences(_ input: Request) -> [StudyNote] {
        guard input.scope == nil, !input.term.isEmpty else { return [] }
        return model.study.sentences.filter { note in
            [note.cue.text, note.translation ?? "", note.source.title].contains { $0.localizedCaseInsensitiveContains(input.term) }
        }
    }

    // 以按下回车这一刻的结果为准，输入框刚出现时查询可能还没有完成。
    private func openSingleResult() {
        let current = request
        guard !current.term.isEmpty, completed == current, !isSearching, !reconnecting, searchResults.failed.isEmpty,
              results.count == 1, let match = results.first, matchingSentences(current).isEmpty else { return }
        let targets = model.servers.filter { current.scope == nil || $0.id == current.scope }
        guard !targets.isEmpty, targets.allSatisfy({ $0.state == .online }) else { return }
        browse.detail(match)
    }

    private var searchBar: some View {
        @Bindable var state = browse
        return HStack(spacing: 14) {
            IconAction("chevron.left", "返回", size: 18) { browse.back() }
            HStack(spacing: 11) {
                if isSearching { ProgressView().controlSize(.small) }
                else { Image(systemName: "magnifyingglass").foregroundStyle(Pixon.muted) }
                TextField("搜索影片或剧集", text: $state.searchTerm)
                    .textFieldStyle(.plain).font(.system(size: 17)).focused($focused)
                    .onExitCommand { browse.back() }
                    .onSubmit(openSingleResult)
                if !browse.searchTerm.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", diameter: 25) { browse.searchTerm = ""; focused = true }
                }
                Divider().frame(height: 20)
                Menu {
                    Button("全部服务器") { browse.searchScope = nil }
                    ForEach(browse.sorted(model.servers)) { server in
                        Button(server.name) { browse.searchScope = server.id }
                    }
                } label: {
                    Text(model.server(browse.searchScope)?.name ?? "全部服务器")
                }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("搜索范围")
                    .accessibilityValue(model.server(browse.searchScope)?.name ?? "全部服务器")
            }
            .padding(.horizontal, 16).frame(height: 47)
            .background(Pixon.control, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(focused ? Pixon.accent : Pixon.line))
            Button("取消") { browse.back() }.buttonStyle(PixonButton(.quiet, padding: 2))
        }.frame(height: 93)
    }

    @ViewBuilder private func empty(_ input: Request, unavailable: [ServerConnection], total: Int) -> some View {
        let current = model.server(input.scope)
        let noneAvailable = unavailable.count == total
        let headline = if total == 0 { "还没有连接服务器" }
        else if noneAvailable { "暂时无法搜索影片" }
        else if !unavailable.isEmpty { "部分片库未能完成搜索" }
        else { "没有找到“\(input.term)”" }
        VStack(spacing: 15) {
            Image(systemName: noneAvailable ? "wifi.slash" : "magnifyingglass")
                .font(.system(size: 39, weight: .light)).foregroundStyle(Pixon.muted)
            Text(headline)
                .font(.system(size: 23, weight: .semibold)).lineLimit(2)
            if total == 0 {
                Button("连接 Emby") { browse.showAdd = true }.buttonStyle(PixonButton(.selected))
            } else if noneAvailable {
                Text("无法读取当前来源，请检查连接后重试。关键词已保留。").foregroundStyle(Pixon.muted)
                Button("重试") { retry(unavailable) }.buttonStyle(PixonButton())
            } else if !unavailable.isEmpty {
                Text("\(unavailable.map(\.name).joined(separator: "、")) 暂时不可用，其他片库未找到匹配的作品。")
                    .foregroundStyle(Pixon.muted)
                Button("重试搜索") { retry(unavailable) }.buttonStyle(PixonButton())
            } else if let current {
                Text("\(current.name) 的片库中没有匹配的作品。").foregroundStyle(Pixon.muted)
            } else {
                Text("试试英文片名或更短的关键词。").foregroundStyle(Pixon.muted)
                Button("清空搜索") { browse.searchTerm = ""; focused = true }.buttonStyle(PixonButton())
            }
            if current != nil {
                Button("搜索全部服务器") { browse.searchScope = nil }.buttonStyle(PixonButton(.selected))
            }
        }.frame(maxWidth: .infinity).padding(.top, layout.height * 0.16)
    }

    @ViewBuilder private func matches(_ label: String, kind: EmbyItem.Kind) -> some View {
        let items = results.filter { $0.item.kind == kind }
        if !items.isEmpty {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle(label)
                Text("\(items.count)").font(.system(size: 14)).foregroundStyle(Pixon.muted)
            }
            if let first = items.first, items.count == 1 {
                SearchResultCard(source: first)
            } else {
                LazyVGrid(columns: layout.columns(layout.posterCount), spacing: 26) {
                    ForEach(items) { MediaPoster(source: $0) }
                }
            }
        }
    }

    private func retry(_ servers: [ServerConnection]) {
        guard !reconnecting else { return }
        reconnecting = true
        Task {
            defer { reconnecting = false }
            for server in servers where server.state == .offline { await server.refresh() }
            retryRevision += 1
        }
    }

    private func search(_ input: Request) async {
        guard !Task.isCancelled, completed != input else { return }
        completed = nil
        let pending = searchResults.begin(term: input.term, scope: input.scope, online: input.online)
        results = browse.preferredResults(searchResults.entries)
        isSearching = !input.term.isEmpty
        defer { if !Task.isCancelled && request == input { isSearching = false } }
        guard !input.term.isEmpty else { return }
        if results.isEmpty && !pending.isEmpty {
            do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
        }
        let targets = model.servers.filter { pending.contains($0.id) }
        await withTaskGroup(of: (String, [EmbyItem]?).self) { group in
            for server in targets {
                let id = server.id, client = server.client
                group.addTask { (id, try? await client.search(input.term)) }
            }
            for await (id, items) in group {
                guard !Task.isCancelled && request == input else { group.cancelAll(); return }
                searchResults.receive(items, from: id)
                results = browse.preferredResults(searchResults.entries)
            }
        }
        if !Task.isCancelled && request == input { completed = input }
    }
}

private struct SearchWaitMessage: View {
    let connecting: Bool
    @State private var visible = false

    var body: some View {
        Text(connecting ? "正在连接服务器…" : "正在搜索影片与剧集…")
            .foregroundStyle(Pixon.muted).frame(maxWidth: .infinity)
            .opacity(visible ? 1 : 0)
            .task {
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                visible = true
            }
    }
}
