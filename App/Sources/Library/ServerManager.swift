import DesignSystem
import SwiftUI

struct ServerManager: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @State private var pendingRemoval: ServerConnection?

    var body: some View {
        let servers = browse.sorted(model.servers)
        VStack(spacing: 0) {
            PageHeading(title: "管理服务器") { EmptyView() }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        SectionTitle("侧栏中的 Emby", size: 19)
                        Spacer()
                        Button { browse.showAdd = true } label: { Label("添加服务器", systemImage: "plus") }
                            .buttonStyle(PixonButton(.selected, height: 37, radius: 10))
                    }
                    VStack(spacing: 0) {
                        ForEach(servers) { server in
                            serverRow(server, first: server.id == servers.first?.id, last: server.id == servers.last?.id)
                            if server.id != servers.last?.id { Divider().padding(.horizontal, 18) }
                        }
                    }
                    .background(Pixon.panel, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Pixon.line))
                    Text("调整顺序会同步到侧栏。隐藏只收起入口，影片仍可在全部媒体库中找到。")
                        .font(.system(size: 13)).foregroundStyle(Pixon.muted)
                }
                .frame(maxWidth: 1038).padding(.horizontal, layout.pad).padding(.top, 24)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(Pixon.base)
        .confirmationDialog("删除「\(pendingRemoval?.name ?? "")」？",
                            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            presenting: pendingRemoval) { server in
            Button("删除服务器", role: .destructive) { model.removeServer(server.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("只从 Pixon 移除这台服务器，不会删除服务器上的影片。") }
    }

    private func serverRow(_ server: ServerConnection, first: Bool, last: Bool) -> some View {
        let hidden = browse.hidden.contains(server.storageID)
        return HStack(spacing: 16) {
            Button { browse.select(.server(server.id)) } label: {
                HStack(spacing: 12) {
                    ServerIcon(server: server, size: 34)
                    Text(server.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                }
            }.buttonStyle(ClickablePlainButtonStyle()).help("进入 \(server.name)")
                .frame(minWidth: 125, maxWidth: 190, alignment: .leading)
            HStack(spacing: 7) {
                Circle().fill(server.state == .online ? Pixon.online : Pixon.muted).frame(width: 7, height: 7)
                Text(server.state == .offline ? "离线" : server.state == .online ? "在线" : "连接中")
            }.frame(width: 67, alignment: .leading)
            Text("\(server.libraries.count) 个媒体库").foregroundStyle(Pixon.muted)
            Spacer(minLength: 2)
            if server.isRefreshing { ProgressView().controlSize(.small) }
            else if server.state == .offline {
                Button("重新连接") { Task { await server.refresh() } }
                    .buttonStyle(PixonButton(height: 32, padding: 10, size: 13)).help(server.errorMessage ?? "重试")
            }
            HStack(spacing: 1) {
                IconAction("arrow.up", "上移 " + server.name, size: 14) { browse.move(server, by: -1, in: model.servers) }
                    .disabled(first)
                IconAction("arrow.down", "下移 " + server.name, size: 14) { browse.move(server, by: 1, in: model.servers) }
                    .disabled(last)
            }
            Button { browse.toggleVisibility(server) } label: {
                Label(hidden ? "已隐藏" : "已显示", systemImage: hidden ? "eye.slash" : "eye")
            }.buttonStyle(PixonButton(.quiet, height: 33, padding: 10, size: 13))
                .help((hidden ? "显示 " : "隐藏 ") + server.name)
            Menu {
                Button("刷新媒体库") {
                    model.libraryStore.markStale(serverID: server.id)
                    Task { await server.refresh() }
                }
                Divider()
                Button("删除服务器", role: .destructive) { pendingRemoval = server }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(server.name + "管理选项")
        }.font(.system(size: 13)).padding(.horizontal, 20).frame(height: layout.width < 1200 ? 80 : 96)
    }
}
