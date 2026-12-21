import Foundation
import SwiftUI
import UIKit

// Минимальный, но полноценный для мобильного терминала эмулятор VT100/ANSI:
// сетка строк, курсор, backspace/перенос, альтернативный экран, scrollback,
// SGR-цвета (16/256/truecolor), часто используемые CSI-последовательности.
// Рендер — в атрибутированную строку для UITextView (только по изменению
// ревизии, без пересборки на каждый байт).

enum TerminalColor: Equatable {
    case `default`
    case palette(Int)
    case rgb(UInt8, UInt8, UInt8)
}

struct TerminalStyle: Equatable {
    var fg: TerminalColor = .default
    var bg: TerminalColor = .default
    var bold = false
    var dim = false
    var underline = false
    var inverse = false
}

struct TerminalCell: Equatable {
    var text: String = " "
    var style = TerminalStyle()
}

@MainActor
final class TerminalEmulator: ObservableObject {
    @Published private(set) var revision: UInt64 = 0

    private(set) var rows: Int
    private(set) var cols: Int
    private(set) var cursorRow = 0
    private(set) var cursorCol = 0
    private(set) var cursorVisible = true
    private(set) var altScreenActive = false

    private var screen: [[TerminalCell]] = []
    private var scrollback: [[TerminalCell]] = []
    private var savedScreen: [[TerminalCell]]?
    private var savedCursor: (row: Int, col: Int, style: TerminalStyle)?
    private var style = TerminalStyle()
    private var scrollTop = 0
    private var scrollBottom: Int
    private var pendingWrap = false
    private var autoWrap = true
    private var insertMode = false

    private enum ParseState { case ground, escape, csi, osc, oscEscape, skipOne }
    private var parseState: ParseState = .ground
    private var csiBuffer = ""
    private var csiPrivate = false
    private var csiIntermediate = ""

    let maxScrollback = 250

    var onResponse: ((String) -> Void)?

    init(rows: Int = 24, cols: Int = 80) {
        self.rows = max(2, rows)
        self.cols = max(10, cols)
        self.scrollBottom = self.rows - 1
        resetGrid()
    }

    func reset() {
        rows = max(2, rows)
        cols = max(10, cols)
        scrollBottom = rows - 1
        resetGrid()
        bump()
    }

    private func resetGrid() {
        screen = (0..<rows).map { _ in blankLine() }
        scrollback.removeAll()
        cursorRow = 0
        cursorCol = 0
        style = TerminalStyle()
        scrollTop = 0
        scrollBottom = rows - 1
        pendingWrap = false
        autoWrap = true
        insertMode = false
        altScreenActive = false
        savedScreen = nil
        savedCursor = nil
        cursorVisible = true
        parseState = .ground
        csiBuffer = ""
        csiPrivate = false
        csiIntermediate = ""
    }

    func clearScreenAndScrollback() {
        clearScrollback()
        screen = (0..<rows).map { _ in blankLine() }
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
        bump()
    }

    func clearScrollback() {
        scrollback.removeAll()
        bump()
    }

    private func bump() {
        revision &+= 1
    }

    private func blankLine() -> [TerminalCell] {
        Array(repeating: TerminalCell(), count: cols)
    }

    // MARK: - Размер

    func resize(rows newRows: Int, cols newCols: Int) {
        let r = max(2, newRows)
        let c = max(10, newCols)
        guard r != rows || c != cols else { return }

        // Горизонталь: сохраняем строки, дополняем/обрезаем.
        var newScreen: [[TerminalCell]] = []
        for row in screen {
            var cells = Array(row.prefix(c))
            if cells.count < c {
                cells.append(contentsOf: Array(repeating: TerminalCell(), count: c - cells.count))
            }
            newScreen.append(cells)
        }
        if newScreen.count < r {
            newScreen.append(contentsOf: (0..<(r - newScreen.count)).map { _ in
                Array(repeating: TerminalCell(), count: c)
            })
        } else if newScreen.count > r {
            // При уменьшении высоты оставляем нижнюю часть, верх уходит в scrollback.
            let drop = newScreen.count - r
            if !altScreenActive {
                let removed = Array(newScreen.prefix(drop))
                scrollback.append(contentsOf: removed)
                trimScrollback()
            }
            newScreen.removeFirst(drop)
            cursorRow = max(0, cursorRow - drop)
        }
        scrollback = scrollback.map { row in
            var cells = Array(row.prefix(c))
            if cells.count < c {
                cells.append(contentsOf: Array(repeating: TerminalCell(), count: c - cells.count))
            }
            return cells
        }
        screen = newScreen
        rows = r
        cols = c
        cursorRow = min(max(0, cursorRow), rows - 1)
        cursorCol = min(max(0, cursorCol), cols)
        if cursorCol >= cols { cursorCol = cols - 1 }
        scrollTop = 0
        scrollBottom = rows - 1
        pendingWrap = false
        bump()
    }

