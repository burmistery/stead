import SwiftUI
import SteadCore
import DockerAPIKit

// Окно «Ядро» (макет `s-enginesettings`): состояние с индикатором,
// включение/остановка, ресурсы с занятым местом и расширением диска,
// журнал с настройками хранения, система и снимок ядра.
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
    @State private var retentionDays = 14
    @State private var maxTotalGB = 0
    @State private var logBusy = false
    @State private var showExtend = false

    private let dayChoices = [1, 3, 7, 14, 30, 90]
    private let sizeChoices = [0, 1, 4, 16]

    private var engineReady: Bool { controller.status.isReady }

    private var currentDiskGB: Int {
        let bytes = controller.dataDiskSizeBytes
        guard bytes > 0 else { return 0 }
        return Int((Double(bytes) / Double(1024 * 1024 * 1024)).rounded(.up))
    }

    private var extendChoices: [Int] {
        let base = max(currentDiskGB, 0)
        return [base + 1, base + 2, base + 4, base + 8, base + 16, base + 32]
            .filter { $0 <= 4096 }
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

                resourcesSection
                logsSection
                systemSection
                snapshotSection

                Text("Stead \(AppInfo.version) · \(AppInfo.guestOS)")
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 18)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .navigationTitle(loc("Ядро"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            controller.refreshDataDiskSize()
            refreshSnapshotText()
        }
        .task {
            controller.refreshDataDiskSize()
            await refreshData()
        }
        .refreshable {
            await refreshData()
        }
        .onChange(of: controller.status.phase) { _, _ in
            refreshSnapshotText()
            if controller.status.isReady {
                Task { await refreshData() }
            }
        }
        .onChange(of: controller.engineResetActive) { _, _ in refreshSnapshotText() }
        .confirmationDialog("Увеличить диск данных?", isPresented: $showExtend, titleVisibility: .visible) {
            ForEach(extendChoices, id: \.self) { size in
                Button("До \(size) ГБ") { runExtend(size) }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Ядро остановится, диск будет увеличен, и ядро запустится снова. Свободное место на диске: \(SteadFormat.bytes(controller.dataDiskSizeBytes))")
        }
    }

    private func refreshData() async {
        await controller.loadSystemInfo()
        await controller.loadDiskUsage()
        await loadLogs()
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
                KeyValueRow(key: "Диск данных", value: dataDiskText)

                if controller.diskUsageLoading && controller.diskUsage == nil {
                    ListDivider()
                    loadingRow("Считаю занятое место…")
                } else if let usage = controller.diskUsage {
                    ListDivider()
                    KeyValueRow(key: "Образы", value: "\(usage.images.count) · \(SteadFormat.bytes(usage.layersSize))")
                    ListDivider()
                    KeyValueRow(key: "Приложения", value: "\(usage.containers.count)")
                    ListDivider()
                    KeyValueRow(key: "Тома", value: "\(usage.volumes.count) · \(SteadFormat.bytes(usage.volumes.reduce(0) { $0 + $1.sizeBytes }))")
                    ListDivider()
                    KeyValueRow(key: "Свободно на диске данных", value: freeSpaceText(usage))
                } else if let error = controller.diskUsageError, !error.isEmpty {
                    ListDivider()
                    errorRow(error)
                } else if engineReady {
                    ListDivider()
                    passiveRow("Ядро недоступно")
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

    private var dataDiskText: String {
        let bytes = controller.dataDiskSizeBytes
        guard bytes > 0 else { return "—" }
        let total = SteadFormat.bytes(bytes)
        if let usage = controller.diskUsage {
            return loc("%@ · занято %@", total, SteadFormat.bytes(usage.layersSize))
        }
        return total
    }

    private var extendRowTitle: String {
        let target = extendChoices.first ?? (max(currentDiskGB, 0) + 1)
        return loc("Расширить до %lld ГБ…", target)
    }

    private func freeSpaceText(_ usage: DockerDiskUsage) -> String {
        guard controller.dataDiskSizeBytes > 0 else { return "—" }
        let used = usage.layersSize
        let free = max(0, controller.dataDiskSizeBytes - used)
        return SteadFormat.bytes(free)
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
                        Picker("Хранить", selection: $retentionDays) {
                            ForEach(dayChoices, id: \.self) { days in
                                Text(daysText(days)).tag(days)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(logBusy || !engineReady)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    ListDivider()
                    HStack {
                        Text("Общий лимит")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                        Spacer()
                        Picker("Общий лимит", selection: $maxTotalGB) {
                            ForEach(sizeChoices, id: \.self) { gb in
                                Text(gb == 0 ? "Без лимита" : "\(gb) ГБ").tag(gb)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(logBusy || !engineReady)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 48)
                    ListDivider()
                    Button {
                        applyLogs()
                    } label: {
                        actionRow(
                            title: "Сохранить настройки журналов",
                            glyph: Glyph.check.systemName,
                            tint: SteadColors.blue,
                            subtitle: nil,
                            busy: logBusy
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(logBusy || !engineReady)
                    ListDivider()
                    Button {
                        pruneLogs()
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
                    .disabled(logBusy || !engineReady)
                } else if let logError, !logError.isEmpty {
                    errorRow(logError)
                } else if engineReady {
                    loadingRow("Читаю журналы…")
                } else {
                    passiveRow("Ядро недоступно")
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

    private func loadLogs() async {
        guard engineReady else { return }
        do {
            let info = try await controller.logStorage()
            logInfo = info
            logError = nil
            if dayChoices.contains(info.retentionDays) { retentionDays = info.retentionDays }
            let gb = Int((Double(info.maxTotalBytes) / Double(1024 * 1024 * 1024)).rounded())
            maxTotalGB = sizeChoices.contains(gb) ? gb : (info.maxTotalBytes == 0 ? 0 : 1)
        } catch {
            logError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
    }

    private func applyLogs() {
        logBusy = true
        logError = nil
        actionError = nil
        Task {
            do {
                let info = try await controller.updateLogRetention(
                    retentionDays: retentionDays,
                    maxTotalBytes: Int64(maxTotalGB) * 1024 * 1024 * 1024
                )
                logInfo = info
                actionNote = "Настройки журналов сохранены"
            } catch {
                logError = (error as? DockerClientError)?.description ?? error.localizedDescription
            }
            logBusy = false
        }
    }

    private func pruneLogs() {
        logBusy = true
        logError = nil
        actionError = nil
        Task {
            do {
                let info = try await controller.pruneLogsNow()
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
                    KeyValueRow(key: "Ядро", value: info.serverVersion)
                    ListDivider()
                    KeyValueRow(key: "Система", value: "\(info.operatingSystem) · \(info.architecture)")
                    ListDivider()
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
                    passiveRow("Ядро недоступно")
                }
            }
            .steadCard()
        }
    }

    // MARK: Снимок ядра

    /// Блок «Снимок ядра» (макет `s-enginesettings`): состояние снимка и
    /// пересоздание. Приложения, образы и данные при этом сохраняются.
    private var snapshotSection: some View {
        Group {
            PlainSectionLabel(text: "Снимок ядра")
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
                .accessibilityLabel("Пересоздать снимок ядра")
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
                actionNote = "Снимок ядра пересоздан"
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

    private func passiveRow(_ text: String) -> some View {
        HStack {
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
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    /// Заголовок состояния: при выключенном Docker карточка показывает только
    /// индикатор и «Включить ядро», без иконки и второго заголовка «Ядро».
    private var statusTitle: String {
        switch controller.status.phase {
        case .ready: return loc("Работает")
        case .preparing, .restoring, .booting, .waitingDocker, .savingGolden: return loc("Запускается")
        case .failed: return loc("Не запустился")
        case .idle: return loc("Ядро")
        }
    }

    private var statusSubtitle: String {
        switch controller.status.phase {
        case .ready:
            let active = controller.containerRows.filter { $0.isRunning }.count
            let source: String
            switch controller.status.source {
            case .golden: source = loc("из снимка")
            case .cold: source = loc("с нуля")
            default: source = "Docker Engine 27"
            }
            return active == 0
                ? "\(source) · \(loc("приложений не запущено"))"
                : "\(source) · \(loc("приложений запущено: %lld", active))"
        case .idle:
            return ""
        default:
            return controller.status.detail.isEmpty ? (controller.operationStage.isEmpty ? loc("Подождите…") : controller.operationStage) : controller.status.detail
        }
    }

    private var statusCard: some View {
        let idle = controller.status.phase == .idle
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if !idle {
                    GlyphTile(glyph: .box, tint: controller.status.isReady ? .green : .gray, size: .md)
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
                }
                Spacer(minLength: 8)
                StatusDot(state: statusDot, size: 12)
            }
            if controller.status.isBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(controller.operationStage.isEmpty ? "Подождите…" : controller.operationStage)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                    Spacer()
                }
                .padding(.top, 12)
            }
            if !controller.status.isReady && !controller.status.isBusy {
                Button {
                    Haptics.tap()
                    controller.toggleVM()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: Glyph.play.systemName)
                            .font(.system(size: 13, weight: .semibold))
                        Text("Включить ядро")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(tint: SteadColors.green))
                .disabled(!controller.canToggleVM)
                .padding(.top, 12)
            } else if controller.status.isReady {
                HStack(spacing: 8) {
                    Button {
                        Haptics.tap()
                        actionNote = nil
                        actionError = nil
                        controller.stopEngineNow()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: Glyph.stop.systemName)
                                .font(.system(size: 13, weight: .semibold))
                            Text("Остановить")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(controller.status.isBusy || !controller.canToggleVM)

                    Button {
                        path.append(.engineLog)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: Glyph.doc.systemName)
                                .font(.system(size: 13, weight: .semibold))
                            Text("Журнал")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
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
        if megabytes % 1024 == 0 { return loc("Автоматически · %lld ГБ", megabytes / 1024) }
        return loc("Автоматически · %.1f ГБ", Double(megabytes) / 1024.0)
    }

    private var plannedCPUsText: String {
        let cpus = controller.plannedCPUs > 0 ? controller.plannedCPUs : SteadConfig.VM.cpus
        return loc("Автоматически · все ядра телефона (%lld)", cpus)
    }

    private var plannedSwapText: String {
        let megabytes = controller.swapMB
        guard megabytes > 0 else { return loc("Автоматически") }
        if megabytes % 1024 == 0 { return loc("Автоматически · %lld ГБ", megabytes / 1024) }
        return loc("Автоматически · %.1f ГБ", Double(megabytes) / 1024.0)
    }
}
