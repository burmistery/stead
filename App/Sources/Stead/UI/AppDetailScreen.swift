import SwiftUI
import UIKit
import SteadCore

// Обзор приложения (макет 5.4): имя, состояние, адрес, действия, «Как запущено»
// и удаление. Все кнопки опираются на реальные операции движка.

struct AppDetailScreen: View {
    @EnvironmentObject private var controller: EngineController
    let itemID: String
    @Binding var path: [AppRoute]

    @State private var browser: BrowserTarget?
    @State private var imageInfoRepo: CatalogRepository?
    @State private var imageInfoReference = ""
    @State private var imageHubBrowser: BrowserTarget?
    @State private var confirmDelete = false
    @State private var confirmClearData = false
    @State private var clearingData = false
    @State private var qrTarget: QRSheetTarget?
    @State private var toast: String?
    @StateObject private var exitNotices = ExitNoticeStore.shared
    /// Остановка идёт прямо сейчас: кнопки показывают прогресс и неактивны,
    /// пока контейнер не остановится (или не истечёт таймаут).
    @State private var stopping = false

    private enum QRSheetTarget: Identifiable {
        case recipe
        case address

        var id: String {
            switch self {
            case .recipe: return "recipe"
            case .address: return "address"
            }
        }
    }

    private var item: AppItem? {
        guard let row = controller.containerRows.first(where: { $0.id == itemID }) else { return nil }
        return controller.appItem(for: row)
    }

    private func isStarting(_ item: AppItem) -> Bool {
        controller.isStartingContainer(item.row)
    }

    private func isStoppingNow(_ item: AppItem) -> Bool {
        stopping
    }

    private func togglePower(_ item: AppItem) {
        // Остановка доступна и во время запуска (отмена запуска): бэкенд
        // поддерживает отмену старта, UI не должен блокировать кнопку.
        guard !isStoppingNow(item) else { return }
        // Группа — единое целое: питание любого её приложения запускает или
        // останавливает всю группу, смешанных состояний внутри группы нет.
        if let groupID = item.local?.groupID, !groupID.isEmpty {
            let group = controller.containerGroups.first(where: { $0.name == groupID })
                ?? LocalGroup(name: groupID)
            let memberIDs = controller.containerRows.compactMap { row -> String? in
                guard let local = row.localID.flatMap({ id in controller.localContainers.first(where: { $0.id == id }) }),
                      local.groupID == groupID else { return nil }
                return row.id
            }
            if item.isRunning || isStarting(item) {
                guard controller.canStopContainer(item.row) else { return }
                stopping = true
                Haptics.tap()
                RecentErrorStopStore.shared.markManualStop(memberIDs)
                Task { @MainActor in
                    let error = await controller.stopGroup(group)
                    stopping = false
                    if let error, !error.isEmpty { showToast(error) }
                }
            } else {
                guard controller.uiCanStartContainer(item.row) else { return }
                Haptics.tap()
                RecentErrorStopStore.shared.markManualStart(memberIDs)
                Task { @MainActor in
                    let error = await controller.startGroup(group)
                    if let error, !error.isEmpty { showToast(error) }
                }
            }
            return
        }
        if item.isRunning || isStarting(item) {
            guard controller.canStopContainer(item.row) else { return }
            stopping = true
            Haptics.tap()
            RecentErrorStopStore.shared.markManualStop([item.id])
            controller.stopContainer(item.row)
        } else {
            guard controller.uiCanStartContainer(item.row) else { return }
            Haptics.tap()
            RecentErrorStopStore.shared.markManualStart([item.id])
            controller.startContainer(item.row)
        }
    }

    var body: some View {
        if let item {
            content(item)
        } else {
            Text("Приложение не найдено")
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
        }
    }

