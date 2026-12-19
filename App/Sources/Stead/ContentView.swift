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
    @State private var direction: Edge = .trailing
    @State private var tabBarHidden = false
    @State private var resetToken = 0

    private var animatedTab: Binding<SteadTab> {
        Binding(
            get: { tab },
            set: { newValue in
                resetToken &+= 1
                guard newValue != tab else { return }
                let oldIndex = order.firstIndex(of: tab) ?? 0
                let newIndex = order.firstIndex(of: newValue) ?? 0
                direction = newIndex >= oldIndex ? .trailing : .leading
                withAnimation(.easeInOut(duration: 0.24)) {
                    tab = newValue
                }
            }
        )
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                switch tab {
                case .apps:
                    AppsScreen(tab: animatedTab, resetToken: resetToken)
                case .library:
                    LibraryScreen(tab: animatedTab, resetToken: resetToken)
                case .storage:
                    StorageTabScreen(resetToken: resetToken)
                case .settings:
                    SettingsScreen(resetToken: resetToken)
                }
            }
            .id(tab)
            .transition(.asymmetric(
                insertion: .move(edge: direction),
                removal: .move(edge: direction == .trailing ? .leading : .trailing)
            ))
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
                    case .diagnostics:
                        DiagnosticsScreen()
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
    @Namespace private var selectionNS

    var body: some View {
        HStack(spacing: 0) {
            ForEach(SteadTab.allCases, id: \.self) { item in
                Button {
                    Haptics.tap()
                    tab = item
                } label: {
                    ZStack {
                        Color.clear
                        if tab == item {
                            Capsule(style: .continuous)
                                .fill(
                                    Color.dynamic(
                                        dark: Color.white.opacity(0.14),
                                        light: Color.white.opacity(0.78)
                                    )
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(
                                            Color.dynamic(
                                                dark: Color.white.opacity(0.4),
                                                light: Color.black.opacity(0.12)
                                            ),
                                            lineWidth: 0.9
                                        )
                                )
                                .frame(height: 46)
                                .padding(.horizontal, 3)
                                .padding(.vertical, 8)
                                .matchedGeometryEffect(id: "tabSelection", in: selectionNS)
                        }
                        Image(systemName: item.glyph.systemName)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(tab == item ? SteadColors.label : SteadColors.label2)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(item.title)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 62)
        .glassPill(radius: 31)
        .animation(.easeInOut(duration: 0.24), value: tab)
    }
}
