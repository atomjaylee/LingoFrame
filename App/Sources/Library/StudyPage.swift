import DesignSystem
import LearningCore
import MediaServerKit
import SwiftUI

enum StudySection: String, CaseIterable {
    case courses = "在学", words = "生词本", sentences = "收藏的句子", calendar = "学习日历"

    var icon: String {
        switch self {
        case .courses: "play.rectangle"
        case .words: "book.closed"
        case .sentences: "text.quote"
        case .calendar: "calendar"
        }
    }
}

extension EmbyItem {
    func studySource(serverID: String) -> StudySource {
        let title = [cardTitle, episodeCode].compactMap { $0 }.joined(separator: " · ")
        return StudySource(serverID: serverID, itemID: id, title: title)
    }
}

struct StudyPage: View {
    let page: StudySection
    let searchLibrary: () -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.contentLeadingInset) private var inset
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""
    @State private var filter = WordFilter.all
    @State private var pendingRemoval: StudyNote?
    @State private var missingServer = false

    private enum WordFilter: String, CaseIterable {
        case all = "全部", learning = "学习中", mastered = "已掌握"
    }

    private var study: StudyLibrary { model.study }
    private var notes: [StudyNote] { page == .words ? study.words : study.sentences }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    Text(page.rawValue).font(.system(size: 26, weight: .bold))
                    if page != .calendar {
                        Text("\(page == .courses ? study.courses.count : notes.count)")
                            .font(.title3.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        if page == .courses && !study.courses.isEmpty {
                            Button(action: searchLibrary) { Label("查找影片", systemImage: "magnifyingglass") }
                                .buttonStyle(RexChipStyle(isSelected: true))
                        } else if page != .courses && !notes.isEmpty {
                            HStack {
                                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                TextField(page == .words ? "搜索单词、例句或片名" : "搜索原句、译文或片名", text: $query)
                                    .textFieldStyle(.plain)
                                if !query.isEmpty {
                                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                        .accessibilityLabel("清空搜索")
                                }
                            }
                            .padding(.horizontal, 12).frame(width: 258, height: 34).rexGlass(cornerRadius: 17)
                        }
                    }
                }
                if let message = study.errorMessage { Label(message, systemImage: "exclamationmark.triangle") }
                switch page {
                case .courses: courses
                case .words, .sentences: notebook
                case .calendar: StudyCalendar(study: study, play: play)
                }
            }
            .buttonStyle(ClickablePlainButtonStyle())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, inset)
            .padding(.trailing, RexChrome.contentTrailing)
            .padding(.top, 54)
            .padding(.bottom, 48)
        }
        .alert("找不到原资源库", isPresented: $missingServer) {
            Button("知道了") {}
        } message: { Text("请先重新连接收藏时使用的资源库和账号。") }
        .confirmationDialog(page == .words ? "从生词本删除这个词？" : "取消收藏这句话？",
                            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            titleVisibility: .visible, presenting: pendingRemoval) { note in
            Button("移除", role: .destructive) { study.remove(note) }
            Button("取消", role: .cancel) {}
        }
    }

    private func play(_ source: StudySource, _ position: Double?) {
        guard model.server(source.serverID) != nil else { missingServer = true; return }
        model.showPlayer(.study(serverID: source.serverID, itemID: source.itemID, position: position), using: openWindow)
    }

    private func empty(_ title: String, _ hint: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: page.icon)
        } description: {
            Text(hint)
        } actions: {
            Button("查找影片", action: searchLibrary).buttonStyle(RexPrimaryButtonStyle(height: 40))
        }
        .frame(minHeight: 360)
    }

    @ViewBuilder private var courses: some View {
        if study.courses.isEmpty {
            empty("还没有在学的影片", "在影片详情页点击书本图标，或在播放时打开「字幕与学习」。")
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 265), spacing: 18)], spacing: 22) {
                ForEach(study.courses) { course in
                    let server = model.server(course.source.serverID)
                    VStack(alignment: .leading, spacing: 8) {
                        Button { play(course.source, course.position) } label: {
                            StudyThumbnail(course: course, client: server?.client)
                        }
                        .accessibilityLabel((course.position == nil ? "开始学习 " : "继续学习 ") + course.source.title)
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(course.source.title).font(.headline).lineLimit(1)
                                Text(server?.name ?? "未连接资源库").foregroundStyle(.secondary).font(.subheadline)
                            }
                            Spacer()
                            Menu {
                                Button("移出在学") { study.toggleCourse(course.source) }
                            } label: { Image(systemName: "ellipsis").frame(width: 30, height: 28) }
                            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).clickablePointer()
                            .accessibilityLabel("在学选项")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var notebook: some View {
        if notes.isEmpty {
            if page == .words {
                empty("还没有生词", "在「字幕与学习」中点击单词加入生词本，也可以按住 ⌥ 点词。")
            } else {
                empty("还没有收藏的句子", "点击字幕行右侧的书签，或按 F 收藏当前句。")
            }
        } else {
            if page == .words {
                HStack(spacing: 6) {
                    ForEach(WordFilter.allCases, id: \.self) { option in
                        Button(option.rawValue) { filter = option }
                            .buttonStyle(RexChipStyle(isSelected: option == filter, height: 32))
                    }
                }
            }
            let results = notes.filter { note in
                (filter == .all || note.mastered == (filter == .mastered)) &&
                (term.isEmpty || [note.word, note.cue.text, note.translation, note.source.title]
                    .compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(term) })
            }
            if results.isEmpty {
                ContentUnavailableView("没有匹配的记录", systemImage: "magnifyingglass", description: Text("试试其他关键词或筛选条件。"))
                    .frame(minHeight: 260)
            }
            LazyVStack(spacing: 0) {
                ForEach(results) { note in
                    Divider()
                    StudyNoteRow(note: note, study: study, server: model.server(note.source.serverID)?.name,
                                 play: { play(note.source, note.cue.range.start.seconds) },
                                 remove: { pendingRemoval = note })
                }
            }
        }
    }
}