    @ViewBuilder
    private func content(_ item: AppItem) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                heroCard(item)
                if controller.isPreparingFirstRun {
                    FirstRunBanner()
                        .padding(.top, 12)
                }
                if item.isRunning || item.hasError || item.exitErrorCodeForBanner != nil {
                    statusBanner(item)
                }
                howItRuns(item)
                if let error = controller.operationError, !error.isEmpty {
                    errorBanner(error)
                }
                dangerZone(item)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .task(id: mountTaskKey(item)) {
            guard controller.status.isReady, let dockerID = item.row.dockerID, !dockerID.isEmpty else { return }
            await controller.loadDockerMounts(for: dockerID)
        }
        .navigationTitle(item.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .steadSolidNavBar()
        .sheet(item: $browser) { target in
            SafariSheet(url: target.url).ignoresSafeArea()
        }
        .sheet(item: $qrTarget) { target in
            switch target {
            case .recipe:
                QRShareSheet(title: item.displayName, text: recipe, containerRow: item.row)
            case .address:
                QRShareSheet(
                    title: item.displayName,
                    text: addressText(item) ?? "",
                    containerRow: item.row
                )
            }
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.82), in: Capsule())
                    .padding(.bottom, 26)
                    .transition(.opacity)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if browserURL(item) != nil {
                        Button {
                            openWebBrowser(item)
                        } label: {
                            Label("Открыть в браузере", systemImage: Glyph.arrowNE.systemName)
                        }
                    }
                    Button {
                        togglePower(item)
                    } label: {
                        let stoppingNow = isStoppingNow(item)
                        let stopMode = item.isRunning || isStarting(item)
                        Label(
                            loc(stoppingNow ? "Останавливается…"
                                : (stopMode ? "Остановить" : "Запустить")),
                            systemImage: (stopMode && !stoppingNow) ? Glyph.stop.systemName : Glyph.play.systemName
                        )
                    }
                    .disabled(isStoppingNow(item)
                              || ((item.isRunning || isStarting(item))
                                  ? !controller.canStopContainer(item.row)
                                  : !controller.uiCanStartContainer(item.row)))
                    Button {
                        if let local = item.local {
                            path.append(.edit(local.id))
                        } else {
                            Task { @MainActor in
                                if let id = await controller.adoptDockerContainer(item.row) {
                                    path.append(.edit(id))
                                } else if let error = controller.operationError {
                                    showToast(error)
                                }
                            }
                        }
                    } label: {
                        Label("Настройки приложения", systemImage: Glyph.pencil.systemName)
                    }
                    .disabled(!controller.canLocalOperate)
                    Button {
                        path.append(.terminal(item.id))
                    } label: {
                        Label("Открыть терминал", systemImage: Glyph.term.systemName)
                    }
                    .disabled(!item.isRunning)
                    Button {
                        if let error = controller.cloneContainerDirect(item.row) {
                            showToast(error)
                        } else {
                            showToast("Создана копия")
                        }
                    } label: {
                        Label("Клонировать", systemImage: "doc.on.doc")
                    }
                    .disabled(item.row.localID == nil && item.row.dockerID == nil)
                    Menu {
                        Button {
                            qrTarget = .recipe
                        } label: {
                            Label("Показать QR-код настроек", systemImage: Glyph.qr.systemName)
                        }
                        if addressText(item) != nil {
                            Divider()
                            Button {
                                qrTarget = .address
                            } label: {
                                Label("Показать QR-код адреса", systemImage: Glyph.qr.systemName)
                            }
                        }
                    } label: {
                        Label("Поделиться", systemImage: Glyph.share.systemName)
                    }
                    Divider()
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("Удалить", systemImage: Glyph.trash.systemName)
                    }
                    .disabled(!controller.canLocalOperate || item.local == nil)
                } label: {
                    Image(systemName: Glyph.ellipsis.systemName)
                        .font(.system(size: 17, weight: .semibold))
                }
            }
        }
        .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
            controller.stopContainerLogs()
        }) {
            ContainerLogsSheet().environmentObject(controller)
        }
        .sheet(item: $imageInfoRepo) { repo in
            CatalogImageSheet(
                repo: repo,
                installed: true,
                onCreate: { _ in },
                onOpenHub: { url in imageHubBrowser = BrowserTarget(url: url) },
                titleReference: imageInfoReference,
                allowsCreate: false
            )
            .environmentObject(controller)
            .sheet(item: $imageHubBrowser) { target in
                SafariSheet(url: target.url).ignoresSafeArea()
            }
        }
        .confirmationDialog("Удалить приложение?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                let row = item.row
                if !path.isEmpty { path.removeLast() }
                Task { @MainActor in
                    let failure = await controller.deleteContainersInBackground([row])
                    if let failure, !failure.isEmpty {
                        controller.operationError = failure
                    }
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Приложение будет остановлено и удалено. Образ и данные в томах останутся.")
        }
        .onChange(of: item.isRunning) { _, running in
            if !running && !isStarting(item) { stopping = false }
        }
        .onChange(of: isStarting(item)) { _, starting in
            if !starting && !item.isRunning { stopping = false }
        }
        .onChange(of: controller.operationError) { _, error in
            if let error, !error.isEmpty { stopping = false }
        }
        .task(id: stopping) {
            guard stopping else { return }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if !Task.isCancelled { stopping = false }
        }
        .onAppear {
            AppOpenHistory.mark(item.id)
            // Открыли настройки с описанием произошедшего — считаем ошибку
            // выхода замеченной: красный индикатор в списке больше не нужен.
            if item.hasError {
                ExitNoticeStore.shared.acknowledge(item.id, code: item.exitCode, force: true)
            } else if item.exitedWithError, let code = item.exitCode {
                ExitNoticeStore.shared.acknowledge(item.id, code: code)
            } else if ExitNoticeStore.shared.notice(for: item.id) != nil {
                ExitNoticeStore.shared.acknowledge(item.id)
            }
        }
    }

    private func heroCard(_ item: AppItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                GlyphTile(glyph: item.glyph, tint: item.tint, size: .lg, image: item.image)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.displayName)
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(SteadColors.label)
                    HStack(spacing: 7) {
                        let stoppingNow = isStoppingNow(item)
                        let downloading = !item.isRunning && !stoppingNow && controller.isImageDownloading(for: item.row)
                        let readiness = controller.containerReadiness(for: item.row)
                        let phase = appLaunchPhase(
                            for: item,
                            readiness: readiness,
                            controller: controller,
                            downloading: downloading
                        )
                        StatusDot(
                            state: stoppingNow ? .busy : appLaunchDotState(phase),
                            size: 8,
                            pulse: !stoppingNow && appLaunchPulse(phase)
                        )
                        Text(stoppingNow ? "Останавливается…"
                             : (downloading ? "Скачивается…"
                                : appLaunchText(phase, readiness: readiness)))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(
                                stoppingNow || phase == .downloading || phase == .starting ? SteadColors.orange
                                    : (phase == .waiting || phase == .ready ? SteadColors.green
                                       : (phase == .failed ? SteadColors.red : SteadColors.label2))
                            )
                    }
                    if let look = AppCatalog.look(for: item.image), !look.tagline.isEmpty {
                        Text(look.tagline)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                            .padding(.top, 2)
                    }
                    if let url = addressText(item) {
                        Text(url)
                            .font(SteadFont.mono)
                            .foregroundStyle(SteadColors.blue)
                            .textSelection(.enabled)
                            .padding(.top, 4)
                        Text(controller.containerLanAccess(for: item.row)
                             ? loc("доступно с других устройств")
                             : loc("только с этого устройства"))
                            .font(SteadFont.small)
                            .foregroundStyle(SteadColors.label2)
                    }
                }
                Spacer(minLength: 0)
            }

            if item.webPort != nil, item.isRunning {
                Button {
                    openWebBrowser(item)
                } label: {
                    Label("Открыть в браузере", systemImage: Glyph.arrowNE.systemName)
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 16)
            }

            HStack(spacing: 8) {
                let stoppingNow = isStoppingNow(item)
                let stopMode = item.isRunning || isStarting(item)
                Button {
                    togglePower(item)
                } label: {
                    HStack(spacing: 6) {
                        if stoppingNow {
                            ProgressView()
                                .controlSize(.small)
                                .tint(SteadColors.label)
                        } else {
                            Image(systemName: stopMode ? Glyph.stop.systemName : Glyph.play.systemName)
                                .font(.system(size: 13, weight: .semibold))
                        }
                        Text(stoppingNow ? "Останавливается…"
                             : (stopMode ? "Остановить" : "Запустить"))
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(stoppingNow || (stopMode ? !controller.canStopContainer(item.row) : !controller.uiCanStartContainer(item.row)))

                Button {
                    Haptics.tap()
                    if let local = item.local {
                        path.append(.edit(local.id))
                    } else {
                        Task { @MainActor in
                            if let id = await controller.adoptDockerContainer(item.row) {
                                path.append(.edit(id))
                            } else if let error = controller.operationError {
                                showToast(error)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: Glyph.pencil.systemName)
                            .font(.system(size: 13, weight: .semibold))
                        Text("Изменить")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(!controller.canLocalOperate)

                Menu {
                    Button {
                        qrTarget = .recipe
                    } label: {
                        Label("Показать QR-код настроек", systemImage: Glyph.qr.systemName)
                    }
                    if addressText(item) != nil {
                        Divider()
                        Button {
                            qrTarget = .address
                        } label: {
                            Label("Показать QR-код адреса", systemImage: Glyph.qr.systemName)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: Glyph.share.systemName)
                            .font(.system(size: 13, weight: .semibold))
                        Text("Поделиться")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
            .padding(.top, 12)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .steadCard()
        .padding(.top, 12)
    }

    private func browserURL(_ item: AppItem) -> URL? {
        let localOnly = !controller.containerLanAccess(for: item.row)
        return item.browserURL(lanAddress: DeviceNetwork.lanAddress(), localOnly: localOnly, scheme: item.webScheme.rawValue)
    }

    private func openWebBrowser(_ item: AppItem) {
        let localOnly = !controller.containerLanAccess(for: item.row)
        guard let url = item.browserURL(lanAddress: DeviceNetwork.lanAddress(), localOnly: localOnly) else { return }
        Haptics.tap()
        browser = BrowserTarget(url: url)
    }

    private func addressText(_ item: AppItem) -> String? {
        guard let port = item.hostPorts.first else { return nil }
        let localOnly = !controller.containerLanAccess(for: item.row)
        return AppEndpoint.address(port: port, lanAccess: !localOnly, scheme: item.webScheme.rawValue)
    }

    @ViewBuilder
    private func statusBanner(_ item: AppItem) -> some View {
        if item.hasError || item.exitErrorCodeForBanner != nil {
            let errorText = item.local?.error ?? item.row.error ?? "Приложение завершилось с ошибкой"
            let exitCode = item.hasError ? nil : item.exitErrorCodeForBanner
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: Glyph.warn.systemName)
                    .foregroundStyle(SteadColors.red)
                VStack(alignment: .leading, spacing: 3) {
                    Text(exitCode != nil ? loc("Приложение вылетело") : loc("Не запустилось"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    if let exitCode {
                        Text(loc("Код выхода %lld — приложение завершилось само. Подробности в журнале.", exitCode))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                            .textSelection(.enabled)
                    } else {
                        Text(loc(errorText))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .steadCard()
            .padding(.top, 10)
        }
    }

    private var recipe: String {
        if let item { return RecipeText.make(for: item) }
        return ""
    }

    /// Полное имя образа для свойств контейнера: с тегом (`nginx:latest`).
    private func fullImageReference(_ item: AppItem) -> String {
        let raw = item.image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return raw }
        return ImageNameMatch.normalize(raw)
    }

    private func imageRepository(for reference: String) -> CatalogRepository {
        var name = reference
        if let at = name.firstIndex(of: "@") {
            name = String(name[..<at])
        }
        if let colon = name.lastIndex(of: ":"),
           colon > (name.lastIndex(of: "/") ?? name.startIndex) {
            name = String(name[..<colon])
        }
        let parts = name.split(separator: "/").map(String.init)
        let repoName = parts.last ?? name
        let namespace = parts.dropLast().joined(separator: "/")
        let official = namespace.isEmpty || namespace == "library"
        return CatalogRepository(
            name: repoName,
            namespace: official ? "" : namespace,
            isOfficial: official
        )
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = loc(text) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeInOut(duration: 0.25)) { toast = nil }
        }
    }

    private func mountTaskKey(_ item: AppItem) -> String {
        "\(item.row.dockerID ?? "")-\(controller.status.isReady)"
    }

    /// Все тома приложения: прописанные у нас и фактические из Docker
    /// (включая анонимные тома, созданные образом).
    private func allMounts(for item: AppItem) -> [ContainerMount] {
        var list = item.local?.mounts ?? []
        if let dockerID = item.row.dockerID,
           let actual = controller.containerDockerMounts[dockerID] {
            for mount in actual where !list.contains(where: {
                $0.volumeName == mount.volumeName && $0.containerPath == mount.containerPath
            }) {
                list.append(mount)
            }
        }
        return list
    }

    private func howItRuns(_ item: AppItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            PlainSectionLabel(text: "Открыть")
            VStack(spacing: 0) {
                Button {
                    controller.showContainerLogs(item.row)
                } label: {
                    TiledRow(glyph: .doc, tint: .gray, title: "Журнал", subtitle: "", chevron: true) { EmptyView() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                ListDivider()
                Button {
                    path.append(.terminal(item.id))
                } label: {
                    TiledRow(glyph: .term, tint: .dark, title: "Терминал", subtitle: "", chevron: true) { EmptyView() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!item.isRunning || item.row.dockerID == nil)
                let volumeMounts = allMounts(for: item)
                if !volumeMounts.isEmpty {
                    ForEach(volumeMounts, id: \.self) { mount in
                        ListDivider()
                        Button {
                            path.append(.volumeFiles(volume: mount.volumeName, path: "/"))
                        } label: {
                            TiledRow(
                                glyph: .folder,
                                tint: .orange,
                                title: "Файлы \(volumeDisplayTitle(forDockerName: mount.volumeName, controller: controller))",
                                subtitle: mount.containerPath,
                                chevron: true
                            ) { EmptyView() }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .steadCard()

            PlainSectionLabel(text: "Как запущено")
            VStack(spacing: 0) {
                Button {
                    let reference = fullImageReference(item)
                    imageInfoReference = reference
                    imageInfoRepo = imageRepository(for: reference)
                } label: {
                    KeyValueRow(key: "Образ", value: fullImageReference(item), mono: true, chevron: true)
                }
                .buttonStyle(.plain)
                if let local = item.local {
                    if let mapping = local.ports.first(where: { $0.hostPort != nil }) {
                        ListDivider()
                        KeyValueRow(
                            key: "Порт",
                            value: "\(mapping.hostPort ?? 0) → \(mapping.containerPort)"
                        )
                    }
                    ListDivider()
                    Menu {
                        Button {
                            controller.setContainerLanAccess(item.row, enabled: true)
                        } label: {
                            if controller.containerLanAccess(for: item.row) {
                                Label("Всем в локальной сети", systemImage: Glyph.check.systemName)
                            } else {
                                Text("Всем в локальной сети")
                            }
                        }
                        Button {
                            controller.setContainerLanAccess(item.row, enabled: false)
                        } label: {
                            if !controller.containerLanAccess(for: item.row) {
                                Label("Только с этого устройства", systemImage: Glyph.check.systemName)
                            } else {
                                Text("Только с этого устройства")
                            }
                        }
                    } label: {
                        KeyValueRow(
                            key: "Доступ",
                            value: controller.containerLanAccess(for: item.row) ? "всем в локальной сети" : "только с этого устройства",
                            chevron: true
                        )
                    }
                    .disabled(!controller.canLocalOperate)
                    ListDivider()
                    groupRow(item, local: local)
                    let volumeMounts = allMounts(for: item)
                    if !volumeMounts.isEmpty {
                        ForEach(volumeMounts, id: \.self) { mount in
                            ListDivider()
                            KeyValueRow(
                                key: "Данные",
                                value: "\(volumeDisplayTitle(forDockerName: mount.volumeName, controller: controller)) → \(mount.containerPath)\(mount.readOnly ? " (чтение)" : "")"
                            )
                        }
                    }
                }
            }
            .steadCard()
        }
    }

    @ViewBuilder
    private func groupRow(_ item: AppItem, local: LocalContainer) -> some View {
        if let current = local.groupID, !current.isEmpty {
            KeyValueRow(key: "Группа", value: current)
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.red)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button("Скрыть") { controller.clearOperationError() }
                .font(SteadFont.caption)
        }
        .padding(12)
        .steadCard()
        .padding(.top, 10)
    }

    private func clearData(_ item: AppItem) {
        guard !clearingData else { return }
        let row = item.row
        clearingData = true
        if controller.operationError != nil { controller.clearOperationError() }
        Task { @MainActor in
            let failure = await controller.clearContainerData(row)
            clearingData = false
            if let failure, !failure.isEmpty {
                controller.operationError = failure
            } else {
                showToast(loc("Данные очищены"))
            }
        }
    }

    private func dangerZone(_ item: AppItem) -> some View {
        VStack(spacing: 10) {
            ClearDataAppRow(clearing: clearingData) {
                confirmClearData = true
            }
            .confirmationDialog(
                loc("Очистить данные приложения?"),
                isPresented: $confirmClearData,
                titleVisibility: .visible
            ) {
                Button(loc("Очистить"), role: .destructive) {
                    clearData(item)
                }
                Button(loc("Отмена"), role: .cancel) {}
            } message: {
                Text(loc("Данные приложения будут удалены, приложение остановится. Настройки сохранятся."))
            }

            DeleteAppRow(enabled: item.row.localID != nil || item.row.dockerID != nil) {
                confirmDelete = true
            }
        }
        .padding(.top, 18)
    }
}

private struct ClearDataAppRow: View {
    let clearing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SteadColors.orange.opacity(0.16))
                    if clearing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(SteadColors.orange)
                    } else {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SteadColors.orange)
                    }
                }
                .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(clearing ? loc("Очищаю данные…") : loc("Очистить данные приложения"))
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(clearing ? SteadColors.label2 : SteadColors.orange)
                    Text(loc("Настройки сохранятся"))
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
        .disabled(clearing)
        .opacity(clearing ? 0.75 : 1)
        .steadCard()
    }
}
