import SwiftUI
import UIKit
import SteadCore
import DockerAPIKit

// Экраны запуска ядра и ошибки запуска (макет 5.1 и 5.3), журнал ядра и лог
// контейнера.

struct BootView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLog = false
    @State private var startDate = Date()

    private struct Step {
        let title: String
        let matches: (EnginePhase) -> Bool
    }

    private var restoring: Bool { controller.status.phase == .restoring }
    private var firstRun: Bool { controller.status.isFirstRunSetup }

    private var pageTitle: String {
        if firstRun { return loc(controller.status.title) }
        return loc(restoring ? "Восстанавливаю ядро" : "Запускаю ядро")
    }

    private var pageSubtitle: String {
        if firstRun { return loc("Однократная системная подготовка") }
        return loc(restoring ? "Из сохранённого снимка" : "Обычно это занимает пару секунд")
    }

    private var steps: [Step] {
        [
            Step(title: "Проверил окружение", matches: { $0 != .preparing && $0 != .idle }),
            Step(title: firstRun ? "Подготовка системы" : "Запустил систему", matches: { $0 == .waitingDocker || $0 == .booting || $0 == .savingGolden }),
            Step(title: firstRun ? "Готовлю систему" : (restoring ? "Восстанавливаю ядро" : "Запускаю ядро"), matches: { $0 == .waitingDocker || $0 == .savingGolden }),
            Step(title: "Проверяю готовность", matches: { _ in false })
        ]
    }

    private func activeIndex(_ phase: EnginePhase) -> Int {
        switch phase {
        case .preparing: return 0
        case .restoring: return 0
        case .booting: return 1
        case .waitingDocker: return 2
        case .savingGolden: return 3
        case .idle, .ready, .failed: return steps.count
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            GlyphTile(glyph: .box, tint: .blue, size: .lg)
                .scaleEffect(1.25)
                .padding(.bottom, 18)
            Text(pageTitle)
                .font(SteadFont.headline)
                .foregroundStyle(SteadColors.label)
            Text(pageSubtitle)
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.bottom, 20)

            VStack(spacing: 0) {
                let current = activeIndex(controller.status.phase)
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(spacing: 12) {
                        stepMark(done: index < current && !(index == 0 && controller.status.phase == .preparing) || isDone(index: index, current: current, phase: controller.status.phase))
                            .frame(width: 22, height: 22)
                        Text(loc(step.title))
                            .font(SteadFont.body)
                            .foregroundStyle(index <= current ? SteadColors.label : SteadColors.label2)
                        Spacer()
                        if index <= current, controller.status.phase == .savingGolden, index == 3 {
                            Text(loc("Готовлю системный снимок"))
                                .font(.system(size: 12.5))
                                .foregroundStyle(SteadColors.label2)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(minHeight: 48)
                    if index < steps.count - 1 {
                        ListDivider()
                    }
                }
            }
            .steadCard()

            if firstRun {
                Text(loc("Приложения пока нельзя запускать."))
                    .font(.system(size: 12))
                    .foregroundStyle(SteadColors.label2)
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
            }

            Button("Показать журнал") {
                showLog = true
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(.top, 14)

            Spacer(minLength: 20)
        }
        .padding(.horizontal, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showLog) {
            EngineLogScreen(inSheet: true)
                .environmentObject(controller)
        }
    }

    private func isDone(index: Int, current: Int, phase: EnginePhase) -> Bool {
        if phase == .savingGolden { return index < 3 }
        if phase == .preparing { return index < 0 }
        if phase == .restoring { return index < current || (index == 0 && current > 0) }
        return index < current
    }

    @ViewBuilder
    private func stepMark(done: Bool) -> some View {
        ZStack {
            if done {
                Circle().fill(SteadColors.green.opacity(0.18))
                Image(systemName: Glyph.check.systemName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(SteadColors.green)
            } else {
                Circle().strokeBorder(SteadColors.label3, lineWidth: 1.5)
                ProgressView()
                    .controlSize(.mini)
            }
        }
    }
}

struct EngineErrorView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLog = false

    private var humanMessage: String {
        let detail = controller.status.detail.lowercased()
        if detail.contains("memory") || detail.contains("памят") || detail.contains("mem") {
            return "Не хватило памяти: не удалось запустить ядро. Закройте другие приложения и попробуйте снова."
        }
        return "Ядро не удалось запустить. Попробуйте ещё раз — подробности в журнале."
    }

    private var codeLine: String {
        let detail = controller.status.detail.lowercased()
        let code = (detail.contains("memory") || detail.contains("памят")) ? "E_MEM" : "E_ENGINE"
        return "Код \(code) · подробности в журнале"
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            ZStack {
                Circle().fill(SteadColors.red.opacity(0.14)).frame(width: 86, height: 86)
                Image(systemName: Glyph.warn.systemName)
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(SteadColors.red)
            }
            .padding(.bottom, 18)
            Text("Ядро не запустилось")
                .font(SteadFont.headline)
                .foregroundStyle(SteadColors.label)
            Text(humanMessage)
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
            Text(codeLine)
                .font(SteadFont.monoSmall)
                .foregroundStyle(SteadColors.label2)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(SteadColors.bg3, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.top, 14)

            Button("Повторить") {
                controller.toggleVM()
            }
            .buttonStyle(PrimaryButtonStyle())
            .padding(.top, 20)

            Button("Показать журнал") {
                showLog = true
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(.top, 10)

            Spacer(minLength: 20)
        }
        .padding(.horizontal, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showLog) {
            EngineLogScreen(inSheet: true)
                .environmentObject(controller)
        }
    }
}

