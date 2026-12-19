import SwiftUI
import UIKit

/// Тап в любом месте вне поля поиска (по всей области окна, включая
/// кнопки и прокрутку) — закрывает клавиатуру/поиск. Сам тап не
/// перехватывается: кнопки, карточки и скролл продолжают работать.
struct OutsideTapDismiss: UIViewRepresentable {
    let isEnabled: Bool
    let ignoringFrame: CGRect
    let onTapOutside: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TapView {
        let view = TapView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: TapView, context: Context) {
        context.coordinator.isEnabled = isEnabled
        context.coordinator.ignoringFrame = ignoringFrame
        context.coordinator.onTapOutside = onTapOutside
        view.refreshAttachment()
    }

    final class TapView: UIView {
        weak var coordinator: Coordinator?
        private weak var attachedWindow: UIWindow?
        private var gesture: UITapGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            refreshAttachment()
        }

        func refreshAttachment() {
            if let window {
                if attachedWindow === window, gesture != nil { return }
                detach()
                let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
                tap.cancelsTouchesInView = false
                tap.delaysTouchesBegan = false
                tap.delaysTouchesEnded = false
                tap.delegate = coordinator
                window.addGestureRecognizer(tap)
                gesture = tap
                attachedWindow = window
            } else {
                detach()
            }
        }

        private func detach() {
            if let gesture { gesture.view?.removeGestureRecognizer(gesture) }
            gesture = nil
            attachedWindow = nil
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            coordinator?.handle(gesture)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = false
        var ignoringFrame: CGRect = .null
        var onTapOutside: () -> Void = {}

        func handle(_ gesture: UITapGestureRecognizer) {
            guard isEnabled, let view = gesture.view else { return }
            if isInsideIgnoredArea(gesture.location(in: view)) { return }
            onTapOutside()
        }

        private func isInsideIgnoredArea(_ point: CGPoint) -> Bool {
            guard !ignoringFrame.isNull, !ignoringFrame.isEmpty else { return false }
            return ignoringFrame.insetBy(dx: -6, dy: -6).contains(point)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled, let view = gestureRecognizer.view else { return false }
            return !isInsideIgnoredArea(touch.location(in: view))
        }
    }
}

/// Кадр строки поиска в координатах экрана — чтобы `OutsideTapDismiss`
/// не считал нажатием «вовне» тап по самому полю и кнопке отмены.
struct SearchRowFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

extension View {
    func trackSearchRowFrame(_ frame: Binding<CGRect>) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SearchRowFrameKey.self,
                    value: proxy.frame(in: .global)
                )
            }
        )
        .onPreferenceChange(SearchRowFrameKey.self) { frame.wrappedValue = $0 }
    }
}
