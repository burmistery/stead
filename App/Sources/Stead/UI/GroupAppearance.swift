import SwiftUI

/// Внешний вид группы-папки (общий для блока в сетке и окна группы):
/// цвет обводки/тени и «шляпка» папки как в macOS. Модель `LocalGroup`
/// цвета не хранит, поэтому он стабильно выбирается из палитры макета
/// по имени группы.
enum GroupAppearance {
    static let palette: [GlyphTint] = [.pink, .purple, .orange, .teal, .blue, .green, .indigo]

    static func tint(for name: String) -> GlyphTint {
        var hash: UInt64 = 1469598103934665603
        for byte in name.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

/// Отдельный язычок-шапка папки (рисуется сзади основного квадрата):
/// сверху слева со скруглением и диагональным срезом справа.
struct FolderTabShape: Shape {
    /// Скругление верхнего левого угла «шляпки» папки.
    var corner: CGFloat = 5

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let r = min(corner, h)
        let cut = max(4, h * 0.5)
        var p = Path()
        p.move(to: CGPoint(x: 0, y: h))
        p.addLine(to: CGPoint(x: 0, y: r))
        p.addQuadCurve(to: CGPoint(x: r, y: 0), control: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: w - cut, y: 0))
        p.addLine(to: CGPoint(x: w, y: h))
        p.closeSubpath()
        return p
    }
}
