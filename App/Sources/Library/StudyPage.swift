import AVFoundation
import DesignSystem
import LearningCore
import MediaServerKit
import PlaybackKit
import SwiftUI
import TMDBKit

enum StudySection: String {
    case courses = "在学", words = "生词", sentences = "台词", calendar = "学习日历", discover = "按难度选片"
    var isNotebook: Bool { self == .words || self == .sentences }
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

/// 页面之间切换时保留各自的搜索条件、日期及本次窗口已获取的剧照。
@MainActor @Observable
final class StudyPageState {
    enum WordFilter: String, CaseIterable {
        case all = "全部", learning = "学习中", mastered = "已掌握"
    }

    var forms: [UUID: String] = [:]
    var wordSelection: UUID?
    var lineSelection: UUID?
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
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @Environment(\.openWindow) private var openWindow
    @State private var removed: [StudyNote] = []
    @State private var missingServer = false
    @State private var today = Calendar.current.startOfDay(for: .now)
    @State private var speaker: AVSpeechSynthesizer?
    @State private var clip: StudyNote?
    @Environment(\.scenePhase) private var scenePhase

    private var study: StudyLibrary { model.study }
    private var notes: [StudyNote] { page == .words ? study.words : study.sentences }
    private var query: Binding<String> { page == .words ? $state.wordQuery : $state.sentenceQuery }
    private var selection: Binding<UUID?> { page == .words ? $state.wordSelection : $state.lineSelection }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "学习空间") { EmptyView() }
            header.padding(.horizontal, layout.pad).padding(.bottom, 26)
            if let message = study.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle").padding(.horizontal, layout.pad)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    switch page {
                    case .courses: courses
                    case .words, .sentences: notebook
                    case .calendar: StudyCalendar(study: study, selection: $state.date, play: play)
                    case .discover: DiscoverPage()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, layout.pad).padding(.bottom, 48)
            }.scrollIndicators(.never).id(page)
        }
        .background(Pixon.base)
        .buttonStyle(ClickablePlainButtonStyle())
        .overlay(alignment: .bottom) { undo }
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
        .sheet(item: $clip) { NotePlayback(note: $0) }
        .onDisappear { speaker?.stopSpeaking(at: .immediate) }
        .onChange(of: page) { speaker?.stopSpeaking(at: .immediate) }
        .alert("找不到原服务器", isPresented: $missingServer) {
            Button("知道了") {}
        } message: { Text("请先重新连接收藏时使用的服务器和账号。") }
    }

    @ViewBuilder private var undo: some View {
        if let note = removed.last {
            HStack(spacing: 16) {
                Text(note.word.map { "已移除 \($0)" } ?? "已取消收藏")
                Button("撤销") {
                    study.restore(note)
                    if study.errorMessage == nil { _ = removed.popLast() }
                }.foregroundStyle(Pixon.accent)
            }
            .padding(.horizontal, 18).frame(height: 43).background(.regularMaterial, in: Capsule())
            .padding(.bottom, 20)
            .task(id: note.id) {
                AccessibilityNotification.Announcement("已移除笔记，可撤销").post()
                do { try await Task.sleep(for: .seconds(7)) } catch { return }
                removed.removeAll()
            }
        }
    }

    private var header: some View {
        let due = study.reviewPlan(on: today).due.count
        return HStack(spacing: 28) {
            ForEach([StudySection.courses, .words, .calendar, .discover], id: \.self) { tab in
                let active = page == tab || (tab == .words && page == .sentences)
                Button { show(tab) } label: {
                    Text(tab == .words ? "笔记" : tab.rawValue)
                        .font(.system(size: 15, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? Pixon.text : Pixon.muted)
                        .frame(height: 42)
                        .overlay(alignment: .bottom) { Capsule().fill(active ? Pixon.accent : .clear).frame(height: 2) }
                }
            }
            Spacer()
            if page != .courses && due > 0 {
                Button("开始复习  \(due)") { browse.push(.review) }.buttonStyle(PixonButton(.selected))
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Pixon.line).frame(height: 1) }
    }

    private func play(_ source: StudySource, _ position: Double?) {
        guard model.server(source.serverID) != nil else { missingServer = true; return }
        speaker?.stopSpeaking(at: .immediate)
        model.showPlayer(.study(serverID: source.serverID, itemID: source.itemID, position: position), using: openWindow)
    }

    private var featured: StudyCourse? { model.currentCourse ?? study.courses.first }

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
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text("选一部影片开始学习").font(.system(size: 26, weight: .bold))
                Text("在影片详情的更多操作中加入在学，或在播放时打开逐句学习。").foregroundStyle(Pixon.muted)
                HStack(spacing: 12) {
                    Button("按难度选片") { show(.discover) }.buttonStyle(PixonButton(.selected))
                    Button("搜索片库", action: searchLibrary).buttonStyle(PixonButton())
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(28)
                .background(Pixon.panel, in: RoundedRectangle(cornerRadius: 14))
        }
        let plan = study.reviewPlan(on: today)
        HStack(spacing: 15) {
            Image(systemName: "square.stack.3d.up").font(.title2).foregroundStyle(Pixon.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text("今日复习").font(.system(size: 17, weight: .semibold))
                Text(study.reviewError ?? (plan.due.isEmpty ? (plan.completed > 0 ? "今天已复习 \(plan.completed) 个词" : "今天暂无待复习的生词") :
                    "用电影原声复习 \(plan.due.count) 个单词")).foregroundStyle(Pixon.muted)
            }
            Spacer()
            if !plan.due.isEmpty {
                Button { browse.push(.review) } label: { Label("开始复习", systemImage: "arrow.right") }
                    .buttonStyle(PixonButton())
            }
        }
        .padding(.bottom, 23).padding(.horizontal, 2).overlay(alignment: .bottom) { Divider() }
        if !study.sentences.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle("最近收藏") { show(.sentences) }
                ForEach(study.sentences.prefix(3)) { note in
                    NoteLine(note: note, replay: { clip = note }, remove: { remove(note) })
                }
            }
        }
        if study.courses.count > 1 {
            SectionTitle("其他在学影片")
            LazyVGrid(columns: layout.columns(layout.landscapeCount), spacing: 16) {
                ForEach(study.courses.filter { $0.id != featured?.id }) { cover($0, large: false) }
            }
        }
    }

    private func remove(_ note: StudyNote) {
        study.remove(note)
        if study.errorMessage == nil { removed.append(note) }
    }

    @ViewBuilder private var notebook: some View {
        HStack(spacing: 14) {
            PixonSegments(values: [StudySection.words, .sentences],
                          selection: Binding(get: { page }, set: { show($0) }),
                          name: { $0 == .words ? "生词  \(study.words.count)" : "台词  \(study.sentences.count)" })
            if page == .words {
                Picker("学习状态", selection: $state.filter) {
                    ForEach(StudyPageState.WordFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().frame(width: 100)
            }
            Spacer()
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                TextField("搜索笔记", text: query).textFieldStyle(.plain)
                if !query.wrappedValue.isEmpty {
                    IconAction("xmark.circle.fill", "清空", diameter: 22) { query.wrappedValue = "" }
                }
            }.foregroundStyle(Pixon.muted).padding(.horizontal, 12).frame(width: 206, height: 33)
                .background(Pixon.control, in: RoundedRectangle(cornerRadius: 9))
        }
        let term = query.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = notes.filter { note in
                (page != .words || state.filter == .all || note.mastered == (state.filter == .mastered)) &&
                (term.isEmpty || [note.word, state.forms[note.id], note.cue.text, note.translation, note.source.title]
                    .compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(term) })
            }
        if let note = results.first(where: { $0.id == selection.wrappedValue }) ?? results.first {
            HStack(alignment: .top, spacing: layout.compact ? 20 : 40) {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if page == .words {
                            ForEach(WordForms.group(results, by: state.forms)) { group in
                                if group.notes.count > 1 {
                                    DisclosureGroup("\(group.id) · \(group.notes.count) 个词形") {
                                        ForEach(group.notes) { row($0, active: note.id) }
                                    }.padding(.vertical, 8)
                                } else if let first = group.notes.first { row(first, active: note.id) }
                            }
                        } else {
                            ForEach(results) { row($0, active: note.id) }
                        }
                    }
                }.frame(width: max(315, layout.content * (layout.compact ? 0.49 : 0.52)), height: max(360, layout.height - 255))
                noteDetail(note).id(note.id).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if notes.isEmpty {
            ContentUnavailableView(page == .words ? "收下第一个生词" : "收藏第一句台词",
                                   systemImage: "bookmark",
                                   description: Text(page == .words ? "在逐句学习中，按住 ⌥ 点击单词可保存生词和原句。" : "在逐句学习中，按 F 或点击书签收藏当前句。"))
                .frame(height: 300)
        } else {
            ContentUnavailableView {
                Label("没有匹配的记录", systemImage: "magnifyingglass")
            } actions: {
                Button("显示全部") { query.wrappedValue = ""; state.filter = .all }.buttonStyle(PixonButton())
            }.frame(height: 300)
        }
    }

    private func row(_ note: StudyNote, active: UUID) -> some View {
        let selected = active == note.id
        return HStack(spacing: 11) {
            IconAction("play", "回放原句", diameter: 31, style: .filled, size: 12) { clip = note }
            Button { selection.wrappedValue = note.id } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(note.word ?? note.cue.text).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                        .foregroundStyle(selected ? Pixon.accent : Pixon.text)
                    Text(note.word != nil ? note.cue.text : note.translation ?? note.source.title)
                        .font(.system(size: 13)).lineLimit(1).foregroundStyle(Pixon.muted)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            Button { play(note.source, note.cue.range.start.seconds) } label: {
                HStack(spacing: 4) {
                    Text(TimeFormat.clock(note.cue.range.start.seconds)).monospacedDigit()
                    Image(systemName: "arrow.up.right").font(.caption)
                }.foregroundStyle(Pixon.muted).font(.system(size: 12))
            }.help("回到原片的这一句").accessibilityLabel("回到原片的这一句")
        }.padding(13).background(selected ? Pixon.tint : Color.clear, in: RoundedRectangle(cornerRadius: 11))
            .overlay(alignment: .bottom) { if !selected { Divider() } }
    }

    private func noteDetail(_ note: StudyNote) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 9) {
                    Text([model.server(note.source.serverID)?.name, note.source.title, TimeFormat.clock(note.cue.range.start.seconds)]
                        .compactMap { $0 }.joined(separator: "  ·  ")).font(.system(size: 13)).foregroundStyle(Pixon.muted)
                    HStack(spacing: 8) {
                        Text(note.word ?? "收藏台词").font(.system(size: 26, weight: .bold))
                        if let word = note.word {
                            IconAction("speaker.wave.2", "朗读 " + word) {
                                if speaker == nil { speaker = AVSpeechSynthesizer() }
                                speaker?.stopSpeaking(at: .immediate)
                                let utterance = AVSpeechUtterance(string: word)
                                utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
                                speaker?.speak(utterance)
                            }
                        }
                    }
                }
                Spacer()
                IconAction("bookmark.fill", "移出笔记") { remove(note) }
            }
            if let word = note.word {
                DictionaryMeaning(word: word, sentence: note.cue.text)
            }
            Button { clip = note } label: { StudyArtwork(source: note.source) }
                .accessibilityLabel("回放原句").help("仅回放这一句")
            Text(note.cue.text).font(.system(size: 19, weight: .medium)).textSelection(.enabled)
            if let translation = note.translation { Text(translation).font(.system(size: 15)).foregroundStyle(Pixon.muted) }
            HStack {
                Button { play(note.source, note.cue.range.start.seconds) } label: { Label("回到原片", systemImage: "arrow.up.right") }
                    .buttonStyle(PixonButton())
                if note.word != nil {
                    Button(note.mastered ? "已掌握" : "标为掌握") { study.toggleMastery(note) }
                        .buttonStyle(PixonButton(note.mastered ? .selected : .quiet))
                }
            }
        }.padding(.leading, layout.compact ? 20 : 38)
            .overlay(alignment: .leading) { Rectangle().fill(Pixon.line).frame(width: 1) }
    }
}

