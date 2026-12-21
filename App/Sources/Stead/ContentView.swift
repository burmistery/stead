import SwiftUI
import UIKit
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
    @State private var resetTokens: [SteadTab: Int] = [:]
    @State private var tabBarHidden = false
    @State private var resetTask: Task<Void, Never>?
    @ObservedObject private var pagerLock = PageSwipeDragLock.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            // Родной свайп между страницами (UIPageViewController под капотом):
            // перетаскивание пальца по экрану не нажимает кнопки под пальцем.
            TabView(selection: $tab) {
                AppsScreen(tab: $tab, resetToken: resetTokens[.apps] ?? 0)
                    .tag(SteadTab.apps)
                LibraryScreen(tab: $tab, resetToken: resetTokens[.library] ?? 0)
                    .tag(SteadTab.library)
                StorageTabScreen(isActive: tab == .storage, resetToken: resetTokens[.storage] ?? 0)
                    .tag(SteadTab.storage)
                SettingsScreen(resetToken: resetTokens[.settings] ?? 0)
                    .tag(SteadTab.settings)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea(.container, edges: .bottom)
            .onPreferenceChange(TabBarHiddenKey.self) { tabBarHidden = $0 }
            .background(
                PagerScrollLockView(locked: pagerLock.pagingLocked)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
            )

            if !tabBarHidden {
                SteadTabBar(tab: $tab, onSelect: select)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 20)
                    .transition(.opacity)
            }
        }
        // Сброс стека ушедшей вкладки — после завершения перехода и только
        // если пользователь не вернулся: иначе посреди анимации свайпа
        // старый экран успевал перестроиться и переход дёргался.
        .onChange(of: tab) { old, new in
            guard old != new else { return }
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled, tab == new else { return }
                resetTokens[old, default: 0] &+= 1
            }
        }
        .onDisappear { resetTask?.cancel() }
    }

    private func select(_ item: SteadTab) {
        if tab == item {
            // Повторное нажатие активной вкладки возвращает её к корню.
            resetTokens[item, default: 0] &+= 1
        } else {
            let tabs = SteadTab.allCases
            let from = tabs.firstIndex(of: tab) ?? 0
            let to = tabs.firstIndex(of: item) ?? 0
            if abs(from - to) == 1 {
                // Соседняя вкладка — короткий слайд на одну страницу.
                withAnimation(.easeInOut(duration: 0.22)) { tab = item }
            } else {
                // Через несколько вкладок — сразу на нужную, без пробега
                // по промежуточным страницам.
                tab = item
            }
        }
        Haptics.tap()
    }
}

