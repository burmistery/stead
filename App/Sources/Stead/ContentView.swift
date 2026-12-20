import SwiftUI
import SteadCore

// Корневой экран приложения Stead: экран запуска ядра, экран ошибки и
// вкладки макета (`docs/design/stead-ui.html`). Канон дизайнера — 5 вкладок
// без подписей: Приложения, Библиотека, Помощник (центральная), Хранилище,
// Профиль. Помощник (LLM) ждёт API `dev` (§1.15), пока 4 вкладки.

enum SteadTab: Hashable, CaseIterable {
    case apps, library, storage, settings

    var glyph: Glyph {
        switch self {
        case .apps: return .box
        case .library: return .grid
        case .storage: return .drive
        case .settings: return .user
        }
    }

    var title: String {
        switch self {
        case .apps: return loc("Приложения")
        case .library: return loc("Библиотека")
        case .storage: return loc("Тома")
        case .settings: return loc("Профиль")
        }
    }
}

enum SteadAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: return loc("Как в системе")
        case .light: return loc("Светлое")
        case .dark: return loc("Тёмное")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var controller: EngineController
    @AppStorage("stead.appearance") private var appearanceRaw = SteadAppearance.system.rawValue
    @State private var tab: SteadTab = .apps

    var body: some View {
        ZStack {
            SteadBackground()
            content
        }
        .sheet(item: $controller.browserRequest) { target in
            SafariSheet(url: target.url)
                .ignoresSafeArea()
        }
        .preferredColorScheme(SteadAppearance(rawValue: appearanceRaw)?.colorScheme)
        .tint(SteadColors.blue)
    }

    @ViewBuilder
    private var content: some View {
        if controller.status.phase == .failed {
            EngineErrorView()
        } else {
            MainTabs(tab: $tab)
        }
    }
}

struct SteadBackground: View {
    var body: some View {
        SteadColors.bg
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

struct MainTabs: View {
    @Binding var tab: SteadTab

    private let order: [SteadTab] = [.apps, .library, .storage, .settings]
    @State private var tabBarHidden = false
    @State private var resetToken = 0

    private var animatedTab: Binding<SteadTab> {
        Binding(
            get: { tab },
            set: { newValue in
                // Нажатие на любую вкладку (активную или нет) всегда
                // возвращает её на корневой экран: переключаем видимость
                // уже смонтированных экранов и сбрасываем подменю/подокна
                // и поиск во всех вкладках.
                if newValue != tab {
                    tab = newValue
                }
                resetToken &+= 1
            }
        )
    }

    private var screenSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) >= 70, abs(dx) >= abs(dy) * 2 else { return }
                guard let current = order.firstIndex(of: tab) else { return }
                let next = dx < 0 ? current + 1 : current - 1
                guard order.indices.contains(next) else { return }
                animatedTab.wrappedValue = order[next]
                Haptics.tap()
            }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                // Все вкладки держим смонтированными: переключение — это
                // только opacity/hit-testing, без пересборки тяжёлых экранов.
                AppsScreen(tab: animatedTab, resetToken: resetToken)
                    .opacity(tab == .apps ? 1 : 0)
                    .allowsHitTesting(tab == .apps)
                    .accessibilityHidden(tab != .apps)
                    .zIndex(tab == .apps ? 1 : 0)
                LibraryScreen(tab: animatedTab, resetToken: resetToken)
                    .opacity(tab == .library ? 1 : 0)
                    .allowsHitTesting(tab == .library)
                    .accessibilityHidden(tab != .library)
                    .zIndex(tab == .library ? 1 : 0)
                StorageTabScreen(resetToken: resetToken)
                    .opacity(tab == .storage ? 1 : 0)
                    .allowsHitTesting(tab == .storage)
                    .accessibilityHidden(tab != .storage)
                    .zIndex(tab == .storage ? 1 : 0)
                SettingsScreen(resetToken: resetToken)
                    .opacity(tab == .settings ? 1 : 0)
                    .allowsHitTesting(tab == .settings)
                    .accessibilityHidden(tab != .settings)
                    .zIndex(tab == .settings ? 1 : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Плавающая панель вкладок занимает нижние ~82 pt: резервируем
            // место, чтобы журнал ядра и меню не залезали под неё и
            // прокручивались до конца. На экране терминала панель скрыта.
            .safeAreaPadding(.bottom, tabBarHidden ? 0 : 96)
            .onPreferenceChange(TabBarHiddenKey.self) { hidden in
                if tabBarHidden != hidden {
                    withAnimation(.easeInOut(duration: 0.2)) { tabBarHidden = hidden }
                }
            }
            .clipped()
            .simultaneousGesture(screenSwipeGesture)

            if !tabBarHidden {
                VStack {
                    Spacer(minLength: 0)
                    SteadTabBar(tab: animatedTab)
                        .padding(.horizontal, 26)
                        .padding(.bottom, 20)
                }
                .ignoresSafeArea(.container, edges: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}

/// Экран вкладки (например терминал) может скрыть плавающую панель вкладок.
struct TabBarHiddenKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct StorageTabScreen: View {
    var resetToken: Int = 0
    @State private var path: [AppRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            VolumesScreen(path: $path, rootTitle: "Тома", showDeviceFree: true)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .volumeFiles(let volume, let directory):
                        VolumeFilesScreen(volume: volume, path: directory, pathStack: $path)
                    case .volumeEdit(let volume, let file):
                        VolumeEditorScreen(volume: volume, path: file, pathStack: $path)
                    default:
                        EmptyView()
                    }
                }
        }
        .onChange(of: resetToken) { _, _ in
            path.removeAll()
        }
    }
}