struct NoteLine: View {
    let note: StudyNote
    var replay: () -> Void
    var remove: (() -> Void)?
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 16) {
            IconAction("play", "回放原句", style: .filled, size: 12, action: replay)
            VStack(alignment: .leading, spacing: 5) {
                Text(note.cue.text).font(.system(size: 15, weight: .medium)).lineLimit(2)
                if let translation = note.translation { Text(translation).foregroundStyle(Pixon.muted).lineLimit(1) }
            }
            Spacer()
            let time = note.cue.range.start.seconds
            Button {
                model.showPlayer(.study(serverID: note.source.serverID, itemID: note.source.itemID, position: time), using: openWindow)
            } label: {
                HStack(spacing: 7) {
                    Text(note.source.title).lineLimit(1)
                    Text(TimeFormat.clock(time)).monospacedDigit()
                    Image(systemName: "arrow.up.right").font(.caption)
                }.foregroundStyle(Pixon.muted).font(.system(size: 13))
            }
            .buttonStyle(ClickablePlainButtonStyle()).disabled(model.server(note.source.serverID) == nil)
            if let remove { IconAction("bookmark.fill", "移出笔记", action: remove) }
        }.padding(.bottom, 15).overlay(alignment: .bottom) { Divider() }
    }
}

private struct StudyArtwork: View {
    let source: StudySource
    var ratio: CGFloat = 16 / 9
    @Environment(AppModel.self) private var model
    @State private var url: URL?
    var body: some View {
        MediaArtwork(url: url, ratio: ratio, radius: 11, pixels: 1120)
            .overlay { Image(systemName: "play.circle").font(.system(size: 44)).foregroundStyle(.white).shadow(radius: 6) }
            .task(id: source.id) {
                url = nil
                guard let client = model.server(source.serverID)?.client,
                      let item = try? await client.item(source.itemID), !Task.isCancelled else { return }
                url = client.imageURL(for: item, type: item.kind == .episode ? .primary : .backdrop, maxWidth: 1120)
                    ?? client.imageURL(for: item, type: .thumb, maxWidth: 1120)
                    ?? client.imageURL(for: item, type: .primary, maxWidth: 1120)
            }
    }
}