    // MARK: - Ввод вывода

    func feed(_ text: String) {
        guard !text.isEmpty else { return }
        for ch in text {
            process(ch)
        }
        bump()
    }

    private func process(_ ch: Character) {
        switch parseState {
        case .ground:
            ground(ch)
        case .escape:
            escape(ch)
        case .skipOne:
            parseState = .ground
        case .osc:
            if ch == "\u{07}" {
                parseState = .ground
            } else if ch == "\u{1B}" {
                parseState = .oscEscape
            }
        case .oscEscape:
            if ch == "\\" {
                parseState = .ground
            } else if ch != "\u{1B}" {
                parseState = .osc
            }
        case .csi:
            csi(ch)
        }
    }

    private func ground(_ ch: Character) {
        switch ch {
        case "\u{1B}":
            parseState = .escape
        case "\r\n":
            // Swift считает пару CRLF одним Character (графемой), поэтому
            // отдельные ветки "\r" и "\n" её не ловят: без этого перевода
            // строки не было вовсе, и новый вывод печатался в той же строке.
            cursorCol = 0
            lineFeed()
        case "\r":
            cursorCol = 0
            pendingWrap = false
        case "\n":
            lineFeed()
        case "\u{08}":
            if cursorCol > 0 { cursorCol -= 1 }
            pendingWrap = false
        case "\t":
            let next = ((cursorCol / 8) + 1) * 8
            cursorCol = min(cols - 1, next)
            pendingWrap = false
        case "\u{07}":
            break
        default:
            let scalar = ch.unicodeScalars.first?.value ?? 0
            if scalar < 0x20 || scalar == 0x7F {
                return
            }
            put(ch)
        }
    }

    private func escape(_ ch: Character) {
        switch ch {
        case "[":
            parseState = .csi
            csiBuffer = ""
            csiPrivate = false
            csiIntermediate = ""
        case "]":
            parseState = .osc
        case "7":
            savedCursor = (cursorRow, cursorCol, style)
            parseState = .ground
        case "8":
            if let saved = savedCursor {
                cursorRow = min(max(0, saved.row), rows - 1)
                cursorCol = min(max(0, saved.col), cols - 1)
                style = saved.style
            }
            parseState = .ground
        case "D":
            lineFeed()
            parseState = .ground
        case "E":
            cursorCol = 0
            lineFeed()
            parseState = .ground
        case "M":
            reverseIndex()
            parseState = .ground
        case "c":
            resetGrid()
            parseState = .ground
        case "(", ")", "*", "+", "#":
            parseState = .skipOne
        default:
            parseState = .ground
        }
    }

    private func csi(_ ch: Character) {
        let scalar = ch.unicodeScalars.first?.value ?? 0
        if ch == "?" || ch == ">" || ch == "!" {
            if csiBuffer.isEmpty && csiIntermediate.isEmpty {
                csiPrivate = true
                if ch != "?" { csiIntermediate.append(ch) }
            }
            return
        }
        if (0x30...0x39).contains(scalar) || ch == ";" || ch == ":" {
            csiBuffer.append(ch)
            return
        }
        if (0x20...0x2F).contains(scalar) {
            csiIntermediate.append(ch)
            return
        }
        if (0x40...0x7E).contains(scalar) {
            parseState = .ground
            executeCSI(final: ch)
        } else {
            parseState = .ground
        }
    }

    private func numbers() -> [Int] {
        guard !csiBuffer.isEmpty else { return [] }
        return csiBuffer.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
    }

    private func p(_ params: [Int], _ index: Int, _ def: Int = 1) -> Int {
        guard index < params.count else { return def }
        let value = params[index]
        return value == 0 ? def : value
    }