/// Разобранная строка журнала: `16:31:02.123 +012.345 I категория  текст`.
struct ParsedLogLine {
    let time: String
    let elapsed: String?
    let level: String
    let category: String
    let message: String

    /// Название уровня для фильтра журнала.
    var levelTitle: String {
        switch level.uppercased() {
        case "D", "DEBUG": return "Debug"
        case "W", "WARN", "WARNING": return "Warning"
        case "E", "ERROR": return "Error"
        default: return "Info"
        }
    }

    static func parse(_ line: String) -> ParsedLogLine? {
        let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count == 5 else { return nil }
        let time = String(parts[0])
        let elapsedRaw = String(parts[1])
        let level = String(parts[2])
        let category = String(parts[3])
        guard time.contains(":"), elapsedRaw.hasPrefix("+"),
              ["D", "I", "W", "E"].contains(level), !category.isEmpty else { return nil }
        let message = String(parts[4]).trimmingCharacters(in: .whitespaces)
        return ParsedLogLine(
            time: time,
            elapsed: String(elapsedRaw.dropFirst()),
            level: level,
            category: category,
            message: message
        )
    }
}

/// Одна строка журнала: как в консоли — время, уровень, категория и текст
/// подряд в одну строку с переносом по словам, но без колонок и фиксированных
/// ширин; время бирюзовое, уровень и текст окрашены по важности, категория —
/// своим цветом.
struct LogRowView: View {
    let line: String