struct NotePlayback: View {
    let note: StudyNote
    var hideAnswer = false
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var clip = ReviewClip()

    private var mainBusy: Bool {
        ReviewClip.busy(model.playbackEngine) || model.activeSession?.discMenu != nil || model.activeSession?.openingDiscMenu == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(note.source.title + "  ·  原句回放").font(.system(size: 19, weight: .semibold)).lineLimit(1)
                Spacer()
                IconAction("xmark", "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text([model.server(note.source.serverID)?.name, TimeFormat.clock(note.cue.range.start.seconds)].compactMap { $0 }.joined(separator: " · "))
                .foregroundStyle(Pixon.muted)
            if let player = clip.engine {
                PlayerSurface(engine: player)
                    .id(ObjectIdentifier(player)).frame(width: 492, height: 277)
                    .overlay {
                        if clip.state == .loading || player.isWaitingForMedia {
                            ProgressView("正在加载片段…").controlSize(.small)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.black).environment(\.colorScheme, .dark)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 11)).allowsHitTesting(false)
                HStack {
                    ProgressView(value: min(1, max(0, (player.absoluteTime - note.cue.range.start.seconds) /
                        max(0.1, note.cue.range.end.seconds - note.cue.range.start.seconds)))).tint(Pixon.accent)
                    IconAction(player.isMuted ? "speaker.slash" : "speaker.wave.2", "切换片段声音") { player.isMuted.toggle() }
                    IconAction("stop.fill", "停止回放") { clip.stop() }
                }
            } else {
                Button(action: replay) { StudyArtwork(source: note.source) }.buttonStyle(ClickablePlainButtonStyle())
                    .accessibilityLabel("重新回放").disabled(mainBusy)
                if mainBusy { Text("暂停正片后可播放片段").foregroundStyle(Pixon.muted) }
                else if let message = clip.message { Text(message).foregroundStyle(Pixon.muted) }
                else {
                    HStack {
                        Button("重新回放", action: replay).buttonStyle(PixonButton())
                        if !hideAnswer, clip.state == .finished, model.server(note.source.serverID) != nil {
                            Spacer()
                            Button("从这句继续学") {
                                dismiss()
                                model.showPlayer(.study(serverID: note.source.serverID, itemID: note.source.itemID,
                                                        position: note.cue.range.start.seconds), using: openWindow)
                            }
                            .buttonStyle(PixonButton(.selected))
                            .help("从本句开始播放原片，不改变观影进度")
                        }
                    }
                }
            }
            Text(hideAnswer ? (note.reviewPrompt ?? "回想这个词的意思") : note.cue.text).lineLimit(3).font(.headline)
            if !hideAnswer, let translation = note.translation { Text(translation).foregroundStyle(Pixon.muted).lineLimit(2) }
        }
        .padding(24).frame(width: 540).background(Pixon.panel)
        .onAppear(perform: replay)
        .onDisappear { clip.stop() }
        .onChange(of: mainBusy) { _, busy in if busy { clip.stop() } }
    }

    private func replay() {
        guard !mainBusy else { return }
        clip.play(note, client: model.server(note.source.serverID)?.client, main: model.playbackEngine)
    }
}

