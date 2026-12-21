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

    var body: some View {
        TabView(selection: $tab) {
            AppsScreen(tab: $tab, resetToken: resetTokens[.apps] ?? 0)
                .tabItem {
                    Label(SteadTab.apps.title, systemImage: SteadTab.apps.glyph.systemName)
                }
                .tag(SteadTab.apps)

            LibraryScreen(tab: $tab, resetToken: resetTokens[.library] ?? 0)
                .tabItem {
                    Label(SteadTab.library.title, systemImage: SteadTab.library.glyph.systemName)
                }
                .tag(SteadTab.library)

            StorageTabScreen(isActive: tab == .storage, resetToken: resetTokens[.storage] ?? 0)
                .tabItem {
                    Label(SteadTab.storage.title, systemImage: SteadTab.storage.glyph.systemName)
                }
                .tag(SteadTab.storage)

            SettingsScreen(resetToken: resetTokens[.settings] ?? 0)
                .tabItem {
                    Label(SteadTab.settings.title, systemImage: SteadTab.settings.glyph.systemName)
                }
                .tag(SteadTab.settings)
        }
        // При уходе с вкладки её стек сбрасывается сразу, пока она скрыта:
        // при возврате открывается корневой экран, без мелькания вложенного.
        .onChange(of: tab) { old, new in
            guard old != new else { return }
            resetTokens[old, default: 0] &+= 1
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
