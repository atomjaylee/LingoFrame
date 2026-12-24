import AVFoundation
import DesignSystem
import LearningCore
import MediaServerKit
import PlaybackKit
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

private extension AppModel {
    var currentCourse: StudyCourse? {
        study.courses.first { server($0.source.serverID) != nil }
    }
}

/// 只在已有学习记录时展示，继续学习使用独立的学习位置。
struct HomeStudyStrip: View {
    let showStudy: (StudySection) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.contentLeadingInset) private var inset
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase
    @State private var reviewing = false
    @State private var today = Calendar.current.startOfDay(for: .now)

    var body: some View {
        let study = model.study
        if !study.courses.isEmpty || !study.words.isEmpty || !study.sentences.isEmpty || !study.days.isEmpty {
            let course = model.currentCourse
            HStack(spacing: 0) {
                action(course == nil ? "学习中心" : "继续学习", value: course?.source.title ?? "查看在学影片",
                       icon: "play.circle.fill") {
                    guard let course else { showStudy(.courses); return }
                    model.showPlayer(.study(serverID: course.source.serverID, itemID: course.source.itemID,
                                            position: course.position), using: openWindow)
                }
                Divider().frame(height: 32)
                reviewAction
                Divider().frame(height: 32)
                action("今日学习", value: studyDuration(study.days[today]?.seconds ?? 0), icon: "calendar") {
                    showStudy(.calendar)
                }
            }
            .rexGlass()
            .padding(.leading, inset)
            .padding(.trailing, RexChrome.contentTrailing)
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                today = Calendar.current.startOfDay(for: .now)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { today = Calendar.current.startOfDay(for: .now) }
            }
            .sheet(isPresented: $reviewing) { DailyReview(study: study, today: today) }
        }
    }

    private var reviewAction: some View {
        let plan = model.study.reviewPlan(on: today)
        let available = model.study.reviewError == nil && !plan.due.isEmpty
        let status = plan.completed > 0 ? "已完成 \(plan.completed) 个词" : "查看生词本"
        return action("每日复习", value: available ? "\(plan.due.count) 个词待复习" : status,
                      icon: "rectangle.stack.fill", highlighted: available) {
            if available { reviewing = true } else { showStudy(.words) }
        }
    }

    private func action(_ title: String, value: String, icon: String, highlighted: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 19)).frame(width: 24)
                    .foregroundStyle(highlighted ? Color.orange : Color.primary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.primary.opacity(0.75))
                    Text(value).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, minHeight: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(ClickablePlainButtonStyle())
    }
}

/// 页面之间切换时保留各自的搜索条件、日期及本次窗口已获取的剧照。
@MainActor @Observable
final class StudyPageState {
    enum WordFilter: String, CaseIterable {
        case all = "全部", learning = "学习中", mastered = "已掌握"
    }

    var forms: [UUID: String] = [:]
    var wordQuery = ""
    var sentenceQuery = ""
    var filter = WordFilter.all
    var date = Calendar.current.startOfDay(for: .now)
    var artwork: [String: (url: URL, duration: Double?)] = [:]
}