/// 生词复习沿用原来的每日计划和写入规则。答错的词在本轮末尾再练一次，不重复写复习记录。
struct DailyReview: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.openWindow) private var openWindow
    @Environment(\.libraryLayout) private var layout
    @State private var retry: [StudyNote] = []
    @State private var revealed = false
    @State private var clip: StudyNote?
    @State private var count = 0

    var body: some View {
        let plan = model.study.reviewPlan()
        let note = plan.due.first ?? retry.first
        VStack(spacing: 14) {
            HStack {
                IconAction("chevron.left", "返回") { browse.back() }
                SectionTitle("原句复习", size: 27)
                Spacer()
            }.padding(.horizontal, layout.pad).frame(height: 84)
            ScrollView {
                if let note {
                    VStack(spacing: 18) {
                        HStack {
                            Text("余 \(plan.due.count + retry.count) 词").foregroundStyle(Pixon.muted)
                            ProgressView(value: Double(max(0, plan.completed - retry.count)), total: Double(max(1, plan.total)))
                                .tint(Pixon.accent).frame(width: 126)
                            Spacer()
                            Text(note.source.title + "   ·   " + TimeFormat.clock(note.cue.range.start.seconds))
                                .foregroundStyle(Pixon.muted).lineLimit(1)
                        }
                        Button { clip = note } label: { StudyArtwork(source: note.source, ratio: 2.44) }
                            .buttonStyle(ClickablePlainButtonStyle()).accessibilityLabel("回放原句")
                        Text(revealed ? note.cue.text : (note.reviewPrompt ?? "回想这个词的意思"))
                            .font(.system(size: 23, weight: .semibold)).multilineTextAlignment(.center)
                        if let translation = note.translation { Text(translation).font(.system(size: 15)).foregroundStyle(Pixon.muted) }
                        if let error = model.study.reviewError { Text(error).foregroundStyle(.red) }
                        if revealed {
                            if let word = note.word {
                                Text(word).font(.title2.bold()).foregroundStyle(Pixon.accent)
                                DictionaryMeaning(word: word, sentence: note.cue.text).id(note.id)
                            }
                            HStack(spacing: 14) {
                                Button("忘了，再来一次") { answer(note, remembered: false, repeatOnly: plan.due.isEmpty) }
                                    .buttonStyle(PixonButton(height: 40))
                                Button("记得") { answer(note, remembered: true, repeatOnly: plan.due.isEmpty) }
                                    .buttonStyle(PixonButton(.selected, height: 40))
                            }
                        } else {
                            Button("查看答案") { revealed = true }.buttonStyle(PixonButton(.selected, height: 40))
                        }
                    }.frame(maxWidth: min(680, max(490, layout.height * 0.75)))
                } else {
                    VStack(spacing: 22) {
                        let next = browse.resume.first(where: { model.server($0.serverID)?.state == .online })
                        if let next {
                            MediaArtwork(url: next.image(in: model, width: 1280), ratio: 3.2, pixels: 1280)
                            Text(next.item.cardTitle).foregroundStyle(Pixon.muted)
                        }
                        Text("本轮复习完成").font(.system(size: 28, weight: .bold))
                        Text("已复习 \(count) 个词" + (next?.item.watchPosition.map { "，正片仍停在 " + $0 } ?? ""))
                            .foregroundStyle(Pixon.muted)
                        HStack(spacing: 15) {
                            Button("回到学习空间") { browse.back() }.buttonStyle(PixonButton(height: 41))
                            if let next {
                                Button("继续观看") { next.play(in: model, openWindow: openWindow) }
                                    .buttonStyle(PixonButton(.selected, height: 41))
                            }
                        }
                    }.frame(maxWidth: 690)
                }
            }.frame(maxWidth: .infinity)
        }
        .background(Pixon.base)
        .sheet(item: $clip) { NotePlayback(note: $0, hideAnswer: !revealed) }
    }

    private func answer(_ note: StudyNote, remembered: Bool, repeatOnly: Bool) {
        if repeatOnly {
            retry.removeFirst()
        } else {
            guard model.study.review(note, remembered: remembered) else { return }
            count += 1
        }
        if !remembered { retry.append(note) }
        revealed = false
    }
}

