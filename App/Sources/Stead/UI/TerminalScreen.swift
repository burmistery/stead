import SwiftUI
import UIKit
import SteadCore

// Терминал контейнера (макет 5.14 `s-terminal`): интерактивный PTY.
// Ввод идёт напрямую в терминал (системная/аппаратная клавиатура + панель
// клавиш), вывод разбирает VT100/ANSI-эмулятор (курсор, backspace, цвета,
// альтернативный экран, scrollback) и рисует UITextView батчами, а не
// пересборкой SwiftUI-текста на каждый байт.

struct TerminalScreen: View {
    @EnvironmentObject private var controller: EngineController
    let itemID: String
    @Binding var path: [AppRoute]

    @StateObject private var emulator = TerminalEmulator()
    @StateObject private var keyboardProxy = TerminalKeyboardProxy()
    @State private var started = false
    @State private var ctrlActive = false
    @State private var altActive = false
    @State private var gridRows = 24
    @State private var gridCols = 80
    @State private var resizeTask: Task<Void, Never>?

    private let terminalFont = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)

    /// Оболочка: bash, если он есть в контейнере (Ubuntu/Debian и т.п.),
    /// иначе sh. `exec` заменяет промежуточный sh, поэтому в сеансе один shell.
    static let shellCommand = [
        "/bin/sh",
        "-c",
        "if command -v bash >/dev/null 2>&1; then exec bash -l; else exec sh; fi"
    ]

    private var row: ContainerRow? {
        controller.containerRows.first { $0.id == itemID }
    }

    private var title: String {
        if case .some(let row) = row {
            let local = row.localID.flatMap { id in controller.localContainers.first { $0.id == id } }
            return AppCatalog.displayName(name: row.displayName, image: row.image, labels: local?.labels ?? [:])
        }
        return loc("Терминал")
    }

    private var isRunning: Bool {
        guard let row else { return false }
        return controller.appItem(for: row).isRunning
    }

    private var hasError: Bool {
        !(controller.terminalError ?? "").isEmpty
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                outputArea
                if let error = controller.terminalError, !error.isEmpty {
                    Text(error)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(SteadColors.bg2)
                }
                if let code = controller.terminalExitCode, !controller.terminalRunning {
                    Text(loc("Сеанс завершён · код %d", code))
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(SteadColors.bg2)
                }
                if ctrlActive || altActive { modifierLetters }
                keyBar
            }
            .background(SteadColors.bg)

            // Прозрачный перехватчик клавиатуры (UIKeyInput): ввод символов,
            // Backspace и аппаратные стрелки/Esc/Tab уходят прямо в PTY.
            TerminalKeyboardView(
                proxy: keyboardProxy,
                onText: handleTyped,
                onSpecial: handleSpecial
            )
            .frame(width: 1, height: 1)
            .opacity(0.02)
            .allowsHitTesting(false)
        }
        .navigationTitle(loc(title))
        .navigationBarTitleDisplayMode(.inline)
        .steadSolidNavBar()
        .steadChevronBack()
        .toolbar(.hidden, for: .tabBar)
        .preference(key: TabBarHiddenKey.self, value: true)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    emulator.reset()
                    controller.clearTerminal()
                    if controller.terminalRunning { keyboardProxy.focus() }
                } label: {
                    Image(systemName: "eraser")
                }
                .disabled(controller.terminalOutput.isEmpty && !controller.terminalRunning)
                .accessibilityLabel("Очистить")
            }
        }
        .onAppear {
            emulator.onResponse = { text in
                controller.sendTerminalInputQueued(Data(text.utf8))
            }
        }
        .task {
            guard !started, let row, row.isRunning else { return }
            started = true
            emulator.reset()
            emulator.resize(rows: gridRows, cols: gridCols)
            let result = await controller.startTerminal(for: row, command: TerminalScreen.shellCommand)
            guard result == nil else { return }
            if gridRows != 24 || gridCols != 80 {
                _ = await controller.resizeTerminal(rows: gridRows, cols: gridCols)
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
            if controller.terminalRunning {
                keyboardProxy.focus()
            }
        }
        .onChange(of: controller.terminalChunkSeq) { _, _ in
            let chunk = controller.terminalChunk
            if !chunk.isEmpty {
                emulator.feed(chunk)
            }
        }
        .onChange(of: controller.terminalRunning) { _, running in
            if !running { keyboardProxy.blur() }
        }
        .onDisappear {
            resizeTask?.cancel()
            resizeTask = nil
            emulator.onResponse = nil
            keyboardProxy.blur()
            controller.closeTerminal()
        }
    }

    // MARK: - Вывод

    private var outputArea: some View {
        GeometryReader { geo in
            let metrics = TerminalGridMetrics(size: geo.size, font: terminalFont)
            ZStack {
                TerminalOutputView(
                    emulator: emulator,
                    font: terminalFont,
                    onTap: { focusKeyboard() }
                )

                if let row, !row.isRunning, !controller.terminalRunning,
                   controller.terminalExitCode == nil, !hasError {
                    VStack {
                        InfoNote(text: loc("Приложение остановлено — запустите его, чтобы работать в терминале."))
                            .padding(14)
                        Spacer(minLength: 0)
                    }
                } else if started, isRunning, !controller.terminalActive,
                          !controller.terminalRunning, controller.terminalExitCode == nil, !hasError {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Запускаю терминал…")
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                    }
                    .padding(14)
                }
            }
            .onAppear { applyGrid(metrics) }
            .onChange(of: metrics) { _, new in applyGrid(new) }
        }
        .background(Color(hex: 0x08090B))
    }

    private func applyGrid(_ metrics: TerminalGridMetrics) {
        guard metrics.rows >= 4, metrics.cols >= 20 else { return }
        gridRows = metrics.rows
        gridCols = metrics.cols
        emulator.resize(rows: metrics.rows, cols: metrics.cols)
        resizeTask?.cancel()
        let rows = metrics.rows
        let cols = metrics.cols
        resizeTask = Task {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, controller.terminalRunning else { return }
            _ = await controller.resizeTerminal(rows: rows, cols: cols)
        }
    }

    private func focusKeyboard() {
        guard controller.terminalRunning, isRunning else { return }
        keyboardProxy.focus()
    }

    // MARK: - Ввод

    private func handleTyped(_ text: String) {
        guard controller.terminalRunning, !text.isEmpty else { return }
        if text.count == 1, let scalar = text.uppercased().unicodeScalars.first,
           scalar.value >= 65, scalar.value <= 90 {
            if ctrlActive {
                if let control = UnicodeScalar(Int(scalar.value) - 64) {
                    send(String(Character(control)))
                }
                ctrlActive = false
                altActive = false
                return
            }
            if altActive {
                send("\u{1B}" + text.lowercased())
                altActive = false
                return
            }
        }
        ctrlActive = false
        altActive = false
        controller.sendTerminalInputQueued(Data(text.utf8))
    }

    private func handleSpecial(_ sequence: String) {
        guard controller.terminalRunning else { return }
        Haptics.tap()
        controller.sendTerminalInputQueued(Data(sequence.utf8))
    }

    private func send(_ text: String) {
        guard controller.terminalRunning else { return }
        Haptics.tap()
        controller.sendTerminalInputQueued(Data(text.utf8))
    }

    // MARK: - Клавиатурная панель (Termius)

    private var keyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                key("esc") { send("\u{1B}") }
                key("tab") { send("\t") }
                modifierKey("ctrl", active: $ctrlActive)
                modifierKey("alt", active: $altActive)
                key("←") { send("\u{1B}[D") }
                key("↓") { send("\u{1B}[B") }
                key("↑") { send("\u{1B}[A") }
                key("→") { send("\u{1B}[C") }
                key("⌫") { send("\u{7F}") }
                key("|") { send("|") }
                key("/") { send("/") }
                key("-") { send("-") }
                key("~") { send("~") }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .blocksPageSwipe(in: "mainPager")
        .background(SteadColors.bg2)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 0.5)
        }
    }

    private var modifierLetters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ"), id: \.self) { ch in
                    Button {
                        let upper = String(ch)
                        if ctrlActive, let scalar = upper.unicodeScalars.first {
                            let code = Int(scalar.value) - 64
                            if code >= 1, let u = UnicodeScalar(code) {
                                send(String(Character(u)))
                            }
                        } else {
                            send("\u{1B}" + upper.lowercased())
                        }
                        ctrlActive = false
                        altActive = false
                    } label: {
                        Text(String(ch))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(SteadColors.label)
                            .frame(width: 28, height: 30)
                            .background(SteadColors.bg3, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .blocksPageSwipe(in: "mainPager")
        .background(SteadColors.bg3.opacity(0.55))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 0.5)
        }
    }

    private func key(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(controller.terminalRunning ? SteadColors.label : SteadColors.label3)
                .padding(.horizontal, 9)
                .frame(minWidth: 34, minHeight: 30)
                .background(SteadColors.bg3, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!controller.terminalRunning)
    }

    private func modifierKey(_ label: String, active: Binding<Bool>) -> some View {
        Button {
            let next = !active.wrappedValue
            ctrlActive = false
            altActive = false
            active.wrappedValue = next
        } label: {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(active.wrappedValue ? .white : SteadColors.label)
                .padding(.horizontal, 9)
                .frame(minWidth: 40, minHeight: 30)
                .background(
                    active.wrappedValue ? SteadColors.blue : SteadColors.bg3,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .disabled(!controller.terminalRunning)
    }

    /// Убрать escape-последовательности терминала (используется журналом
    /// загрузки в BootScreens; терминальный экран рисует их эмулятором).
    static func cleanOutput(_ raw: String) -> String {
        var text = raw
        let esc = "\u{1B}"
        let patterns = [
            esc + "\\[[0-9;?]*[ -/]*[@-~]",
            esc + "\\][^\u{07}" + esc + "]*(?:\u{07}|" + esc + "\\\\)",
            esc + "[@-Z\\\\-_]",
            "\\r(?!\\n)"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
        }
        return text
    }
}

// MARK: - Сетка под размер экрана

private struct TerminalGridMetrics: Equatable {
    let rows: Int
    let cols: Int

    init(size: CGSize, font: UIFont) {
        let cell = ("M" as NSString).size(withAttributes: [.font: font])
        let cellWidth = max(1, cell.width)
        let cellHeight = max(1, cell.height)
        let usableWidth = max(1, size.width - 24) // textContainerInset 12 + 12
        let usableHeight = max(1, size.height - 20) // textContainerInset 10 + 10
        cols = max(20, Int(floor(usableWidth / cellWidth)))
        rows = max(4, Int(floor(usableHeight / cellHeight)))
    }
}

// MARK: - Вывод UITextView

private struct TerminalOutputView: UIViewRepresentable {
    let emulator: TerminalEmulator
    let font: UIFont
    let onTap: () -> Void

    final class Coordinator: NSObject {
        var lastRevision: UInt64 = .max
        var lastWidth: CGFloat = -1
        var onTap: (() -> Void)?

        @objc func tapped() {
            onTap?()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.showsVerticalScrollIndicator = true
        view.indicatorStyle = .white
        view.backgroundColor = UIColor(red: 0.031, green: 0.035, blue: 0.043, alpha: 1)
        view.textContainerInset = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.widthTracksTextView = true
        view.font = font
        view.keyboardDismissMode = .interactive
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.onTap = onTap
        let revision = emulator.revision
        let width = view.bounds.width
        if context.coordinator.lastRevision == revision && context.coordinator.lastWidth == width {
            return
        }
        context.coordinator.lastRevision = revision
        context.coordinator.lastWidth = width
        let wasAtBottom = view.contentOffset.y + view.bounds.height >= view.contentSize.height - 24
        view.attributedText = emulator.attributedString(font: font)
        if wasAtBottom || context.coordinator.lastRevision == revision && view.contentOffset.y == 0 {
            view.layoutManager.ensureLayout(for: view.textContainer)
            let maxOffset = max(-view.adjustedContentInset.top,
                                view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
            view.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: false)
        }
    }
}

// MARK: - Ввод клавиатуры (UIKeyInput)

@MainActor
final class TerminalKeyboardProxy: ObservableObject {
    weak var view: TerminalKeyboardInputView?

    func focus() {
        guard let view, !view.isFirstResponder else { return }
        view.becomeFirstResponder()
    }

    func blur() {
        view?.resignFirstResponder()
    }
}

final class TerminalKeyboardInputView: UIView, UIKeyInput {
    var onText: ((String) -> Void)?
    var onSpecial: ((String) -> Void)?

    override var canBecomeFirstResponder: Bool { true }

    var hasText: Bool { true }

    var keyboardType: UIKeyboardType = .asciiCapable
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var textContentType: UITextContentType? = nil

    func insertText(_ text: String) {
        onText?(text.replacingOccurrences(of: "\n", with: "\r"))
    }

    func deleteBackward() {
        onSpecial?("\u{7F}")
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = []
        func add(_ input: String, _ modifiers: UIKeyModifierFlags = [], _ action: Selector) {
            let command = UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
            command.wantsPriorityOverSystemBehavior = true
            commands.append(command)
        }
        add(UIKeyCommand.inputUpArrow, [], #selector(up))
        add(UIKeyCommand.inputDownArrow, [], #selector(down))
        add(UIKeyCommand.inputLeftArrow, [], #selector(left))
        add(UIKeyCommand.inputRightArrow, [], #selector(right))
        add(UIKeyCommand.inputEscape, [], #selector(escape))
        add("\t", [], #selector(tab))
        for character in "abcdefghijklmnopqrstuvwxyz" {
            let input = String(character)
            add(input, .control, #selector(controlKey(_:)))
            add(input, .alternate, #selector(altKey(_:)))
        }
        return commands
    }

    @objc private func up() { onSpecial?("\u{1B}[A") }
    @objc private func down() { onSpecial?("\u{1B}[B") }
    @objc private func right() { onSpecial?("\u{1B}[C") }
    @objc private func left() { onSpecial?("\u{1B}[D") }
    @objc private func escape() { onSpecial?("\u{1B}") }
    @objc private func tab() { onSpecial?("\t") }

    @objc private func controlKey(_ command: UIKeyCommand) {
        guard let input = command.input, let scalar = input.uppercased().unicodeScalars.first else { return }
        let code = Int(scalar.value) - 64
        if code >= 1, let control = UnicodeScalar(code) {
            onSpecial?(String(Character(control)))
        }
    }

    @objc private func altKey(_ command: UIKeyCommand) {
        guard let input = command.input else { return }
        onSpecial?("\u{1B}" + input.lowercased())
    }
}

private struct TerminalKeyboardView: UIViewRepresentable {
    let proxy: TerminalKeyboardProxy
    let onText: (String) -> Void
    let onSpecial: (String) -> Void

    func makeUIView(context: Context) -> TerminalKeyboardInputView {
        let view = TerminalKeyboardInputView()
        view.backgroundColor = .clear
        view.onText = onText
        view.onSpecial = onSpecial
        proxy.view = view
        return view
    }

    func updateUIView(_ view: TerminalKeyboardInputView, context: Context) {
        view.onText = onText
        view.onSpecial = onSpecial
        if proxy.view !== view {
            proxy.view = view
        }
    }
}

/// Короткая поясняющая строка состояния на экране (не подсказка внизу).
struct InfoNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: Glyph.info.systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SteadColors.orange)
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
            Spacer(minLength: 0)
        }
        .padding(12)
        .steadCard()
    }
}