    var body: some View {
        if let entry = ParsedLogLine.parse(line) {
            lineText(entry)
                .font(SteadFont.monoSmall)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(SteadVocabulary.neutralize(line).isEmpty ? " " : SteadVocabulary.neutralize(line))
                .font(SteadFont.monoSmall)
                .foregroundStyle(fallbackColor(line))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func lineText(_ entry: ParsedLogLine) -> Text {
        var text = Text(entry.time).foregroundStyle(SteadColors.teal)
        if let elapsed = entry.elapsed {
            text = text + Text(" +\(elapsed)").foregroundStyle(SteadColors.label3)
        }
        text = text + Text(" \(entry.level)").foregroundStyle(levelColor(entry.level))
        text = text + Text(" \(SteadVocabulary.category(entry.category))").foregroundStyle(categoryColor(entry.category))
        let message = SteadVocabulary.neutralize(entry.message)
        text = text + Text("  \(message.isEmpty ? " " : message)")
            .foregroundStyle(messageColor(entry.level))
        return text
    }

    private func levelColor(_ level: String) -> Color {
        switch level {
        case "E": return SteadColors.red
        case "W": return SteadColors.orange
        case "D": return SteadColors.label3
        default: return SteadColors.green
        }
    }

    private func messageColor(_ level: String) -> Color {
        switch level {
        case "E": return SteadColors.red.opacity(0.95)
        case "W": return SteadColors.orange.opacity(0.95)
        case "D": return SteadColors.label2
        default: return SteadColors.label
        }
    }

    private func categoryColor(_ category: String) -> Color {
        switch category.lowercased() {
        case "engine", "qemu", "диагностика":
            return Color(red: 0x64 / 255, green: 0xD2 / 255, blue: 0xFF / 255)
        case "memory":
            return Color(red: 0x70 / 255, green: 0xE2 / 255, blue: 0xE8 / 255)
        case "linux":
            return Color(red: 0x7D / 255, green: 0x7A / 255, blue: 0xFF / 255)
        case "golden":
            return Color(red: 0xFF / 255, green: 0xB3 / 255, blue: 0x40 / 255)
        case "guest":
            return Color(red: 0xBF / 255, green: 0x5A / 255, blue: 0xF2 / 255)
        default:
            return Color(red: 0xFF / 255, green: 0x7E / 255, blue: 0xA5 / 255)
        }
    }

    private func fallbackColor(_ line: String) -> Color {
        let lower = line.lowercased()
        if lower.contains("error") || lower.contains("fatal") || lower.contains("panic") || lower.contains("ошибк") {
            return SteadColors.red.opacity(0.95)
        }
        if lower.contains("warn") || lower.contains("предупрежд") {
            return SteadColors.orange.opacity(0.95)
        }
        return SteadColors.label2
    }
}

/// Журнал Docker (5.22): текущий запуск и прошлые сеансы. Открывается и
/// пушем в навигации (без вложенного NavigationStack), и листом (`inSheet`).
/// Показываем последние строки ленивым списком: один огромный Text со всем
/// журналом съедал память и приложение вылетало при открытии.
struct EngineLogScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    var inSheet = false

    /// Порция строк, которая показывается сразу и подгружается сверху.
    private static let pageSize = 300

    @State private var logFilter: LogFilter = .all
    @State private var levelFilter: LogLevelFilter = .info
    @State private var sharePayload: LogSharePayload?
    @State private var reportError: String?
    @State private var allLines: [String] = []
    @State private var filteredLines: [String] = []
    @State private var visibleCount = 300

    /// Категории журнала (макет 5.22): «Все категории» и 4 группы.
    /// Показываются выпадающим списком, а не чипами.
    private enum LogFilter: String, CaseIterable, Hashable {
        case all = "Все категории"
        case kernel = "Ядро"
        case system = "Система"
        case snapshot = "Снимок"
        case apps = "Приложения"
    }

    /// Порог уровня: Debug — самый низкий и содержит все остальные;
    /// Info — по умолчанию (без Debug); Warning/Error — только важные.
    private enum LogLevelFilter: String, CaseIterable, Hashable {
        case debug = "Debug"
        case info = "Info"
        case warning = "Warning"
        case error = "Error"

        var rank: Int {
            switch self {
            case .debug: return 0
            case .info: return 1
            case .warning: return 2
            case .error: return 3
            }
        }
    }

    private func filterPill(title: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 13, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.white : SteadColors.label)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(active ? Color.white.opacity(0.85) : SteadColors.label2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(active ? SteadColors.blue : SteadColors.bg3, in: Capsule())
    }

    /// Та же карта, что в макете: каждая исходная категория попадает ровно
    /// в одну группу, неизвестные — в «Приложения».
    private static func filterGroup(for category: String) -> LogFilter {
        switch category.lowercased() {
        case "engine", "memory", "qemu", "диагностика":
            return .kernel
        case "linux", "guest":
            return .system
        case "golden":
            return .snapshot
        default:
            return .apps
        }
    }

    private var logSource: String {
        controller.viewedText.isEmpty ? controller.logText : controller.viewedText
    }

    private func levelRank(_ title: String) -> Int {
        switch title {
        case "Debug": return 0
        case "Info": return 1
        case "Warning": return 2
        case "Error": return 3
        default: return 1
        }
    }

    private var visibleRange: Range<Int> {
        let end = filteredLines.count
        let start = max(0, end - min(visibleCount, end))
        return start..<end
    }

    private var visibleLineCount: Int {
        max(0, min(visibleCount, filteredLines.count))
    }

    private func rebuildSource(resetVisible: Bool) {
        allLines = logSource
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        applyFilters(resetVisible: resetVisible)
    }

    private func applyFilters(resetVisible: Bool) {
        filteredLines = allLines.filter { line in
            guard let entry = ParsedLogLine.parse(line) else {
                return logFilter == .all && levelFilter.rank <= 1
            }
            if logFilter != .all, Self.filterGroup(for: entry.category) != logFilter { return false }
            return levelRank(entry.levelTitle) >= levelFilter.rank
        }
        if resetVisible { visibleCount = Self.pageSize }
    }

    /// Прокрутка вверх до начала загруженных строк сразу подгружает более
    /// ранние строки; жёсткого лимита строк нет. После подгрузки держим
    /// прежнюю первую строку у верха, чтобы не прыгала прокрутка и можно
    /// было прокрутить ещё выше за следующей порцией.
    private func loadOlderIfNeeded(_ proxy: ScrollViewProxy) {
        guard filteredLines.count > visibleCount else { return }
        let anchor = visibleRange.lowerBound
        visibleCount = min(filteredLines.count, visibleCount + Self.pageSize)
        guard filteredLines.indices.contains(anchor) else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(anchor, anchor: .top)
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard !filteredLines.isEmpty else { return }
        DispatchQueue.main.async {
            proxy.scrollTo("engine-log-bottom", anchor: .bottom)
        }
    }

    var body: some View {
        if inSheet {
            NavigationStack {
                content
            }
        } else {
            content
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if !logSource.isEmpty {
                logHeader
            }
            ScrollViewReader { proxy in
                ScrollView {
                    if logSource.isEmpty {
                        Text("Журнал пуст — ядро ещё не запускалось")
                            .font(SteadFont.sub)
                            .foregroundStyle(SteadColors.label2)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            if filteredLines.count > visibleCount {
                                Color.clear
                                    .frame(height: 1)
                                    .onAppear { loadOlderIfNeeded(proxy) }
                                    .id("engine-log-top")
                            }
                            ForEach(visibleRange, id: \.self) { index in
                                // Индекс может устареть между пересборкой
                                // диапазона и отрисовкой строки (журнал
                                // обновляется/фильтруется) — не падаем.
                                if filteredLines.indices.contains(index) {
                                    LogRowView(line: filteredLines[index])
                                }
                            }
                            // Отступ под плавающей панелью вкладок стоит ДО
                            // якоря: scrollTo(anchor: .bottom) ставит последнюю
                            // строку над панелью, а не под ней.
                            Color.clear.frame(height: 120)
                            Color.clear.frame(height: 1).id("engine-log-bottom")
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                    }
                }
                .background(SteadColors.bg)
                .onChange(of: controller.viewedText) { _, _ in
                    rebuildSource(resetVisible: false)
                    scrollToBottom(proxy)
                }
                .onChange(of: controller.viewedSession) { _, _ in
                    visibleCount = Self.pageSize
                }
                .onChange(of: logFilter) { _, _ in
                    applyFilters(resetVisible: true)
                    scrollToBottom(proxy)
                }
                .onChange(of: levelFilter) { _, _ in
                    applyFilters(resetVisible: true)
                    scrollToBottom(proxy)
                }
                .onAppear {
                    rebuildSource(resetVisible: true)
                    scrollToBottom(proxy)
                }
            }
        }
        .navigationTitle(loc("Журнал"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(SteadColors.bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            if inSheet {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("Текущий запуск") { controller.viewSession(nil) }
                    ForEach(controller.sessions) { session in
                        Button(Self.sessionTitle(session)) { controller.viewSession(session.url) }
                    }
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                Menu {
                    Button {
                        sharePayload = LogSharePayload(kind: .text(SteadVocabulary.neutralize(logSource)))
                    } label: {
                        Label("Текстом", systemImage: "doc.on.doc")
                    }
                    Button {
                        reportError = nil
                        if let url = controller.makeDiagnosticsBundle() {
                            sharePayload = LogSharePayload(kind: .zip(url))
                        } else if let error = controller.diagnosticsError, !error.isEmpty {
                            reportError = error
                        } else {
                            reportError = loc("Не удалось собрать отчёт")
                        }
                    } label: {
                        Label("Отчёт об ошибке", systemImage: "archivebox")
                    }
                } label: {
                    Image(systemName: Glyph.share.systemName)
                }
                .disabled(logSource.isEmpty)
                .accessibilityLabel("Поделиться журналом")
            }
        }
        .sheet(item: $sharePayload) { payload in
            LogShareSheet(payload: payload).ignoresSafeArea()
        }
        .alert("Отчёт об ошибке", isPresented: Binding(
            get: { reportError != nil },
            set: { if !$0 { reportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(reportError ?? "")
        }
    }

    /// Шапка журнала закреплена под навигационной шапкой: живая пилюля,
    /// фильтры категории/уровня и счётчик показанных строк не прокручиваются.
    private var logHeader: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(SteadColors.green)
                    .frame(width: 7, height: 7)
                Text("Обновляется")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(SteadColors.bg3, in: Capsule())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 8)

            HStack(spacing: 8) {
                Menu {
                    Picker("Категория", selection: $logFilter) {
                        ForEach(LogFilter.allCases, id: \.self) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                } label: {
                    filterPill(title: logFilter.rawValue, active: logFilter != .all)
                }
                .buttonStyle(.plain)

                Menu {
                    Picker("Уровень", selection: $levelFilter) {
                        ForEach(LogLevelFilter.allCases, id: \.self) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                } label: {
                    filterPill(title: levelFilter.rawValue, active: levelFilter != .info)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 4)

            if visibleLineCount > 0 {
                Text(loc("Показаны последние %lld строк, «Поделиться» сохраняет журнал целиком", visibleLineCount))
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
            }
        }
        .background(SteadColors.bg)
    }

    private static func sessionTitle(_ session: SessionSummary) -> String {
        formatter.string(from: session.startedAt)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm:ss"
        return formatter
    }()
}

/// Лог контейнера из Docker (stdout+stderr), обновляется, пока лист открыт.
struct ContainerLogsSheet: View {
    @EnvironmentObject private var controller: EngineController
    @State private var followTail = true
    @State private var didInitialScroll = false
    @State private var sharePayload: LogSharePayload?

    /// Текст журнала для показа и обмена: без ANSI, `\r`, пустых строк
    /// и хвостовых пробелов — строка лога ровно одна строка.
    /// Пока ядро уже включено, но приложение ещё не запущено, журнала нет —
    /// говорим о запуске приложения, а не о включении ядра.
    private var displayedLogText: String {
        let raw = controller.containerLogsText
        if controller.status.isReady,
           raw == "Приложение ещё не запущено: журнал появится после включения ядра." {
            return "Приложение ещё не запущено: журнал появится после запуска."
        }
        return raw
    }

    private var normalizedLogText: String {
        let clean = TerminalScreen.cleanOutput(displayedLogText)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = clean
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    private var containerLines: [String] {
        normalizedLogText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// Один `Text` на весь журнал: при выделении и копировании iOS не
    /// вставляет лишние переводы строк между соседними `Text` из LazyVStack.
    private var attributedLog: AttributedString {
        var result = AttributedString()
        for (index, line) in containerLines.enumerated() {
            if index > 0 { result += AttributedString("\n") }
            var part = AttributedString(line)
            part.foregroundColor = color(for: line)
            result += part
        }
        return result
    }

    private var orderedSessions: [DockerLogSession] {
        controller.containerLogSessions.sorted { $0.id > $1.id }
    }

    private var activeSession: DockerLogSession? {
        if let selected = controller.containerLogsSelectedSession,
           let match = controller.containerLogSessions.first(where: { $0.id == selected }) {
            return match
        }
        return controller.containerLogSessions.max(by: { $0.id < $1.id })
    }

    private func sessionTitle(_ session: DockerLogSession) -> String {
        var parts = [loc("Сеанс %d", session.id), Self.dateText(session.startedAt)]
        if session.running {
            parts.append(loc("идёт"))
        } else if let code = session.exitCode {
            parts.append(loc("код %d", code))
        }
        return parts.joined(separator: " · ")
    }

    private static func dateText(_ raw: String) -> String {
        guard let date = isoFormatter.date(from: raw) ?? isoFormatterNoFraction.date(from: raw) else {
            return raw
        }
        return displayFormatter.string(from: date)
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoFormatterNoFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let displayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm:ss"
        return formatter
    }()

    private func color(for line: String) -> Color {
        let low = line.lowercased()
        if low.contains("error") || low.contains("fatal") || low.contains("panic") || low.contains("exception") {
            return Color(hex: 0xFF6B7A)
        }
        if low.contains("warn") { return Color(hex: 0xFFB454) }
        if low.contains("listening") || low.contains("started") || low.contains("ready") {
            return Color(hex: 0x6EE7A8)
        }
        return Color(hex: 0xD6DAE3)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let session = activeSession {
                            HStack(spacing: 6) {
                                Image(systemName: "clock")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(SteadColors.label2)
                                Text(sessionTitle(session))
                                    .font(SteadFont.small)
                                    .foregroundStyle(SteadColors.label2)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(SteadColors.bg2)
                        }
                        if controller.containerLogsLoading && displayedLogText.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Читаю журнал…")
                                    .font(SteadFont.caption)
                                    .foregroundStyle(SteadColors.label2)
                            }
                            .padding(16)
                        } else if let error = controller.containerLogsError, !error.isEmpty {
                            Text(error)
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.orange)
                                .padding(14)
                        }
                        if !controller.containerLogsLoading || !normalizedLogText.isEmpty {
                            Text(attributedLog)
                                .font(.system(size: 11.5, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            Color.clear.frame(height: 1).id("container-log-bottom")
                        } else if normalizedLogText.isEmpty {
                            Text("Журнал пуст")
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.label2)
                                .padding(16)
                        }
                    }
                }
                .background(Color(hex: 0x08090B))
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let remaining = geometry.contentSize.height - geometry.visibleRect.maxY
                    return geometry.contentSize.height <= geometry.visibleRect.height + 60 || remaining <= 80
                } action: { _, isNearBottom in
                    followTail = isNearBottom
                }
                .onChange(of: controller.containerLogsText) { _, _ in
                    guard controller.containerLogsVisible else { return }
                    if !didInitialScroll {
                        didInitialScroll = true
                        followTail = true
                    }
                    guard followTail else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("container-log-bottom", anchor: .bottom)
                    }
                }
            }
            .navigationTitle(controller.containerLogsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .steadSolidNavBar()
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if !orderedSessions.isEmpty {
                        Menu {
                            Button {
                                controller.selectContainerLogSession(nil)
                            } label: {
                                if controller.containerLogsSelectedSession == nil {
                                    Label("Последний сеанс", systemImage: Glyph.check.systemName)
                                } else {
                                    Text("Последний сеанс")
                                }
                            }
                            ForEach(orderedSessions, id: \.id) { session in
                                Button {
                                    controller.selectContainerLogSession(session.id)
                                } label: {
                                    if controller.containerLogsSelectedSession == session.id {
                                        Label(sessionTitle(session), systemImage: Glyph.check.systemName)
                                    } else {
                                        Text(sessionTitle(session))
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .accessibilityLabel("Сеансы журнала")
                    }
                    Menu {
                        Button {
                            sharePayload = LogSharePayload(kind: .text(normalizedLogText))
                        } label: {
                            Label("Текстом", systemImage: "doc.on.doc")
                        }
                        Button {
                            if let url = LogShareBuilder.zipURL(
                                text: normalizedLogText,
                                fileName: "container.log"
                            ) {
                                sharePayload = LogSharePayload(kind: .zip(url))
                            }
                        } label: {
                            Label("ZIP", systemImage: "archivebox")
                        }
                    } label: {
                        Image(systemName: Glyph.share.systemName)
                    }
                    .disabled(normalizedLogText.isEmpty)
                    .accessibilityLabel("Поделиться журналом")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { controller.containerLogsVisible = false }
                }
            }
        }
        .sheet(item: $sharePayload) { payload in
            LogShareSheet(payload: payload).ignoresSafeArea()
        }
    }
}
