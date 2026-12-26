import SwiftUI
import UIKit

// Общие элементы интерфейса из макета: плитки, заголовки секций, карточки,
// строки, кнопки, точки состояния, тост.

struct GlyphTile: View {
    enum Size { case sm, md, lg }

    let glyph: Glyph
    let tint: GlyphTint
    var size: Size = .md
    /// Ссылка на образ: если у него есть логотип с Docker Hub — показываем его.
    var image: String? = nil

    @StateObject private var icons = RemoteIconStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let side: CGFloat = size == .sm ? 34 : (size == .lg ? 68 : 44)
        let radius: CGFloat = size == .sm ? 10 : (size == .lg ? 19 : 12)
        let iconSide: CGFloat = size == .sm ? 18 : (size == .lg ? 36 : 24)
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(tint.gradient)
            .frame(width: side, height: side)
            .overlay {
                if let image, let ui = icons.image(for: image) {
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFit()
                        .padding(side * 0.12)
                } else {
                    Image(systemName: glyph.systemName)
                        .font(.system(size: iconSide * 0.78, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.5)
            )
            .shadow(
                color: .black.opacity(colorScheme == .dark ? 0.35 : 0.14),
                radius: colorScheme == .dark ? 6 : 5,
                x: 0,
                y: colorScheme == .dark ? 5 : 3
            )
            .onAppear {
                if let image { icons.load(image) }
            }
    }
}

struct SectionLabel: View {
    let text: String
    var second = false

    var body: some View {
        Text(loc(text).uppercased())
            .font(SteadFont.section)
            .tracking(0.8)
            .foregroundStyle(second ? SteadColors.seclSecond : SteadColors.secl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 20)
            .padding(.bottom, 9)
            .padding(.horizontal, 4)
    }
}

/// Заголовок секции для списковых экранов (не сетка приложений).
struct PlainSectionLabel: View {
    let text: String

    var body: some View {
        Text(loc(text))
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(SteadColors.label2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 18)
            .padding(.bottom, 7)
            .padding(.horizontal, 6)
    }
}

struct CardBackground: ViewModifier {
    var radius: CGFloat = SteadMetrics.cardRadius

    func body(content: Content) -> some View {
        content
            .background(SteadColors.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
    }
}

extension View {
    func steadCard(radius: CGFloat = SteadMetrics.cardRadius) -> some View {
        modifier(CardBackground(radius: radius))
    }
}

/// Liquid glass навигационных элементов (таб-бар, капсула ядра, «+»):
/// матовое стекло с бликом сверху, светлой кромкой и мягкой тенью — как
/// `.tabbar`/`.iconbtn.accent` макета.
struct GlassBackground: ViewModifier {
    var radius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    private var dark: Bool { colorScheme == .dark }

    func body(content: Content) -> some View {
        content
            .background {
                if #available(iOS 26.0, *) {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(Color.clear)
                        .glassEffect(
                            .regular,
                            in: RoundedRectangle(cornerRadius: radius, style: .continuous)
                        )
                        .shadow(
                            color: .black.opacity(dark ? 0.34 : 0.12),
                            radius: dark ? 16 : 13,
                            y: dark ? 9 : 7
                        )
                } else {
                    legacyGlass
                }
            }
    }

    @ViewBuilder
    private var legacyGlass: some View {
        ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: dark
                                    ? [Color.white.opacity(0.20), Color.white.opacity(0.05)]
                                    : [Color.white.opacity(0.56), Color.white.opacity(0.22)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color.white.opacity(dark ? 0.26 : 0.62),
                                    Color.clear,
                                ],
                                center: .topLeading,
                                startRadius: 0,
                                endRadius: radius * 4.5
                            )
                        )
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(hex: 0x9ecbff).opacity(dark ? 0.10 : 0.24),
                                    Color.clear,
                                ],
                                startPoint: .bottom,
                                endPoint: .top
                            )
                        )
                }
            .overlay {
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(dark ? 0.66 : 0.98),
                                    Color.white.opacity(dark ? 0.12 : 0.42),
                                    Color.white.opacity(dark ? 0.26 : 0.64),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.9
                        )
                    if !dark {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.07), lineWidth: 0.5)
                    }
                }
            }
            .shadow(
                color: .black.opacity(dark ? 0.55 : 0.13),
                radius: dark ? 20 : 16,
                y: dark ? 12 : 8
            )
            .shadow(color: .black.opacity(dark ? 0.24 : 0.05), radius: 4, y: 2)
    }
}

extension View {
    func glassPill(radius: CGFloat) -> some View {
        modifier(GlassBackground(radius: radius))
    }
}

struct StatusDot: View {
    enum State { case off, ok, busy, error }

    private let state: State
    private let size: CGFloat
    private let pulse: Bool
    @State private var dimmed = false