struct SteadTabBar: View {
    @Binding var tab: SteadTab
    @State private var dragX: CGFloat?
    @State private var dragIndex: Int?

    private let tabs: [SteadTab] = SteadTab.allCases
    private let barHeight: CGFloat = 62

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let itemWidth = width / CGFloat(max(tabs.count, 1))
            let selectedIndex = tabs.firstIndex(of: tab) ?? 0
            let activeIndex = dragIndex ?? selectedIndex
            let idleCenter = (CGFloat(selectedIndex) + 0.5) * itemWidth
            let rawCenter = dragX ?? idleCenter
            let minCenter = itemWidth / 2
            let maxCenter = max(minCenter, width - itemWidth / 2)
            let center = min(max(rawCenter, minCenter), maxCenter)
            let dragDistance = dragX == nil ? 0 : abs(rawCenter - idleCenter)
            let stretch = 1 + min(0.26, (dragDistance / max(itemWidth, 1)) * 0.38)
            let bulge = dragX == nil ? 1.0 : 0.92

            ZStack(alignment: .leading) {
                // Капля выбора: тянется за пальцем при перетаскивании и
                // пружинисто догоняет вкладку при отпускании.
                Capsule(style: .continuous)
                    .fill(
                        Color.dynamic(
                            dark: Color.white.opacity(0.16),
                            light: Color.white.opacity(0.80)
                        )
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                Color.dynamic(
                                    dark: Color.white.opacity(0.42),
                                    light: Color.black.opacity(0.12)
                                ),
                                lineWidth: 0.9
                            )
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(dragX == nil ? 0.14 : 0.22),
                                        Color.clear
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    )
                    .frame(width: max(0, itemWidth - 8) * stretch, height: 46 * bulge)
                    .shadow(color: Color.black.opacity(0.16), radius: dragX == nil ? 8 : 14, y: 4)
                    .position(x: center, y: barHeight / 2)
                    .animation(
                        dragX == nil ? .spring(response: 0.36, dampingFraction: 0.92) : nil,
                        value: "\(activeIndex)-\(dragX == nil)"
                    )
                    .allowsHitTesting(false)

                HStack(spacing: 0) {
                    ForEach(Array(tabs.enumerated()), id: \.element) { index, item in
                        Button {
                            guard dragX == nil else { return }
                            // Всегда присваиваем вкладку (даже активную), чтобы
                            // сработал сброс к корневому экрану.
                            tab = item
                            Haptics.tap()
                        } label: {
                            Image(systemName: item.glyph.systemName)
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(index == activeIndex ? SteadColors.label : SteadColors.label2)
                                .scaleEffect(index == activeIndex ? 1.03 : 1.0)
                                .animation(.easeOut(duration: 0.18), value: activeIndex)
                                .frame(width: itemWidth, height: barHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                        .accessibilityAddTraits(index == selectedIndex ? .isSelected : [])
                    }
                }
                .frame(width: width, height: barHeight)
            }
            .frame(width: width, height: barHeight)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .local)
                    .onChanged { value in
                        if dragX == nil { Haptics.selection() }
                        dragX = value.location.x
                        let index = index(atX: value.location.x, itemWidth: itemWidth)
                        if index != dragIndex {
                            dragIndex = index
                            if index != selectedIndex { Haptics.selection() }
                        }
                    }
                    .onEnded { value in
                        let index = index(atX: value.location.x, itemWidth: itemWidth)
                        let target = tabs[index]
                        dragX = nil
                        dragIndex = nil
                        tab = target
                        Haptics.tap()
                    }
            )
        }
        .frame(height: barHeight)
        .padding(.horizontal, 6)
        .glassPill(radius: 31)
    }

    private func index(atX x: CGFloat, itemWidth: CGFloat) -> Int {
        guard itemWidth > 0 else { return 0 }
        let raw = Int(floor(max(0, x) / itemWidth))
        return min(max(raw, 0), max(tabs.count - 1, 0))
    }
}
