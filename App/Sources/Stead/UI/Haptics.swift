import SwiftUI
import UIKit

// Тактильная отдача (настройка «Тактильная отдача» в «Профиле»).
// Читает @AppStorage-ключ «stead.haptics» (по умолчанию включена) и
// коротко откликается системным UIImpactFeedbackGenerator.

enum Haptics {
    @MainActor private static let lightTap = UIImpactFeedbackGenerator(style: .light)
    @MainActor private static let selectionGen = UISelectionFeedbackGenerator()

    @MainActor static func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        if style == .light {
            lightTap.impactOccurred()
        } else {
            UIImpactFeedbackGenerator(style: style).impactOccurred()
        }
    }

    @MainActor static func selection() {
        selectionGen.selectionChanged()
    }

    @MainActor static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}