private struct DiscoverPage: View {
    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    @Environment(\.libraryLayout) private var layout
    @State private var level = "全部"
    @State private var missing: CatalogEntry?

    var body: some View {
        let titles = model.recommendations.titles
        let refs = titles.mapValues(\.ref)
        let sections = HomeShelves(refs: refs, inLibrary: { model.match($0) != nil })
        VStack(alignment: .leading, spacing: 21) {
            PixonSegments(values: ["全部","A2","B1","B2","C1"], selection: $level) { value in
                ["A2": "A2 入门","B1": "B1 进阶","B2": "B2 高阶","C1": "C1 熟练"][value] ?? value
            }
            if titles.isEmpty {
                HStack {
                    SectionTitle("按难度推荐")
                    Spacer()
                    if model.recommendations.isLoading { ProgressView().controlSize(.small) }
                    if model.servers.isEmpty {
                        Button("连接 Emby") { browse.showAdd = true }.buttonStyle(PixonButton(.selected))
                    } else {
                        Button("影视资料设置") { browse.select(.settings) }.buttonStyle(PixonButton())
                    }
                }
                // 未配置 TMDB 或离线时仍可浏览内置选片清单，不把它伪装成已经入库的影片。
                LazyVStack(spacing: 0) {
                    ForEach(LearningCatalog.allEntries.filter { level == "全部" || $0.level == level }) { entry in
                        Button {
                            if model.servers.isEmpty { missing = entry }
                            else { browse.search(); browse.searchTerm = entry.title }
                        } label: {
                            HStack(spacing: 18) {
                                Text(entry.level).foregroundStyle(Pixon.accent)
                                    .frame(width: 42, height: 32).background(Pixon.tint, in: RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(entry.title).font(.system(size: 16, weight: .semibold))
                                    Text(entry.reason).foregroundStyle(Pixon.muted)
                                }
                                Spacer()
                                Text(String(entry.year)).foregroundStyle(Pixon.muted)
                                Image(systemName: model.servers.isEmpty ? "chevron.right" : "magnifyingglass")
                            }.padding(.vertical, 16).contentShape(Rectangle())
                        }.buttonStyle(ClickablePlainButtonStyle())
                        Divider()
                    }
                }
            }
            group("片库已有", entries: sections.library, titles: titles)
            group("更多推荐 · 暂未入库", entries: sections.discover, titles: titles)
        }.sheet(item: $missing) { entry in
            VStack(alignment: .leading, spacing: 17) {
                let info = titles[entry.id]
                HStack {
                    SectionTitle(info?.title ?? entry.title)
                    Spacer()
                    IconAction("xmark", "关闭") { missing = nil }
                }
                if let image = model.tmdb?.imageURL(info?.backdropPath, size: .original) {
                    MediaArtwork(url: image, pixels: 940)
                }
                Text(entry.level + "   ·   " + entry.reason)
                Text("已连接的片库中还没有这部作品。可换一部，或连接收录它的 Emby。").foregroundStyle(Pixon.muted)
                HStack {
                    Button("继续选片") { missing = nil }.buttonStyle(PixonButton())
                    Button("连接 Emby") { missing = nil; browse.showAdd = true }.buttonStyle(PixonButton(.selected))
                }
            }.padding(22).frame(width: 486).background(Pixon.panel)
        }
    }

