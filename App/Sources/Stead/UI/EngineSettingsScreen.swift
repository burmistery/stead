import SwiftUI
import SteadCore
import DockerAPIKit

// Окно «Ядро» (макет `s-enginesettings`): состояние с индикатором,
// включение/остановка, ресурсы с занятым местом и расширением диска,
// журнал с настройками хранения, система и системный снимок.
// Слово «выключено» не пишем — состояние показывает индикатор.

struct EngineSettingsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]

    @State private var actionNote: String?
    @State private var actionError: String?
    @State private var snapshotReady = false
    @State private var snapshotBytes: Int64 = 0
    @State private var snapshotDate: Date?

    @State private var logInfo: DockerLogStorage?
    @State private var logError: String?
    @State private var retentionDays = 7
    @State private var maxTotalMB = 200
    @State private var logBusy = false
    @State private var showClearLogsConfirm = false
    @State private var showExtend = false
    @State private var launchMode: EngineLaunchMode = .onApp

    private let dayChoices = [1, 3, 7, 14, 30, 90]
    private let sizeChoices = [0, 100, 200, 500, 1024]

    private var currentDiskGB: Int {
        let bytes = controller.dataDiskSizeBytes
        guard bytes > 0 else { return 0 }
        let gib = Int64(1024 * 1024 * 1024)
        return Int((bytes + gib - 1) / gib)
    }

    private var logsLocked: Bool {
        logBusy || controller.operationBusy || controller.status.isBusy
    }

    private var extendRowTitle: String {
        loc("Расширить диск данных…")
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                statusCard

                if let error = actionError ?? controller.operationError ?? controller.dataDiskResizeError,
                   !error.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(error)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        Button("Скрыть") {
                            actionError = nil
                        }
                        .font(SteadFont.caption)
                    }
                    .padding(12)
                    .steadCard()
                    .padding(.top, 10)
                }
                if let actionNote {
                    Text(loc(actionNote))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                        .padding(.horizontal, 4)
                }

                engineLaunchSection
                resourcesSection
                logsSection
                systemSection
                snapshotSection

                Text("Stead \(AppInfo.version)")
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 18)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.top, 8)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .navigationTitle(loc("Ядро"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(SteadColors.bg, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            controller.refreshDataDiskSize()
            refreshSnapshotText()
            launchMode = EngineLaunchMode.current
        }
        .task {
            controller.refreshDataDiskSize()
            await refreshData()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                await refreshData()
            }
        }
        .onChange(of: controller.status.phase) { _, _ in
            refreshSnapshotText()
            if controller.status.isReady || controller.status.phase == .idle {
                Task { await refreshData() }
            }
        }
        .onChange(of: controller.engineResetActive) { _, _ in refreshSnapshotText() }
        .sheet(isPresented: $showExtend) {
            ExtendDiskSheet(
                currentGB: currentDiskGB,
                currentSizeText: diskBytes(controller.dataDiskSizeBytes)
            ) { size in
                runExtend(size)
            }
        }
    }

    private func refreshData() async {
        await controller.loadSystemInfo()
        await controller.loadDiskUsage()
        await loadLogs()
    }

    // MARK: Запуск ядра

    private var engineLaunchSection: some View {
        Group {
            PlainSectionLabel(text: "Запуск")
            VStack(alignment: .leading, spacing: 2) {
                Text("Запуск ядра")
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                Picker("Запуск ядра", selection: Binding(
                    get: { launchMode },
                    set: { newValue in
                        launchMode = newValue
                        EngineLaunchMode.set(newValue)
                        if newValue == .withApp,
                           controller.status.phase == .idle,
                           !controller.operationBusy {
                            controller.toggleVM()
                        }
                    }
                )) {
                    Text(loc("Вместе со Stead")).tag(EngineLaunchMode.withApp)
                    Text(loc("При запуске приложений")).tag(EngineLaunchMode.onApp)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 48, alignment: .leading)
            .steadCard()
        }
    }

    // MARK: Ресурсы и занятое место

    private var resourcesSection: some View {
        Group {
            PlainSectionLabel(text: "Ресурсы")
            VStack(spacing: 0) {
                KeyValueRow(key: "Память", value: plannedMemoryText)
                ListDivider()
                KeyValueRow(key: "Процессоры", value: plannedCPUsText)
                ListDivider()
                KeyValueRow(key: "Файл подкачки", value: plannedSwapText)
                ListDivider()
                dataDiskUsageRow
                ListDivider()

                if controller.diskUsageLoading && controller.diskUsage == nil && controller.dataDiskSpace == nil {
                    loadingRow("Считаю занятое место…")
                } else {
                    if let images = imagesText {
                        KeyValueRow(key: "Образы", value: images)
                        ListDivider()
                    }
                    if let usage = controller.diskUsage {
                        KeyValueRow(key: "Приложения", value: "\(usage.containers.count)")
                        ListDivider()
                        KeyValueRow(key: "Тома", value: "\(usage.volumes.count) · \(diskBytes(usage.volumes.reduce(0) { $0 + $1.sizeBytes }))")
                        ListDivider()
                    } else if !controller.localContainers.isEmpty {
                        KeyValueRow(key: "Приложения", value: "\(controller.localContainers.count)")
                        ListDivider()
                    }
                    if let error = diskSpaceErrorText {
                        ListDivider()
                        errorRow(error)
                    }
                }

                ListDivider()
                Button {
                    actionError = nil
                    actionNote = nil
                    showExtend = true
                } label: {
                    HStack(spacing: 12) {
                        if controller.dataDiskResizeActive {
                            ProgressView().controlSize(.small).frame(width: 26)
                        } else {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(SteadColors.blue)
                                .frame(width: 26)
                        }
                        Text(extendRowTitle)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(SteadColors.blue)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 13)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(controller.dataDiskResizeActive
                          || currentDiskGB == 0
                          || currentDiskGB >= 4096
                          || !controller.canLocalOperate)
            }
            .steadCard()
        }
    }

    /// Один блок диска данных: всего / занято / свободно и полоса-график
    /// заполнения (как в «Хранилище»).
    private var dataDiskUsageRow: some View {
        let space = controller.dataDiskSpace
        let total = space?.capacityBytes ?? controller.dataDiskSizeBytes
        let used = space?.usedBytes ?? 0
        let free = space?.freeBytes ?? 0
        let fraction: CGFloat = (space != nil && total > 0)
            ? min(1, max(0, CGFloat(used) / CGFloat(total)))
            : 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Диск данных")
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 8)
                Text(total > 0 ? loc("всего %@", diskBytes(total)) : "—")
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(SteadColors.bg3)
                    if fraction > 0 {
                        Capsule()
                            .fill(GlyphTint.indigo.gradient)
                            .frame(width: max(4, geo.size.width * fraction))
                    }
                }
            }
            .frame(height: 8)
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Circle().fill(GlyphTint.indigo.colors[0]).frame(width: 7, height: 7)
                    Text(space != nil ? loc("занято %@", diskBytes(used)) : loc("занято %@", "—"))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Circle().fill(SteadColors.label3).frame(width: 7, height: 7)
                    Text(space != nil ? loc("свободно %@", diskBytes(free)) : loc("свободно %@", "—"))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var imagesText: String? {
        // Те же цифры, что в «Хранилище»: сумма размеров образов из
        // `imageRows` и формат `SteadFormat.bytes`, иначе настройки ядра
        // показывали размер всего файла диска образов и другое округление.
        let rows = controller.imageRows
        let count = rows.isEmpty ? (controller.diskUsage?.images.count ?? controller.localImages.count) : rows.count
        let rowBytes = rows.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
        let bytes = rowBytes > 0
            ? rowBytes
            : (controller.diskUsage?.layersSize ?? controller.imagesDiskSpace?.usedBytes)
        guard count > 0 || bytes != nil else { return nil }
        if let bytes, bytes > 0 {
            return "\(count) · \(SteadFormat.bytes(bytes))"
        }
        return "\(count)"
    }

    private var diskSpaceErrorText: String? {
        if let error = controller.diskUsageError, !error.isEmpty { return error }
        if let error = controller.diskSpaceError, !error.isEmpty { return error }
        return nil
    }

    /// Размеры диска и образов — в двоичных единицах (16 ГиБ → «16 ГБ»),
    /// чтобы совпадать с шагом расширения «до 17 ГБ».
    private func diskBytes(_ value: Int64) -> String {
        guard value > 0 else { return "0 ГБ" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        formatter.allowedUnits = [.useGB, .useMB, .useKB]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: value)
    }

    // MARK: Журналы

    private var logsSection: some View {
        Group {
            PlainSectionLabel(text: "Журналы")
            VStack(spacing: 0) {
                Button {
                    path.append(.engineLog)
                } label: {
                    TiledRow(glyph: .doc, tint: .gray, title: "Журнал", subtitle: "", chevron: true) { EmptyView() }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                ListDivider()

                if let info = logInfo {
                    KeyValueRow(key: "Занято", value: loc("%@ · сессий: %lld", SteadFormat.bytes(info.totalBytes), info.sessionCount))
                    ListDivider()
                    HStack {
                        Text("Хранить")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                        Spacer()
                        Picker("Хранить", selection: Binding(
                            get: { retentionDays },
                            set: { newValue in
                                retentionDays = newValue
                                applyLogs(retentionDays: newValue, maxTotalMB: maxTotalMB)
                            }
                        )) {
                            ForEach(dayChoices, id: \.self) { days in
                                Text(daysText(days)).tag(days)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(logsLocked)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    ListDivider()
                    HStack {
                        Text("Общий лимит")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                        Spacer()
                        Picker("Общий лимит", selection: Binding(
                            get: { maxTotalMB },
                            set: { newValue in
                                maxTotalMB = newValue
                                applyLogs(retentionDays: retentionDays, maxTotalMB: newValue)
                            }
                        )) {
                            ForEach(sizeChoices, id: \.self) { mb in
                                Text(limitText(mb)).tag(mb)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(logsLocked)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    ListDivider()
                    Button {
                        showClearLogsConfirm = true
                    } label: {
                        actionRow(
                            title: "Очистить журналы сейчас",
                            glyph: Glyph.trash.systemName,
                            tint: SteadColors.orange,
                            subtitle: nil,
                            busy: logBusy
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(logsLocked)
                    .alert(loc("Очистить журналы?"), isPresented: $showClearLogsConfirm) {
                        Button(loc("Очистить"), role: .destructive) { clearLogs() }
                        Button(loc("Отмена"), role: .cancel) {}
                    } message: {
                        Text(loc("Все журналы приложений будут удалены. Настройки хранения сохранятся."))
                    }
                    if let logError, !logError.isEmpty {
                        ListDivider()
                        errorRow(logError)
                    }
                } else if let logError, !logError.isEmpty {
                    errorRow(logError)
                } else {
                    loadingRow("Читаю журналы…")
                }
            }
            .steadCard()
        }
    }

    private func daysText(_ days: Int) -> String {
        if days == 1 { return loc("1 день") }
        if [2, 3, 4].contains(days % 10) && ![12, 13, 14].contains(days % 100) { return loc("%lld дня", days) }
        return loc("%lld дней", days)
    }

    private func limitText(_ mb: Int) -> String {
        if mb == 0 { return loc("Без лимита") }
        if mb >= 1024 { return loc("%lld ГБ", mb / 1024) }
        return loc("%lld МБ", mb)
    }

    private func loadLogs() async {
        do {
            let info = try await controller.logStorage()
            logInfo = info
            logError = nil
            retentionDays = info.retentionDays
            maxTotalMB = Int(info.maxTotalBytes / (1024 * 1024))
        } catch {
            logError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
    }

    /// Настройки журналов сохраняются сразу при смене любого значения: без
    /// отдельной кнопки. При ошибке возвращаем прежние значения из `logInfo`.
    private func applyLogs(retentionDays days: Int, maxTotalMB mb: Int) {
        let previous = logInfo
        logBusy = true
        logError = nil
        actionError = nil
        Task {
            do {
                let info = try await controller.updateLogRetention(
                    retentionDays: days,
                    maxTotalBytes: Int64(mb) * 1024 * 1024
                )
                logInfo = info
                retentionDays = info.retentionDays
                maxTotalMB = Int(info.maxTotalBytes / (1024 * 1024))
            } catch {
                if let previous {
                    retentionDays = previous.retentionDays
                    maxTotalMB = Int(previous.maxTotalBytes / (1024 * 1024))
                }
                logError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
            logBusy = false
        }
    }

    /// Очистка всех журналов (после подтверждения), работает и без ядра.
    private func clearLogs() {
        logBusy = true
        logError = nil
        actionError = nil
        Task {
            do {
                let info = try await controller.clearAllLogsNow()
                logInfo = info
                actionNote = "Журналы очищены"
            } catch {
                logError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
            logBusy = false
        }
    }

    // MARK: Система

    private var systemSection: some View {
        Group {
            PlainSectionLabel(text: "Система")
            VStack(spacing: 0) {
                if controller.systemInfoLoading && controller.systemInfo == nil {
                    loadingRow("Читаю сведения о системе…")
                } else if let info = controller.systemInfo {
                    KeyValueRow(key: "Процессоры", value: "\(info.ncpu)")
                    ListDivider()
                    KeyValueRow(key: "Память", value: SteadFormat.bytes(Int64(info.memTotal)))
                    ListDivider()
                    KeyValueRow(key: "Приложения", value: loc("%lld работают · %lld остановлены", info.containersRunning, info.containersStopped))
                    ListDivider()
                    KeyValueRow(key: "Образы", value: "\(info.images)")
                } else if let error = controller.systemInfoError, !error.isEmpty {
                    errorRow(error)
                } else {
                    loadingRow("Читаю сведения о системе…")
                }
            }
            .steadCard()
        }
    }

    // MARK: Системный снимок

    /// Блок «Системный снимок» (макет `s-enginesettings`): состояние снимка и
    /// пересоздание. Приложения, образы и данные при этом сохраняются.
    private var snapshotSection: some View {
        Group {
            PlainSectionLabel(text: "Системный снимок")
            VStack(spacing: 0) {
                KeyValueRow(key: "Состояние", value: snapshotStateText)
                ListDivider()
                Button {
                    recreateSnapshot()
                } label: {
                    HStack(spacing: 8) {
                        if controller.engineResetActive {
                            ProgressView().controlSize(.small)
                        }
                        Text("Пересоздать")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(snapshotActionDisabled ? SteadColors.label3 : SteadColors.blue)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(snapshotActionDisabled)
                .accessibilityLabel("Пересоздать системный снимок")
            }
            .steadCard()

            Text("Приложения и данные сохранятся")
                .font(SteadFont.small)
                .foregroundStyle(SteadColors.label3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
                .padding(.horizontal, 4)
        }
    }

    /// Снимок сейчас готовится: пересоздание или фоновое снятие при первом
    /// запуске (когда снимка ещё нет или он не подходит).
    private var snapshotBusy: Bool {
        controller.engineResetActive || controller.isPreparingFirstRun
    }

    private var snapshotActionDisabled: Bool {
        controller.engineResetActive || controller.operationBusy || controller.status.isBusy
    }

    private var snapshotStateText: String {
        if snapshotBusy { return loc("создаётся…") }
        guard snapshotReady else { return loc("нет снимка") }
        let size = SteadFormat.bytes(snapshotBytes)
        if let snapshotDate {
            return loc("готов · %@ · %@", size, snapshotDate.formatted(.dateTime.day().month(.abbreviated)))
        }
        return loc("готов · %@", size)
    }

    private func recreateSnapshot() {
        actionNote = nil
        actionError = nil
        Haptics.tap()
        Task { @MainActor in
            let error = await controller.recreateGoldenSnapshot()
            refreshSnapshotText()
            if let error, !error.isEmpty {
                actionError = error
            } else {
                actionNote = "Системный снимок пересоздан"
            }
        }
    }

    /// Состояние снимка читаем из каталога golden: наличие файлов, суммарный
    /// размер и дату изменения. Так UI показывает реальный снимок, а не
    /// состояние движка (снимок может быть готов и при выключенном Docker).
    private func refreshSnapshotText() {
        let fm = FileManager.default
        let dir = controller.paths.goldenDir
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            snapshotReady = false
            snapshotBytes = 0
            snapshotDate = nil
            return
        }
        let files = (try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        guard !files.isEmpty else {
            snapshotReady = false
            snapshotBytes = 0
            snapshotDate = nil
            return
        }
        let total = files.reduce(Int64(0)) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(size)
        }
        snapshotReady = true
        snapshotBytes = total
        snapshotDate = (try? fm.attributesOfItem(atPath: dir.path)[.modificationDate]) as? Date
    }

    // MARK: Действия

    private func runExtend(_ size: Int) {
        actionError = nil
        actionNote = nil
        Task {
            if let error = await controller.extendDataDisk(toGB: size), !error.isEmpty {
                actionError = error
            } else {
                actionNote = loc("Диск данных увеличен до %lld ГБ", size)
                await controller.loadDiskUsage()
            }
        }
    }

    // MARK: Строки

    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.label2)
            Spacer()
        }
        .padding(14)
    }

    private func errorRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.red)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(14)
    }

    private func actionRow(title: String, glyph: String, tint: Color, subtitle: String?, busy: Bool) -> some View {
        HStack(spacing: 12) {
            if busy {
                ProgressView().controlSize(.small).frame(width: 26)
            } else {
                Image(systemName: glyph)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 26)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(loc(title))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                if let subtitle, !subtitle.isEmpty {
                    Text(loc(subtitle))
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label2)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    // MARK: Состояние

    private var statusDot: StatusDot.State {
        if controller.engineStopping { return .busy }
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    /// Заголовок состояния: при выключенном ядре карточка показывает только
    /// индикатор и «Включить ядро», без иконки и второго заголовка «Ядро».
    private var statusTitle: String {
        if controller.engineStopping { return loc("Останавливаю ядро") }
        switch controller.status.phase {
        case .ready: return loc("Работает")
        case .preparing: return loc("Подготовка")
        case .restoring: return loc("Запускаю ядро")
        case .booting: return loc("Первичная настройка")
        case .waitingDocker: return loc("Запускаю ядро")
        case .savingGolden: return loc("Готовлю быстрый запуск")
        case .failed: return loc("Не запустился")
        case .idle: return loc("Ядро")
        }
    }

    private var statusSubtitle: String {
        if controller.engineStopping {
            let stage = SteadVocabulary.neutralize(controller.operationStage)
            return stage.isEmpty ? loc("Останавливаю ядро…") : loc(stage)
        }
        switch controller.status.phase {
        case .ready:
            let active = controller.containerRows.filter { $0.isRunning }.count
            let source: String
            switch controller.status.source {
            case .golden: source = loc("из снимка")
            case .cold: source = loc("с нуля")
            default: source = loc("Ядро")
            }
            return active == 0
                ? "\(source) · \(loc("приложений не запущено"))"
                : "\(source) · \(loc("приложений запущено: %lld", active))"
        case .idle:
            return SteadVocabulary.neutralize(controller.status.detail)
        default:
            let detail = SteadVocabulary.neutralize(controller.status.detail)
            let stage = SteadVocabulary.neutralize(controller.operationStage)
            return detail.isEmpty ? (stage.isEmpty ? loc("Подождите…") : stage) : detail
        }
    }

    private var statusCard: some View {
        let idle = controller.status.phase == .idle
        let showStart = !controller.status.isReady && !controller.status.isBusy
        let busyPresentation = controller.status.isBusy || controller.engineStopping
        return VStack(alignment: .leading, spacing: 0) {
            if !idle {
                HStack(spacing: 12) {
                    GlyphTile(
                        glyph: .box,
                        tint: controller.engineStopping ? .orange : (controller.status.isReady ? .green : .gray),
                        size: .md
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(loc(statusTitle))
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(SteadColors.label)
                        if !statusSubtitle.isEmpty {
                            Text(loc(statusSubtitle))
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.label2)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 8)
                    if !showStart {
                        StatusDot(state: statusDot, size: 12, pulse: controller.engineStopping)
                    }
                }
            }
            if busyPresentation {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(
                        controller.operationStage.isEmpty
                            ? (controller.engineStopping ? loc("Останавливаю ядро…") : loc("Подождите…"))
                            : loc(SteadVocabulary.neutralize(controller.operationStage))
                    )
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                    Spacer()
                }
                .padding(.top, 12)
            }
            if showStart {
                if idle && !statusSubtitle.isEmpty {
                    Text(loc(statusSubtitle))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 10)
                }
                HStack(alignment: .center, spacing: 10) {
                    StatusDot(state: statusDot, size: 12)
                    Button {
                        Haptics.tap()
                        controller.toggleVM()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: Glyph.play.systemName)
                                .font(.system(size: 12, weight: .semibold))
                            Text("Включить ядро")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(CompactCoreButtonStyle(tint: SteadColors.green))
                    .disabled(!controller.canToggleVM)
                    Spacer(minLength: 0)
                }
                .padding(.top, idle ? 0 : 12)
            } else if controller.status.isReady {
                HStack(spacing: 8) {
                    Button {
                        Haptics.tap()
                        actionNote = nil
                        actionError = nil
                        controller.stopEngineNow()
                    } label: {
                        HStack(spacing: 6) {
                            if controller.engineStopping {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: Glyph.stop.systemName)
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            Text(controller.engineStopping ? loc("Останавливаю…") : loc("Остановить"))
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(controller.engineStopping || controller.status.isBusy || !controller.canToggleVM)
                }
                .padding(.top, 12)
            }
        }
        .padding(16)
        .steadCard()
        .padding(.top, 12)
    }

    private var plannedMemoryText: String {
        let megabytes = controller.plannedMemoryMB > 0 ? controller.plannedMemoryMB : SteadConfig.VM.memoryMB
        if megabytes % 1024 == 0 { return loc("%lld ГБ", megabytes / 1024) }
        return loc("%.1f ГБ", Double(megabytes) / 1024.0)
    }

    private var plannedCPUsText: String {
        let cpus = controller.plannedCPUs > 0 ? controller.plannedCPUs : SteadConfig.VM.cpus
        return "\(cpus)"
    }

    private var plannedSwapText: String {
        let megabytes = controller.swapMB
        guard megabytes > 0 else { return "—" }
        if megabytes % 1024 == 0 { return loc("%lld ГБ", megabytes / 1024) }
        return loc("%.1f ГБ", Double(megabytes) / 1024.0)
    }
}

private struct CompactCoreButtonStyle: ButtonStyle {
    var tint: Color = SteadColors.green

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                tint.opacity(configuration.isPressed ? 0.8 : 1),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
    }
}

/// Лист расширения диска данных: любое целое число больше текущего размера,
/// затем отдельное предупреждение перед началом расширения.
private struct ExtendDiskSheet: View {
    @Environment(\.dismiss) private var dismiss

    let currentGB: Int
    let currentSizeText: String
    let onConfirm: (Int) -> Void

    @State private var text = ""
    @State private var confirmTarget: Int?
    @State private var showConfirm = false
    @FocusState private var focused: Bool

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsed: Int? {
        Int(trimmed)
    }

    private var validationMessage: String? {
        guard !trimmed.isEmpty else { return nil }
        guard let value = parsed else { return loc("Введите целое число") }
        if value <= currentGB {
            return loc("Новый размер должен быть больше %lld ГБ", currentGB)
        }
        if value > 4096 {
            return loc("Максимум — 4096 ГБ")
        }
        return nil
    }

    private var canContinue: Bool {
        guard let value = parsed else { return false }
        return value > currentGB && value <= 4096
    }

    private var confirmTitle: String {
        loc("Расширить диск до %lld ГБ?", confirmTarget ?? 0)
    }

    private var confirmMessage: String {
        loc(
            "Место для приложений, образов и данных увеличится до %lld ГБ. Приложения и данные сохранятся, но на время расширения приложения будут недоступны — это может занять несколько минут. После завершения запустите их заново.",
            confirmTarget ?? 0
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(loc("Расширить диск данных"))
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(SteadColors.label)

            HStack {
                Text(loc("Текущий размер"))
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label2)
                Spacer()
                Text(currentSizeText)
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .steadCard()

            VStack(alignment: .leading, spacing: 6) {
                Text(loc("Новый размер, ГБ"))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                TextField(loc("Введите размер"), text: $text)
                    .keyboardType(.numberPad)
                    .focused($focused)
                    .steadField()
                    .onChange(of: text) { _, newValue in
                        let digits = String(newValue.filter(\.isNumber))
                        if digits != newValue { text = digits }
                    }
                if let message = validationMessage {
                    Text(message)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button(loc("Отмена")) { dismiss() }
                    .buttonStyle(SecondaryButtonStyle())
                Button(loc("Далее")) {
                    guard let value = parsed, canContinue else { return }
                    confirmTarget = value
                    showConfirm = true
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canContinue)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SteadColors.bg)
        .presentationDetents([.height(360)])
        .presentationDragIndicator(.visible)
        .onAppear { focused = true }
        .alert(confirmTitle, isPresented: $showConfirm) {
            Button(loc("Отмена"), role: .cancel) {}
            Button(loc("Расширить")) {
                let value = confirmTarget ?? 0
                dismiss()
                onConfirm(value)
            }
        } message: {
            Text(confirmMessage)
        }
    }
}