/// Экран вкладки (например терминал) может скрыть плавающую панель вкладок.
struct TabBarHiddenKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Плавающий островок вкладок на нативном Liquid Glass (iOS 26 `.glassEffect`,
/// на более старых версиях — прежняя стеклянная подложка).
struct SteadTabBar: View {
    @Binding var tab: SteadTab
    let onSelect: (SteadTab) -> Void
    /// Текущее положение пальца при горизонтальном перетаскивании капли.
    /// `@GestureState` сбрасывается сам, если жест отменён системой, поэтому
    /// панель не залипает в перетаскивании.
    @GestureState private var dragX: CGFloat?

    private let tabs: [SteadTab] = SteadTab.allCases
    private let barHeight: CGFloat = 62

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let itemWidth = width / CGFloat(max(tabs.count, 1))
            let selectedIndex = tabs.firstIndex(of: tab) ?? 0
            let activeIndex = dragX.map { index(atX: $0, itemWidth: itemWidth) } ?? selectedIndex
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
                            onSelect(item)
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
                DragGesture(minimumDistance: 12, coordinateSpace: .local)
                    .updating($dragX) { value, state, _ in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        guard abs(dx) > abs(dy) * 1.2, abs(dx) > 6 else { return }
                        state = value.location.x
                    }
                    .onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        guard abs(dx) > abs(dy) * 1.2, abs(dx) > 16 else { return }
                        let index = index(atX: value.location.x, itemWidth: itemWidth)
                        let target = tabs[index]
                        guard target != tab else { return }
                        onSelect(target)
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

/// Признак идущего перетаскивания плитки (нужен для приглушения её места).
@MainActor
final class PageSwipeDragLock: ObservableObject {
    static let shared = PageSwipeDragLock()
    @Published var isDraggingItem = false
    /// ID плитки, которую сейчас тащат: её место в сетке приглушается,
    /// чтобы было видно, что плитка «поднята».
    @Published var draggingItemID: String?
    /// Вкладки, у которых открыт вложенный экран (path не пуст).
    @Published private var nestedOwners: Set<String> = []

    /// Пока открыт вложенный экран, свайп страниц вкладок выключен:
    /// иначе он перехватывает системный свайп «назад» от левого края.
    var pagingLocked: Bool { !nestedOwners.isEmpty }

    func setNested(_ owner: String, _ nested: Bool) {
        var next = nestedOwners
        if nested { next.insert(owner) } else { next.remove(owner) }
        if next != nestedOwners { nestedOwners = next }
    }
}

extension View {
    /// Сообщить общему замку, что во вкладке открыт вложенный экран.
    func tracksTabNesting(_ owner: String, isEmpty: Bool) -> some View {
        onAppear { PageSwipeDragLock.shared.setNested(owner, !isEmpty) }
            .onChange(of: isEmpty) { _, empty in
                PageSwipeDragLock.shared.setNested(owner, !empty)
            }
            .onDisappear { PageSwipeDragLock.shared.setNested(owner, false) }
    }
}

/// Выключает пользовательскую прокрутку нативной страничной панели вкладок
/// (`TabView(.page)`), когда открыт вложенный экран — системный свайп-назад
/// от левого края снова работает.
struct PagerScrollLockView: UIViewRepresentable {
    let locked: Bool

    func makeUIView(context: Context) -> PagerScrollLockUIView {
        let view = PagerScrollLockUIView()
        view.locked = locked
        return view
    }

    func updateUIView(_ uiView: PagerScrollLockUIView, context: Context) {
        uiView.locked = locked
        uiView.applyLock()
        DispatchQueue.main.async { uiView.applyLock() }
    }
}

final class PagerScrollLockUIView: UIView {
    var locked = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyLock()
        DispatchQueue.main.async { [weak self] in self?.applyLock() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyLock()
    }

    func applyLock() {
        guard let root = window?.rootViewController else { return }
        for controller in pagerControllers(from: root) {
            for scroll in scrollViews(in: controller.view) {
                let enabled = !locked
                if scroll.isScrollEnabled != enabled { scroll.isScrollEnabled = enabled }
                if scroll.panGestureRecognizer.isEnabled != enabled {
                    scroll.panGestureRecognizer.isEnabled = enabled
                }
            }
        }
    }

    private func pagerControllers(from root: UIViewController) -> [UIViewController] {
        var result: [UIViewController] = []
        func walk(_ controller: UIViewController) {
            let name = String(describing: type(of: controller))
            if controller is UIPageViewController || name.contains("PageView") || name.contains("Paging") {
                result.append(controller)
            }
            controller.children.forEach(walk)
        }
        walk(root)
        return result
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        var result: [UIScrollView] = []
        func walk(_ current: UIView) {
            if let scroll = current as? UIScrollView { result.append(scroll) }
            current.subviews.forEach(walk)
        }
        walk(view)
        return result
    }
}

struct StorageTabScreen: View {
    var isActive: Bool = true
    var resetToken: Int = 0
    @State private var path: [AppRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            VolumesScreen(path: $path, rootTitle: "Тома", showDeviceFree: true, isActive: isActive)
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
            withTransaction(Transaction(animation: nil)) { path.removeAll() }
        }
        .tracksTabNesting("storage", isEmpty: path.isEmpty)
    }
}