    @ViewBuilder private func group(_ title: String, entries: [CatalogEntry], titles: [String: TMDBTitle]) -> some View {
        let filtered = entries.filter { level == "全部" || $0.level == level }
        if !filtered.isEmpty {
            SectionTitle(title)
            LazyVGrid(columns: layout.columns(layout.landscapeCount), spacing: 24) {
                ForEach(filtered) { entry in
                    let info = titles[entry.id]
                    Button {
                        if let ref = info?.ref, let match = model.match(ref) { browse.detail(match, scoped: false) }
                        else { missing = entry }
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            MediaArtwork(url: model.tmdb?.imageURL(info?.backdropPath ?? info?.posterPath, size: .original))
                                .overlay(alignment: .bottomTrailing) {
                                    Text(entry.level).font(.caption.bold()).foregroundStyle(.white)
                                        .padding(5).background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 5)).padding(9)
                                }
                            Text(info?.title ?? entry.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            Text(entry.reason).font(.system(size: 13)).foregroundStyle(Pixon.muted).lineLimit(1)
                        }
                    }.buttonStyle(ClickablePlainButtonStyle())
                }
            }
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
    @Environment(\.theme) private var theme

    @Environment(AppModel.self) private var model
    @Environment(LibraryBrowser.self) private var browse
    private var action: String { course.position == nil ? "开始学习" : "继续学习" }