struct StudyPage: View {
    let page: StudySection
    @Bindable var state: StudyPageState
    let searchLibrary: () -> Void
    let show: (StudySection) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.contentLeadingInset) private var inset
    @Environment(\.openWindow) private var openWindow
    @State private var removed: [StudyNote] = []
    @State private var missingServer = false
    @State private var reviewing = false
    @State private var today = Calendar.current.startOfDay(for: .now)
    @Environment(\.scenePhase) private var scenePhase
    @State private var speaker: AVSpeechSynthesizer?

    private var study: StudyLibrary { model.study }
    private var notes: [StudyNote] { page == .words ? study.words : study.sentences }
    private var query: Binding<String> { page == .words ? $state.wordQuery : $state.sentenceQuery }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            if let message = study.errorMessage { Label(message, systemImage: "exclamationmark.triangle") }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch page {
                    case .courses: courses
                    case .words, .sentences: notebook
                    case .calendar: StudyCalendar(study: study, selection: $state.date, play: play)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 72)
            }
            .scrollIndicators(.hidden)
            .id(page)
        }
        .buttonStyle(ClickablePlainButtonStyle())
        .overlay(alignment: .bottom) {
            if let last = removed.last {
                HStack(spacing: 18) {
                    Text(last.word.map { "已移除 \($0)" } ?? "已取消收藏").lineLimit(1)
                    Button("撤销") {
                        if let note = removed.popLast() { study.restore(note) }
                    }.fontWeight(.bold)
                }
                .padding(.horizontal, 20).frame(height: 44)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
                .padding(.bottom, 20)
                .task(id: last.id) {
                    do { try await Task.sleep(for: .seconds(7)) } catch { return }
                    removed.removeAll()
                }
            }
        }
        .frame(maxWidth: 1200)
        .padding(.leading, inset)
        .padding(.trailing, RexChrome.contentTrailing)
        .padding(.top, 38)
        .task(id: page == .words ? study.words.map(\.id) : []) {
            guard page == .words else { return }
            let forms = await WordForms.identify(study.words, known: state.forms)
            if !Task.isCancelled { state.forms = forms }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            today = Calendar.current.startOfDay(for: .now)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { today = Calendar.current.startOfDay(for: .now) }
        }
        .sheet(isPresented: $reviewing) {
            DailyReview(study: study, today: today)
        }
        .onDisappear { speaker?.stopSpeaking(at: .immediate) }
        .onChange(of: page) { speaker?.stopSpeaking(at: .immediate) }
        .alert("找不到原资源库", isPresented: $missingServer) {
            Button("知道了") {}
        } message: { Text("请先重新连接收藏时使用的资源库和账号。") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(page.rawValue).font(.system(size: 26, weight: .bold))
            let count = page == .courses ? study.courses.count : notes.count
            if page != .calendar && count > 0 {
                Text("\(count)").font(.headline.monospacedDigit()).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).frame(height: 24).background(.primary.opacity(0.08), in: Capsule())
            }
            Spacer()
            if page == .calendar {
                Button("今天") { state.date = Calendar.current.startOfDay(for: .now) }
                    .buttonStyle(RexChipStyle(isSelected: true))
            } else if page == .courses || notes.isEmpty {
                if !study.courses.isEmpty {
                    Button(action: searchLibrary) { Label("查找影片", systemImage: "magnifyingglass") }
                        .buttonStyle(RexChipStyle(isSelected: true))
                }
            } else {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(page == .words ? "搜索单词、例句或片名" : "搜索原句、译文或片名", text: query)
                        .textFieldStyle(.plain)
                    if !query.wrappedValue.isEmpty {
                        Button { query.wrappedValue = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, 14).frame(width: 256, height: 36).rexGlass(cornerRadius: 18)
            }
        }
        .frame(height: 38)
    }

    private func play(_ source: StudySource, _ position: Double?) {
        guard model.server(source.serverID) != nil else { missingServer = true; return }
        speaker?.stopSpeaking(at: .immediate)
        model.showPlayer(.study(serverID: source.serverID, itemID: source.itemID, position: position), using: openWindow)
    }

    private var featured: StudyCourse? {
        study.courses.first { model.server($0.source.serverID) != nil } ?? study.courses.first
    }

    private func cover(_ course: StudyCourse, large: Bool) -> some View {
        let server = model.server(course.source.serverID)
        return StudyCover(course: course, server: server, state: state, large: large,
                          play: { play(course.source, course.position) },
                          remove: { study.toggleCourse(course.source) })
            .id(course.id)
    }

    @ViewBuilder private var courses: some View {
        if let featured {
            cover(featured, large: true)
            HStack(spacing: 14) {
                let plan = study.reviewPlan(on: today)
                shortcut(.words, study.reviewError != nil ? "查看复习进度" : "今日 \(plan.due.count) 个待复习",
                         review: study.reviewError == nil && !plan.due.isEmpty)
                shortcut(.sentences, "\(study.sentences.count) 句收藏")
                shortcut(.calendar, "今日 " + studyDuration(study.days[today]?.seconds ?? 0))
            }
            if study.courses.count > 1 {
                Text("其他在学影片").font(.title3.bold()).padding(.top, 6)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 228), spacing: 16)], spacing: 16) {
                    ForEach(study.courses.filter { $0.id != featured.id }) { cover($0, large: false) }
                }
            }
        } else {
            if !study.words.isEmpty { reviewBanner }
            hint("选择一部影片开始学习", "在详情页点击书本图标，或在播放时打开「字幕与学习」。")
        }
    }

    private func shortcut(_ section: StudySection, _ detail: String, review: Bool = false) -> some View {
        Button {
            if review {
                reviewing = true
                return
            }
            if section == .calendar { state.date = Calendar.current.startOfDay(for: .now) }
            show(section)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: section.icon).font(.system(size: 20))
                VStack(alignment: .leading, spacing: 4) {
                    Text(review ? "每日复习" : section.rawValue).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(18).rexGlass(cornerRadius: 16).contentShape(Rectangle())
        }
    }

    private func hint(_ title: String, _ description: String) -> some View {
        VStack(spacing: 13) {
            Image(systemName: page.icon).font(.system(size: 32, weight: .medium))
                .frame(width: 72, height: 72).rexGlass(cornerRadius: 22)
            Text(title).font(.title2.bold())
            Text(description).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("选择影片", action: searchLibrary).buttonStyle(RexPrimaryButtonStyle(height: 40)).padding(.top, 8)
        }
        .frame(maxWidth: .infinity, minHeight: 380)
    }

    @ViewBuilder private var notebook: some View {
        if notes.isEmpty {
            let words = page == .words
            let title = words ? "收下第一个生词" : "收藏第一句台词"
            let tip = words ? "在学习字幕中按住 ⌥ 点击单词，原句和出处会一起保存。" : "在学习字幕中按 F 收藏当前句，也可以点每行右侧的书签。"
            if let featured {
                cover(featured, large: true)
                HStack(spacing: 16) {
                    Image(systemName: words ? "plus.book.closed" : "bookmark").font(.title2)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title).font(.headline)
                        Text(tip).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 4)
            } else {
                hint(title, tip)
            }
        } else {
            if page == .words {
                reviewBanner
                HStack(spacing: 4) {
                    ForEach(StudyPageState.WordFilter.allCases, id: \.self) { option in
                        Button(option.rawValue) { state.filter = option }
                            .buttonStyle(RexChipStyle(isSelected: option == state.filter, height: 32))
                    }
                }
            }
            let term = query.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let results = notes.filter { note in
                (page != .words || state.filter == .all || note.mastered == (state.filter == .mastered)) &&
                (term.isEmpty || [note.word, state.forms[note.id], note.cue.text, note.translation, note.source.title]
                    .compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(term) })
            }
            if results.isEmpty {
                VStack(spacing: 14) {
                    Text("没有匹配的记录").font(.headline)
                    Button("显示全部") {
                        query.wrappedValue = ""
                        state.filter = .all
                    }.buttonStyle(RexChipStyle(isSelected: true))
                }.frame(maxWidth: .infinity, minHeight: 200)
            }
            LazyVStack(spacing: 0) {
                if page == .words {
                    ForEach(WordForms.group(results, by: state.forms)) { group in
                        if group.notes.count > 1 {
                            DisclosureGroup {
                                ForEach(group.notes) { note in noteRow(note) }
                            } label: {
                                HStack(spacing: 12) {
                                    Text(group.id).font(.title3.bold())
                                    Text(group.notes.compactMap(\.word).filter { $0.lowercased() != group.id }.joined(separator: "  ·  "))
                                        .foregroundStyle(.secondary).lineLimit(1)
                                    Spacer()
                                    Text("\(group.notes.count) 个词形").foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 18)
                            }
                            .padding(.horizontal, 14)
                        } else if let note = group.notes.first {
                            noteRow(note)
                        }
                        Divider()
                    }
                } else {
                    ForEach(results) { note in
                        noteRow(note)
                        Divider()
                    }
                }
            }
        }
    }

    private func noteRow(_ note: StudyNote) -> some View {
        StudyNoteRow(note: note, study: study, server: model.server(note.source.serverID)?.name,
                     speaker: $speaker, play: { play(note.source, note.cue.range.start.seconds) },
                     remove: {
                         study.remove(note)
                         removed.append(note)
                     })
    }

    private var reviewBanner: some View {
        let plan = study.reviewPlan(on: today)
        return HStack(spacing: 16) {
            Image(systemName: "rectangle.stack.fill").font(.title2).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 5) {
                Text("每日复习").font(.headline)
                if let error = study.reviewError {
                    Text(error).foregroundStyle(.secondary)
                } else if plan.due.isEmpty {
                    Text(plan.completed == 0 ? "今天没有到期的生词" : "今日已完成 \(plan.completed) 个词")
                        .foregroundStyle(.secondary)
                } else {
                    Text("今日待复习 \(plan.due.count) 个  ·  已完成 \(plan.completed) 个").foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !plan.due.isEmpty {
                Button(plan.completed > 0 ? "继续复习" : "开始复习") {
                    speaker?.stopSpeaking(at: .immediate)
                    reviewing = true
                }.buttonStyle(RexPrimaryButtonStyle(height: 38))
            }
        }
        .padding(18).rexGlass(cornerRadius: 16)
    }
}

