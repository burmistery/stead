import SwiftUI
import UIKit
import SteadCore

// Вкладка «Настройки» (макет 5.7 «Профиль»): имя профиля, состояние ядра,
// хранилище, оформление и «О программе».

struct SettingsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @AppStorage("stead.appearance") private var appearanceRaw = SteadAppearance.system.rawValue
    var resetToken: Int = 0
    @State private var path: [AppRoute] = []
    @State private var storage: StorageInfo?
    @State private var showStorage = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    LargeHeader(title: "Профиль", compact: true)

                    profileCard
                    engineCard
                    registriesCard
                    storageCard
                    appearanceCard
                    supportCard
                    aboutCard
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, 130)
            }
            .scrollIndicators(.hidden)
            .safeAreaPadding(.top, 8)
            .steadScreenBackground()
            .steadHideTopEdgeEffect()
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .engineSettings:
                    EngineSettingsScreen(path: $path)
                case .engineLog:
                    EngineLogScreen()
                case .registries:
                    RegistriesScreen(path: $path)
                case .registry(let host):
                    RegistryFormScreen(path: $path, existingDisplayHost: host)
                case .about:
                    AboutScreen()
                case .create(let image, let name):
                    ContainerFormScreen(mode: .create(image: image, name: name), path: $path)
                case .edit(let id):
                    ContainerFormScreen(mode: .edit(localID: id), path: $path)
                case .detail(let id):
                    AppDetailScreen(itemID: id, path: $path)
                case .imageDetail(let reference):
                    ImageDetailScreen(reference: reference, path: $path)
                case .terminal(let id):
                    TerminalScreen(itemID: id, path: $path)
                case .group(let name):
                    GroupScreen(groupName: name, path: $path)
                case .cloneGroup(let name):
                    CloneGroupScreen(groupName: name, path: $path)
                case .cloneItem(let id):
                    CloneContainerScreen(itemID: id, path: $path)
                case .volumes:
                    VolumesScreen(path: $path)
                case .volumeFiles(let volume, let directory):
                    VolumeFilesScreen(volume: volume, path: directory, pathStack: $path)
                case .volumeEdit(let volume, let file):
                    VolumeEditorScreen(volume: volume, path: file, pathStack: $path)
                }
            }
            .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
                controller.stopContainerLogs()
            }) {
                ContainerLogsSheet().environmentObject(controller)
            }
            .pageSwipeAllowed(path.isEmpty, for: .settings)
            .onChange(of: resetToken) { _, _ in
                withTransaction(Transaction(animation: nil)) { path.removeAll() }
                showStorage = false
            }
            .task {
                storage = await StorageInfo.load()
            }
        }
    }

    private var profileCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(GlyphTint.indigo.gradient)
                    .frame(width: 54, height: 54)
                Image(systemName: Glyph.user.systemName)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Владелец")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Text("Аккаунта нет · всё хранится на устройстве")
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .steadCard()
        .padding(.top, 12)
    }

    private var engineCard: some View {
        Button {
            guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
            path.append(.engineSettings)
        } label: {
            HStack(spacing: 12) {
                StatusDot(state: engineDot, size: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ядро")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    if !engineSubtitle.isEmpty {
                        Text(loc(engineSubtitle))
                            .font(SteadFont.small)
                            .foregroundStyle(SteadColors.label2)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
            .padding(14)
            .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
    }

    private var storageCard: some View {
        Button {
            guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
            showStorage = true
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Хранилище")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Spacer()
                    if let storage {
                        Text("свободно \(SteadFormat.bytes(storage.free))")
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                    }
                    Image(systemName: Glyph.chev.systemName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SteadColors.label3)
                }
                if let storage {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(SteadColors.bg3)
                            Capsule()
                                .fill(GlyphTint.indigo.gradient)
                                .frame(width: max(6, geo.size.width * storage.usedFraction))
                        }
                    }
                    .frame(height: 8)
                }
            }
            .padding(14)
            .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
        .sheet(isPresented: $showStorage) {
            StorageSheet().environmentObject(controller)
        }
    }

    /// Строка «Оформление» (макет: `s-settings`) — вся строка открывает меню
    /// выбора темы, как остальные карточки-строки «Профиля»: тап в любом месте
    /// строки, а не только по узкой подписи значения; высота и отступы те же,
    /// что у соседних строк (`TiledRow`: 14/10, minHeight 58, отступ 10).
    private var appearanceCard: some View {
        Menu {
            ForEach(SteadAppearance.allCases, id: \.self) { item in
                Button {
                    appearanceRaw = item.rawValue
                } label: {
                    if appearanceRaw == item.rawValue {
                        Label(item.title, systemImage: Glyph.check.systemName)
                    } else {
                        Text(item.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 12) {
                Text("Оформление")
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 8)
                Text(appearanceTitle)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(SteadColors.label2)
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .steadCard()
        .padding(.top, 10)
    }

    private var appearanceTitle: String {
        SteadAppearance(rawValue: appearanceRaw)?.title ?? SteadAppearance.system.title
    }

    private var registriesCard: some View {
        Button {
            guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
            path.append(.registries)
        } label: {
            TiledRow(
                glyph: .lock,
                tint: .gray,
                title: "Реестры и входы",
                subtitle: registriesSubtitle,
                chevron: true
            ) { EmptyView() }
            .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
    }

    private var registriesSubtitle: String {
        if let hub = controller.registryAccounts.first(where: { $0.isDockerHub }) {
            let others = controller.registryAccounts.count - 1
            return others > 0
                ? loc("Docker Hub · %@ и ещё %lld", hub.login, others)
                : "Docker Hub · \(hub.login)"
        }
        return controller.registryAccounts.isEmpty
            ? loc("Docker Hub и свои реестры")
            : loc("Своих реестров: %lld", controller.registryAccounts.count)
    }


    private var supportCard: some View {
        Button {
            guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
            if let url = URL(string: "https://t.me/stead_app") {
                UIApplication.shared.open(url)
            }
        } label: {
            TiledRow(glyph: .paperplane, tint: .blue, title: "Поддержка", subtitle: "", chevron: true) { EmptyView() }
                .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
    }

    private var aboutCard: some View {
        Button {
            guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
            path.append(.about)
        } label: {
            TiledRow(glyph: .info, tint: .gray, title: "О программе", subtitle: "", chevron: true) { EmptyView() }
                .steadCard()
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
    }

    private var engineDot: StatusDot.State {
        if controller.engineStopping { return .busy }
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    /// Состояние Docker показываем индикатором (StatusDot), без слова
    /// «выключено»: при выключенном Docker подписи нет.
    private var engineSubtitle: String {
        if controller.engineStopping { return loc("останавливается…") }
        // «Скачивается…» относится только к приложению/образу, а не к ядру:
        // у ядра свой статус (работает / запускается / не запустился).
        switch controller.status.phase {
        case .ready:
            let active = controller.containerRows.filter { $0.isRunning }.count
            return active == 0 ? loc("приложений не запущено") : loc("работает приложений: %lld", active)
        case .failed:
            return loc("не запустился — подробности в журнале")
        case .idle:
            return ""
        default:
            return controller.operationStage.isEmpty ? loc("запускается…") : controller.operationStageText
        }
    }
}

/// Сведения о свободном месте на устройстве (общий системный том).
struct StorageInfo: Equatable {
    let total: Int64
    let free: Int64

    var usedFraction: Double {
        guard total > 0 else { return 0 }
        return max(0, min(1, Double(total - free) / Double(total)))
    }

    static func load() async -> StorageInfo? {
        await Task.detached(priority: .utility) { () -> StorageInfo? in
            let url = URL(fileURLWithPath: NSHomeDirectory())
            guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
                  let total = values.volumeTotalCapacity,
                  let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
            return StorageInfo(total: Int64(total), free: free)
        }.value
    }
}