    private func executeCSI(final: Character) {
        let params = numbers()
        if csiPrivate {
            switch final {
            case "h", "l":
                let on = final == "h"
                for mode in params {
                    switch mode {
                    case 25:
                        cursorVisible = on
                    case 1049, 1047, 47:
                        if on { enterAltScreen() } else { leaveAltScreen() }
                    case 7:
                        autoWrap = on
                    case 4:
                        insertMode = on
                    default:
                        break
                    }
                }
            default:
                break
            }
            return
        }
        switch final {
        case "A":
            cursorRow = max(scrollTop, cursorRow - p(params, 0))
            pendingWrap = false
        case "B":
            cursorRow = min(scrollBottom, cursorRow + p(params, 0))
            pendingWrap = false
        case "C":
            cursorCol = min(cols - 1, cursorCol + p(params, 0))
            pendingWrap = false
        case "D":
            cursorCol = max(0, cursorCol - p(params, 0))
            pendingWrap = false
        case "E":
            cursorRow = min(scrollBottom, cursorRow + p(params, 0))
            cursorCol = 0
            pendingWrap = false
        case "F":
            cursorRow = max(scrollTop, cursorRow - p(params, 0))
            cursorCol = 0
            pendingWrap = false
        case "G", "`":
            cursorCol = min(cols - 1, max(0, p(params, 0) - 1))
            pendingWrap = false
        case "d":
            cursorRow = min(rows - 1, max(0, p(params, 0) - 1))
            pendingWrap = false
        case "H", "f":
            cursorRow = min(rows - 1, max(0, p(params, 0) - 1))
            cursorCol = min(cols - 1, max(0, p(params, 1) - 1))
            pendingWrap = false
        case "J":
            eraseDisplay(params.first ?? 0)
        case "K":
            eraseLine(params.first ?? 0)
        case "X":
            eraseChars(p(params, 0))
        case "P":
            deleteChars(p(params, 0))
        case "@":
            insertChars(p(params, 0))
        case "L":
            insertLines(p(params, 0))
        case "M":
            deleteLines(p(params, 0))
        case "S":
            scrollUp(p(params, 0), top: scrollTop, bottom: scrollBottom, toScrollback: false)
        case "T":
            scrollDown(p(params, 0), top: scrollTop, bottom: scrollBottom)
        case "m":
            applySGR(params)
        case "r":
            let top = max(1, p(params, 0)) - 1
            let bottom = min(rows, p(params, 1, rows)) - 1
            if bottom > top {
                scrollTop = top
                scrollBottom = bottom
                cursorRow = min(max(cursorRow, scrollTop), scrollBottom)
                cursorCol = 0
                pendingWrap = false
            }
        case "s":
            savedCursor = (cursorRow, cursorCol, style)
        case "u":
            if let saved = savedCursor {
                cursorRow = min(max(0, saved.row), rows - 1)
                cursorCol = min(max(0, saved.col), cols - 1)
                style = saved.style
            }
        case "n":
            if params.first == 6, let respond = onResponse {
                respond("\u{1B}[\(cursorRow + 1);\(cursorCol + 1)R")
            }
        case "c":
            if params.first == 0 || params.isEmpty {
                onResponse?("\u{1B}[?1;2c")
            }
        default:
            break
        }
    }

    private func applySGR(_ params: [Int]) {
        let list = params.isEmpty ? [0] : params
        var i = 0
        while i < list.count {
            let code = list[i]
            switch code {
            case 0:
                style = TerminalStyle()
            case 1:
                style.bold = true
            case 2:
                style.dim = true
            case 4:
                style.underline = true
            case 7:
                style.inverse = true
            case 21, 22:
                style.bold = false
                style.dim = false
            case 24:
                style.underline = false
            case 27:
                style.inverse = false
            case 30...37:
                style.fg = .palette(code - 30)
            case 39:
                style.fg = .default
            case 40...47:
                style.bg = .palette(code - 40)
            case 49:
                style.bg = .default
            case 90...97:
                style.fg = .palette(code - 90 + 8)
            case 100...107:
                style.bg = .palette(code - 100 + 8)
            case 38, 48:
                let isForeground = code == 38
                if i + 1 < list.count {
                    if list[i + 1] == 5, i + 2 < list.count {
                        let idx = list[i + 2]
                        let color = TerminalColor.palette(max(0, min(255, idx)))
                        if isForeground { style.fg = color } else { style.bg = color }
                        i += 2
                    } else if list[i + 1] == 2, i + 4 < list.count {
                        let color = TerminalColor.rgb(
                            UInt8(max(0, min(255, list[i + 2]))),
                            UInt8(max(0, min(255, list[i + 3]))),
                            UInt8(max(0, min(255, list[i + 4])))
                        )
                        if isForeground { style.fg = color } else { style.bg = color }
                        i += 4
                    }
                }
            default:
                break
            }
            i += 1
        }
    }