private struct DailyReview: View {
    let study: StudyLibrary
    let today: Date
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    @State private var revealed: UUID?
    @State private var clip = ReviewClip()

    private var mainBusy: Bool {
        ReviewClip.busy(model.playbackEngine) || model.activeSession?.discMenu != nil || model.activeSession?.openingDiscMenu == true
    }

    var body: some View {
        let plan = study.reviewPlan(on: today)
        VStack(spacing: 18) {
            HStack(spacing: 10) {
                Text("每日复习").font(.title3.bold())
                Text("\(plan.completed) / \(plan.total)").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if let note = plan.due.first { clipControls(note) }
                Button { clip.stop(); dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(RexIconButtonStyle(diameter: 30)).accessibilityLabel("关闭复习")
                    .keyboardShortcut(.cancelAction)
            }
            ProgressView(value: Double(plan.completed), total: Double(max(plan.total, 1))).tint(.orange)
            if let note = plan.due.first, let word = note.word {
                let showing = revealed == note.id
                if let player = clip.engine {
                    PlayerSurface(engine: player)
                        .id(ObjectIdentifier(player))
                        .frame(height: 196)
                        .overlay {
                            if clip.state == .loading || player.isWaitingForMedia {
                                ProgressView("正在加载片段…").controlSize(.small)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(.black).environment(\.colorScheme, .dark)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .allowsHitTesting(false)
                } else if let message = clip.message {
                    Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        let prompt = note.reviewPrompt
                        if !showing {
                            Text(prompt == nil ? "回想这个词的意思" : "原句中缺了哪个词？")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text(showing ? note.cue.text : (prompt ?? word))
                            .font(.system(size: 23, weight: .semibold)).lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                        if showing, let translation = note.translation {
                            Text(translation).font(.system(size: 15)).foregroundStyle(.secondary)
                        }
                        Label(note.source.title + "  ·  " + TimeFormat.clock(note.cue.range.start.seconds),
                              systemImage: "film").font(.subheadline).foregroundStyle(.secondary)
                        if showing {
                            Divider()
                            Text(word).font(.title.bold()).foregroundStyle(.orange)
                            DictionaryMeaning(word: word, sentence: note.cue.text)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: showing || clip.engine != nil ? 0 : 226, alignment: .leading)
                    .padding(.vertical, 8)
                }
                .id(note.id)
                if let error = study.reviewError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if showing {
                    HStack(spacing: 16) {
                        Button("忘了") { clip.stop(); study.review(note, remembered: false) }
                            .buttonStyle(RexChipStyle(isSelected: true, height: 42))
                        Button("记得") { clip.stop(); study.review(note, remembered: true) }
                            .buttonStyle(RexPrimaryButtonStyle(height: 42))
                    }
                } else {
                    Button("查看答案") { revealed = note.id }.buttonStyle(RexPrimaryButtonStyle(height: 42))
                }
            } else {
                Spacer()
                Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
                Text("今日复习完成").font(.title2.bold())
                Text("今天复习了 \(plan.completed) 个词").foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(RexPrimaryButtonStyle(height: 42))
            }
        }
        .padding(26)
        .frame(width: 520, height: 510)
        .onChange(of: plan.due.first?.id) { clip.stop() }
        .onChange(of: mainBusy) { _, busy in if busy { clip.stop() } }
        .onDisappear { clip.stop() }
    }

    @ViewBuilder private func clipControls(_ note: StudyNote) -> some View {
        if mainBusy {
            Text("暂停正片后可播放片段").font(.subheadline).foregroundStyle(.secondary)
        } else if let player = clip.engine {
            if clip.state == .playing {
                Button { player.isMuted.toggle() } label: {
                    Image(systemName: player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(RexIconButtonStyle(diameter: 30))
                .accessibilityLabel(player.isMuted ? "打开片段声音" : "片段静音")
            }
            Button { clip.stop() } label: {
                Label(clip.state == .loading ? "取消加载" : "停止片段", systemImage: "stop.fill")
            }
            .buttonStyle(RexChipStyle(isSelected: true, height: 32))
        } else {
            Button {
                clip.play(note, client: model.server(note.source.serverID)?.client, main: model.playbackEngine)
            } label: {
                Label(clip.state == .finished ? "重播片段" : "播放原片片段", systemImage: "play.fill")
            }
            .buttonStyle(RexChipStyle(isSelected: true, height: 32))
            .help("只播放这句台词，不改变续播位置")
        }
    }
}

private struct StudyCover: View {
    let course: StudyCourse
    let server: ServerConnection?
    let state: StudyPageState
    let large: Bool
    let play: () -> Void
    let remove: () -> Void
    @State private var hovered = false

    private var action: String { course.position == nil ? "开始学习" : "继续学习" }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: large ? 22 : 14, style: .continuous)
        let artwork = state.artwork[course.id]
        Button(action: play) {
            ZStack(alignment: .bottomLeading) {
                Color(white: 0.105)
                if let url = artwork?.url {
                    GeometryReader { geo in
                        RemoteImage(url: url, maxPixelSize: large ? 1920 : 720, showsPlaceholder: false)
                            .frame(width: geo.size.width * (large ? 0.78 : 1), height: geo.size.height)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                if large {
                    LinearGradient(stops: [.init(color: Color(white: 0.105), location: 0.23),
                                           .init(color: .black.opacity(0.42), location: 0.55),
                                           .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
                }
                LinearGradient(colors: [.clear, .black.opacity(large ? 0.42 : 0.86)], startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: large ? 14 : 6) {
                    Text(server?.name ?? "未连接资源库").font(.subheadline.bold()).foregroundStyle(.white.opacity(0.8))
                    Text(course.source.title).font(.system(size: large ? 30 : 16, weight: .bold))
                        .lineLimit(2).minimumScaleFactor(0.8)
                    if let seconds = course.position {
                        let duration = artwork?.duration
                        HStack(spacing: 10) {
                            if let duration, duration > 0 {
                                ProgressCapsule(value: seconds / duration, height: 4).frame(width: large ? 130 : 70)
                            }
                            Text(TimeFormat.clock(seconds) + (duration.map { " / " + TimeFormat.clock($0) } ?? ""))
                                .monospacedDigit().foregroundStyle(.white.opacity(0.85))
                        }.font(.system(size: 12, weight: .medium))
                    }
                    if large {
                        Label(action, systemImage: "play.fill").font(.system(size: 15, weight: .semibold))
                            .padding(.horizontal, 23).frame(height: 42)
                            .foregroundStyle(.black).background(.white.opacity(hovered ? 0.84 : 1), in: Capsule())
                            .padding(.top, 8)
                    }
                }
                .foregroundStyle(.white)
                .padding(large ? 32 : 16)
                .padding(.trailing, large ? 56 : 0)
            }
            .frame(height: large ? 288 : 152)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(hovered ? 0.4 : 0.1)))
            .contentShape(shape)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityLabel(action + " " + course.source.title)
        .onHover { hovered = $0 }.hoverTransition(value: hovered)
        .overlay(alignment: .topTrailing) {
            Menu { Button("移出在学", action: remove) } label: {
                Image(systemName: "ellipsis").frame(width: 32, height: 32)
                    .foregroundStyle(.white).background(.black.opacity(0.52), in: Circle())
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).clickablePointer()
            .accessibilityLabel("在学选项").padding(12)
        }
        .task(id: course.id) {
            guard artwork == nil, let client = server?.client,
                  let item = try? await client.item(course.source.itemID), !Task.isCancelled else { return }
            let url = client.imageURL(for: item, type: .backdrop, maxWidth: 1920)
                ?? client.imageURL(for: item, type: .thumb, maxWidth: 1440)
                ?? client.imageURL(for: item, type: .primary, maxWidth: 1440)
            if let url { state.artwork[course.id] = (url, item.runTimeTicks.map { Double($0) / 10_000_000 }) }
        }
    }
}

private struct StudyNoteRow: View {
    let note: StudyNote
    let study: StudyLibrary
    let server: String?
    @Binding var speaker: AVSpeechSynthesizer?
    let play: () -> Void
    let remove: () -> Void
    @State private var lookup = false
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 14) {
            Button(action: play) { Image(systemName: "play.fill") }
                .buttonStyle(RexIconButtonStyle(diameter: 38)).help("回到原片").accessibilityLabel("回到原片")
            VStack(alignment: .leading, spacing: 7) {
                if let word = note.word {
                    HStack(spacing: 8) {
                        Button { lookup = true } label: {
                            HStack(spacing: 7) {
                                Text(word).font(.system(size: 21, weight: .bold))
                                Image(systemName: "book").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .help("查看释义")
                        .popover(isPresented: $lookup) {
                            LookupCard(lookup: WordLookup(word: word, sentence: note.cue.text, line: 0, index: 0),
                                       translation: note.translation, save: nil) { lookup = false }
                                .environment(\.colorScheme, .dark).foregroundStyle(.white)
                        }
                        Button {
                            if speaker == nil { speaker = AVSpeechSynthesizer() }
                            speaker?.stopSpeaking(at: .immediate)
                            let utterance = AVSpeechUtterance(string: word)
                            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
                            speaker?.speak(utterance)
                        } label: {
                            Image(systemName: "speaker.wave.2.fill").frame(width: 30, height: 30).contentShape(Rectangle())
                        }
                        .accessibilityLabel("朗读 \(word)").help("朗读")
                    }
                }
                Text(note.cue.text).font(.system(size: 16, weight: .medium)).textSelection(.enabled)
                if let translation = note.translation {
                    Text(translation).font(.system(size: 14)).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Button(action: play) {
                    HStack(spacing: 8) {
                        Text(TimeFormat.clock(note.cue.range.start.seconds)).monospacedDigit()
                            .padding(.horizontal, 7).padding(.vertical, 3).background(.primary.opacity(0.09), in: Capsule())
                        Text([note.source.title, server].compactMap { $0 }.joined(separator: "  ·  ")).lineLimit(1)
                    }.font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                }.help("从这句开始播放")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if note.word != nil {
                Button { study.toggleMastery(note) } label: {
                    Label(note.mastered ? "已掌握" : "标为掌握", systemImage: note.mastered ? "checkmark.circle.fill" : "circle")
                }
                .buttonStyle(RexChipStyle(isSelected: note.mastered, height: 34))
                .help(note.mastered ? "恢复学习" : "标为掌握")
            }
            Button(action: remove) {
                Image(systemName: note.word == nil ? "bookmark.fill" : "trash")
                    .foregroundStyle(note.word == nil ? Color.orange : Color.secondary)
                    .frame(width: 34, height: 34).contentShape(Rectangle())
            }
            .accessibilityLabel(note.word == nil ? "取消收藏" : "删除生词")
            .help(note.word == nil ? "取消收藏" : "删除生词")
        }
        .padding(14)
        .background(.primary.opacity(hovered ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 14))
        .onHover { hovered = $0 }.hoverTransition(value: hovered)
    }
}

private func studyDuration(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds) 秒" }
    if seconds < 3600 { return "\(seconds / 60) 分钟" }
    return "\(seconds / 3600) 小时 \(seconds % 3600 / 60) 分钟"
}

private struct StudyCalendar: View {
    let study: StudyLibrary
    @Binding var selection: Date
    let play: (StudySource, Double?) -> Void
    private let calendar = Calendar.current

    private var month: Date { calendar.dateInterval(of: .month, for: selection)!.start }
    private var dates: [Date] {
        let count = calendar.range(of: .day, in: .month, for: month)!.count
        return (0..<count).compactMap { calendar.date(byAdding: .day, value: $0, to: month) }
    }

    var body: some View {
        let days = dates
        let words = study.words.filter { calendar.isDate($0.date, inSameDayAs: selection) }
        let sentences = study.sentences.filter { calendar.isDate($0.date, inSameDayAs: selection) }
        let noteDates = Set((study.words + study.sentences).map { calendar.startOfDay(for: $0.date) })
        let active = Set(days.filter { study.days[$0] != nil || noteDates.contains($0) })
        let total = days.reduce(0) { $0 + (study.days[$1]?.seconds ?? 0) }
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 26) {
                monthGrid(days, active, total).frame(minWidth: 414, maxWidth: 566)
                agenda(words, sentences).frame(minWidth: 295, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 24) {
                monthGrid(days, active, total)
                agenda(words, sentences)
            }
        }
    }

    private func monthGrid(_ days: [Date], _ active: Set<Date>, _ total: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(month, format: .dateTime.year().month(.wide)).font(.title2.bold())
                Spacer()
                Button { move(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("上个月")
                Button { move(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("下个月")
                    .disabled(calendar.isDate(month, equalTo: .now, toGranularity: .month))
            }.buttonStyle(RexIconButtonStyle(diameter: 32))
            Text("学习 \(active.count) 天  ·  \(studyDuration(total))").foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 6) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { name in
                    Text(name).font(.subheadline).foregroundStyle(.secondary).padding(.bottom, 5)
                }
                ForEach(0..<((calendar.component(.weekday, from: month) + 5) % 7), id: \.self) { _ in Color.clear }
                ForEach(days, id: \.self) { day in
                    cell(day, active: active.contains(day))
                }
            }
        }.padding(20).rexGlass(cornerRadius: 20)
    }

    private func agenda(_ words: [StudyNote], _ sentences: [StudyNote]) -> some View {
        let day = study.days[selection]
        return VStack(alignment: .leading, spacing: 14) {
            Text(selection, format: .dateTime.month().day().weekday()).font(.title2.bold())
            Text("\(studyDuration(day?.seconds ?? 0))  ·  \(words.count) 个生词  ·  \(sentences.count) 句收藏")
                .foregroundStyle(.secondary)
            Divider()
            if day == nil && words.isEmpty && sentences.isEmpty {
                Text("当天没有学习记录").foregroundStyle(.secondary).padding(.top, 6)
            }
            ForEach(day?.sources ?? []) { source in
                Button { play(source, study.courses.first { $0.id == source.id }?.position) } label: {
                    Label(source.title, systemImage: "play.circle.fill").font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12).rexGlass(cornerRadius: 12)
                }.help("继续学习")
            }
            ForEach(words + sentences) { note in
                Button { play(note.source, note.cue.range.start.seconds) } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Label(note.word ?? note.cue.text, systemImage: note.word == nil ? "text.quote" : "book.closed")
                            .lineLimit(3).multilineTextAlignment(.leading)
                        Spacer()
                        Text(TimeFormat.clock(note.cue.range.start.seconds)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 32).contentShape(Rectangle())
                }.help("回到原片")
            }
        }.padding(.top, 12)
    }

    private func move(_ offset: Int) {
        if let target = calendar.date(byAdding: .month, value: offset, to: month) {
            selection = calendar.isDate(target, equalTo: .now, toGranularity: .month) ? calendar.startOfDay(for: .now) : target
        }
    }

    private func cell(_ date: Date, active: Bool) -> some View {
        let selected = date == selection
        let today = calendar.isDateInToday(date)
        return Button { selection = date } label: {
            Text(String(calendar.component(.day, from: date)))
                .font(.system(size: 15, weight: selected || today ? .bold : .medium))
                .frame(width: 40, height: 40)
                .foregroundStyle(selected ? Color.black : Color.primary)
                .background(selected ? Color.orange : .clear, in: Circle())
                .overlay(Circle().strokeBorder(today ? Color.orange : .clear))
                .overlay(alignment: .bottom) {
                    if active { Circle().fill(selected ? Color.black : Color.orange).frame(width: 5, height: 5).padding(.bottom, 4) }
                }
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .disabled(date > Date.now).opacity(date > Date.now ? 0.55 : 1)
        .accessibilityLabel(Text(date, format: .dateTime.month().day()))
        .accessibilityValue(active ? "有学习记录" : "无记录")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
