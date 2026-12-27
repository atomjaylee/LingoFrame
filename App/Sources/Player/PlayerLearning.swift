import AVFoundation
import CoreServices
import DesignSystem
import LearningCore
import MediaServerKit
import PlaybackKit
import SwiftUI
import Translation

// 视频保留原字幕；双语、查词和逐句精听由独立学习面板提供。

// MARK: - 字幕层

/// 视频只显示内核当前选中的原字幕，不读取学习窗口的识别和翻译结果。
struct PlaybackSubtitleOverlay: View {
    let engine: NativePlayerEngine

    var body: some View {
        if let text = engine.currentSubtitleText {
            Text(text)
                .font(.system(size: 28, weight: .semibold))
                .multilineTextAlignment(.center)
                .shadow(color: .black.opacity(0.85), radius: 1.5, y: 1)
                .shadow(color: .black.opacity(0.45), radius: 7)
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
        }
    }
}

private enum SubtitleText {
    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// 去掉词两端的标点，保留词中间的撇号和连字符（I'm、well-known）。
    static func bare(_ word: String) -> String {
        word.trimmingCharacters(in: .punctuationCharacters.union(.symbols)).trimmingCharacters(in: CharacterSet(charactersIn: "‘’“”"))
    }
}

/// 光盘位图字幕（PGS / DVB / DVD）按视频内容区域定位，不受控制条和窗口尺寸影响。
struct BitmapSubtitleOverlay: View {
    let engine: NativePlayerEngine

    var body: some View {
        GeometryReader { proxy in
            let videoRect = fittedVideoRect(container: proxy.size, video: engine.presentationSize)
            ForEach(engine.currentSubtitleImages) { subtitle in
                let frame = subtitle.frame(in: videoRect)
                Image(decorative: subtitle.cgImage, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            }
        }
    }

    private func fittedVideoRect(container: CGSize, video: CGSize) -> CGRect {
        guard video.width > 0, video.height > 0 else { return CGRect(origin: .zero, size: container) }
        let scale = min(container.width / video.width, container.height / video.height)
        let size = CGSize(width: video.width * scale, height: video.height * scale)
        return CGRect(x: (container.width - size.width) / 2,
                      y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }
}

private struct SubtitleWord: View {
    let word: String
    let color: Color
    let saved: Bool
    let translation: String?
    @Binding var lookup: WordLookup?
    let identity: WordLookup
    let save: () -> Void
    let action: () -> Void
    @State private var isHovered = false

    private var isSelected: Bool { lookup == identity }

    var body: some View {
        Text(word)
            .underline(saved, color: .orange.opacity(0.75))
            .foregroundStyle(isSelected ? .black : color)
            .padding(.horizontal, 1)
            .background {
                if isSelected { RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.white) }
                else if isHovered { RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.white.opacity(0.18)) }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .hoverTransition(value: isHovered)
            .gesture(TapGesture().modifiers(.option).onEnded { save() }
                .exclusively(before: TapGesture().onEnded { action() }))
            .accessibilityAction(named: "加入生词本", save)
            .clickablePointer()
            .popover(isPresented: Binding(get: { isSelected }, set: { if !$0 { lookup = nil } })) {
                LookupCard(lookup: identity, translation: translation, save: {
                    save()
                    lookup = nil
                }) { lookup = nil }
                .environment(\.colorScheme, .dark)
            }
    }
}

/// 从左到右排、放不下就换行、每行居中的布局，用来排可点击的字幕单词。
struct FlowLayout: Layout {
    var spacing: Double = 6
    var lineSpacing: Double = 4
    var alignment: HorizontalAlignment = .center

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * Double(max(rows.count - 1, 0))
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(width: bounds.width, subviews: subviews) {
            var x = bounds.minX + (alignment == .leading ? 0 : (bounds.width - row.width) / 2)
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: Double = 0; var height: Double = 0 }