    // MARK: - Операции экрана

    private func put(_ ch: Character) {
        if pendingWrap {
            cursorCol = 0
            lineFeed()
            pendingWrap = false
        }
        guard cursorRow >= 0, cursorRow < rows, cursorCol >= 0, cursorCol < cols else { return }
        let cell = TerminalCell(text: String(ch), style: style)
        if insertMode {
            screen[cursorRow].insert(cell, at: cursorCol)
            screen[cursorRow].removeLast()
        } else {
            screen[cursorRow][cursorCol] = cell
        }
        if cursorCol >= cols - 1 {
            if autoWrap { pendingWrap = true } else { cursorCol = cols - 1 }
        } else {
            cursorCol += 1
        }
    }

    private func lineFeed() {
        pendingWrap = false
        if cursorRow == scrollBottom {
            scrollUp(1, top: scrollTop, bottom: scrollBottom, toScrollback: scrollTop == 0)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        pendingWrap = false
        if cursorRow == scrollTop {
            scrollDown(1, top: scrollTop, bottom: scrollBottom)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func scrollUp(_ n: Int, top: Int, bottom: Int, toScrollback: Bool) {
        let count = max(1, n)
        let t = max(0, min(top, rows - 1))
        let b = max(t, min(bottom, rows - 1))
        let regionCount = b - t + 1
        let shift = min(count, regionCount)
        let removed = Array(screen[t..<(t + shift)])
        if toScrollback && !altScreenActive {
            scrollback.append(contentsOf: removed)
            trimScrollback()
        }
        screen.removeSubrange(t..<(t + shift))
        screen.insert(contentsOf: (0..<shift).map { _ in blankLine() }, at: t)
    }

    private func scrollDown(_ n: Int, top: Int, bottom: Int) {
        let count = max(1, n)
        let t = max(0, min(top, rows - 1))
        let b = max(t, min(bottom, rows - 1))
        let regionCount = b - t + 1
        let shift = min(count, regionCount)
        screen.removeSubrange((b - shift + 1)...b)
        screen.insert(contentsOf: (0..<shift).map { _ in blankLine() }, at: t)
    }

    private func trimScrollback() {
        if scrollback.count > maxScrollback {
            scrollback.removeFirst(scrollback.count - maxScrollback)
        }
    }

    private func eraseDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseLine(0)
            if cursorRow + 1 < rows {
                for r in (cursorRow + 1)..<rows where r >= scrollTop && r <= scrollBottom {
                    screen[r] = blankLine()
                }
            }
        case 1:
            eraseLine(1)
            if cursorRow > 0 {
                for r in 0..<cursorRow where r >= scrollTop && r <= scrollBottom {
                    screen[r] = blankLine()
                }
            }
        case 2:
            for r in 0..<rows { screen[r] = blankLine() }
        case 3:
            clearScrollback()
            for r in 0..<rows { screen[r] = blankLine() }
        default:
            break
        }
    }

    private func eraseLine(_ mode: Int) {
        guard cursorRow >= 0, cursorRow < rows else { return }
        switch mode {
        case 0:
            if cursorCol < cols {
                for c in cursorCol..<cols {
                    screen[cursorRow][c] = TerminalCell(style: TerminalStyle(bg: style.bg))
                }
            }
        case 1:
            if cursorCol < cols {
                for c in 0...cursorCol {
                    screen[cursorRow][c] = TerminalCell(style: TerminalStyle(bg: style.bg))
                }
            }
        case 2:
            for c in 0..<cols {
                screen[cursorRow][c] = TerminalCell(style: TerminalStyle(bg: style.bg))
            }
        default:
            break
        }
    }

    private func eraseChars(_ n: Int) {
        guard cursorRow >= 0, cursorRow < rows else { return }
        let end = min(cols, cursorCol + max(1, n))
        if cursorCol < end {
            for c in cursorCol..<end {
                screen[cursorRow][c] = TerminalCell(style: TerminalStyle(bg: style.bg))
            }
        }
    }

    private func deleteChars(_ n: Int) {
        guard cursorRow >= 0, cursorRow < rows, cursorCol < cols else { return }
        let count = min(max(1, n), cols - cursorCol)
        screen[cursorRow].removeSubrange(cursorCol..<(cursorCol + count))
        screen[cursorRow].append(contentsOf: (0..<count).map { _ in TerminalCell(style: TerminalStyle(bg: style.bg)) })
    }

    private func insertChars(_ n: Int) {
        guard cursorRow >= 0, cursorRow < rows, cursorCol < cols else { return }
        let count = min(max(1, n), cols - cursorCol)
        let blanks = (0..<count).map { _ in TerminalCell(style: TerminalStyle(bg: style.bg)) }
        screen[cursorRow].insert(contentsOf: blanks, at: cursorCol)
        screen[cursorRow].removeLast(count)
    }

    private func insertLines(_ n: Int) {
        guard cursorRow >= scrollTop, cursorRow <= scrollBottom else { return }
        let count = min(max(1, n), scrollBottom - cursorRow + 1)
        screen.removeSubrange((scrollBottom - count + 1)...scrollBottom)
        screen.insert(contentsOf: (0..<count).map { _ in blankLine() }, at: cursorRow)
    }

    private func deleteLines(_ n: Int) {
        guard cursorRow >= scrollTop, cursorRow <= scrollBottom else { return }
        let count = min(max(1, n), scrollBottom - cursorRow + 1)
        screen.removeSubrange(cursorRow..<(cursorRow + count))
        screen.insert(contentsOf: (0..<count).map { _ in blankLine() }, at: cursorRow)
    }

    private func enterAltScreen() {
        guard !altScreenActive else { return }
        savedScreen = screen
        savedCursor = (cursorRow, cursorCol, style)
        altScreenActive = true
        screen = (0..<rows).map { _ in blankLine() }
        cursorRow = 0
        cursorCol = 0
        scrollTop = 0
        scrollBottom = rows - 1
        pendingWrap = false
    }

    private func leaveAltScreen() {
        guard altScreenActive else { return }
        altScreenActive = false
        if let saved = savedScreen {
            screen = saved
        }
        if let saved = savedCursor {
            cursorRow = min(max(0, saved.row), rows - 1)
            cursorCol = min(max(0, saved.col), cols - 1)
            style = saved.style
        }
        savedScreen = nil
        savedCursor = nil
        scrollTop = 0
        scrollBottom = rows - 1
        pendingWrap = false
    }

    // MARK: - Рендер

    private static let palette: [UIColor] = [
        UIColor(red: 0.11, green: 0.12, blue: 0.15, alpha: 1),
        UIColor(red: 0.96, green: 0.42, blue: 0.42, alpha: 1),
        UIColor(red: 0.49, green: 0.91, blue: 0.53, alpha: 1),
        UIColor(red: 0.95, green: 0.80, blue: 0.38, alpha: 1),
        UIColor(red: 0.42, green: 0.71, blue: 1.00, alpha: 1),
        UIColor(red: 0.82, green: 0.66, blue: 1.00, alpha: 1),
        UIColor(red: 0.34, green: 0.83, blue: 0.87, alpha: 1),
        UIColor(red: 0.79, green: 0.82, blue: 0.85, alpha: 1),
        UIColor(red: 0.35, green: 0.37, blue: 0.42, alpha: 1),
        UIColor(red: 1.00, green: 0.55, blue: 0.55, alpha: 1),
        UIColor(red: 0.64, green: 0.97, blue: 0.66, alpha: 1),
        UIColor(red: 1.00, green: 0.90, blue: 0.55, alpha: 1),
        UIColor(red: 0.55, green: 0.79, blue: 1.00, alpha: 1),
        UIColor(red: 0.90, green: 0.75, blue: 1.00, alpha: 1),
        UIColor(red: 0.48, green: 0.93, blue: 0.96, alpha: 1),
        UIColor(red: 0.94, green: 0.96, blue: 0.98, alpha: 1)
    ]
    private static let defaultFg = UIColor(red: 0.90, green: 0.93, blue: 0.95, alpha: 1)
    private static let defaultBg = UIColor(red: 0.031, green: 0.035, blue: 0.043, alpha: 1)
    private static let cursorBg = UIColor(red: 0.84, green: 0.88, blue: 0.93, alpha: 1)
    private static let cursorFg = UIColor(red: 0.031, green: 0.035, blue: 0.043, alpha: 1)

    private func uiColor(_ color: TerminalColor, foreground: Bool) -> UIColor {
        switch color {
        case .default:
            return foreground ? Self.defaultFg : Self.defaultBg
        case .palette(let index):
            let idx = max(0, min(255, index))
            if idx < 16 {
                return Self.palette[idx]
            }
            if idx < 232 {
                let v = idx - 16
                let r = v / 36
                let g = (v / 6) % 6
                let b = v % 6
                func level(_ x: Int) -> CGFloat { x == 0 ? 0 : CGFloat(55 + x * 40) / 255 }
                return UIColor(red: level(r), green: level(g), blue: level(b), alpha: 1)
            }
            let gray = CGFloat(8 + (idx - 232) * 10) / 255
            return UIColor(red: gray, green: gray, blue: gray, alpha: 1)
        case .rgb(let r, let g, let b):
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
    }

    private func resolvedStyle(_ style: TerminalStyle, isCursor: Bool) -> (fg: UIColor, bg: UIColor?, bold: Bool, underline: Bool) {
        if isCursor {
            return (Self.cursorFg, Self.cursorBg, style.bold, style.underline)
        }
        var fg = uiColor(style.fg, foreground: true)
        var bg: UIColor? = style.bg == .default ? nil : uiColor(style.bg, foreground: false)
        if style.inverse {
            let newBg = fg
            let newFg = bg ?? Self.defaultBg
            fg = newFg
            bg = newBg
        }
        if style.dim {
            fg = fg.withAlphaComponent(0.62)
        }
        return (fg, bg, style.bold, style.underline)
    }

    func attributedString(font: UIFont) -> NSAttributedString {
        let boldFont = UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold)
        let result = NSMutableAttributedString()
        let scrollCount = scrollback.count
        let total = scrollCount + rows
        for lineIndex in 0..<total {
            let line: [TerminalCell]
            let isScreenLine = lineIndex >= scrollCount
            if isScreenLine {
                line = screen[lineIndex - scrollCount]
            } else {
                line = scrollback[lineIndex]
            }
            let cursorOnLine = isScreenLine && cursorVisible && (lineIndex - scrollCount) == cursorRow

            // Обрезаем хвост из пустых ячеек по умолчанию (кроме курсора).
            var end = line.count
            while end > 0 {
                let cell = line[end - 1]
                let isCursorCell = cursorOnLine && (end - 1) == cursorCol
                if !isCursorCell && cell.text == " " && cell.style == TerminalStyle() {
                    end -= 1
                } else {
                    break
                }
            }
            if cursorOnLine && cursorCol >= end {
                end = min(line.count, cursorCol + 1)
            }

            var runText = ""
            var runStyle = TerminalStyle()
            var haveRun = false
            var runIsCursor = false

            func flushRun() {
                guard haveRun, !runText.isEmpty else { return }
                let resolved = resolvedStyle(runStyle, isCursor: runIsCursor)
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: resolved.bold ? boldFont : font,
                    .foregroundColor: resolved.fg
                ]
                if let bg = resolved.bg {
                    attrs[.backgroundColor] = bg
                }
                if resolved.underline {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                result.append(NSAttributedString(string: runText, attributes: attrs))
                runText = ""
                haveRun = false
            }

            if end > 0 {
                for ci in 0..<end {
                    let cell = line[ci]
                    let isCursorCell = cursorOnLine && ci == cursorCol
                    let effectiveStyle = isCursorCell ? cell.style : cell.style
                    if !haveRun || effectiveStyle != runStyle || isCursorCell != runIsCursor {
                        flushRun()
                        runStyle = effectiveStyle
                        runIsCursor = isCursorCell
                        haveRun = true
                    }
                    runText += cell.text
                }
                flushRun()
            } else if cursorOnLine && cursorCol == 0 {
                let resolved = resolvedStyle(TerminalStyle(), isCursor: true)
                result.append(NSAttributedString(string: " ", attributes: [
                    .font: font,
                    .foregroundColor: resolved.fg,
                    .backgroundColor: resolved.bg ?? Self.cursorBg
                ]))
            }

            if lineIndex < total - 1 {
                result.append(NSAttributedString(string: "\n", attributes: [
                    .font: font,
                    .foregroundColor: Self.defaultFg
                ]))
            }
        }
        return result
    }
}