private struct StudyThumbnail: View {
    let course: StudyCourse
    let client: EmbyClient?
    @State private var item: EmbyItem?

    var body: some View {
        Color.black.opacity(0.25).aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let item {
                    RemoteImage(url: client?.imageURL(for: item, type: .thumb, maxWidth: 720)
                                ?? client?.imageURL(for: item, type: .primary, maxWidth: 720), maxPixelSize: 720)
                }
            }
            .overlay { LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom) }
            .overlay(alignment: .bottomLeading) {
                HStack {
                    Label(course.position == nil ? "开始学习" : "继续学习", systemImage: "play.fill")
                    Spacer()
                    if let position = course.position { Text(TimeFormat.clock(position)).monospacedDigit() }
                }
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).padding(14)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
            .task(id: course.id) { item = try? await client?.item(course.source.itemID) }
    }
}

private struct StudyNoteRow: View {
    let note: StudyNote
    let study: StudyLibrary
    let server: String?
    let play: () -> Void
    let remove: () -> Void
    @State private var lookup = false

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Button(action: play) { Image(systemName: "play.fill") }
                .buttonStyle(RexIconButtonStyle(diameter: 36)).help("回到原片").accessibilityLabel("回到原片")
            VStack(alignment: .leading, spacing: 7) {
                if let word = note.word {
                    Button { lookup = true } label: {
                        HStack {
                            Text(word).font(.system(size: 21, weight: .bold))
                            Image(systemName: "book").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .help("查看释义和发音")
                    .popover(isPresented: $lookup) {
                        LookupCard(lookup: WordLookup(word: word, sentence: note.cue.text, line: 0, index: 0),
                                   save: nil) { lookup = false }
                            .environment(\.colorScheme, .dark).foregroundStyle(.white)
                    }
                }
                Text(note.cue.text).font(.system(size: 16, weight: .medium)).textSelection(.enabled)
                if let translation = note.translation {
                    Text(translation).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text([server, note.source.title, TimeFormat.clock(note.cue.range.start.seconds)].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if note.word != nil {
                Button(note.mastered ? "已掌握" : "标为掌握") { study.toggleMastery(note) }
                    .buttonStyle(RexChipStyle(isSelected: note.mastered, height: 32))
                    .help(note.mastered ? "恢复学习" : "标为掌握")
            }
            Button(action: remove) {
                Image(systemName: note.word == nil ? "bookmark.fill" : "trash")
                    .foregroundStyle(note.word == nil ? Color.orange : Color.secondary).frame(width: 30, height: 32)
            }
            .accessibilityLabel(note.word == nil ? "取消收藏" : "删除生词")
        }
        .padding(.vertical, 17)
    }
}

private struct StudyCalendar: View {
    let study: StudyLibrary
    let play: (StudySource, Double?) -> Void
    @State private var selection = Calendar.current.startOfDay(for: .now)
    private let calendar = Calendar.current

    private var month: Date { calendar.dateInterval(of: .month, for: selection)!.start }
    private var dates: [Date] {
        let count = calendar.range(of: .day, in: .month, for: month)!.count
        return (0..<count).compactMap { calendar.date(byAdding: .day, value: $0, to: month) }
    }

    private func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) 秒" }
        if seconds < 3600 { return "\(seconds / 60) 分钟" }
        return "\(seconds / 3600) 小时 \(seconds % 3600 / 60) 分钟"
    }

    var body: some View {
        let days = dates
        let activity = days.compactMap { study.days[$0] }
        let wordDays = Dictionary(grouping: study.words) { calendar.startOfDay(for: $0.date) }
        let sentenceDays = Dictionary(grouping: study.sentences) { calendar.startOfDay(for: $0.date) }
        let activeDays = days.filter { study.days[$0] != nil || wordDays[$0] != nil || sentenceDays[$0] != nil }
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Text("\(calendar.component(.year, from: month))年\(calendar.component(.month, from: month))月" as String)
                    .font(.title2.bold())
                Button { move(-1) } label: { Image(systemName: "chevron.left") }.accessibilityLabel("上个月")
                Button { move(1) } label: { Image(systemName: "chevron.right") }.accessibilityLabel("下个月")
                    .disabled(calendar.isDate(month, equalTo: .now, toGranularity: .month))
                Button("今天") { selection = calendar.startOfDay(for: .now) }
                    .buttonStyle(RexChipStyle(isSelected: true, height: 30))
                Spacer()
                Text("学习 \(activeDays.count) 天  ·  \(duration(activity.reduce(0) { $0 + $1.seconds }))")
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { name in
                    Text(name).font(.subheadline).foregroundStyle(.secondary).padding(.bottom, 6)
                }
                ForEach(0..<((calendar.component(.weekday, from: month) + 5) % 7), id: \.self) { _ in Color.clear }
                ForEach(days, id: \.self) { day in
                    cell(day, active: activeDays.contains(day))
                }
            }
            Divider().padding(.vertical, 4)
            let words = wordDays[selection] ?? []
            let sentences = sentenceDays[selection] ?? []
            let day = study.days[selection]
            HStack {
                Text(selection, format: .dateTime.month().day().weekday()).font(.headline)
                Spacer()
                Text("\(duration(day?.seconds ?? 0))  ·  \(words.count) 个生词  ·  \(sentences.count) 句收藏").foregroundStyle(.secondary)
            }
            if day == nil && words.isEmpty && sentences.isEmpty {
                Text("这一天还没有学习记录。播放时打开「字幕与学习」即可开始计时。").foregroundStyle(.secondary)
            }
            ForEach(day?.sources ?? []) { source in
                Button { play(source, study.courses.first { $0.id == source.id }?.position) } label: {
                    Label(source.title, systemImage: "play.circle").font(.body.bold())
                }
            }
            ForEach(words + sentences) { note in
                Button { play(note.source, note.cue.range.start.seconds) } label: {
                    Label(note.word ?? note.cue.text, systemImage: note.word == nil ? "text.quote" : "book.closed")
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
            }
        }
        .padding(20).rexGlass(cornerRadius: 18)
    }

    private func move(_ offset: Int) {
        if let target = calendar.date(byAdding: .month, value: offset, to: month) {
            selection = calendar.isDate(target, equalTo: .now, toGranularity: .month) ? calendar.startOfDay(for: .now) : target
        }
    }

    private func cell(_ date: Date, active: Bool) -> some View {
        let selected = date == selection
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button { selection = date } label: {
            VStack(spacing: 4) {
                Text(String(calendar.component(.day, from: date))).font(.system(size: 15, weight: .semibold))
                if let day = study.days[date] {
                    Text(duration(day.seconds)).font(.system(size: 10)).lineLimit(1)
                } else {
                    Circle().fill(active ? Color.primary : .clear).frame(width: 5, height: 5)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 54)
            .foregroundStyle(selected ? Color.black : Color.primary)
            .background(selected ? Color.orange : active ? Color.orange.opacity(0.23) : Color.primary.opacity(0.045), in: shape)
            .overlay(shape.strokeBorder(calendar.isDateInToday(date) ? Color.orange : .clear))
            .contentShape(shape)
        }
        .disabled(date > Date.now)
        .opacity(date > Date.now ? 0.56 : 1)
        .accessibilityLabel(Text(date, format: .dateTime.month().day()))
    }
}
