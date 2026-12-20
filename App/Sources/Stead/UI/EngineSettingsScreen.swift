import SwiftUI
import SteadCore

// Экран «Docker» (макет `s-enginesettings`): состояние с индикатором,
// включение/остановка, журнал, снимок ядра, ресурсы и версия с гостевой системой.
// Слово «выключено» не пишем — состояние показывает индикатор.

struct EngineSettingsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    @State private var actionNote: String?
    @State private var snapshotReady = false
    @State private var snapshotBytes: Int64 = 0
    @State private var snapshotDate: Date?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                statusCard
                if let error = controller.operationError, !error.isEmpty {
                    Text(error)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                        .padding(.horizontal, 4)
                }
                if let actionNote {
                    Text(loc(actionNote))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 10)
                        .padding(.horizontal, 4)
                }

                PlainSectionLabel(text: "Ресурсы")
                VStack(spacing: 0) {
                    KeyValueRow(key: "Память", value: plannedMemoryText)
                    ListDivider()
                    KeyValueRow(key: "Процессоры", value: plannedCPUsText)
                    ListDivider()
                    KeyValueRow(key: "Файл подкачки", value: plannedSwapText)
                    ListDivider()
                    KeyValueRow(key: "Диск данных", value: controller.dataDiskSizeBytes > 0 ? SteadFormat.bytes(controller.dataDiskSizeBytes) : "—")
                }
                .steadCard()

                PlainSectionLabel(text: "Журналы")
                VStack(spacing: 0) {
                    Button {
                        path.append(.engineLog)
                    } label: {
                        TiledRow(glyph: .doc, tint: .gray, title: "Журнал ядра", subtitle: "", chevron: true) { EmptyView() }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    ListDivider()
                    Button {
                        path.append(.diagnostics)
                    } label: {
                        TiledRow(glyph: .gear, tint: .gray, title: "Обслуживание и диагностика", subtitle: "", chevron: true) { EmptyView() }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .steadCard()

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
        .navigationTitle("Docker")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshSnapshotText() }
        .onChange(of: controller.status.phase) { _, _ in refreshSnapshotText() }
        .onChange(of: controller.engineResetActive) { _, _ in refreshSnapshotText() }
    }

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
        Haptics.tap()
        Task { @MainActor in
            let error = await controller.recreateGoldenSnapshot()
            refreshSnapshotText()
            if let error, !error.isEmpty {
                actionNote = error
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

    private var statusDot: StatusDot.State {
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    /// Заголовок состояния: при выключенном Docker — только название и
    /// индикатор, без слова «выключено».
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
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
