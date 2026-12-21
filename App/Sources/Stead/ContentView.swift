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
    @State private var resetTokens: [SteadTab: Int] = [:]
    @State private var tabBarHidden = false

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

            if !tabBarHidden {
                SteadTabBar(tab: $tab, onSelect: select)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 20)
                    .transition(.opacity)
            }
        }
        // При уходе с вкладки её стек сбрасывается сразу, пока она скрыта:
        // при возврате открывается корневой экран, без мелькания вложенного.
        .onChange(of: tab) { old, new in
            guard old != new else { return }
            resetTokens[old, default: 0] &+= 1
        }
    }

    private func select(_ item: SteadTab) {
        if tab == item {
            // Повторное нажатие активной вкладки возвращает её к корню.
            resetTokens[item, default: 0] &+= 1
        } else {
            withAnimation(.easeInOut(duration: 0.25)) {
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

    private let tabs: [SteadTab] = SteadTab.allCases

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.self) { item in
                Button {
                    onSelect(item)
                } label: {
                    ZStack {
                        if tab == item {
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
                                .padding(2)
                        }
                        Image(systemName: item.glyph.systemName)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(tab == item ? SteadColors.label : SteadColors.label2)
                            .scaleEffect(tab == item ? 1.03 : 1.0)
                            .animation(.easeOut(duration: 0.18), value: tab)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
        }
        .padding(8)
        .frame(height: 62)
        .modifier(NativeGlassIsland())
    }
}

private struct NativeGlassIsland: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule(style: .continuous))
        } else {
            content.glassPill(radius: 31)
        }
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
    }
}
