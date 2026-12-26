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
        .fullScreenCover(item: $controller.browserRequest) { target in
            InAppBrowserSheet(target: target)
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

    @State private var tabBarHidden = false
    @State private var tabResetTokens: [SteadTab: Int] = [:]
    @State private var deferredResetTask: Task<Void, Never>?
    @State private var dragTranslation: CGFloat = 0
    @State private var swipeAxis: PagerSwipeAxis?
    private enum PagerSwipeAxis { case horizontal, vertical }
    @State private var blockedSwipeRects: [CGRect] = []
    @State private var rootSwipeAllowed: [SteadTab: Bool] = [:]
    @State private var jumpFrom: SteadTab?
    @State private var jumpTo: SteadTab?
    @State private var jumpDirection: CGFloat = 0
    @State private var jumpProgress: CGFloat = 0
    @State private var jumpTask: Task<Void, Never>?
    @StateObject private var dragLock = PageSwipeDragLock.shared
    private let blockStore = PageSwipeBlockStore.shared

    private let pages: [SteadTab] = SteadTab.allCases
    private let pagerSpace = "mainPager"

    /// Свайп вкладок разрешён только когда текущая вкладка на корневом
    /// экране (не в push-подразделе и не в открытой панели группы) и не
    /// идёт перетаскивание приложения в группу.
    private var canSwipePages: Bool {
        (rootSwipeAllowed[tab] ?? false) && !dragLock.isDraggingItem
            && jumpFrom == nil && jumpTo == nil
    }

    private var animatedTab: Binding<SteadTab> {
        Binding(
            get: { tab },
            set: { newValue in
                // Нажатие на любую вкладку (активная или нет) возвращает её
                // на корневой экран. Целевую вкладку сбрасываем сразу (она
                // ещё за экраном), а остальные — когда страница уже уехала:
                // иначе текущий подраздел на глазах прыгает на корень, и
                // только потом начинается сдвиг вкладки.
                if newValue != tab {
                    let old = tab
                    let oldIndex = pageIndex(old)
                    let newIndex = pageIndex(newValue)
                    bumpReset(for: newValue)
                    scheduleDeferredReset()
                    if abs(newIndex - oldIndex) > 1 {
                        // Переход кнопкой через несколько вкладок: не
                        // пролистываем промежуточные экраны, а показываем
                        // только старую и новую страницы, как соседние.
                        tab = newValue
                        startJump(
                            from: old,
                            to: newValue,
                            direction: newIndex > oldIndex ? 1 : -1
                        )
                    } else {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
                            tab = newValue
                        }
                    }
                } else {
                    bumpReset(for: newValue)
                    resetAllTabs(keeping: newValue)
                }
            }
        )
    }

    private func bumpReset(for page: SteadTab) {
        tabResetTokens[page, default: 0] &+= 1
    }

    private func resetAllTabs(keeping keep: SteadTab) {
        for page in pages where page != keep {
            bumpReset(for: page)
        }
    }

    /// Сброс вкладок, с которых ушли, после завершения сдвига: пока страница
    /// видна, её подраздел не должен меняться на корень.
    private func scheduleDeferredReset() {
        deferredResetTask?.cancel()
        deferredResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            resetAllTabs(keeping: tab)
        }
    }

    private func startJump(from old: SteadTab, to new: SteadTab, direction: CGFloat) {
        jumpTask?.cancel()
        withTransaction(Transaction(animation: nil)) {
            jumpFrom = old
            jumpTo = new
            jumpDirection = direction
            jumpProgress = 0
        }
        let from = old
        let to = new
        jumpTask = Task { @MainActor in
            // Даём SwiftUI зафиксировать стартовые позиции (старая страница
            // в центре, новая — ровно за краем), затем сдвигаем обе на один
            // экран, как при переходе к соседней вкладке.
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
                jumpProgress = 1
            }
            try? await Task.sleep(nanoseconds: 520_000_000)
            guard !Task.isCancelled else { return }
            guard jumpFrom == from, jumpTo == to else { return }
            withTransaction(Transaction(animation: nil)) {
                jumpFrom = nil
                jumpTo = nil
                jumpDirection = 0
                jumpProgress = 0
            }
        }
    }

    /// Пока страница едет за пальцем по горизонтали, вертикальная прокрутка
    /// внутри вкладки заблокирована: иначе при диагональном движении ScrollView
    /// одновременно уводит содержимое вверх/вниз. Флаг читается модификатором
    /// `.scrollDisabled` у всех страниц пейджера.
    private func setPaging(_ active: Bool) {
        if dragLock.isPaging != active {
            dragLock.isPaging = active
        }
    }

    private func pageIndex(_ page: SteadTab) -> CGFloat {
        CGFloat(pages.firstIndex(of: page) ?? 0)
    }

    private func pageOffset(for page: SteadTab, width: CGFloat) -> CGFloat {
        if let from = jumpFrom, let to = jumpTo {
            if page == to {
                return jumpDirection * width * (1 - jumpProgress)
            }
            if page == from {
                return -jumpDirection * width * jumpProgress
            }
            // Промежуточные вкладки уходят за экран в сторону движения и
            // в кадр не попадают.
            return jumpDirection * width * 2
        }
        return (pageIndex(page) - pageIndex(tab)) * width + dragTranslation
    }

    /// Точка касания попала в блок с собственным горизонтальным свайпом
    /// (например, категории «Библиотеки») — страницу вкладок не тянем.
    /// Рамки внутри NavigationStack не доходят до пейджера как preference,
    /// поэтому такие блоки регистрируются в общем хранилище в window-координатах.
    private func isInBlockedSwipeArea(_ point: CGPoint, pagerOrigin: CGPoint) -> Bool {
        if blockedSwipeRects.contains(where: { $0.contains(point) }) { return true }
        let global = CGPoint(x: point.x + pagerOrigin.x, y: point.y + pagerOrigin.y)
        return blockStore.blocks.values.contains { $0.contains(global) }
    }

    /// Свайп по области экрана двигает все окна за пальцем (крайние — с
    /// оттяжкой) и после отпускания доводит до соседней вкладки. Свайп от
    /// левого края не перехватываем — это системный возврат из вложенного
    /// экрана. Ось фиксируется в начале жеста: вертикальная прокрутка
    /// блокирует горизонтальный свайп вкладок, горизонтальный — вертикальный
    /// (иначе страница замирала на полпути и дёргалась при отпускании).
    private func pageDrag(width: CGFloat, pagerOrigin: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 18, coordinateSpace: .named(pagerSpace))
            .onChanged { value in
                guard canSwipePages else {
                    swipeAxis = nil
                    setPaging(false)
                    dragTranslation = 0
                    return
                }
                guard value.startLocation.x > 28 else {
                    swipeAxis = nil
                    setPaging(false)
                    dragTranslation = 0
                    return
                }
                guard !isInBlockedSwipeArea(value.startLocation, pagerOrigin: pagerOrigin) else {
                    swipeAxis = nil
                    setPaging(false)
                    dragTranslation = 0
                    return
                }
                let dx = value.translation.width
                let dy = value.translation.height
                if swipeAxis == nil {
                    if abs(dx) > abs(dy) * 1.15 {
                        swipeAxis = .horizontal
                        dragLock.suppressTaps(for: 0.3)
                        setPaging(true)
                    } else if abs(dy) > abs(dx) * 1.15 {
                        swipeAxis = .vertical
                        setPaging(false)
                    } else {
                        return
                    }
                }
                guard swipeAxis == .horizontal else {
                    setPaging(false)
                    if dragTranslation != 0 { dragTranslation = 0 }
                    return
                }
                let idx = Int(pageIndex(tab))
                let atEdge = (idx == 0 && dx > 0) || (idx == pages.count - 1 && dx < 0)
                dragTranslation = atEdge ? dx * 0.28 : dx
            }
            .onEnded { value in
                let axis = swipeAxis
                swipeAxis = nil
                if axis == .horizontal {
                    dragLock.suppressTaps(for: 0.25)
                }
                setPaging(false)
                guard canSwipePages else {
                    dragTranslation = 0
                    return
                }
                guard value.startLocation.x > 28 else {
                    dragTranslation = 0
                    return
                }
                guard !isInBlockedSwipeArea(value.startLocation, pagerOrigin: pagerOrigin) else {
                    dragTranslation = 0
                    return
                }
                guard axis == .horizontal else {
                    if dragTranslation != 0 {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
                            dragTranslation = 0
                        }
                    } else {
                        dragTranslation = 0
                    }
                    return
                }
                let dx = value.translation.width
                let idx = Int(pageIndex(tab))
                let threshold = min(max(width * 0.2, 60), 110)
                var target: Int?
                if dx <= -threshold, idx + 1 < pages.count {
                    target = idx + 1
                } else if dx >= threshold, idx - 1 >= 0 {
                    target = idx - 1
                }
                withAnimation(.spring(response: 0.38, dampingFraction: 0.88)) {
                    dragTranslation = 0
                    if let target {
                        bumpReset(for: pages[target])
                        tab = pages[target]
                    }
                }
                if target != nil {
                    scheduleDeferredReset()
                    Haptics.tap()
                }
            }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                let pagerOrigin = geometry.frame(in: .global).origin
                ZStack {
                    PagerPageSlot(
                        token: "apps-\(tabResetTokens[.apps] ?? 0)-\(tab == .apps)",
                        content: AppsScreen(tab: animatedTab, resetToken: tabResetTokens[.apps] ?? 0)
                    )
                    .equatable()
                    .frame(width: width, height: geometry.size.height)
                    .offset(x: pageOffset(for: .apps, width: width))
                    .allowsHitTesting(tab == .apps)
                    .accessibilityHidden(tab != .apps)
                    PagerPageSlot(
                        token: "library-\(tabResetTokens[.library] ?? 0)-\(tab == .library)",
                        content: LibraryScreen(tab: animatedTab, resetToken: tabResetTokens[.library] ?? 0)
                    )
                    .equatable()
                    .frame(width: width, height: geometry.size.height)
                    .offset(x: pageOffset(for: .library, width: width))
                    .allowsHitTesting(tab == .library)
                    .accessibilityHidden(tab != .library)
                    PagerPageSlot(
                        token: "storage-\(tabResetTokens[.storage] ?? 0)-\(tab == .storage)",
                        content: StorageTabScreen(isActive: tab == .storage, resetToken: tabResetTokens[.storage] ?? 0)
                    )
                    .equatable()
                    .frame(width: width, height: geometry.size.height)
                    .offset(x: pageOffset(for: .storage, width: width))
                    .allowsHitTesting(tab == .storage)
                    .accessibilityHidden(tab != .storage)
                    PagerPageSlot(
                        token: "settings-\(tabResetTokens[.settings] ?? 0)-\(tab == .settings)",
                        content: SettingsScreen(resetToken: tabResetTokens[.settings] ?? 0)
                    )
                    .equatable()
                    .frame(width: width, height: geometry.size.height)
                    .offset(x: pageOffset(for: .settings, width: width))
                    .allowsHitTesting(tab == .settings)
                    .accessibilityHidden(tab != .settings)
                }
                .frame(width: width, height: geometry.size.height, alignment: .topLeading)
                .scrollDisabled(dragLock.isPaging)
                .clipped()
                .contentShape(Rectangle())
                .coordinateSpace(name: pagerSpace)
                .simultaneousGesture(pageDrag(width: width, pagerOrigin: pagerOrigin))
                .onPreferenceChange(PageSwipeBlockedRectsKey.self) { rects in
                    if blockedSwipeRects != rects { blockedSwipeRects = rects }
                }
                .onPreferenceChange(TabRootVisibilityKey.self) { map in
                    if rootSwipeAllowed != map { rootSwipeAllowed = map }
                }
                // Началось системное перетаскивание плитки (long-press):
                // свайп вкладок мог успеть начаться до подъёма превью; гасим
                // его и возвращаем страницу на место, иначе она застревала
                // в частичном сдвиге до ручного свайпа.
                .onChange(of: dragLock.isDraggingItem) { _, dragging in
                    guard dragging else { return }
                    swipeAxis = nil
                    setPaging(false)
                    if dragTranslation != 0 {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                            dragTranslation = 0
                        }
                    }
                }
            }
            // Страницы заходят под плавающую панель (сквозь стекло видно
            // контент), а конец прокрутки останавливается выше кнопок за
            // счёт нижнего отступа самих экранов.
            .ignoresSafeArea(.container, edges: .bottom)
            .onPreferenceChange(TabBarHiddenKey.self) { hidden in
                if tabBarHidden != hidden {
                    withAnimation(.easeInOut(duration: 0.2)) { tabBarHidden = hidden }
                }
            }

            if !tabBarHidden {
                VStack {
                    Spacer(minLength: 0)
                    SteadTabBar(tab: animatedTab)
                        .frame(maxWidth: 340)
                        .padding(.horizontal, 42)
                        .padding(.bottom, 20)
                }
                .ignoresSafeArea(.container, edges: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: tab) { _, _ in
            setPaging(false)
        }
        .onDisappear {
            setPaging(false)
        }
    }
}