    private var phrase: String? {
        guard large, let at = course.position else { return nil }
        return model.study.sentences.first {
            $0.source.id == course.id && $0.cue.range.start.seconds <= at && at < $0.cue.range.end.seconds
        }?.cue.text
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: large ? theme.metrics.radiusLg : theme.metrics.radiusMd, style: .continuous)
        let artwork = state.artwork[course.id]
        let known = browse.index.match(serverID: course.source.serverID, itemID: course.source.itemID)
        Button(action: play) {
            ZStack(alignment: large ? .leading : .bottomLeading) {
                Color(white: 0.105)
                if let url = artwork?.url ?? known?.image(in: model, width: 1920) {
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
                    let position = large ? course.position.map { "上次学到 " + TimeFormat.clock($0) } : nil
                    Text([server?.name ?? "未连接服务器", position].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                    Text(course.source.title).font(.system(size: large ? 30 : 16, weight: .bold))
                        .lineLimit(2).minimumScaleFactor(0.8)
                    if let phrase {
                        Text(phrase).lineLimit(1).font(.system(size: 16)).foregroundStyle(.white.opacity(0.9))
                    } else if !large, let seconds = course.position {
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
            .frame(height: large ? 270 : 152)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(hovered ? 0.4 : 0.1)))
            .contentShape(shape)
        }
        .buttonStyle(ClickablePlainButtonStyle())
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
    @Environment(\.libraryLayout) private var layout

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
            HStack(alignment: .top, spacing: 34) {
                monthGrid(days, active, total).frame(width: max(410, (layout.content - 34) * 0.64))
                agenda(words, sentences).frame(minWidth: 255, maxWidth: .infinity, alignment: .leading)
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
        }.padding(.top, 12)
    }

    private func agenda(_ words: [StudyNote], _ sentences: [StudyNote]) -> some View {
        let day = study.days[selection]
        let sources = day?.sources ?? []
        return VStack(alignment: .leading, spacing: 14) {
            Text(selection, format: .dateTime.month().day().weekday()).font(.title2.bold())
            Text("\(studyDuration(day?.seconds ?? 0))  ·  \(words.count) 个生词  ·  \(sentences.count) 句收藏")
                .foregroundStyle(.secondary)
            Divider()
            if day == nil && words.isEmpty && sentences.isEmpty {
                Text("当天没有学习记录").foregroundStyle(.secondary).padding(.top, 6)
            }
            if let first = sources.first {
                let point = study.courses.first { $0.id == first.id }?.position
                Button { play(first, point) } label: { StudyArtwork(source: first) }
                    .buttonStyle(ClickablePlainButtonStyle()).accessibilityLabel("继续学习 " + first.title)
                Text(first.title).font(.system(size: 17, weight: .semibold))
                Button("继续学习") { play(first, point) }.buttonStyle(PixonButton())
            }
            ForEach(sources.dropFirst()) { source in
                Button { play(source, study.courses.first { $0.id == source.id }?.position) } label: {
                    Label(source.title, systemImage: "play.circle").font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 7)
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
        let duration = study.days[date]?.seconds ?? 0
        return Button { selection = date } label: {
            VStack(spacing: 7) {
                Text(String(calendar.component(.day, from: date)))
                    .font(.system(size: 15, weight: selected || calendar.isDateInToday(date) ? .bold : .medium))
                Text(duration > 0 ? studyDuration(duration) : active ? "已收藏" : " ")
                    .font(.system(size: 11)).foregroundStyle(Pixon.accent).lineLimit(1).minimumScaleFactor(0.76)
            }
            .frame(maxWidth: .infinity, minHeight: layout.compact ? 56 : 72)
            .foregroundStyle(selected ? Pixon.accent : Pixon.text)
            .background(selected ? Pixon.tint : Pixon.control, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? Pixon.accent : .clear))
            .contentShape(Rectangle())
        }
        .disabled(date > Date.now).opacity(date > Date.now ? 0.55 : 1)
        .accessibilityLabel(Text(date, format: .dateTime.month().day()))
        .accessibilityValue(active ? "有学习记录" : "无记录")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