    init(state: State, size: CGFloat = 8, pulse: Bool = false) {
        self.state = state
        self.size = size
        self.pulse = pulse
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .strokeBorder(halo.opacity(0.15), lineWidth: 3)
                    .frame(width: size + 6, height: size + 6)
            )
            .opacity(pulse ? (dimmed ? 0.25 : 1) : 1)
            .scaleEffect(pulse && dimmed ? 0.84 : 1)
            .task(id: pulse) {
                if !pulse {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { dimmed = false }
                    return
                }
                dimmed = false
                while !Task.isCancelled {
                    withAnimation(.easeInOut(duration: 0.7)) { dimmed = true }
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    if Task.isCancelled { break }
                    withAnimation(.easeInOut(duration: 0.7)) { dimmed = false }
                    try? await Task.sleep(nanoseconds: 700_000_000)
                }
            }
    }

    private var color: Color {
        switch state {
        case .off: return SteadColors.label3
        case .ok: return SteadColors.green
        case .busy: return SteadColors.orange
        case .error: return SteadColors.red
        }
    }

    private var halo: Color { color }
}

// MARK: - Кнопки

struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = SteadColors.blue

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(tint.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(SteadColors.label)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(SteadColors.bg3.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(SteadColors.blue.opacity(configuration.isPressed ? 0.6 : 1))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
    }
}

/// Маленькая «мягкая» кнопка в строке карточки (как «Создать» в библиотеке).
struct SoftSmallButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(SteadColors.blue)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(SteadColors.blue.opacity(configuration.isPressed ? 0.25 : 0.16), in: Capsule())
    }
}

// MARK: - Поля ввода

struct SteadTextFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(SteadFont.body)
            .foregroundStyle(SteadColors.label)
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension View {
    func steadField() -> some View { modifier(SteadTextFieldStyle()) }
}

struct SearchField: View {
    let placeholder: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding? = nil

    @ViewBuilder
    private var field: some View {
        if let focus {
            TextField(
                "",
                text: $text,
                prompt: Text(loc(placeholder)).foregroundStyle(SteadColors.label2)
            )
            .focused(focus)
            .submitLabel(.search)
            .onSubmit { focus.wrappedValue = false }
        } else {
            TextField(
                "",
                text: $text,
                prompt: Text(loc(placeholder)).foregroundStyle(SteadColors.label2)
            )
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: Glyph.search.systemName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(SteadColors.label2)
            field
                .font(.system(size: 16))
                .foregroundStyle(SteadColors.label)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: Glyph.x.systemName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SteadColors.label3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc("Очистить поиск"))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    Color.dynamic(
                        dark: Color.white.opacity(0.08),
                        light: Color.black.opacity(0.08)
                    ),
                    lineWidth: 0.6
                )
        )
        .shadow(
            color: Color.dynamic(dark: .clear, light: .black.opacity(0.05)),
            radius: 5,
            y: 2
        )
    }
}

extension View {
    /// Единый фон приложения на всей площади экрана, включая область
    /// контента и safe area (системный фон NavigationStack/ScrollView в
    /// светлой теме даёт белые полосы поверх `SteadColors.bg`).
    func steadScreenBackground() -> some View {
        background(SteadColors.bg.ignoresSafeArea())
    }

    /// Непрозрачная системная шапка с кнопками: единый вид у всех вложенных
    /// экранов, тело страницы не уезжает под кнопки и заголовок.
    func steadSolidNavBar() -> some View {
        toolbarBackground(SteadColors.bg, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }

    /// Стрелка «назад» без подписи — как `back iconback` в макете. В альбомной
    /// ориентации на iOS 26 системная подпись «Back» обрезалась до последней
    /// буквы (`:k`), поэтому системную кнопку прячем и рисуем стрелку сами;
    /// системный свайп-возврат с левого края остаётся (`InteractivePopEnabler`).
    func steadChevronBack(enabled: Bool = true) -> some View {
        modifier(SteadChevronBackModifier(enabled: enabled))
    }

    /// Убрать системную полупрозрачную «полоску» (scroll edge effect) у
    /// верхнего края прокручиваемого экрана: на iOS 26 она появляется под
    /// строкой состояния при потягивании вниз и выглядит как лишняя плашка.
    @ViewBuilder
    func steadHideTopEdgeEffect() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }
}

// MARK: - Строки списков

/// Строка списка: иконка-плитка, две строки текста, необязательный трейлинг.
struct TiledRow<Trailing: View>: View {
    let glyph: Glyph
    let tint: GlyphTint
    let title: String
    let subtitle: String
    var chevron = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            GlyphTile(glyph: glyph, tint: tint, size: .sm)
            VStack(alignment: .leading, spacing: 2) {
                Text(loc(title))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(loc(subtitle))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing()
            if chevron {
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }
}

/// Простая строка «ключ — значение» в карточке.
struct KeyValueRow: View {
    let key: String
    let value: String
    var mono = false
    var chevron = false