    private func rows(width: Double, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (i, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            let needed = row.items.isEmpty ? size.width : row.width + spacing + size.width
            if needed > width, !row.items.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append(i)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

// MARK: - 查词

struct WordLookup: Equatable {
    let word: String
    let sentence: String
    let line: Int
    let index: Int
}

/// 查词卡片：单词、朗读、系统词典里的释义，以及这句原文。
struct LookupCard: View {
    @Environment(AppModel.self) private var model
    let lookup: WordLookup
    let translation: String?
    let save: (() -> Void)?
    let close: () -> Void
    @State private var speaker: AVSpeechSynthesizer?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(lookup.word).font(.system(size: 20, weight: .semibold))
                Spacer()
                Button {
                    let utterance = AVSpeechUtterance(string: lookup.word)
                    utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
                    if speaker == nil { speaker = AVSpeechSynthesizer() }
                    speaker?.stopSpeaking(at: .immediate)
                    speaker?.speak(utterance)
                } label: { Image(systemName: "speaker.wave.2.fill") }
                    .buttonStyle(RexIconButtonStyle(diameter: 36))
                    .accessibilityLabel("朗读")
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(RexIconButtonStyle(diameter: 36))
                    .accessibilityLabel("关闭词典")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(lookup.sentence).font(.system(size: 15, weight: .medium))
                        if let translation, !translation.isEmpty {
                            Text(translation).font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    DictionaryMeaning(word: lookup.word, sentence: lookup.sentence)
                }
                .textSelection(.enabled)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            if let save {
                HStack {
                    let saved = model.study.hasWord(lookup.word)
                    Button(saved ? "已加入生词本" : "加入生词本", action: save)
                        .buttonStyle(RexChipStyle(isSelected: true))
                        .disabled(saved)
                    Spacer()
                    Button("返回字幕", action: close).buttonStyle(RexChipStyle(isSelected: false))
                }
            }
        }
        .padding(16)
        .frame(width: 360)
        .background(Color(red: 0.27, green: 0.31, blue: 0.34).opacity(0.94), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
        .onTapGesture {}
        .onDisappear { speaker?.stopSpeaking(at: .immediate) }
    }
}

struct DictionaryMeaning: View {
    let word: String
    let sentence: String
    @State private var entry: DictionaryEntry?
    @State private var base = ""
    @State private var loading = true
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if loading {
                Text("正在查词…").foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("系统词典").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    if base != word.lowercased() {
                        Text("原形 " + base).font(.subheadline.bold()).foregroundStyle(.orange)
                    }
                    Spacer()
                    if let entry, entry.summary != entry.full || entry.full.count > 36 {
                        Button(expanded ? "收起" : "更多释义") { expanded.toggle() }
                            .buttonStyle(.link).clickablePointer()
                    }
                }
                if let entry {
                    Text(expanded ? entry.full : entry.summary)
                        .font(.system(size: 14)).lineSpacing(3)
                        .lineLimit(expanded ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } else {
                    Text("未找到匹配的英文释义").foregroundStyle(.secondary)
                    if let encoded = word.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                       let url = URL(string: "dict://" + encoded) {
                        Link("在系统词典中查找", destination: url)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: word) {
            loading = true
            expanded = false
            let result = await Self.lookup(word, sentence: sentence)
            guard !Task.isCancelled else { return }
            (base, entry) = result
            loading = false
        }
    }

    @concurrent private static func lookup(_ word: String, sentence: String) async -> (String, DictionaryEntry?) {
        func definition(_ term: String) -> DictionaryEntry? {
            guard !term.isEmpty else { return nil }
            let range = CFRange(location: 0, length: term.utf16.count)
            guard let text = DCSCopyTextDefinition(nil, term as CFString, range)?.takeRetainedValue() as String? else { return nil }
            return DictionaryEntry(word: term, text: text)
        }
        let base = WordForms.base(word, sentence: sentence)
        let match = definition(word)
        if base != word.lowercased(), match == nil || match?.summary.contains("→") == true {
            return (base, definition(base) ?? match)
        }
        return (base, match)
    }
}

// MARK: - 学习面板

/// 字幕学习窗口：布局对应设计稿 Player 画板的字幕栏，字幕列表跟随播放，常用操作固定在底部。
struct LearningPanel: View {
    @Environment(AppModel.self) private var model
    @Bindable var session: PlaybackSession
    let hide: () -> Void
    @State private var followRequest = 0

    private var currentLine: Int? {
        session.activeLine ?? session.primaryCues.indices.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if session.subtitleMode == .bilingual, let note = session.translationNote {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
            if session.subtitleMode == .off {
                ContentUnavailableView("学习字幕已隐藏", systemImage: "captions.bubble")
                    .frame(maxWidth: .infinity, minHeight: 270, maxHeight: .infinity)
            } else {
                TranscriptList(session: session, currentLine: currentLine, followRequest: followRequest)
                    .id(session.learningPrimarySubtitle)
                    .id(session.studySource?.id)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 270, maxHeight: .infinity)
            }
            StudyControls(session: session) { followRequest += 1 }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background(Color(white: 0.075).opacity(0.97))
        .background(.ultraThinMaterial)
        .modifier(SubtitleTranslation(session: session))
        .onAppear { session.setLearningPanelVisible(true) }
        .onDisappear {
            session.setLearningPanelVisible(false)
            model.study.flush()
        }
        .task(id: session.studySource?.id) {
            guard let source = session.studySource else { return }
            // 同一次学习中手动移出在学后，只计时，不重新加入。
            var autoEnroll = !model.study.courses.contains { $0.id == source.id }
            while !Task.isCancelled {
                let playing = session.isStudying
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, session.isLearningPanelVisible, session.studySource?.id == source.id else { return }
                if playing, session.isStudying {
                    model.study.recordSecond(source, position: session.engine.absoluteTime, autoEnroll: autoEnroll)
                    autoEnroll = false
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Text("字幕").font(.system(size: 15, weight: .semibold))
                if let currentLine {
                    Text("第 \(currentLine + 1) 句 / 共 \(session.primaryCues.count) 句")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.45))
                }
                Spacer(minLength: 8)
            }
            .frame(maxWidth: .infinity, minHeight: 26)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents()
            subtitleMenu
            Button(action: hide) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickablePointer()
            .foregroundStyle(.secondary)
            .accessibilityLabel("关闭面板")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var subtitleMenu: some View {
        Menu {
            Menu("主字幕") {
                ForEach(session.subtitleOptions) { option in
                    Button { session.selectPrimarySubtitle(option) } label: {
                        if option == session.learningPrimarySubtitle { Label(option.title, systemImage: "checkmark") }
                        else { Text(option.title) }
                    }
                }
            }
            Menu("副字幕") {
                Button { session.selectSecondarySubtitle(nil) } label: {
                    if session.secondarySubtitle == nil { Label("无", systemImage: "checkmark") }
                    else { Text("无") }
                }
                Divider()
                ForEach(session.subtitleOptions) { option in
                    Button { session.selectSecondarySubtitle(option) } label: {
                        if option == session.secondarySubtitle { Label(option.title, systemImage: "checkmark") }
                        else { Text(option.title) }
                    }
                }
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 14))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).clickablePointer().menuIndicator(.hidden)
        .foregroundStyle(.secondary)
        .accessibilityLabel("字幕设置")
    }
}

/// 翻译会话只存在于学习窗口中，窗口关闭后系统任务随视图取消。
struct SubtitleTranslation: ViewModifier {
    let session: PlaybackSession
    @State private var configuration: TranslationSession.Configuration?
    @State private var nextConfiguration = TranslationSession.Configuration(source: Locale.Language(identifier: "en"),
                                                                           target: Locale.Language(identifier: "zh-Hans"))

    func body(content: Content) -> some View {
        content
            .task(id: session.systemTranslationID) {
                configuration = nil
                guard await session.prepareSystemTranslation() else { return }
                nextConfiguration.invalidate()
                configuration = nextConfiguration
            }
            .translationTask(configuration) { translator in
                await session.translateSubtitles(using: translator)
            }
    }
}

/// 逐句跳转和学习设置固定在面板底部，给字幕阅读留出空间。
private struct StudyControls: View {
    @Bindable var session: PlaybackSession
    let followCurrent: () -> Void

    var body: some View {
        let hasLines = !session.primaryCues.isEmpty
        VStack(alignment: .leading, spacing: 9) {
            GeometryReader { geometry in
                // 三个按钮按 1 : 1.3 : 1 分配，重播本句最宽。
                let unit = (geometry.size.width - 12) / 3.3
                HStack(spacing: 6) {
                    step("backward.end.fill", "上一句", prominent: false) { session.previousSentence() }
                        .frame(width: unit)
                    step("arrow.counterclockwise", "重播本句", prominent: true) { session.replaySentence() }
                        .frame(width: unit * 1.3)
                    step("forward.end.fill", "下一句", prominent: false) { session.nextSentence() }
                        .frame(width: unit)
                }
            }
            .frame(height: 38)
            .disabled(!hasLines)
            HStack(spacing: 6) {
                Menu {
                    Picker("单句循环", selection: $session.loopMode) {
                        ForEach(LoopMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    setting("repeat", session.loopEnabled ? session.loopMode.rawValue : "循环", active: session.loopEnabled)
                }
                .disabled(!hasLines || session.subtitleMode == .off)
                .help("单句循环（L）")

                Button { session.pauseAfterSentence.toggle() } label: {
                    setting("pause.fill", "句末停", active: session.pauseAfterSentence && !session.loopEnabled)
                }
                .disabled(!hasLines || session.subtitleMode == .off || session.loopEnabled)
                .help(session.loopEnabled ? "循环时自动接续" : "每句后暂停")

                Menu {
                    Picker("字幕显示", selection: $session.subtitleMode) {
                        ForEach(SubtitleMode.allCases) { mode in Text(mode.short).tag(mode) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    setting("captions.bubble", session.subtitleMode.short)
                }
                .help("切换学习字幕（H） · 开关翻译（T）")

                Menu {
                    ForEach(PlaybackSession.rateSteps, id: \.self) { rate in
                        Button { session.setRate(rate) } label: {
                            let title = String(format: "%g×", rate)
                            if abs(session.engine.rate - rate) < 0.001 { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                    }
                } label: {
                    setting("speedometer", String(format: "%g×", session.engine.rate))
                }
                .help("播放速度（[ / ]）")
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.08)).frame(height: 1) }
    }

    private func step(_ icon: String, _ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button {
            followCurrent()
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(.white)
            .background(.white.opacity(prominent ? 0.18 : 0.08),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickablePointer()
        .help(title == "上一句" ? "本句开始超过 1.2 秒时先回句首，再按一次回到上一句" : title == "重播本句" ? "重播本句（R）" : title)
    }

    private func setting(_ icon: String, _ title: String, active: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(title).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, minHeight: 28)
        .foregroundStyle(active ? Color.orange : .white.opacity(0.8))
        .background((active ? Color.orange : .white).opacity(active ? 0.15 : 0.06),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .clickablePointer()
    }
}

extension PlaybackSession {
    fileprivate var isStudying: Bool {
        isLearningPanelVisible && subtitleMode != .off && engine.state == .playing && !engine.isWaitingForMedia
    }

    var studySource: StudySource? {
        guard let serverID, let item else { return nil }
        return item.studySource(serverID: serverID)
    }

    func toggleSentence(_ cue: SubtitleCue, in study: StudyLibrary) {
        guard let source = studySource else { return }
        study.toggleSentence(source: source, cue: cue, translation: translation(for: cue))
        flash(study.errorMessage ?? (study.sentence(source: source, cue: cue) == nil
                                    ? "已取消收藏" : "已存到学习空间 › 笔记 › 台词"))
    }
}

private struct TranscriptList: View {
    @Environment(AppModel.self) private var model
    let session: PlaybackSession
    let currentLine: Int?
    let followRequest: Int
    @State private var noteFeedback: String?
    @State private var lookup: WordLookup?
    @State private var resumeAfterLookup = false
    @State private var following = true
    @State private var revealed: SubtitleCue?

    var body: some View {
        if session.primaryCues.isEmpty {
            VStack(spacing: 10) {
                if session.subtitleNote?.contains("正在") == true {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "captions.bubble")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.secondary)
                }
                Text("暂无可学习的文本字幕")
                    .font(.system(size: 14, weight: .semibold))
                Text(session.subtitleNote ?? "正在读取字幕")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 230)
            }
                .frame(maxHeight: .infinity)
        } else {
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            let cues = session.primaryCues
                            ForEach(cues.indices, id: \.self) { i in
                                row(i, cues[i]).id(i)
                            }
                        }
                        .padding(.horizontal, 6)
                    }
                    .scrollIndicators(.never)
                    .onScrollPhaseChange { _, phase in
                        if phase == .interacting || phase == .decelerating { following = false }
                    }
                    .padding(.bottom, 30)
                    .overlay(alignment: .bottom) {
                        Group {
                            if let noteFeedback, session.hud == noteFeedback {
                                Text(noteFeedback).font(.system(size: 12, weight: .medium))
                                    .lineLimit(1).foregroundStyle(.secondary)
                            } else if !following, let currentLine {
                                Button {
                                    following = true
                                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(currentLine, anchor: .center) }
                                } label: {
                                    Label("回到当前句", systemImage: "scope")
                                        .font(.system(size: 12, weight: .semibold))
                                        .padding(.horizontal, 12).padding(.vertical, 4)
                                        .background(.white.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain).clickablePointer()
                            } else {
                                Text(session.subtitleMode == .blurPrimary ? "悬停查看原句  ·  ⌥ 点击单词收藏" : "点时间跳转  ·  点词查义  ·  ⌥ 点词收藏")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(height: 30)
                    }
                    .onChange(of: followRequest) {
                        guard !following else { return }
                        following = true
                        if let currentLine { proxy.scrollTo(currentLine, anchor: .center) }
                    }
                    .onChange(of: currentLine, initial: true) { _, line in
                        guard following, let line else { return }
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(line, anchor: .center) }
                    }
                    .onChange(of: geometry.size.height) { _, _ in
                        if following, let currentLine { proxy.scrollTo(currentLine, anchor: .center) }
                    }
                    .onChange(of: session.subtitleMode) {
                        revealed = nil
                        if following, let currentLine { proxy.scrollTo(currentLine, anchor: .center) }
                    }
                }
            }
            .onChange(of: lookup) { old, new in
                if old != nil, new == nil, resumeAfterLookup { session.engine.play() }
            }
        }
    }

    private func saveWord(_ word: String, cue: SubtitleCue) {
        guard !word.isEmpty, let source = session.studySource else { return }
        guard !model.study.hasWord(word) else { showWordFeedback("生词本已有这个词"); return }
        model.study.saveWord(word, source: source, cue: cue, translation: session.translation(for: cue),
                             mediaSourceID: session.stream?.mediaSource.id, discTitleID: session.engine.selectedDiscTitleID)
        showWordFeedback(model.study.errorMessage ?? "已存到学习空间 › 笔记 › 生词")
    }

    private func showWordFeedback(_ message: String) {
        noteFeedback = message
        session.flash(message)
    }

    /// 一行：时间 + 英文，双语时译文排在英文下面；行高随内容，整句都显示。
    private func row(_ i: Int, _ cue: SubtitleCue) -> some View {
        let isCurrent = i == currentLine
        let translation = session.subtitleMode == .bilingual ? session.translation(for: cue) : nil
        let concealed = session.subtitleMode == .blurPrimary && revealed != cue && lookup?.line != i
        let isPast = currentLine.map { i < $0 } ?? false
        let amber = Color(red: 1, green: 0.68, blue: 0.03)
        let color = Color.white.opacity(isCurrent ? 1 : isPast ? 0.5 : 0.88)
        // 单词是流式排版，没有可靠的首行基线，时间改用顶对齐再微调。
        return HStack(alignment: .top, spacing: 6) {
            Text(TimeFormat.clock(cue.range.start.seconds))
                .font(.system(size: 11, weight: .medium)).monospacedDigit()
                .foregroundStyle(isCurrent ? amber : .white.opacity(0.4))
                .frame(width: 40, alignment: .leading)
                .help("跳到这一句")
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                FlowLayout(spacing: 2, lineSpacing: 3, alignment: .leading) {
                    ForEach(Array(SubtitleText.words(cue.text).enumerated()), id: \.offset) { index, word in
                        let bare = SubtitleText.bare(word)
                        let identity = WordLookup(word: bare, sentence: cue.text, line: i, index: index)
                        SubtitleWord(word: word, color: color, saved: !concealed && model.study.hasWord(bare),
                                     translation: translation, lookup: $lookup, identity: identity, save: {
                            saveWord(bare, cue: cue)
                        }) {
                            guard !bare.isEmpty else { return }
                            resumeAfterLookup = session.engine.state == .playing
                            session.engine.pause()
                            lookup = identity
                        }
                    }
                }
                // 切句只改颜色和底色。字重变化会重排英文，让下一句先跳一行再滚动。
                .font(.system(size: 15, weight: .medium))
                .redacted(reason: concealed ? .placeholder : [])
                .accessibilityHidden(concealed)
                .allowsHitTesting(!concealed)
                if session.subtitleMode == .bilingual, let translation {
                    Text(translation.replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let source = session.studySource {
                let saved = model.study.sentence(source: source, cue: cue) != nil
                Button {
                    session.toggleSentence(cue, in: model.study)
                    noteFeedback = session.hud
                } label: {
                    Image(systemName: saved ? "bookmark.fill" : "bookmark")
                        .foregroundStyle(saved ? amber : .white.opacity(0.45))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ClickablePlainButtonStyle())
                .help(saved ? "取消收藏" : "收藏句子（F 收藏当前句）")
                .accessibilityLabel(saved ? "取消收藏" : "收藏句子")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isCurrent { RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(0.12)) }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside && session.subtitleMode == .blurPrimary { revealed = cue }
            else if revealed == cue { revealed = nil }
        }
        // 点单词查词，点行内其他位置跳到这一句。
        .onTapGesture { session.jump(toLine: i) }
        .clickablePointer()
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "跳到这一句") { session.jump(toLine: i) }
    }
}

/// 分集列表共用每集自己的剧照，并在图上保留播放状态和进度。
struct EpisodeArtwork: View {
    let episode: EmbyItem
    let client: EmbyClient?
    let isCurrent: Bool

    var body: some View {
        let url = client?.imageURL(for: episode, type: .primary, maxWidth: 320)
        RemoteImage(url: url, maxPixelSize: 320)
            .frame(width: 80, height: 45)
            .overlay {
                if url == nil {
                    Image(systemName: "film").font(.system(size: 16)).foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isCurrent || episode.isPlayed {
                    Image(systemName: isCurrent ? "speaker.wave.2.fill" : "checkmark.circle.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isCurrent ? Color(red: 1, green: 0.68, blue: 0.03) : .white)
                        .padding(3)
                        .background(.black.opacity(0.65), in: Circle())
                        .padding(3)
                }
            }
            .overlay(alignment: .bottom) {
                if let progress = episode.progress, progress > 0, !episode.isPlayed {
                    ProgressCapsule(value: progress, height: 2).padding(5)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityHidden(true)
    }
}