/// Слот вкладки в пейджере: при изменениях только смещения (свайп,
/// анимация) Equatable-обёртка не пересчитывает тяжёлое тело экрана —
/// иначе четыре вкладки перерисовываются на каждом кадре жеста и свайп
/// идёт рывками. Тело слота обновляется при смене вкладки/сбросе пути.
private struct PagerPageSlot<Content: View>: View, Equatable {
    let token: String
    let content: Content

    nonisolated static func == (lhs: PagerPageSlot<Content>, rhs: PagerPageSlot<Content>) -> Bool {
        lhs.token == rhs.token
    }

    var body: some View {
        content
    }
}

/// Общий реестр блоков с собственным горизонтальным свайпом, лежащих
/// внутри NavigationStack (их preference не доходит до пейджера вкладок).
@MainActor
final class PageSwipeBlockStore {
    static let shared = PageSwipeBlockStore()
    var blocks: [String: CGRect] = [:]

    func set(_ id: String, rect: CGRect) {
        if blocks[id] != rect { blocks[id] = rect }
    }

    func remove(_ id: String) {
        blocks.removeValue(forKey: id)
    }
}

extension View {
    /// Пометить блок внутри NavigationStack как обрабатывающий
    /// горизонтальный свайп сам (рамка в window-координатах).
    func pageSwipeBlockMarker(id: String) -> some View {
        onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { rect in
            PageSwipeBlockStore.shared.set(id, rect: rect)
        }
        .onDisappear {
            PageSwipeBlockStore.shared.remove(id)
        }
    }
}