    var body: some View {
        HStack(spacing: 12) {
            Text(loc(key))
                .font(SteadFont.body)
                .foregroundStyle(SteadColors.label2)
            Spacer(minLength: 12)
            Text(loc(value))
                .font(mono ? SteadFont.mono : SteadFont.body)
                .foregroundStyle(SteadColors.label)
                .multilineTextAlignment(.trailing)
            if chevron {
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }
}

/// Разделяет строки в карточке-списке.
struct ListDivider: View {
    var body: some View {
        Rectangle()
            .fill(SteadColors.sep.opacity(0.6))
            .frame(height: 0.5)
            .padding(.leading, 14)
    }
}

// MARK: - Тост

struct ToastView: View {
    let text: String

    var body: some View {
        Text(loc(text))
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(SteadColors.label)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
            .padding(.bottom, 90)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Заголовок экрана

struct LargeHeader<Trailing: View>: View {
    let title: String
    var compact = false
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(loc(title))
                    .font(compact ? SteadFont.appsTitle : SteadFont.largeTitle)
                    .tracking(-0.6)
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(loc(subtitle))
                        .font(.system(size: 12.5))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

extension LargeHeader where Trailing == EmptyView {
    init(title: String, compact: Bool = false) {
        self.init(title: title, compact: compact, subtitle: nil) { EmptyView() }
    }
}

/// Круглая кнопка-иконка.
struct IconButton: View {
    let glyph: Glyph
    var accent = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            let shape = Image(systemName: glyph.systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(accent ? SteadColors.label : SteadColors.label2)
                .frame(width: accent ? 40 : 36, height: accent ? 40 : 36)
            if accent {
                shape.glassPill(radius: 20)
            } else {
                shape
            }
        }
        .buttonStyle(.plain)
    }
}

/// Строка-плитка «Удалить приложение» в едином стиле карточек (как в макете):
/// красная иконка корзины, заголовок и подпись «Данные сохранятся».
struct DeleteAppRow: View {
    var enabled: Bool = true
    /// Карточка вокруг строки: в нативном `List` строку рисует сам список.
    var showsCard: Bool = true
    var action: () -> Void

    private var content: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SteadColors.red.opacity(0.16))
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.red)
                }
                .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Удалить приложение")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(SteadColors.red)
                    Text("Данные сохранятся")
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    var body: some View {
        if showsCard {
            content.steadCard()
        } else {
            content
        }
    }
}

/// Предупреждение на время первого запуска: идёт холодная загрузка и съёмка
/// быстрого снимка, это долго, а запуск приложений пока недоступен.
struct FirstRunBanner: View {
    @EnvironmentObject private var controller: EngineController

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: Glyph.warn.systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SteadColors.orange)
                .frame(width: 18, height: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(loc(controller.status.title))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Text(loc("Однократная подготовка системы. Приложения пока нельзя запускать."))
                    .font(.system(size: 13))
                    .foregroundStyle(SteadColors.label2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(
            SteadColors.orange.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(SteadColors.orange.opacity(0.18), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Адреса приложений. Окно встроенного браузера всегда открывает страницу по
/// `localhost`: если открыть её по IP из локальной сети, сайт ругается на
/// https по чужому имени. Адрес с локальным IP (`address`) остаётся для
/// подписей, «Поделиться» и QR-кодов — другое устройство открывает его по сети.
enum AppEndpoint {
    static func host(lanAccess: Bool) -> String {
        if lanAccess {
            return DeviceNetwork.lanAddress() ?? "127.0.0.1"
        }
        return "127.0.0.1"
    }

    static func address(port: Int, lanAccess: Bool, scheme: String = "http") -> String {
        "\(scheme)://\(host(lanAccess: lanAccess)):\(port)"
    }

    /// Адрес окна встроенного браузера — всегда `localhost`. Одноразовый
    /// query-параметр `_stead` не даёт показать закэшированную страницу прежнего
    /// приложения на том же порту.
    static func localURL(port: Int, scheme: String = "http") -> URL? {
        guard var components = URLComponents(string: "\(scheme)://localhost:\(port)") else {
            return nil
        }
        components.queryItems = [
            URLQueryItem(name: "_stead", value: UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased().description)
        ]
        return components.url
    }
}

/// Кнопка возврата-стрелка в шапке вложенного экрана (макет: `back iconback`).
/// Прячет системную кнопку с подписью «Back», ставит свою стрелку и оставляет
/// системный свайп-возврат с левого края.
struct SteadChevronBackModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .navigationBarBackButtonHidden(true)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 17, weight: .semibold))
                        }
                        .accessibilityLabel(loc("Назад"))
                    }
                }
                .background(
                    InteractivePopEnabler()
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                )
        } else {
            content
        }
    }
}

/// Оставляет системный свайп-возврат с левого края на экранах со скрытой
/// системной кнопкой «Назад» (SwiftUI отключает interactive pop вместе с ней).
struct InteractivePopEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.enablePopGesture()
    }

    final class Controller: UIViewController {
        override func loadView() {
            let v = UIView()
            v.isUserInteractionEnabled = false
            view = v
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enablePopGesture()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enablePopGesture()
        }

        func enablePopGesture() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var responder: UIResponder? = self.view
                while let current = responder {
                    if let nav = current as? UINavigationController {
                        nav.interactivePopGestureRecognizer?.delegate = nil
                        nav.interactivePopGestureRecognizer?.isEnabled = true
                        return
                    }
                    responder = current.next
                }
            }
        }
    }
}