/// Запрет свайпа вкладок, пока идёт нативный drag приложения (long-press →
/// перетаскивание в группу): drag preview помечает начало/конец сессии.
@MainActor
final class PageSwipeDragLock: ObservableObject {
    static let shared = PageSwipeDragLock()
    @Published var isDraggingItem = false
    /// ID плитки, которую сейчас тащат: её место в сетке приглушается,
    /// чтобы было видно, что плитка «поднята».
    @Published var draggingItemID: String?
    /// Идёт горизонтальный свайп между вкладками (включая диагональный,
    /// когда ось уже выбрана горизонтальной).
    @Published var isPaging = false
    /// Короткое окно после свайпа вкладки, когда нажатия на плитки/кнопки
    /// под пальцем считаются продолжением свайпа и не открывают экран.
    private var suppressTapsUntil: Date = .distantPast

    var tapsSuppressed: Bool {
        if isPaging { return true }
        return Date() < suppressTapsUntil
    }

    func suppressTaps(for seconds: TimeInterval = 0.25) {
        suppressTapsUntil = Date().addingTimeInterval(seconds)
    }
}

/// Вкладка сообщает, показан ли её корневой экран (а не push-подраздел):
/// свайп вкладок работает только на корне.
struct TabRootVisibilityKey: PreferenceKey {
    static let defaultValue: [SteadTab: Bool] = [:]
    static func reduce(value: inout [SteadTab: Bool], nextValue: () -> [SteadTab: Bool]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func pageSwipeAllowed(_ allowed: Bool, for tab: SteadTab) -> some View {
        preference(key: TabRootVisibilityKey.self, value: [tab: allowed])
    }
}

/// Блоки с собственным горизонтальным свайпом сообщают свои рамки в
/// координатах пейджера вкладок: если касание началось внутри такого блока,
/// свайп страницы не должен переключать вкладку.
struct PageSwipeBlockedRectsKey: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    /// Пометить блок как самостоятельно обрабатывающий горизонтальный свайп.
    func blocksPageSwipe(in space: String) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: PageSwipeBlockedRectsKey.self,
                    value: [geo.frame(in: .named(space))]
                )
            }
        )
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
        .pageSwipeAllowed(path.isEmpty, for: .storage)
        .onChange(of: resetToken) { _, _ in
            withTransaction(Transaction(animation: nil)) { path.removeAll() }
        }
    }
}

struct SteadTabBar: View {
    @Binding var tab: SteadTab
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
