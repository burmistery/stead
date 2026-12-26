import Foundation
import Darwin
import SwiftUI
import UIKit
import SteadCore
import QEMUKit
import CodecKit
import Ext4Kit
import OCIKit
import DockerAPIKit
import DockerStoreKit

/// Потокобезопасная обёртка над сессией логов: пишет в файл и будит интерфейс.
final class EngineLog: @unchecked Sendable {
    private let session: SessionLog?
    private let lock = NSLock()
    private var onChange: (@Sendable () -> Void)?
    private var buffer = ""
    private var notifyScheduled = false
    private let notifyQueue = DispatchQueue(label: "stead.engine.log.notify", qos: .utility)

    init(session: SessionLog?) {
        self.session = session
    }

    func setOnChange(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        onChange = handler
        lock.unlock()
    }

    /// Строка журнала попадает в память и будит интерфейс не чаще раза в
    /// 120 мс: иначе каждый debug-лог (а их при опросе Docker много) вызывал
    /// перечитывание файла и обновление SwiftUI на главном потоке.
    private func append(_ level: LogLevel, _ category: String, _ message: String) {
        let text = session?.log(level, category, message) ?? ""
        lock.lock()
        if !text.isEmpty { buffer += text }
        let schedule = !notifyScheduled && onChange != nil
        if schedule { notifyScheduled = true }
        lock.unlock()
        guard schedule else { return }
        notifyQueue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.notifyScheduled = false
            let handler = self.onChange
            self.lock.unlock()
            handler?()
        }
    }

    func debug(_ category: String, _ message: String) {
        append(.debug, category, message)
    }

    func info(_ category: String, _ message: String) {
        append(.info, category, message)
    }

    func warn(_ category: String, _ message: String) {
        append(.warn, category, message)
    }

    func error(_ category: String, _ message: String) {
        append(.error, category, message)
    }

    func currentText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    var fileURL: URL? { session?.fileURL }
}

/// Текущий экземпляр движка QEMU, доступный из фонового потока.
final class EngineHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var pointer: OpaquePointer?
    private var console: ConsoleTailer?
    private var qemuLog: ConsoleTailer?

    var current: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        return pointer
    }

    func set(_ newPointer: OpaquePointer?) {
        lock.lock()
        pointer = newPointer
        lock.unlock()
    }

    /// Читатель консоли гостя живёт, пока живёт ВМ: логи изнутри гостя
    /// продолжают идти в сессию и после готовности Docker.
    func setConsole(_ newConsole: ConsoleTailer?) {
        lock.lock()
        let old = console
        console = newConsole
        lock.unlock()
        old?.stop()
    }

    /// Читатель `qemu.log`: ошибки QEMU (в том числе перед `exit()`) должны
    /// попадать в журнал сеанса, а не оставаться в файле на диске.
    func setQEMULog(_ tailer: ConsoleTailer?) {
        lock.lock()
        let old = qemuLog
        qemuLog = tailer
        lock.unlock()
        old?.stop()
    }

    func stopConsole() {
        setConsole(nil)
        setQEMULog(nil)
    }
}

struct EngineRunResult: Sendable {
    var status: EngineStatus
    var readySeconds: Double?
}

/// Токен отмены скачивания образа: потокобезопасно отделяет результат старой
/// задачи от нового запуска и не даёт отменённой загрузке трогать UI.
/// Запуск контейнера, который ждёт предварительного скачивания образа на
/// устройство при выключенной ВМ (чтобы не тянуть образ через TCI-гостя).
private struct PendingStartImagePreparation {
    let rowID: String
    let localID: String?
    let reference: String
    let attempt: UUID
}

final class ImageDownloadToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Ожидающий готовности образа в ядре: контейнер запускают или правят, пока
/// образ скачивается/распаковывается. `owner` — чтобы отменить только этот
/// раннер/правку, не трогая соседние ожидания того же образа.
private struct GuestImageWaiter {
    let owner: String?
    let continuation: CheckedContinuation<String, Error>
}

/// Подготовка образа в ядре как отдельная фоновая работа: один активный
/// образ за раз, остальные ждут в очереди. Глобальный `operationBusy` она не
/// занимает, поэтому интерфейс остаётся живым: можно останавливать ядро,
/// запускать другие приложения и править их.
private final class GuestImagePreparationJob {
    let key: String
    let reference: String
    let token: ImageDownloadToken
    let needsSync: Bool
    let startedAt: Date
    var waiters: [UUID: GuestImageWaiter] = [:]
    var task: Task<String, Error>?
    var loggedUnpack = false

    init(key: String, reference: String, token: ImageDownloadToken, needsSync: Bool) {
        self.key = key
        self.reference = reference
        self.token = token
        self.needsSync = needsSync
        self.startedAt = Date()
    }
}

enum EngineRunner {
    /// 1536 МБ, а не 2048: на устройстве 16 Pro при 2048 МБ + контейнере с /dev/shm 1 ГБ
    /// приложение убил jetsam (лимит на процесс ≈ 3,3 ГБ, включая TCI-буферы QEMU).
    /// Производительность Doom упирается в интерпретатор TCI, а не в RAM.
    static let memoryMB = SteadConfig.VM.memoryMB
    static let cpuCount = SteadConfig.VM.cpus
    static let coldTimeout: TimeInterval = SteadConfig.VM.coldTimeout
    static let restoreTimeout: TimeInterval = SteadConfig.VM.restoreTimeout

    /// Шум UIKit в qemu.log: не предупреждение и не строка журнала.
    nonisolated static func qemuLogLineIsNoise(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("_uinavigationparallaxtransition")
            || lower.contains("interruptibleanimatorfortransition")
            || lower.contains("kcfrunloopcommonmodes")
            || lower.contains("_cfrunlooperror_runcalledwithinvalidmode")
    }

    /// QEMUKit пишет в qemu.log и штатные вехи запуска/остановки движка, и
    /// ошибки. Вехи не должны выглядеть предупреждениями в журнале сеанса.
    nonisolated static func qemuLogLineIsWarning(_ line: String) -> Bool {
        if qemuLogLineIsNoise(line) { return false }
        let lower = line.lowercased()
        if lower.contains("движок qemu инициализирован") || lower.contains("главный цикл qemu завершён") {
            return false
        }
        return true
    }

    static func run(
        paths: SteadPaths,
        assets: GuestAssets,
        store: GoldenSnapshotStore,
        templates: GuestTemplates,
        layout: ImageLayout,
        handle: EngineHandle,
        log: EngineLog,
        clock: ActiveTimeClock,
        monitorSocketPath: String?,
        plan: ResourcePlan,
        report: @escaping @Sendable (EngineStatus) async -> Void
    ) async -> EngineRunResult {
        var status = EngineStatus(phase: .preparing, detail: "проверяю файлы гостя")
        await report(status)

        func failed(_ reason: String) async -> EngineRunResult {
            status.fail(reason)
            log.error("engine", "ошибка: \(reason)")
            await report(status)
            return EngineRunResult(status: status, readySeconds: nil)
        }

        do {
            try paths.ensureDirectories()
        } catch {
            return await failed("каталоги: \(error)")
        }

        do {
            try assets.prepare(templates: templates)
        } catch {
            return await failed("Ядро не ответило")
        }

        let identity = assets.guestIdentity(templates: templates)

        // Второй `qemu_init` в том же процессе QEMU не переживает (на iOS
        // образ библиотеки из памяти не выгружается), поэтому не запускаем
        // новый движок поверх живого/завершившегося в этом процессе.
        if let previous = handle.current {
            let alive = QEMU.isAlive(previous)
            handle.set(nil)
            handle.stopConsole()
            if alive {
                return await failed("Ядро ещё работает — выключите и включите его снова")
            }
            _ = QEMU.stop(previous)
            return await failed("Ядро неожиданно остановилось — перезапустите Stead")
        }

        // Все изменения образов — только силами iPhone прямо в images.img,
        // пока ВМ выключена. Гость не запускается ради подготовки. На первом
        // запуске (без golden) images.img не трогаем: его цель — только снять
        // ранний golden, а образы готовятся при включении ВМ.
        let golden = store.isUsable(guestIdentity: identity, memoryMB: plan.memoryMB, cpus: plan.cpus)
        if golden {
            status.phase = .preparing
            status.detail = "готовлю образы на диске устройства"
            await report(status)
            log.info("образы", "готовлю образы на диске (ядро не запускаю)")
            let pendingCleanup = (try? LocalStore(root: paths.storeDir).pendingDeletes()) ?? PendingDeletes()
            let pendingRemovals = pendingCleanup.imageReferences
            do {
                _ = try ContainerdStore.sync(
                    imagesDisk: paths.imagesDisk,
                    layout: layout,
                    removing: pendingRemovals,
                    removingContainers: pendingCleanup.containerIDs,
                    cleanupOrphans: !pendingRemovals.isEmpty || !pendingCleanup.containerIDs.isEmpty,
                    log: { message in log.info("образы", message) }
                )
            } catch {
                return await failed("подготовка образов на images.img: \(error)")
            }

            status.phase = .restoring
            status.detail = "восстанавливаю снимок"
            await report(status)
            log.info("golden", "восстанавливаю снимок ядра")
        } else {
            // Первый запуск: только холодная загрузка до раннего шлагбаума и
            // съёмка golden. Рабочие диски не монтируются, образы на images.img
            // не трогаем, containerd и контейнеры не запускаются — гость не
            // получает `go`. Подготовка образов и Docker будут при включении ВМ.
            log.info("golden", "снимка нет — первый запуск: готовлю быстрый запуск, ядро не запускаю")
        }
        if golden {
            QEMU.restore(fromStateFile: paths.goldenVMState.path)
        } else {
            QEMU.clearRestore()
        }

        // Рабочий qcow2-диск состояния: для восстановления в том же процессе
        // это копия golden (clonefile на APFS), для холодной загрузки — пустой
        // qcow2, куда QMP snapshot-save положит ранний снимок.
        do {
            try StateDisk.prepare(
                work: paths.stateWork,
                golden: golden ? paths.goldenState : nil
            )
        } catch {
            return await failed("\(error)")
        }

        QEMU.setLibraryDirectory(Bundle.main.bundlePath)
        guard QEMU.isAvailable else {
            return await failed("Ядро недоступно на этом устройстве")
        }

        if !golden && store.filesPresent {
            log.info("golden", "снимок устарел — готовлю новый")
        }

        // Консоль гостя читаем всё время, пока живёт ВМ: логи изнутри гостя
        // не обрываются после готовности Docker.
        try? FileManager.default.removeItem(at: paths.consoleLog)
        let console = ConsoleTailer(
            url: paths.consoleLog,
            onLine: { line in
                let low = line.lowercased()
                // Обычные строки ядра (загрузка, драйверы, таймеры) в журнал не
                // пишем — они остаются в console.log; в сессии только сбои.
                if low.contains("panic") || low.contains("error") || low.contains("fail") {
                    log.warn("guest", "сбой в ядре: \(String(line.prefix(220)))")
                }
            },
            onError: { reason in log.warn("guest", "журнал ядра: \(reason)") }
        )
        console.start()
        handle.setConsole(console)

        let qemuLog = ConsoleTailer(
            url: paths.qemuLog,
            pollInterval: 0.25,
            onLine: { line in
                // В журнал попадают только предупреждения QEMU; штатные вехи
                // запуска и шум UIKit остаются в qemu.log.
                if EngineRunner.qemuLogLineIsWarning(line) {
                    log.warn("qemu", "ядро: \(String(line.prefix(240)))")
                }
            },
            onError: { reason in log.warn("qemu", "журнал ядра: \(reason)") }
        )
        qemuLog.start()
        handle.setQEMULog(qemuLog)

        let startedAt = Date()
        if monitorSocketPath != nil {
        } else {
            log.warn("engine", "управление ядром: локальный сокет не создан, работаю через TCP")
        }
        guard let instance = QEMU.start(
            QEMU.Configuration(
                kernel: paths.kernel.path,
                initramfs: paths.initramfs.path,
                disk: paths.guestDisk.path,
                dataDisk: paths.dataDisk.path,
                imagesDisk: paths.imagesDisk.path,
                stateDisk: paths.stateWork.path,
                stateNode: SteadConfig.VM.stateNode,
                consolePath: paths.consoleLog.path,
                memoryMB: plan.memoryMB,
                cpus: plan.cpus,
                servicePort: Int(EngineStatus.defaultDockerPort),
                controlPort: Int(SteadConfig.Ports.hostControl),
                monitorPort: Int(SteadConfig.Ports.hostMonitor),
                guestServicePort: Int(SteadConfig.Ports.guestDocker),
                guestControlPort: Int(SteadConfig.Ports.guestControl),
                tbSizeMB: SteadConfig.VM.tbSizeMB,
                monitorSocketPath: monitorSocketPath
            )
        ) else {
            handle.setConsole(nil)
            if QEMU.lastErrorCode == "port-busy" {
                log.warn("engine", "ядро не запустилось: \(QEMU.lastError)")
                return await failed(QEMU.lastError)
            }
            log.debug("engine", "ядро не запустилось: \(QEMU.lastError)")
            return await failed("Ядро не запустилось. Подробности в журнале.")
        }
        handle.set(instance)
        log.info("engine", golden ? "ядро запущено из снимка" : "ядро запущено с нуля")

        status.phase = golden ? .restoring : .booting
        status.detail = golden
            ? "продолжаю с сохранённого состояния"
            : "первичная настройка: готовлю систему к быстрому запуску"
        await report(status)

        if golden {
            if let restoreError = await finishRestore(instance: instance, clock: clock) {
                return await failed(restoreError)
            }
        }

        // Ранний шлагбаум гостя: сервис `stead-control` до монтирования
        // рабочих дисков и запуска Docker. На холодной загрузке здесь снимаем
        // золотой снапшот (только память QEMU, диски в него не входят).
        status.detail = golden
            ? "запускаю систему"
            : "первичная настройка: готовлю системный снимок"
        await report(status)
        switch await waitForEarlyHandoff(
            instance: instance,
            timeout: coldTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        if !golden {
            status.phase = .savingGolden
            status.detail = "сохраняю системный снимок"
            await report(status)
            let base = EngineStatus(
                phase: .savingGolden,
                detail: "",
                dockerPort: status.dockerPort
            )
            if let error = await captureEarlyGolden(
                instance: instance,
                paths: paths,
                store: store,
                identity: identity,
                log: log,
                plan: plan,
                progress: { stage in
                    var next = base
                    next.detail = "сохраняю системный снимок: \(stage)"
                    await report(next)
                }
            ) {
                return await failed(error)
            }
        }

        if !golden {
            // Первый запуск: golden уже снят на раннем шлагбауме. Гостю НЕ
            // шлём `go` — рабочие диски не монтируются, containerd, Docker и
            // контейнеры не запускаются. Просто замораживаем ВМ на паузе до
            // нажатия «Включить ВМ» (там будет и подготовка образов).
            let elapsed = clock.activeElapsed(since: startedAt)
            let seconds = String(format: "%.1f", elapsed)
            log.info("engine", "первый запуск готов за \(seconds) с; ядро выключено до нажатия «Включить ядро»")
            if let error = await freezeEarlyGuest(instance: instance, log: log) {
                return await failed(error)
            }
            status.phase = .idle
            status.source = nil
            status.detail = "системный снимок готов"
            await report(status)
            log.info("engine", "снимок готов, ядро выключено")
            return EngineRunResult(status: status, readySeconds: elapsed)
        }

        log.info("engine", "продолжаю запуск: диски и ядро")
        if let goError = await sendGo(instance: instance, log: log, clock: clock) {
            return await failed(goError)
        }

        status.phase = .waitingDocker
        status.detail = "жду ответа ядра"
        await report(status)

        switch await waitForDocker(
            instance: instance,
            port: EngineStatus.defaultDockerPort,
            timeout: restoreTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        let elapsed = clock.activeElapsed(since: startedAt)
        let seconds = String(format: "%.1f", elapsed)

        status.markReady(.golden)
        status.detail = "готово за \(seconds) с"
        log.info("engine", "ядро готово за \(seconds) с (из снимка)")
        await report(status)
        return EngineRunResult(status: status, readySeconds: elapsed)
    }

    /// Дождаться раннего шлагбаума гостя (`stead-control` на TCP 2376).
    private static func waitForEarlyHandoff(
        instance: OpaquePointer,
        timeout: TimeInterval,
        log: EngineLog,
        console: URL,
        clock: ActiveTimeClock
    ) async -> WaitOutcome {
        let started = Date()
        var nextReport: TimeInterval = 5
        while clock.activeElapsed(since: started) < timeout {
            if !QEMU.isAlive(instance) {
                let tail = consoleTail(console)
                if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
                return .failed("система завершилась, не дождавшись готовности")
            }
            if GuestControl.send(command: "ping", timeout: 2) == "ready" {
                return .ready
            }
            let elapsed = clock.activeElapsed(since: started)
            if elapsed >= nextReport {
                log.debug("engine", "жду систему: \(Int(elapsed)) с")
                nextReport += 5
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        let tail = consoleTail(console)
        if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
        return .failed("система не запустилась за \(Int(timeout)) с")
    }

    /// Отправить `go` раннему шлагбауму с повторами.
    private static func sendGo(instance: OpaquePointer, log: EngineLog, clock: ActiveTimeClock) async -> String? {
        let started = Date()
        while clock.activeElapsed(since: started) < 45 {
            if !QEMU.isAlive(instance) { return "Ядро остановилось при запуске" }
            if GuestControl.send(command: "go", timeout: 5) == "ok" {
                log.info("engine", "гость продолжает запуск")
                return nil
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return "ядро не подтвердило запуск"
    }

    /// Снять ранний золотой снапшот: только состояние QEMU (память/CPU), без
    /// рабочих дисков. До монтирования data.img и images.img гость ещё не
    /// трогал их, поэтому снапшот не зависит от их содержимого.
    static func captureEarlyGolden(
        instance: OpaquePointer,
        paths: SteadPaths,
        store: GoldenSnapshotStore,
        identity: String,
        log: EngineLog,
        plan: ResourcePlan,
        progress: @escaping @Sendable (String) async -> Void
    ) async -> String? {
        let totalStart = Date()
        let manager = FileManager.default
        let staging = paths.snapshotsDir.appendingPathComponent("golden.tmp", isDirectory: true)
        try? manager.removeItem(at: staging)
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            return "каталог снапшота: \(error)"
        }
        let vmstate = staging.appendingPathComponent("vmstate.bin")

        await progress("ставлю систему на паузу")
        guard QEMU.pause(instance) == 0 else {
            try? manager.removeItem(at: staging)
            return "не удалось поставить ядро на паузу"
        }

        // Копию того же раннего состояния пишем во внутренний снимок qcow2
        // ДО `migrate` в файл: после завершения migrate блок-слой QEMU уже не
        // принимает snapshot-save. Рабочие raw-диски в снимок не входят.
        await progress("сохраняю снимок")
        let snapshotStart = Date()
        if QEMU.snapshotSave(instance, tag: "golden") != 0 {
            log.debug("engine", "снимок не создан: \(QEMU.lastError)")
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "не удалось сохранить снимок"
        }
        let stateFile = staging.appendingPathComponent("state.qcow2")
        do {
            try StateDisk.copy(from: paths.stateWork, to: stateFile)
        } catch {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "\(error)"
        }
        guard StateDisk.hasValidHeader(stateFile) else {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "снимок повреждён"
        }
        log.debug(
            "golden",
            "сохраняю снимок: \(elapsed(since: snapshotStart)) с, \(megabytes(stateFile)) МБ"
        )

        await progress("сохраняю состояние")
        if QEMU.saveState(instance, to: vmstate.path) != 0 {
            let reason = QEMU.lastError
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "состояние: \(reason)"
        }

        let vmstateBytes = GuestAssets.fileSize(vmstate)
        guard vmstateBytes > 0, GoldenSnapshotStore.stateFileHasMagic(vmstate) else {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "файл состояния повреждён"
        }
        let meta = GoldenMeta(
            createdAt: Date(),
            guestIdentity: identity,
            vmstateBytes: vmstateBytes,
            memoryMB: plan.memoryMB,
            cpus: plan.cpus
        )
        do {
            try store.writeMeta(meta, to: staging)
            let previous = paths.snapshotsDir.appendingPathComponent("golden.prev", isDirectory: true)
            try? manager.removeItem(at: previous)
            if manager.fileExists(atPath: paths.goldenDir.path) {
                try manager.moveItem(at: paths.goldenDir, to: previous)
            }
            do {
                try manager.moveItem(at: staging, to: paths.goldenDir)
                try? manager.removeItem(at: previous)
            } catch {
                try? manager.removeItem(at: paths.goldenDir)
                if manager.fileExists(atPath: previous.path) {
                    try? manager.moveItem(at: previous, to: paths.goldenDir)
                }
                throw error
            }
        } catch {
            _ = QEMU.resume(instance)
            try? manager.removeItem(at: staging)
            return "запись снапшота: \(error)"
        }

        await progress("снимаю паузу")
        guard QEMU.resume(instance) == 0 else {
            return "не удалось возобновить запуск"
        }
        log.info("golden", "снимок готов за \(elapsed(since: totalStart)) с")
        return nil
    }

    /// Заморозить ВМ на раннем шлагбауме после съёмки golden на первом запуске.
    /// Гость не получал `go`: рабочие диски не смонтированы, containerd и
    /// контейнеры не запущены, поэтому `quiesce` не нужен — достаточно паузы
    /// QEMU и сброса кэша корневого диска.
    static func freezeEarlyGuest(instance: OpaquePointer, log: EngineLog) async -> String? {
        let started = Date()
        guard QEMU.pause(instance) == 0 else {
            return "не удалось поставить ядро на паузу"
        }
        _ = QEMU.flushDisk(instance, id: "root")
        log.info("engine", "ядро выключено за \(elapsed(since: started)) с — готов быстрый запуск")
        return nil
    }

    /// Пересоздать ранний golden в уже работающем QEMU, не поднимая второй
    /// `qemu_init` (он в одном процессе на iOS падает на статике QEMU:
    /// `qemu_clock_init`, `drive_config_groups`). Гость штатно останавливается,
    /// старый внутренний снимок удаляется, машина перезагружается
    /// `system_reset` до раннего шлагбаума, снимается новый golden и ВМ
    /// замораживается на паузе.
    static func recreateGolden(
        instance: OpaquePointer,
        paths: SteadPaths,
        store: GoldenSnapshotStore,
        identity: String,
        log: EngineLog,
        plan: ResourcePlan,
        guestWasRunning: Bool,
        dataDiskTargetBytes: UInt64? = nil,
        clock: ActiveTimeClock,
        report: @escaping @Sendable (EngineStatus) async -> Void
    ) async -> EngineRunResult {
        var status = EngineStatus(phase: .preparing, detail: "пересоздаю снимок")
        await report(status)

        func failed(_ reason: String) async -> EngineRunResult {
            status.fail(reason)
            log.error("engine", "ошибка: \(reason)")
            await report(status)
            return EngineRunResult(status: status, readySeconds: nil)
        }

        guard QEMU.isAlive(instance) else {
            return await failed("Ядро неожиданно остановилось — перезапустите Stead")
        }
        if guestWasRunning {
            log.info("golden", "пересоздаю снимок: останавливаю ядро")
            if let error = await suspendGuest(instance: instance, log: log) {
                return await failed(error)
            }
        } else {
            guard QEMU.pause(instance) == 0 else {
                return await failed("не удалось поставить ядро на паузу перед пересозданием")
            }
            _ = QEMU.flushDisk(instance, id: "root")
            _ = QEMU.flushDataDisk(instance)
            _ = QEMU.flushImagesDisk(instance)
        }

        if let targetBytes = dataDiskTargetBytes {
            do {
                let newBytes = try StateDisk.resize(paths.dataDisk, toBytes: targetBytes)
                log.info(
                    "диск",
                    "data.img расширен: \(newBytes / (1024 * 1024)) МБ"
                )
                if QEMU.blockResize(instance, device: "data", bytes: Int64(newBytes)) != 0 {
                    return await failed("Ядро не приняло новый размер диска данных")
                }
            } catch {
                return await failed("расширение data.img: \(error)")
            }
        }

        if QEMU.snapshotDelete(instance, tag: "golden") != 0 {
            return await failed("не удалось удалить старый снимок")
        }
        if QEMU.reset(instance) != 0 {
            return await failed("не удалось сбросить ядро")
        }
        // После system_reset из паузы машина стоит в prelaunch — запускаем
        // гостя. Если он уже пошёл сам, ошибка cont не отменяет пересоздание.
        if QEMU.resume(instance) != 0 {
        }

        status.phase = .booting
        status.detail = "загружаю гостя для нового снимка"
        await report(status)
        switch await waitForEarlyHandoff(
            instance: instance,
            timeout: coldTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        status.phase = .savingGolden
        status.detail = "готовлю новый снимок"
        await report(status)
        let base = EngineStatus(
            phase: .savingGolden,
            detail: "",
            dockerPort: status.dockerPort
        )
        if let error = await captureEarlyGolden(
            instance: instance,
            paths: paths,
            store: store,
            identity: identity,
            log: log,
            plan: plan,
            progress: { stage in
                var next = base
                next.detail = "готовлю новый снимок: \(stage)"
                await report(next)
            }
        ) {
            return await failed(error)
        }
        if let freezeError = await freezeEarlyGuest(instance: instance, log: log) {
            return await failed(freezeError)
        }

        var idle = EngineStatus()
        idle.phase = .idle
        idle.source = nil
        idle.detail = "снимок пересоздан — нажмите «Включить ядро»"
        await report(idle)
        log.info("golden", "снимок пересоздан, ядро выключено")
        return EngineRunResult(status: idle, readySeconds: nil)
    }

    /// Штатно выключить гостя: остановить контейнеры, синхронизировать диски,
    /// поставить машину на паузу и сбросить кэши. Процесс QEMU не
    /// завершается: второй `qemu_init` в том же процессе на iOS невозможен,
    /// поэтому включение поднимает ранний golden в уже работающем движке через
    /// `snapshot-load` (`resumeSuspended`), а не создаёт новый QEMU.
    static func suspendGuest(instance: OpaquePointer, log: EngineLog) async -> String? {
        let started = Date()
        _ = GuestControl.send(command: "quiesce", timeout: 120)
        log.info("engine", "останавливаю ядро")
        guard QEMU.pause(instance) == 0 else {
            return "не удалось поставить ядро на паузу"
        }
        _ = QEMU.flushDisk(instance, id: "root")
        _ = QEMU.flushDataDisk(instance)
        _ = QEMU.flushImagesDisk(instance)
        log.info("engine", "ядро остановлено за \(elapsed(since: started)) с")
        return nil
    }

    /// Включить ВМ в текущем процессе: подготовить образы на устройстве (гость
    /// стоит на паузе), вернуть состояние ВМ к раннему golden через
    /// `snapshot-load` в qcow2-диске состояния и снова довести Docker до
    /// готовности. Рабочие raw-диски при этом не откатываются.
    static func resumeSuspended(
        instance: OpaquePointer,
        paths: SteadPaths,
        layout: ImageLayout,
        log: EngineLog,
        clock: ActiveTimeClock,
        report: @escaping @Sendable (EngineStatus) async -> Void
    ) async -> EngineRunResult {
        let startedAt = Date()
        var status = EngineStatus(phase: .preparing, detail: "готовлю образы на диске устройства")
        await report(status)

        func failed(_ reason: String) async -> EngineRunResult {
            status.fail(reason)
            log.error("engine", "ошибка: \(reason)")
            await report(status)
            return EngineRunResult(status: status, readySeconds: nil)
        }

        guard QEMU.isAlive(instance) else {
            return await failed("Ядро неожиданно остановилось — перезапустите Stead")
        }
        // Сначала гарантированно останавливаем гостя (если он ещё работал
        // после неудачного включения), и только потом правим images.img:
        // гость не должен исполняться во время подготовки образов.
        guard QEMU.pause(instance) == 0 else {
            return await failed("не удалось поставить ядро на паузу перед восстановлением")
        }

        log.info("образы", "готовлю образы на диске (ядро не запускаю)")
        let pendingCleanup = (try? LocalStore(root: paths.storeDir).pendingDeletes()) ?? PendingDeletes()
        let pendingRemovals = pendingCleanup.imageReferences
        do {
            _ = try ContainerdStore.sync(
                imagesDisk: paths.imagesDisk,
                layout: layout,
                removing: pendingRemovals,
                removingContainers: pendingCleanup.containerIDs,
                cleanupOrphans: !pendingRemovals.isEmpty || !pendingCleanup.containerIDs.isEmpty,
                log: { message in log.info("образы", message) }
            )
        } catch {
            return await failed("подготовка образов на images.img: \(error)")
        }

        log.info("golden", "восстанавливаю снимок ядра")
        status.phase = .restoring
        status.detail = "восстанавливаю снимок"
        await report(status)

        if QEMU.snapshotLoad(instance, tag: "golden") != 0 {
            return await failed("не удалось восстановить снимок")
        }

        if let restoreError = await finishRestore(instance: instance, clock: clock) {
            return await failed(restoreError)
        }

        status.detail = "жду раннюю точку загрузки"
        await report(status)
        switch await waitForEarlyHandoff(
            instance: instance,
            timeout: restoreTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        log.info("engine", "продолжаю запуск: диски и ядро")
        if let goError = await sendGo(instance: instance, log: log, clock: clock) {
            return await failed(goError)
        }

        status.phase = .waitingDocker
        status.detail = "жду ответа ядра"
        await report(status)

        switch await waitForDocker(
            instance: instance,
            port: EngineStatus.defaultDockerPort,
            timeout: restoreTimeout,
            log: log,
            console: paths.consoleLog,
            clock: clock
        ) {
        case .failed(let reason):
            return await failed(reason)
        case .ready:
            break
        }

        let elapsed = clock.activeElapsed(since: startedAt)
        let seconds = String(format: "%.1f", elapsed)
        status.markReady(.golden)
        status.detail = "готово за \(seconds) с"
        log.info("engine", "ядро готово за \(seconds) с (из снимка)")
        await report(status)
        return EngineRunResult(status: status, readySeconds: elapsed)
    }

    /// Дождаться окончания загрузки состояния и снять паузу, если гость стоял.
    private static func finishRestore(instance: OpaquePointer, clock: ActiveTimeClock) async -> String? {
        let started = Date()
        var resumeAttempted = false
        while clock.activeElapsed(since: started) < 60 {
            if !QEMU.isAlive(instance) {
                return "движок завершился при восстановлении"
            }
            let state = guestStatus(instance)
            switch RestoreResume.next(state: state, resumeAttempted: resumeAttempted) {
            case .pending:
                break
            case .resume:
                if QEMU.resume(instance) != 0 {
                    return "не удалось возобновить запуск"
                }
                resumeAttempted = true
                // Сразу перечитываем состояние, а не проверяем старое «paused».
                continue
            case .done:
                return nil
            case .failed(let reason):
                return reason
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return "восстановление не завершилось за 60 с"
    }

    static func guestStatus(_ instance: OpaquePointer) -> String {
        QEMU.guestStatus(instance) ?? ""
    }

    enum WaitOutcome {
        case ready
        case failed(String)
    }

    static func waitForDocker(
        instance: OpaquePointer,
        port: UInt16,
        timeout: TimeInterval,
        log: EngineLog,
        console: URL,
        clock: ActiveTimeClock
    ) async -> WaitOutcome {
        let started = Date()
        var nextReport: TimeInterval = 5
        while clock.activeElapsed(since: started) < timeout {
            if !QEMU.isAlive(instance) {
                let tail = consoleTail(console)
                if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
                return .failed("Ядро остановилось, не дождавшись готовности")
            }
            if DockerProbe.ping(port: port, timeout: 1.0) {
                return .ready
            }
            let elapsed = clock.activeElapsed(since: started)
            if elapsed >= nextReport {
                log.debug("engine", "жду ядро: \(Int(elapsed)) с")
                nextReport += 5
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let tail = consoleTail(console)
        if !tail.isEmpty { log.error("console", "хвост консоли: \(tail)") }
        return .failed("Ядро не ответило за \(Int(timeout)) с")
    }

    private static func elapsed(since start: Date) -> String {
        String(format: "%.1f", Date().timeIntervalSince(start))
    }

    private static func megabytes(_ url: URL) -> String {
        let bytes = Double(GuestAssets.fileSize(url))
        return String(format: "%.1f", bytes / Double(1 << 20))
    }

    static func consoleTail(_ url: URL, maxLines: Int = 10) -> String {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return "" }
        let text = String(decoding: data.suffix(4096), as: UTF8.self)
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        return lines.suffix(maxLines).map(String.init).joined(separator: " | ")
    }
}

struct ContainerStartError: Error, CustomStringConvertible, Sendable {
    var description: String

    init(description: String) {
        self.description = description
    }
}

private struct ReadinessProbeTarget: Sendable {
    let id: String
    let port: Int
}

@MainActor
final class EngineController: ObservableObject {
    @Published var status = EngineStatus() {
        didSet {
            guard status.phase != oldValue.phase || status.isReady != oldValue.isReady else { return }
            if volumesKnown || volumesError != nil {
                refreshVolumes()
            }
        }
    }
    @Published var logText = ""
    @Published var sessions: [SessionSummary] = []
    @Published var viewedSession: URL?
    @Published var viewedText = ""
    @Published var copied = false
    @Published var busy = false
    @Published var readySeconds: Double?
    /// Отметка «был на первой версии»: по ней s-appicon показывает подарочную
    /// иконку SteadFirst. Ставится один раз при первом запуске в окне v1 и
    /// хранится локально и в iCloud key-value (ключ FirstVersionBadge.iCloudKey).
    @Published var hasFirstVersion = false
    private var firstVersionObserver: NSObjectProtocol?

    /// Живой ответ `docker image list` (Docker API `/images/json`).
    @Published var dockerImages: [DockerImage] = []
    @Published var dockerImagesKnown = false
    @Published var dockerContainers: [DockerContainer] = []
    @Published var dockerContainersKnown = false
    /// Образы, скачанные на устройстве в OCI-хранилище (доступны без Docker).
    @Published var localImages: [StoredImage] = []
    /// Контейнеры, созданные в приложении (доступны без Docker).
    @Published var localContainers: [LocalContainer] = []
    /// Идёт импорт/создание отложенных контейнеров в Docker.
    @Published var dockerSyncing = false
    /// Операция с Docker API: скачивание образа, создание/удаление контейнера.
    @Published var operationBusy = false
    /// Контейнеры, которые сейчас запускаются: у каждого свой оранжевый
    /// индикатор, запуск одного не блокирует запуск другого.
    @Published var startingContainerIDs: Set<String> = []
    /// Контейнер уже стартовал в Docker, но живой список ещё не успел
    /// показать `running`: держим для строки признак запуска (rowID → dockerID),
    /// чтобы карточка не мигала серым и треугольником «Запустить» между
    /// снятием `startingContainerIDs` и ответом Docker.
    @Published private var startHoldDockerIDs: [String: String] = [:]
    /// Идёт выключение ядра по кнопке (или последнего контейнера): фаза ещё
    /// `.ready`, но интерфейс должен показывать «Останавливаю ядро…».
    @Published private(set) var engineStopping = false
    @Published var operationStage = ""
    /// Этап операции для показа пользователю. `operationStage` — русский ключ
    /// состояния (по нему проверяют `hasPrefix("скачиваю ")` и сравнивают
    /// стадии), поэтому перевод шаблона (`"скачиваю %@"` и т.п.) — здесь.
    var operationStageText: String {
        Self.localizedTemplateText(operationStage, templates: Self.operationStageTemplates)
    }
    /// Деталь статуса ядра для показа: `status.detail` остаётся русским ключом
    /// состояния (BootScreens различает по нему стадии загрузки), а шаблон с
    /// секундами/этапом переводится здесь.
    var statusDetailText: String {
        Self.localizedTemplateText(status.detail, templates: Self.statusDetailTemplates)
    }
    /// Все шаблоны этапов операции (`operationStage`), которые бывают на экране.
    private static let operationStageTemplates: [String] = [
        "скачиваю %@",
        "распаковываю %@",
        "готовлю образ %@ в ядре",
        "готовлю образы на диске устройства",
        "готовлю образ на устройстве",
        "останавливаю группу %@",
        "останавливаю приложение %@",
        "удаляю образ %@",
        "удаляю приложение %@ с дисков устройства",
        "удаляю приложение %@",
        "очищаю данные приложения %@",
        "пересоздаю приложение %@",
        "переименовываю приложение в %@",
        "переименовываю приложение на диске устройства",
        "убираю образ с диска устройства",
        "убираю приложения с дисков устройства",
        "готовлю приложения в ядре",
        "отменяю скачивание",
        "выключаю ядро",
    ]
    /// Все шаблоны детали статуса ядра (`status.detail`).
    private static let statusDetailTemplates: [String] = [
        "готовлю новый снимок: %@",
        "сохраняю системный снимок: %@",
        "готово за %@ с",
        "Ядро не ответило за %d с",
        "система не запустилась за %d с",
        "жду ответа на порту %@",
        "порт %@ отвечает",
        "проверяю файлы гостя",
        "готовлю образы на диске устройства",
        "восстанавливаю снимок",
        "сохраняю системный снимок",
        "системный снимок готов",
        "жду ответа ядра",
        "пересоздаю снимок",
        "загружаю гостя для нового снимка",
        "готовлю новый снимок",
        "снимок пересоздан — нажмите «Включить ядро»",
        "жду раннюю точку загрузки",
        "система завершилась, не дождавшись готовности",
        "Ядро остановилось, не дождавшись готовности",
        "проверяю доступность…",
        "приложение остановлено",
    ]

    /// Перевод строки-ключа по известным шаблонам: `%@` — подставляется
    /// строкой, `%d` — числом; нет совпадения — переводим строку целиком.
    private static func localizedTemplateText(_ raw: String, templates: [String]) -> String {
        guard !raw.isEmpty else { return "" }
        for template in templates {
            let placeholder = template.range(of: "%@") ?? template.range(of: "%d")
            guard let placeholder else {
                if raw == template { return loc(template) }
                continue
            }
            let prefix = String(template[..<placeholder.lowerBound])
            let suffix = String(template[placeholder.upperBound...])
            guard raw.hasPrefix(prefix), raw.hasSuffix(suffix),
                  raw.count >= prefix.count + suffix.count else { continue }
            let value = String(raw.dropFirst(prefix.count).dropLast(suffix.count))
            if template.contains("%d") {
                guard let number = Int(value) else { continue }
                return loc(template, number)
            }
            return loc(template, value)
        }
        return loc(raw)
    }
    @Published var operationError: String?
    /// Образы, которые прямо сейчас скачиваются/готовятся (строки, как их
    /// запросили). Пока образ качается, запускать контейнер с ним нельзя.
    @Published private(set) var downloadingImageReferences: Set<String> = []
    /// Ссылка образа и канонический хост реестра текущего скачивания для UI
    /// (включая Docker-путь, где реестр становится известен после поиска).
    @Published private(set) var imageDownloadReference: String?
    @Published private(set) var imageDownloadRegistryHost: String?
    /// Скачивание образа (OCI на устройстве и pull в гостевом Docker) не
    /// занимает operationBusy: пока качается образ, другие контейнеры можно
    /// запускать, останавливать и настраивать. Единственный эксклюзивный шаг —
    /// раскладка образа на images.img при выключенной ВМ, её забирает сама
    /// операция скачивания.
    /// IPv4 устройства в локальной сети для ссылок приложений (диагностика;
    /// обновляется `refreshDeviceLanAddress()`).
    @Published private(set) var deviceLanAddress: String?
    /// Сохранённые входы в реестры (без токенов, только маска) для экрана
    /// «Реестры»: в порядке приоритета (`registryOrder`).
    @Published var registryAccounts: [RegistryAccount] = []
    /// Порядок реестров для поиска образов: канонические хосты, верхний —
    /// приоритетный. Docker Hub всегда в списке; реестры можно менять местами.
    @Published var registryOrder: [String] = []
    @Published var pullProgress: DockerPullProgress?
    /// Адрес, который нужно открыть в SafariSheet после создания приложения
    /// (переключатель «Открыть в браузере после запуска»). Лист показывает
    /// корневой ContentView, поэтому форма может закрыться до открытия.
    @Published var browserRequest: BrowserTarget?
    @Published var containerLogsVisible = false
    @Published var containerLogsTitle = ""
    @Published var containerLogsText = ""
    @Published var containerLogsLoading = false
    @Published var containerLogsError: String?
    /// Сеансы журнала контейнера (старые запуски доступны в селекторе).
    @Published var containerLogSessions: [DockerLogSession] = []
    /// Выбранный сеанс (`nil` — последний/текущий).
    @Published var containerLogsSelectedSession: Int? = nil
    /// Тома на `data.img` (`GET /volumes`): размер, число ссылок, метки.
    @Published var volumes: [DockerVolume] = []
    @Published var volumesKnown = false
    @Published var volumesLoading = false
    private var volumesInFlight = false
    private var volumesLoadStarted = false
    private var volumesReloadPending = false
    private var lastVolumeListError: String?
    @Published var volumesError: String?
    /// Готовность запущенных контейнеров (порт/healthcheck), ключ — `ContainerRow.id`.
    @Published private(set) var containerReadinessByRowID: [String: ContainerReadiness] = [:]
    /// Группы контейнеров (сети Docker): одна сеть на группу, изоляция между
    /// группами, резолв имён внутри группы.
    @Published var containerGroups: [LocalGroup] = []
    @Published var groupsKnown = false
    @Published var groupsError: String?
    /// Момент последнего локального изменения групп: loadGroups не схлопывает
    /// группы, пока UI завершает последовательное добавление участников drop-цикла.
    private var lastGroupLocalMutationAt = Date.distantPast
    /// Терминал контейнера (exec): вывод, ввод, размер TTY.
    @Published var terminalActive = false
    @Published var terminalRunning = false
    @Published var terminalContainerName = ""
    @Published var terminalOutput = ""
    /// Очередная порция вывода (батч ~16 мс) для терминального эмулятора:
    /// SwiftUI не перерисовывает экран на каждый байт PTY.
    @Published private(set) var terminalChunk = ""
    @Published private(set) var terminalChunkSeq: UInt64 = 0
    /// Увеличивается при новом запуске/очистке терминала — эмулятор сбрасывается.
    @Published private(set) var terminalResetSeq: UInt64 = 0
    @Published var terminalError: String?
    @Published var terminalExitCode: Int?
    private var terminalSession: DockerExecTerminal?
    private var terminalOutputTask: Task<Void, Never>?
    private var terminalPendingBytes = Data()
    private var terminalFlushTask: Task<Void, Never>?
    private var terminalInputBuffer = Data()
    private var terminalInputTask: Task<Void, Never>?
    /// Сборка образа по Dockerfile в гостевом Docker.
    @Published var imageBuildActive = false
    @Published var imageBuildLog = ""
    @Published var imageBuildError: String?
    @Published var imageBuildResultID: String?
    /// Инспекция/теги/очистка/сохранение/загрузка образов.
    @Published var imageInspectDetails: [String: DockerImageInspect] = [:]
    @Published var imageInspectError: String?
    @Published var imageActionError: String?
    @Published var imageSaveProgress: Int64 = 0
    @Published var lastPrunedBytes: Int64 = 0
    @Published var lastPrunedImages: [String] = []
    /// Сводка движка и использование диска.
    @Published var systemInfo: DockerSystemInfo?
    @Published var systemInfoLoading = false
    @Published var systemInfoError: String?
    @Published var diskUsage: DockerDiskUsage?
    @Published var diskUsageLoading = false
    @Published var diskUsageError: String?
    /// Процессы контейнера (`top`) и результат ожидания остановки.
    @Published var containerProcesses: DockerContainerTop?
    @Published var containerProcessesError: String?
    @Published var lastContainerWaitCode: Int?
    @Published var lastCommittedImageID: String?
    /// Автоматически выбранные ресурсы ВМ (память, vCPU, swap в госте).
    @Published var plannedMemoryMB: Int = SteadConfig.VM.memoryMB
    @Published var plannedCPUs: Int = SteadConfig.VM.cpus
    @Published var swapMB: Int = SteadConfig.Guest.swapMB
    /// Диагностика: готовый zip-архив для сохранения/отправки.
    @Published var diagnosticsBundleURL: URL?
    @Published var diagnosticsError: String?
    @Published var diagnosticsBuilding = false
    /// Рецепт: ошибка импорта/экспорта (текст для экрана).
    @Published var recipeError: String?
    /// Диск данных: размер, операция расширения и сброса движка.
    @Published var dataDiskSizeBytes: Int64 = 0
    /// Занятое и свободное место файловых систем `data.img`/`images.img`,
    /// прочитанное с устройства при выключенном ядре (без Docker).
    @Published var dataDiskSpace: DiskSpaceInfo?
    @Published var imagesDiskSpace: DiskSpaceInfo?
    @Published var diskSpaceError: String?
    @Published var dataDiskResizeActive = false
    @Published var dataDiskResizeError: String?
    @Published var engineResetActive = false
    /// Каталог Docker Hub: динамические категории, кэш образов, поиск и описания.
    @Published var catalogCategories: [CatalogCategory] = []
    @Published var catalogCategoriesLoading = false
    @Published var catalogRepositories: [String: [CatalogRepository]] = [:]
    @Published var catalogLoading = false
    @Published var catalogOffline = false
    @Published var catalogError: String?
    @Published var catalogUpdatedAt: Date?
    @Published var catalogSearchResults: [CatalogRepository] = []
    @Published var catalogSearchLoading = false
    @Published var catalogSearchQuery = ""
    @Published var catalogSearchError: String?
    /// Постраничная загрузка Библиотеки: есть ли ещё страницы у категории/поиска,
    /// идёт ли догрузка и текст ошибки догрузки (уже показанный список остаётся).
    @Published var catalogHasMore: [String: Bool] = [:]
    @Published var catalogLoadingMore = false
    @Published var catalogMoreError: String?
    /// Границы страниц в накопленном списке категории (индексы после каждой
    /// догруженной страницы). Нужны UI, чтобы сортировать страницу отдельно
    /// и не переставлять уже показанные карточки при догрузке.
    @Published private(set) var catalogPageBoundaries: [String: [Int]] = [:]
    @Published var catalogSearchHasMore = false
    @Published var catalogSearchLoadingMore = false
    @Published var catalogSearchMoreError: String?
    @Published private(set) var catalogSearchPageBoundaries: [Int] = []
    @Published var catalogImageInfo: [String: CatalogImageInfo] = [:]
    @Published var catalogImageInfoLoading: Set<String> = []
    @Published var catalogImageInfoErrors: [String: String] = [:]
    private let catalogClient: DockerHubCatalogClient
    private var catalogSearchSequence = 0
    private var catalogSequences: [String: Int] = [:]
    private var catalogPages: [String: Int] = [:]
    private var catalogSearchPage = 1
    private var catalogImageInfoSequences: [String: Int] = [:]
    private var pullDebugPhase: PullProgress.Phase?
    private var pullDebugLayers = -1
    private var imageDownloadTask: Task<Void, Never>?
    private var imageDownloadToken: ImageDownloadToken?
    private var pendingStartImagePreparation: PendingStartImagePreparation?
    /// Приложения, у которых пользователь отменил запуск после создания
    /// (кнопкой ■ или «Отменить» у скачивания): цикл `startContainerAfterCreate`
    /// по этому признаку выходит, а не просит скачать образ/запустить заново.
    private var cancelledAfterCreateLocalIDs: Set<String> = []
    /// Образ, скачивание которого пользователь отменил: цикл запуска после
    /// создания видит отмену по ссылке и тоже выходит.
    private var cancelledImageDownloadReference: String?
    /// Образы, которые при выключенном ядре уже пробовали скачать и не смогли
    /// (ошибка или отмена): сами заново не тянем, иначе подготовка отложенных
    /// запусков крутилась бы по кругу. Повтор — по ▶.
    private var offlineImageFailures: Set<String> = []
    /// Повтор проверки отложенных запусков уже запланирован.
    private var pendingStartResumeScheduled = false
    /// Активная подготовка образа в госте и очередь следующих образов.
    private var activeGuestImageJob: GuestImagePreparationJob?
    private var queuedGuestImageJobs: [GuestImagePreparationJob] = []
    /// Последний этап, записанный в журнал для активного образа, чтобы не
    /// повторять одну и ту же строку каждые 16 секунд.
    private var guestPullLogStage = ""
    let resources: ResourcePlan

    let paths: SteadPaths
    private let templates: GuestTemplates?
    private let assets: GuestAssets
    private let store: GoldenSnapshotStore
    private let localStore: LocalStore
    private let log: EngineLog
    /// Ключи реестров в Keychain: единственное место, где лежит токен.
    private let registryCredentials = RegistryCredentialsKeychain()
    /// QMP через Unix-сокет в коротком временном каталоге контейнера; nil —
    /// fallback на TCP loopback (путь не влез в `sun_path`).
    private let monitorSocketPath: String?
    private let handle = EngineHandle()
    private let clock = ActiveTimeClock()
    /// Приложение уходило в фон при живом движке: таймауты ожидания замирают.
    private var backgroundSuspended = false
    /// Фоновое задание iOS на время запуска ВМ, чтобы холодная загрузка и
    /// съёмка golden успели завершиться, если владелец сразу свернул приложение.
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var foregroundRefreshTask: Task<Void, Never>?
    private var containerLogsTask: Task<Void, Never>?
    private var containerLogsTarget: String?
    private var containerLogsSourceRow: ContainerRow?
    /// Сколько последних сеансов контейнера подмешивать в журнал.
    private static let containerLogSessionLimit = 8
    private var started = false
    private var monitorTask: Task<Void, Never>?
    private var readinessTask: Task<Void, Never>?
    private var readinessStartedAt: [String: Date] = [:]
    private var readinessLastProbe: [String: Date] = [:]
    /// Когда порт последний раз реально ответил HTTP. Нужен, чтобы после
    /// короткого сбоя не зажигать красный сразу: окно ожидания 60 с отсчитывается
    /// от последнего успешного ответа, а не от старта контейнера.
    private var readinessLastReachable: [String: Date] = [:]
    private var readinessTick = 0
    private var readinessRefreshing = false
    /// Ключ проброса порта на устройстве: протокол и номер порта. `8080/tcp`
    /// и `8080/udp` — разные пробросы и друг друга не заменяют.
    private struct HostForwardKey: Hashable, Comparable {
        let port: Int
        let proto: String

        init(port: Int, proto: String) {
            self.port = port
            let lower = proto.lowercased()
            self.proto = lower.isEmpty ? "tcp" : lower
        }

        /// Как показать порт в журнале: `8080` для TCP, `5353/udp` для UDP.
        var label: String { proto == "tcp" ? "\(port)" : "\(port)/\(proto)" }

        static func < (lhs: HostForwardKey, rhs: HostForwardKey) -> Bool {
            lhs.port != rhs.port ? lhs.port < rhs.port : lhs.proto < rhs.proto
        }
    }

    /// Порты, которые приложение уже пробросило с устройства в гостя через QEMU.
    private var forwardedPorts: Set<HostForwardKey> = []
    /// Адрес привязки для каждого проброшенного порта: `0.0.0.0` (из локальной
    /// сети) или `127.0.0.1` (только с устройства). Нужен, чтобы снять правило с
    /// тем же адресом, с которым оно добавлялось, и переоформить при смене
    /// `lanAccess` у контейнера.
    private var forwardedBindAddresses: [HostForwardKey: String] = [:]
    /// Переключатель «Доступ из локальной сети» для контейнеров, созданных
    /// через Docker API или в группе (у них нет локальной записи): ключ
    /// `id:<dockerID>` или `name:<имя>` → включён ли LAN. По умолчанию
    /// выключен: проброс только на 127.0.0.1.
    private var lanAccessOverrides: [String: Bool] = [:]
    private static let lanAccessOverridesDefaultsKey = "stead.lanAccessOverrides"
    /// Последние подписи списков Docker: неизменившийся список не пишется в
    /// журнал повторно (опрос раз в 2 с иначе засыпал бы лог строками).
    private var lastLoggedImagesSignature: String?
    private var lastLoggedContainersSignature: String?
    /// Поколение состояния Docker API: ответ `refreshDocker`, начатый до
    /// синхронизации или смены состояния движка, не должен перетирать свежий
    /// список контейнеров устаревшим.
    private var dockerStateGeneration = 0
    private var dockerRefreshRunning = false
    private var dockerRefreshQueuedReason: String?
    /// Задача текущего опроса Docker и её токен. При смене состояния движка
    /// (выключение/восстановление/сброс) задача отменяется, а её запоздалый
    /// ответ игнорируется: иначе зависший запрос к остановленной ВМ держал
    /// `dockerRefreshRunning = true` до таймаута URLSession (600 с) и после
    /// включения ядра список контейнеров не обновлялся — порты не пробрасывались,
    /// а проверка доступности не запускалась.
    private var dockerRefreshTask: Task<Void, Never>?
    private var dockerRefreshToken = UUID()
    /// Последний успешно прочитанный список контейнеров Docker: хранится на
    /// диске и показывается, пока ядро выключено, чтобы контейнеры не
    /// пропадали с экрана до включения ядра.
    private var cachedDockerContainers: [DockerContainer] = []
    private static let cachedDockerContainersKey = "stead.cachedDockerContainers.v1"
    /// Последний известный список образов Docker: пока ВМ выключена, он
    /// показывается в «Установленных», чтобы образы, живущие только в Docker
    /// (например, скачанные гостем), не пропадали до запуска движка.
    private var cachedDockerImages: [DockerImage] = []
    private static let cachedDockerImagesKey = "stead.cachedDockerImages.v1"
    private var warnedForwardPorts: Set<HostForwardKey> = []
    /// Очередь запусков, нажатых при выключенной ВМ или до готовности Docker:
    /// каждый запуск выполнится в порядке нажатия, второй ▶ не затирает первый.
    private var pendingStarts = ContainerPendingStartQueue()
    /// Автозапуск приложений: один отбор кандидатов за запуск процесса и
    /// подавление для вручную остановленных в этом сеансе.
    private var autoStartTracker = ContainerAutoStartTracker()
    /// Номер текущей попытки запуска строки. Отмена убирает его, и старая
    /// фоновая задача `performStartContainer` больше не может ни запустить
    /// контейнер, ни перезаписать состояние новой попытки.
    private var startAttemptIDs: [String: UUID] = [:]
    /// Причина отложенного выключения ВМ: последний контейнер остановили, пока
    /// шла другая операция (скачивание образа, синхронизация). Выключим ВМ,
    /// когда операции завершатся и не появится новый запуск.
    private var deferredEngineStopReason: String?
    /// Был ли в этом запуске ВМ хотя бы один запущенный контейнер по живому
    /// списку Docker. Нужен, чтобы отличить самостоятельный выход последнего
    /// контейнера от пустого списка на старте ВМ. Сбрасывается при выключении
    /// и перезапуске ВМ.
    private var sawRunningContainerSinceVMStart = false
    /// Образ, уже скачанный на устройство в OCI-расклад, но ещё не
    /// разложенный в гостевой Docker: после окончания синхронизации движок
    /// раскладывает его (выключив и снова включив ВМ), а не качает второй раз.
    private var pendingEngineCycleForImage: String?
    /// Строка приложения, чей запуск ждёт эту раскладку образа.
    private var pendingEngineCycleRowID: String?
    /// Образы, уже отданные в ВМ через `POST /images/load` (ключи `ImageName.key`):
    /// повторно тот же архив в ядро не гоняем.
    private var importedDeviceImageKeys: Set<String> = []

    init() {
        let manager = FileManager.default
        let support = (try? manager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let root = support.appendingPathComponent(SteadConfig.App.supportDirectoryName, isDirectory: true)
        paths = SteadPaths(root: root)
        templates = GuestTemplates.inBundle(.main)

        var session = try? SessionLog(directory: paths.logsDir)
        if session == nil {
            let fallback = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(SteadConfig.App.logsDirectoryName, isDirectory: true)
            session = try? SessionLog(directory: fallback)
        }
        let log = EngineLog(session: session)
        self.log = log
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("q.sock").path
        monitorSocketPath = temporary.utf8.count < 104 ? temporary : nil
        let assets = GuestAssets(paths: paths) { message in
            log.info("guest", message)
        }
        self.assets = assets
        store = GoldenSnapshotStore(paths: paths)
        localStore = LocalStore(root: paths.storeDir)
        let plan = ResourcePlanner.current()
        resources = plan
        plannedMemoryMB = plan.memoryMB
        plannedCPUs = plan.cpus
        swapMB = plan.swapMB
        catalogClient = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: paths.root))

        log.info("app", "\(SteadConfig.App.displayName) запущен")
        do {
            try localStore.prepare()
        } catch {
            log.warn("store", "хранилище устройства не подготовилось: \(error)")
        }
        if templates == nil {
            log.error("app", "в бандле нет гостевых файлов (vmlinuz/guest.img.zlib)")
        }
        log.setOnChange { [weak self] in
            Task { @MainActor in self?.refreshLog() }
        }
        sessions = SessionLog.sessions(in: paths.logsDir)
        loadDockerContainerCache()
        loadDockerImageCache()
        loadLocalState()
        migrateImageVolumeNamesOnLaunch()
        loadLanAccessOverrides()
        refreshRegistryAccounts()
        refreshLog()
        markFirstVersionIfNeeded()
        // Если отметку поставили на другом устройстве того же Apple ID,
        // iCloud key-value пришлёт уведомление — обновим UI.
        firstVersionObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.pullFirstVersionFromCloud() }
        }
    }

    /// Ставит отметку «был на первой версии» при первом запуске сборки из
    /// App Store с версией 1.x и поднимает уже сохранённую отметку из
    /// локального хранилища или iCloud key-value. Тестовые сборки (без чека
    /// App Store / sandboxReceipt) отметку не ставят; повторный вызов
    /// безопасен, отметка никогда не снимается. UI может вызывать в `.task`.
    func markFirstVersionIfNeeded() {
        let defaults = UserDefaults.standard
        let cloud = NSUbiquitousKeyValueStore.default
        let localMark = defaults.bool(forKey: FirstVersionBadge.localDefaultsKey)
        let cloudMark = cloud.bool(forKey: FirstVersionBadge.iCloudKey)
        if localMark || cloudMark {
            if !localMark {
                defaults.set(true, forKey: FirstVersionBadge.localDefaultsKey)
            }
            if !cloudMark {
                cloud.set(true, forKey: FirstVersionBadge.iCloudKey)
                cloud.synchronize()
            }
            hasFirstVersion = true
            return
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let appStoreBuild = FirstVersionBadge.isAppStoreBuild(receiptURL: Self.appStoreReceiptURL())
        guard FirstVersionBadge.shouldMark(
            appStoreBuild: appStoreBuild,
            marketingVersion: version,
            alreadyMarked: false
        ) else {
            hasFirstVersion = false
            return
        }
        defaults.set(true, forKey: FirstVersionBadge.localDefaultsKey)
        cloud.set(true, forKey: FirstVersionBadge.iCloudKey)
        cloud.synchronize()
        hasFirstVersion = true
    }

    /// URL чека App Store. `Bundle.appStoreReceiptURL` в SDK iOS 18 помечен
    /// deprecated в пользу StoreKit 2, но сам чек по-прежнему отдаёт
    /// Foundation; берём его через ObjC-селектор, чтобы сборка оставалась без
    /// предупреждений. Селектора нет или значение не URL — nil (fail closed).
    private static func appStoreReceiptURL() -> URL? {
        let selector = Selector(("appStoreReceiptURL"))
        guard Bundle.main.responds(to: selector),
              let value = Bundle.main.perform(selector)?.takeUnretainedValue() else { return nil }
        if let url = value as? URL { return url }
        if let url = value as? NSURL { return url as URL }
        return nil
    }

    /// Отметка пришла из iCloud key-value с другого устройства того же Apple ID.
    private func pullFirstVersionFromCloud() {
        guard NSUbiquitousKeyValueStore.default.bool(forKey: FirstVersionBadge.iCloudKey) else { return }
        UserDefaults.standard.set(true, forKey: FirstVersionBadge.localDefaultsKey)
        if !hasFirstVersion {
            hasFirstVersion = true
        }
    }


    /// Приложение открылось: ВМ сама не стартует — только по кнопке.
    /// Локальные образы и контейнеры уже на устройстве; состояние ВМ — выключена.
    func startOnAppear() {
        guard !started else { return }
        started = true
        let previousQEMU = LogTail.lastLines(at: paths.qemuLog, maxLines: 10)
        let previousWarnings = previousQEMU.filter {
            !EngineRunner.qemuLogLineIsNoise($0) && EngineRunner.qemuLogLineIsWarning($0)
        }
        if !previousWarnings.isEmpty {
            log.warn("qemu", "прошлый запуск прервался: " + previousWarnings.joined(separator: " | "))
        }
        try? FileManager.default.removeItem(at: paths.qemuLog)
        loadLocalState()
        containerGroups = ((try? localStore.groups()) ?? []).sorted { $0.name < $1.name }
        groupsKnown = true
        groupsError = nil
        _ = normalizeLoneGroupsLocally()
        refreshLog()
        runAutoStartOnLaunchIfNeeded()
    }

    /// Подготовка золотого снапшота при входе: если под текущие шаблоны и
    /// ресурсы его нет — снимаем в фоне (холодная загрузка до раннего
    /// шлагбаума) и сразу выключаем ВМ. Docker при этом не запускается:
    /// индикатор ядра горит «занят», а после съёмки гаснет. Дальнейший запуск
    /// ядра — только по кнопке или при запуске контейнера.
    func prepareGoldenInBackgroundIfNeeded() {
        guard !busy, !operationBusy, status.phase == .idle else { return }
        guard let templates else { return }
        if let instance = handle.current, QEMU.isAlive(instance) { return }
        let identity = assets.guestIdentity(templates: templates)
        if store.isUsable(guestIdentity: identity, memoryMB: resources.memoryMB, cpus: resources.cpus) {
            return
        }
        log.info("golden", "снимка нет — готовлю его в фоне, ядро не запускаю")
        launch()
    }

    /// Физическая память процесса (phys_footprint) в мегабайтах — то, что
    /// считает jetsam. Лог нужен, чтобы отличать нехватку памяти от ошибок
    /// QEMU/диска при разборе вылетов.
    nonisolated static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    /// iOS предупредил о нехватке памяти: пишем след в журнал, чтобы вылет
    /// через секунды после этого был объясним.
    func memoryWarning() {
        log.warn("memory", "iOS предупредил о нехватке памяти: память приложения \(Self.footprintMB()) МБ")
    }

    /// Docker-идентификатор контейнера; если контейнер ещё не создан в
    /// Docker, API наблюдаемости недоступно.
    private func observabilityContainerID(_ row: ContainerRow) throws -> String {
        guard let id = row.dockerID, !id.isEmpty else {
            throw DockerClientError.unexpectedStatus(
                code: 409,
                message: "Приложение ещё не создано — включите ядро"
            )
        }
        return id
    }

    /// Сеансы журнала контейнера: время начала/конца, длительность, код
    /// выхода, размер, активность. Для экрана журнала/селектора сеансов.
    func containerLogSessions(_ row: ContainerRow) async throws -> DockerLogSessionsResponse {
        try await dockerClient.containerLogSessions(id: observabilityContainerID(row))
    }

    /// Текст журнала: `session` — номер сеанса (nil = последний), `tail` —
    /// число последних строк (0 — пусто, при `all=true` — весь журнал),
    /// `offset` — байтовое смещение для инкрементальной догрузки.
    func containerLogText(
        _ row: ContainerRow,
        session: Int? = nil,
        tail: Int = 400,
        offset: Int? = nil,
        all: Bool = false
    ) async throws -> String {
        try await dockerClient.containerLogs(
            id: observabilityContainerID(row),
            tail: tail,
            session: session,
            offset: offset,
            tailAll: all
        )
    }

    /// Потоковый follow журнала (`follow=1`). Отмена задачи прекращает поток.
    func streamContainerLogs(
        _ row: ContainerRow,
        session: Int? = nil,
        tail: Int = 400,
        offset: Int? = nil,
        all: Bool = false,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws {
        try await dockerClient.streamContainerLogs(
            id: observabilityContainerID(row),
            tail: tail,
            session: session,
            offset: offset,
            tailAll: all,
            onChunk: onChunk
        )
    }

    /// Очистить журнал контейнера: `session == nil` — все сеансы (активный
    /// обнуляется), иначе указанный сеанс.
    func clearContainerLogs(_ row: ContainerRow, session: Int? = nil) async throws {
        try await dockerClient.clearContainerLogs(
            id: observabilityContainerID(row),
            session: session
        )
    }

    /// Очистить журналы всех контейнеров в госте; возвращает занятый объём.
    func clearAllContainerLogs() async throws -> DockerLogStorage {
        try await dockerClient.clearAllLogs()
    }

    /// Статистика контейнера: память, CPU, сеть, uptime, число процессов.
    func containerStats(_ row: ContainerRow) async throws -> DockerContainerStats {
        try await dockerClient.containerStats(id: observabilityContainerID(row))
    }

    /// Потоковая статистика (`stream=1`), замер примерно раз в секунду.
    func streamContainerStats(
        _ row: ContainerRow,
        onSample: @escaping @Sendable (DockerContainerStats) -> Void
    ) async throws {
        try await dockerClient.streamContainerStats(
            id: observabilityContainerID(row),
            onSample: onSample
        )
    }

    /// Последние события движка (журнал событий приложения).
    func recentEvents(limit: Int = 200) async throws -> [DockerEvent] {
        try await dockerClient.recentEvents(limit: limit)
    }

    /// Поток событий `/events`; без `since` — только новые.
    func streamEvents(
        since: Date? = nil,
        until: Date? = nil,
        filters: [String: [String]] = [:],
        onEvent: @escaping @Sendable (DockerEvent) -> Void
    ) async throws {
        try await dockerClient.streamEvents(
            since: since,
            until: until,
            filters: filters,
            onEvent: onEvent
        )
    }

    /// Занятый журналами объём и настройки автоочистки. При выключенном
    /// ядре читается прямо с `data.img` силами iPhone.
    func logStorage() async throws -> DockerLogStorage {
        if status.isReady && handle.current != nil {
            return try await dockerClient.logStorage()
        }
        return try await offlineLogWork { try $0.storage() }
    }

    /// Сменить срок хранения и общий лимит журналов (0 — без ограничения);
    /// агент сразу применяет очистку, а при выключенном ядре — iPhone сам.
    func updateLogRetention(retentionDays: Int, maxTotalBytes: Int64) async throws -> DockerLogStorage {
        if status.isReady && handle.current != nil {
            return try await dockerClient.updateLogSettings(
                retentionDays: retentionDays,
                maxTotalBytes: maxTotalBytes
            )
        }
        return try await offlineLogWork {
            try $0.updateSettings(retentionDays: retentionDays, maxTotalBytes: maxTotalBytes)
        }
    }

    /// Принудительная очистка по текущим настройкам; работает и без ядра.
    func pruneLogsNow() async throws -> DockerLogStorage {
        if status.isReady && handle.current != nil {
            return try await dockerClient.pruneLogs()
        }
        return try await offlineLogWork { try $0.prune() }
    }

    /// Полностью очистить журналы всех контейнеров; работает и без ядра.
    func clearAllLogsNow() async throws -> DockerLogStorage {
        if status.isReady && handle.current != nil {
            return try await dockerClient.clearAllLogs()
        }
        return try await offlineLogWork { try $0.clearAll() }
    }

    // MARK: - Тома и файлы томов

    /// Docker готов отвечать за тома (ВМ запущена и агент доступен).
    private var dockerVolumeReady: Bool {
        status.isReady && handle.current != nil
    }

    /// `data.img` можно читать и править с устройства: ВМ выключена или остановлена
    /// на паузе после размонтирования дисков, а Docker ещё не готов.
    private var localVolumeDiskAvailable: Bool {
        if status.phase == .idle { return true }
        if let instance = handle.current, QEMU.isAlive(instance) { return false }
        return !status.isBusy
    }

    private func localVolumeRefCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        for container in localContainers {
            var seen: Set<String> = []
            for mount in container.mounts where !mount.volumeName.isEmpty {
                guard seen.insert(mount.volumeName).inserted else { continue }
                counts[mount.volumeName, default: 0] += 1
            }
        }
        return counts
    }

    /// Операция с `data.img` без Docker: файловые чтения/запись и обход
    /// дерева ext4 выполняются в фоновой задаче, а не на главном потоке,
    /// иначе интерфейс замирает на время операции с томом.
    private func offlineVolumeWork<T: Sendable>(
        _ operation: @escaping @Sendable (LocalVolumeStore) throws -> T
    ) async throws -> T {
        guard localVolumeDiskAvailable else {
            throw LocalVolumeError.unavailable(
                "Управление томами доступно после выключения ядра"
            )
        }
        let disk = paths.dataDisk
        return try await Task.detached(priority: .userInitiated) {
            try operation(LocalVolumeStore(disk: disk))
        }.value
    }

    /// Операция с журналами на `data.img` без Docker.
    private func offlineLogWork<T: Sendable>(
        _ operation: @escaping @Sendable (LocalLogStore) throws -> T
    ) async throws -> T {
        guard localVolumeDiskAvailable else {
            // Пока ядро запускается/работает, data.img занят ВМ: это не ошибка
            // для пользователя — экран журналов просто покажет «Читаю журналы…»
            // без сообщения «Журналы доступны после выключения ядра».
            throw LocalLogError.unavailable("")
        }
        let disk = paths.dataDisk
        return try await Task.detached(priority: .userInitiated) {
            try operation(LocalLogStore(disk: disk))
        }.value
    }

    private static func volumeErrorMessage(_ error: Error) -> String {
        if let error = error as? DockerClientError { return error.description }
        if let error = error as? LocalVolumeError { return error.description }
        return error.localizedDescription
    }

    /// Перечитать список томов (асинхронно, для `.task`/`.refreshable` экрана).
    func refreshVolumes() {
        if volumesInFlight {
            volumesReloadPending = true
            return
        }
        Task { await loadVolumes() }
    }

    /// Загрузить список томов и обновить published-состояние. При выключенном
    /// Docker список читается прямо из `data.img` силами iPhone.
    ///
    /// Фоновый опрос (раз в 2,5 с) не должен ничего публиковать, если список
    /// не изменился: иначе SwiftUI перерисовывает экран томов и все
    /// подписанные на контроллер вкладки каждые несколько секунд, и плитки
    /// заметно мигают. `volumesLoading` поднимается только для самой первой
    /// загрузки (когда показать «Читаю тома…»).
    func loadVolumes() async {
        guard !volumesInFlight else { return }
        volumesInFlight = true
        let showInitialLoading = !volumesLoadStarted && volumes.isEmpty
        volumesLoadStarted = true
        if showInitialLoading && !volumesLoading { volumesLoading = true }
        defer {
            volumesInFlight = false
            if volumesLoading { volumesLoading = false }
            if volumesReloadPending {
                volumesReloadPending = false
                refreshVolumes()
            }
        }
        if dockerVolumeReady {
            do {
                let loaded = try await dockerClient.listVolumes()
                applyLoadedVolumes(loaded)
            } catch {
                applyVolumesError(Self.volumeErrorMessage(error), prefix: "список томов недоступен")
            }
            return
        }
        guard localVolumeDiskAvailable else {
            applyVolumesError(
                "Ядро запускается — управление томами станет доступно после запуска",
                prefix: nil
            )
            return
        }
        do {
            let refCounts = localVolumeRefCounts()
            let loaded = try await offlineVolumeWork { store in
                try store.listVolumes(refCounts: refCounts)
            }
            applyLoadedVolumes(loaded)
        } catch {
            applyVolumesError(Self.volumeErrorMessage(error), prefix: "список томов на диске устройства недоступен")
        }
    }

    private func applyLoadedVolumes(_ loaded: [DockerVolume]) {
        Self.rememberVolumeLabels(from: loaded)
        if volumes != loaded { volumes = loaded }
        if !volumesKnown { volumesKnown = true }
        if volumesError != nil { volumesError = nil }
        lastVolumeListError = nil
    }

    private func applyVolumesError(_ message: String, prefix: String?) {
        if volumesError != message { volumesError = message }
        guard let prefix else { return }
        if lastVolumeListError != message {
            lastVolumeListError = message
            log.warn("тома", "\(prefix): \(message)")
        }
    }

    /// Отображаемое имя тома по внутреннему имени Docker: метка `stead.name`
    /// → резервная карта → само имя (для старых томов без метки).
    func volumeDisplayName(forDockerName name: String) -> String {
        VolumeNames.displayName(
            forDockerName: name,
            volumes: volumes,
            map: Self.volumeDisplayNameMap()
        )
    }

    /// Отображаемое имя тома: метка `stead.name` → резервная карта → имя тома.
    func volumeDisplayName(for volume: DockerVolume) -> String {
        VolumeNames.displayName(for: volume, map: Self.volumeDisplayNameMap())
    }

    /// Разрешить имя из формы (внутреннее, отображаемое или старое валидное
    /// имя Docker) во внутреннее имя существующего тома; `nil`, если том не
    /// найден.
    func volumeInternalName(forDisplayName name: String) -> String? {
        VolumeNames.internalName(
            forDisplayName: name,
            volumes: volumes,
            map: Self.volumeDisplayNameMap()
        )
    }

    private nonisolated static func volumeDisplayNameMap() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: VolumeNames.defaultsKey) as? [String: String]) ?? [:]
    }

    private nonisolated static func saveVolumeDisplayNameMap(_ map: [String: String]) {
        UserDefaults.standard.set(map, forKey: VolumeNames.defaultsKey)
    }

    private nonisolated static func rememberVolumeDisplayName(internalName: String, displayName: String) {
        var map = volumeDisplayNameMap()
        guard map[internalName] != displayName else { return }
        map[internalName] = displayName
        saveVolumeDisplayNameMap(map)
    }

    private nonisolated static func removeVolumeDisplayNameMapping(_ internalName: String) {
        var map = volumeDisplayNameMap()
        guard map.removeValue(forKey: internalName) != nil else { return }
        saveVolumeDisplayNameMap(map)
    }

    private nonisolated static func rememberVolumeLabels(from volumes: [DockerVolume]) {
        var map = volumeDisplayNameMap()
        var changed = false
        for volume in volumes {
            guard let display = VolumeNames.displayName(inLabels: volume.labels) else { continue }
            if map[volume.name] != display {
                map[volume.name] = display
                changed = true
            }
        }
        if changed { saveVolumeDisplayNameMap(map) }
    }

    /// Создать том с произвольным отображаемым именем; `nil` — успех, иначе
    /// текст ошибки для плашки. Внутреннее имя `stead-vol-<id>` генерируется
    /// приложением, отображаемое хранится в метке `stead.name` и резервной
    /// карте `UserDefaults`.
    @discardableResult
    func createVolume(name rawName: String, labels: [String: String] = [:]) async -> String? {
        if let error = VolumeNames.displayNameError(rawName) { return error }
        guard let displayName = VolumeNames.normalizedDisplayName(rawName) else {
            return "Укажите имя тома"
        }
        let map = Self.volumeDisplayNameMap()
        let existing = Set(volumes.map(\.name)).union(map.keys)
        let internalName = VolumeNames.newInternalName(existing: existing)
        let volumeLabels = VolumeNames.labels(addingDisplayName: displayName, to: labels)
        do {
            if dockerVolumeReady {
                let created = try await dockerClient.createVolume(name: internalName, labels: volumeLabels)
                Self.rememberVolumeDisplayName(internalName: created.name, displayName: displayName)
                log.debug("тома", "том создан: \(created.name) («\(displayName)»)")
            } else {
                let refCounts = localVolumeRefCounts()
                let created = try await offlineVolumeWork { store in
                    try store.createVolume(name: internalName, labels: volumeLabels, refCounts: refCounts)
                }
                Self.rememberVolumeDisplayName(internalName: created.name, displayName: displayName)
                log.debug("тома", "том создан на диске устройства: \(created.name) («\(displayName)»)")
            }
            await loadVolumes()
            return nil
        } catch {
            let message = Self.volumeErrorMessage(error)
            log.warn("тома", "том \(internalName) («\(displayName)») не создан: \(message)")
            return message
        }
    }

    /// Удалить том; при занятом контейнером томе без `force` — ошибка 409.
    @discardableResult
    func deleteVolume(name: String, force: Bool = false) async -> String? {
        do {
            if dockerVolumeReady {
                try await dockerClient.removeVolume(name: name, force: force)
                log.debug("тома", "том удалён: \(name)\(force ? " (force)" : "")")
            } else {
                let refCounts = localVolumeRefCounts()
                try await offlineVolumeWork { store in
                    try store.removeVolume(
                        name: name,
                        force: force,
                        refCounts: refCounts
                    )
                }
                log.debug("тома", "том удалён с диска устройства: \(name)\(force ? " (force)" : "")")
            }
            Self.removeVolumeDisplayNameMapping(name)
            await loadVolumes()
            return nil
        } catch {
            let message = Self.volumeErrorMessage(error)
            log.warn("тома", "том \(name) не удалено: \(message)")
            return message
        }
    }

    func listVolumeFiles(volume: String, path: String = "/") async throws -> DockerVolumeListing {
        if dockerVolumeReady {
            return try await dockerClient.listVolumeFiles(volume: volume, path: path)
        }
        return try await offlineVolumeWork { try $0.listFiles(volume: volume, path: path) }
    }

    func volumeFileInfo(volume: String, path: String) async throws -> DockerVolumeFileEntry {
        if dockerVolumeReady {
            return try await dockerClient.statVolumeFile(volume: volume, path: path)
        }
        return try await offlineVolumeWork { try $0.statFile(volume: volume, path: path) }
    }

    func readVolumeFile(volume: String, path: String) async throws -> Data {
        if dockerVolumeReady {
            return try await dockerClient.readVolumeFile(volume: volume, path: path)
        }
        return try await offlineVolumeWork { try $0.readFile(volume: volume, path: path) }
    }

    func streamVolumeFile(
        volume: String,
        path: String,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws {
        if dockerVolumeReady {
            try await dockerClient.streamVolumeFile(volume: volume, path: path, onChunk: onChunk)
            return
        }
        let data = try await offlineVolumeWork { try $0.readFile(volume: volume, path: path) }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(offset + 256 * 1024, data.endIndex)
            onChunk(Data(data[offset..<end]))
            offset = end
        }
    }

    @discardableResult
    func writeVolumeFile(volume: String, path: String, data: Data) async throws -> DockerVolumeWriteResult {
        let result: DockerVolumeWriteResult
        if dockerVolumeReady {
            result = try await dockerClient.writeVolumeFile(volume: volume, path: path, data: data)
        } else {
            result = try await offlineVolumeWork { try $0.writeFile(volume: volume, path: path, data: data) }
        }
        log.debug("тома", "файл записан: \(volume)\(result.path) (\(result.sizeBytes) Б)")
        return result
    }

    @discardableResult
    func uploadVolumeFile(volume: String, path: String, fileAt url: URL) async throws -> DockerVolumeWriteResult {
        let result: DockerVolumeWriteResult
        if dockerVolumeReady {
            result = try await dockerClient.uploadVolumeFile(volume: volume, path: path, fileAt: url)
        } else {
            result = try await offlineVolumeWork { store in
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                guard size <= LocalVolumeStore.maxFileBytes else {
                    throw LocalVolumeError.tooLarge(
                        "файл больше \(LocalVolumeStore.maxFileBytes >> 20) МиБ; уменьшите размер"
                    )
                }
                let data = try Data(contentsOf: url)
                return try store.writeFile(volume: volume, path: path, data: data)
            }
        }
        log.debug("тома", "файл загружен: \(volume)\(result.path) (\(result.sizeBytes) Б)")
        return result
    }

    func createVolumeDirectory(volume: String, path: String) async throws {
        if dockerVolumeReady {
            try await dockerClient.createVolumeDirectory(volume: volume, path: path)
        } else {
            try await offlineVolumeWork { try $0.createDirectory(volume: volume, path: path) }
        }
    }

    func moveOrCopyVolumePath(
        volume: String,
        from: String,
        to: String,
        move: Bool = true,
        overwrite: Bool = false
    ) async throws {
        if dockerVolumeReady {
            try await dockerClient.moveOrCopyVolumePath(
                volume: volume, from: from, to: to, move: move, overwrite: overwrite
            )
        } else {
            _ = try await offlineVolumeWork {
                try $0.moveOrCopy(
                    volume: volume, from: from, to: to, move: move, overwrite: overwrite
                )
            }
        }
    }

    func deleteVolumePath(volume: String, path: String, recursive: Bool = false) async throws {
        if dockerVolumeReady {
            try await dockerClient.deleteVolumePath(volume: volume, path: path, recursive: recursive)
        } else {
            try await offlineVolumeWork { try $0.deletePath(volume: volume, path: path, recursive: recursive) }
        }
    }

    // MARK: - Экспорт и импорт тома архивом

    /// Упаковать весь том `name` в `tar.gz` и вернуть URL архива во временной
    /// папке приложения: `<временная папка>/stead-volume-export/<имя>.tar.gz`.
    /// Работает при выключенном ядре/ВМ (том лежит на `data.img`); пока ВМ
    /// запущена — ошибка `LocalVolumeError.unavailable`. `name` — внутреннее
    /// имя тома (как в списке томов), файл архива называется отображаемым.
    func exportVolumeArchive(name: String) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-volume-export", isDirectory: true)
        let fileURL = directory.appendingPathComponent(
            Self.archiveFileName(for: volumeDisplayName(forDockerName: name)) + ".tar.gz"
        )
        let exportPath = fileURL.path
        let exportURL = fileURL
        try await offlineVolumeWork { store in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try store.exportArchive(name: name, to: exportURL)
        }
        log.debug("тома", "том \(name) экспортирован в \(exportPath)")
        return fileURL
    }

    /// Импортировать архив тома (`tar.gz`/`tgz`/`tar`) в **новый** том. Имя
    /// тома — `name`, иначе из имени файла (без `.tar.gz`/`.tgz`/`.tar`); если
    /// такое имя уже есть — добавляется `-2`, `-3`… Возвращает внутреннее имя
    /// созданного тома. Файл читается с учётом security-scoped доступа
    /// `.fileImporter` (`startAccessingSecurityScopedResource` делает этот
    /// метод, UI открывать доступ не нужно). При ошибке созданный том
    /// удаляется — «полутома» не остаётся. Работает при выключенном ядре/ВМ.
    func importVolumeArchive(from url: URL, name: String? = nil) async throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let sourceName = url.lastPathComponent
        let preferred = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayName: String
        if preferred.isEmpty {
            displayName = LocalVolumeStore.displayName(fromArchiveFile: sourceName)
        } else {
            if let error = VolumeNames.displayNameError(preferred) {
                throw LocalVolumeError.invalidName(error)
            }
            displayName = preferred
        }

        // Копия архива во временной папке приложения: распаковка идёт в
        // фоновой задаче и не зависит от того, остался ли доступ к файлу из
        // «Файлов» (iCloud, security-scoped URL).
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-volume-import", isDirectory: true)
        let copyURL = directory.appendingPathComponent(UUID().uuidString + ".archive")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: copyURL)
            try FileManager.default.copyItem(at: url, to: copyURL)
        } catch {
            throw LocalVolumeError.io("не удалось прочитать выбранный файл: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: copyURL) }

        let created: DockerVolume
        do {
            created = try await offlineVolumeWork { store in
                try store.importArchive(from: copyURL, preferredName: displayName)
            }
        } catch {
            let message = Self.volumeErrorMessage(error)
            log.warn("тома", "том из архива «\(sourceName)» не импортирован: \(message)")
            throw error
        }
        if let label = VolumeNames.displayName(inLabels: created.labels) {
            Self.rememberVolumeDisplayName(internalName: created.name, displayName: label)
        }
        log.debug("тома", "том импортирован из архива «\(sourceName)»: \(created.name)")
        await loadVolumes()
        return created.name
    }

    /// Имя файла архива тома: отображаемое имя, очищенное от слэшей и
    /// управляющих символов (используется и для экспорта, и для подсказки
    /// имени при импорте).
    nonisolated static func archiveFileName(for name: String) -> String {
        var cleaned = ""
        for scalar in name.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            if scalar.value < 32 || scalar == "/" || scalar == "\\" || scalar == ":" {
                cleaned.append("-")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "volume" : trimmed
    }

    // MARK: - Группы контейнеров (сети Docker)

    static func validGroupName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Укажите имя группы" }
        return nil
    }

    // Имя группы в интерфейсе может быть любым (кириллица, пробелы, эмодзи).
    // В Docker группы — это сети, и имя сети должно быть латинским; поэтому
    // отображаемое имя и имя сети разведены и связаны в UserDefaults.
    private nonisolated static func groupNetworkMap() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: "stead.groupNetworkNames.v1") as? [String: String]) ?? [:]
    }

    private nonisolated static func saveGroupNetworkMap(_ map: [String: String]) {
        UserDefaults.standard.set(map, forKey: "stead.groupNetworkNames.v1")
    }

    private nonisolated static func isDockerNetworkNameValid(_ name: String) -> Bool {
        guard name.count <= 63, name != ".", name != "..",
              let first = name.first, first.isASCII, first.isLetter || first.isNumber else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        return name.rangeOfCharacter(from: allowed.inverted) == nil
    }

    /// Имя сети Docker для группы (латиница). Для старых групп с допустимым
    /// латинским именем совпадает с ним; для остальных — стабильный `stead-…`.
    nonisolated static func dockerNetworkName(for group: String) -> String {
        let key = group.trimmingCharacters(in: .whitespacesAndNewlines)
        var map = groupNetworkMap()
        if let existing = map[key], !existing.isEmpty { return existing }
        if isDockerNetworkNameValid(key), !["bridge", "host", "none"].contains(key.lowercased()),
           !map.values.contains(key) {
            map[key] = key
            saveGroupNetworkMap(map)
            return key
        }
        var candidate = "stead-\(UUID().uuidString.prefix(12).lowercased())"
        while map.values.contains(candidate) {
            candidate = "stead-\(UUID().uuidString.prefix(12).lowercased())"
        }
        map[key] = candidate
        saveGroupNetworkMap(map)
        return candidate
    }

    /// Имя сети для группы без создания новой записи в карте отображений:
    /// для латинского имени, совпадающего с именем группы, — само имя.
    nonisolated static func existingGroupNetworkName(for group: String) -> String? {
        let key = group.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let map = groupNetworkMap()
        if let existing = map[key], !existing.isEmpty { return existing }
        if isDockerNetworkNameValid(key), !["bridge", "host", "none"].contains(key.lowercased()),
           !map.values.contains(key) {
            return key
        }
        return nil
    }

    /// Отображаемое имя группы по имени сети Docker.
    nonisolated static func displayGroupName(forNetwork network: String) -> String? {
        groupNetworkMap().first { $0.value == network }?.key
    }

    nonisolated static func rememberGroupNetwork(display: String, network: String) {
        var map = groupNetworkMap()
        guard map[display] == nil else { return }
        map[display] = network
        saveGroupNetworkMap(map)
    }

    nonisolated static func removeGroupNetworkMapping(_ group: String) {
        var map = groupNetworkMap()
        map.removeValue(forKey: group)
        saveGroupNetworkMap(map)
    }

    func containers(inGroup name: String) -> [LocalContainer] {
        localContainers.filter { $0.groupID == name }
    }

    /// Перевести контейнер в группу или снять привязку (`nil` — без группы).
    /// Группы — локальная сущность Stead: запись `groupID` сохраняется сразу,
    /// без участия Docker/ядра и без общей блокировки; сеть группы применяется
    /// в фоне, если Docker готов, иначе — при следующем sync/старте контейнера.
    /// Ошибка сети не откатывает локальный перенос. `nil` — успех, иначе текст
    /// ошибки локального сохранения/проверки группы.
    @discardableResult
    func setContainerGroup(_ row: ContainerRow, to group: String?) async -> String? {
        guard let localID = row.localID,
              let original = localContainers.first(where: { $0.id == localID }) else {
            return "перенести в группу можно только приложение, созданное в Stead"
        }
        let target: String?
        if let raw = group?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let localGroups = (try? localStore.groups()) ?? containerGroups
            guard localGroups.contains(where: { $0.name == raw })
                    || containerGroups.contains(where: { $0.name == raw }) else {
                return "Группа «\(raw)» не найдена"
            }
            target = raw
        } else {
            target = nil
        }
        guard original.groupID != target else { return nil }
        lastGroupLocalMutationAt = Date()
        let displayName = original.displayName
        let oldDockerID = original.dockerID
        let dockerReady = status.isReady && handle.current != nil
        let wasRunning = original.state == .running || row.isRunning
        // В группе приложения либо все работают, либо все остановлены:
        // добавленное приложение принимает состояние группы (для пустой
        // группы — своё). Перенос без группы состояние не меняет.
        let desiredRunning: Bool
        if let target {
            let otherIDs = Set(localContainers.filter { $0.groupID == target && $0.id != localID }.map(\.id))
            if otherIDs.isEmpty {
                desiredRunning = wasRunning
            } else {
                desiredRunning = containerRows.contains { memberRow in
                    guard let memberID = memberRow.localID, otherIDs.contains(memberID) else { return false }
                    return memberRow.isRunning || isStartingContainer(memberRow)
                }
            }
        } else {
            desiredRunning = wasRunning
        }
        let networkDeferred = !dockerReady || busy || operationBusy || dockerSyncing
            || imageDownloadTask != nil || !downloadingImageReferences.isEmpty
        var updated = original
        updated.groupID = target
        updated.error = nil
        // Целевое состояние сохраняем сразу: так UI и повторные drop в той же
        // пачке видят группу уже в новом едином состоянии.
        if !desiredRunning {
            updated.state = .exited
        } else if !wasRunning {
            updated.state = .pending
        }
        if networkDeferred, let oldDockerID {
            // Сеть сейчас не трогаем (ВМ выключена/запускается/идёт образ):
            // запоминаем группу локально, старый контейнер удалим в фоне при
            // следующей синхронизации и пересоздадим уже в новой сети.
            updated.dockerID = nil
            updated.state = .pending
            do {
                try Self.updateContainer(updated, in: localStore)
            } catch {
                let message = String(describing: error)
                log.error("контейнеры", "приложение \(displayName) не перенесено: \(message)")
                refreshLog()
                return message
            }
            enqueuePendingDelete(containerID: oldDockerID, removeVolumes: false)
            if desiredRunning, dockerReady {
                setPendingStart(localID, rowID: row.id)
            }
            loadLocalState()
            log.debug("контейнеры", "переношу \(displayName) в группу \(target ?? "без группы")")
            refreshLog()
            return nil
        }
        do {
            try Self.updateContainer(updated, in: localStore)
        } catch {
            let message = String(describing: error)
            log.error("контейнеры", "приложение \(displayName) не перенесено: \(message)")
            refreshLog()
            return message
        }
        loadLocalState()
        operationError = nil
        log.debug("контейнеры", "переношу \(displayName) в группу \(target ?? "без группы")")
        refreshLog()
        if let oldDockerID, dockerReady {
            switchContainerGroupNetworkInBackground(
                localID: localID,
                rowID: row.id,
                oldDockerID: oldDockerID,
                oldGroup: original.groupID,
                targetGroup: target,
                wasRunning: desiredRunning
            )
        } else if let target, dockerReady {
            createGroupNetworkInBackground(target)
        }
        return nil
    }

    /// Перенести несколько приложений в группу без общей блокировки: каждое
    /// сохраняется локально сразу, сеть — фоном/при следующем sync.
    @discardableResult
    func setContainersGroup(_ rows: [ContainerRow], to group: String?) async -> String? {
        var failures: [String] = []
        for row in rows {
            if let error = await setContainerGroup(row, to: group) {
                failures.append("\(row.displayName): \(error)")
            }
        }
        return failures.isEmpty ? nil : failures.joined(separator: "; ")
    }

    /// Локально схлопнуть группы с 0 или 1 участником (групп из одного
    /// приложения быть не должно). Не ждёт ядро/Docker и не ставит operationBusy:
    /// у последнего участника снимается `groupID`, группа удаляется из
    /// groups.json/UI, сети — фоном. Вызывать после drop-цикла и при загрузке
    /// групп/старте приложения; внутри create/set не вызываем, чтобы не удалить
    /// только что созданную группу до добавления второго участника.
    func collapseLoneGroups() async {
        lastGroupLocalMutationAt = Date()
        _ = normalizeLoneGroupsLocally()
    }

    /// Синхронная локальная нормализация групп: `true`, если что-то изменено.
    /// Сетевую часть (удаление сети, отвязка последнего контейнера) делает фон.
    @discardableResult
    private func normalizeLoneGroupsLocally() -> Bool {
        let groups = containerGroups.isEmpty ? ((try? localStore.groups()) ?? []) : containerGroups
        guard !groups.isEmpty else { return false }
        var containers = (try? localStore.containers()) ?? localContainers
        let plan = GroupLoneCollapse.plan(groups: groups, containers: containers)
        let groupsToRemove = plan.removedGroups
        var lastMembers: [String: (localID: String, rowID: String, oldDockerID: String?, wasRunning: Bool)] = [:]
        var containersChanged = false
        for member in plan.lastMembers {
            lastMembers[member.groupName] = (
                localID: member.containerID,
                rowID: member.containerID,
                oldDockerID: member.dockerID,
                wasRunning: member.wasRunning
            )
            if let index = containers.firstIndex(where: { $0.id == member.containerID }) {
                containers[index].groupID = nil
                containers[index].error = nil
                containersChanged = true
            }
        }
        guard !groupsToRemove.isEmpty else { return false }
        var networks: [String: String] = [:]
        for name in groupsToRemove {
            if let network = Self.existingGroupNetworkName(for: name) {
                networks[name] = network
            }
            Self.removeGroupNetworkMapping(name)
        }
        let remaining = plan.remainingGroups
        do {
            try localStore.saveGroups(remaining)
            if containersChanged {
                try localStore.saveContainers(containers)
            }
        } catch {
            log.warn("store", "свёртка групп не сохранилась: \(error)")
            return false
        }
        localContainers = containers
        containerGroups = remaining
        groupsKnown = true
        groupsError = nil
        let dockerReady = status.isReady && handle.current != nil
        let canBackgroundNetwork = dockerReady && !busy && !operationBusy && !dockerSyncing
            && imageDownloadTask == nil && downloadingImageReferences.isEmpty
        for name in groupsToRemove {
            guard let last = lastMembers[name] else {
                if let network = networks[name], dockerReady {
                    removeGroupNetworkInBackground(name, networkName: network)
                }
                log.debug("сети", "группа \(name) удалена локально: в ней не было приложений")
                continue
            }
            if let oldDockerID = last.oldDockerID, canBackgroundNetwork {
                switchContainerGroupNetworkInBackground(
                    localID: last.localID,
                    rowID: last.rowID,
                    oldDockerID: oldDockerID,
                    oldGroup: name,
                    targetGroup: nil,
                    wasRunning: last.wasRunning,
                    thenRemoveGroup: (name: name, network: networks[name])
                )
            } else {
                if let oldDockerID = last.oldDockerID {
                    if let index = localContainers.firstIndex(where: { $0.id == last.localID }) {
                        localContainers[index].dockerID = nil
                        localContainers[index].state = .pending
                        do {
                            try localStore.saveContainers(localContainers)
                        } catch {
                            log.warn("store", "приложение после свёртки группы не сохранилось: \(error)")
                        }
                    }
                    enqueuePendingDelete(containerID: oldDockerID, removeVolumes: false)
                    if last.wasRunning, dockerReady {
                        setPendingStart(last.localID, rowID: last.rowID)
                    }
                    if networks[name] != nil, dockerReady, !canBackgroundNetwork {
                        // Старый контейнер ещё в сети группы; удалить её можно
                        // только после его пересоздания при следующем sync.
                        log.debug("сети", "сеть группы \(name) будет удалена после пересоздания контейнера")
                    }
                } else if let network = networks[name], dockerReady {
                    removeGroupNetworkInBackground(name, networkName: network)
                }
            }
            log.debug("сети", "группа \(name) стала приложением: осталось меньше двух")
        }
        refreshLog()
        return true
    }

    /// Создать сеть группы в фоне (best-effort): локальная группа уже есть,
    /// ошибка сети только пишется в журнал и повторяется при sync/loadGroups.
    private func createGroupNetworkInBackground(_ name: String) {
        guard status.isReady, handle.current != nil else { return }
        let network = Self.dockerNetworkName(for: name)
        let client = dockerClient
        let log = self.log
        let store = localStore
        Task.detached(priority: .utility) {
            guard ((try? store.groups()) ?? []).contains(where: { $0.name == name }) else { return }
            do {
                let networks = try await client.listNetworks()
                if networks.contains(where: { $0.name == network }) { return }
                _ = try await client.createNetwork(DockerNetworkCreateRequest(name: network))
                log.debug("сети", "сеть группы \(name) создана в фоне (\(network))")
            } catch let error as DockerClientError {
                if case .unexpectedStatus(let code, _) = error, code == 409 { return }
                log.debug("сети", "сеть группы \(name) не создана в фоне: \(error.description)")
            } catch {
                log.debug("сети", "сеть группы \(name) не создана в фоне: \(error.localizedDescription)")
            }
        }
    }

    /// Переключить сеть существующего контейнера в фоне без общей блокировки:
    /// быстрый connect/disconnect, при ошибке — пересоздание через sync. Ошибка
    /// сети не откатывает локальный `groupID` и не поднимает operationError.
    private func switchContainerGroupNetworkInBackground(
        localID: String,
        rowID: String,
        oldDockerID: String,
        oldGroup: String?,
        targetGroup: String?,
        wasRunning: Bool,
        thenRemoveGroup: (name: String, network: String?)? = nil
    ) {
        let client = dockerClient
        let log = self.log
        let store = localStore
        let displayName = localContainers.first(where: { $0.id == localID })?.displayName ?? rowID
        Task.detached(priority: .utility) { [weak self] in
            func currentLocal() -> LocalContainer? {
                (try? store.containers())?.first(where: { $0.id == localID })
            }
            guard let initial = currentLocal(), initial.groupID == targetGroup else { return }
            do {
                let info = try await client.inspectContainer(id: oldDockerID)
                let targetNetwork: String
                if let targetGroup {
                    targetNetwork = Self.dockerNetworkName(for: targetGroup)
                    let networks = try await client.listNetworks()
                    if !networks.contains(where: { $0.name == targetNetwork }) {
                        _ = try await client.createNetwork(DockerNetworkCreateRequest(name: targetNetwork))
                    }
                } else {
                    targetNetwork = "bridge"
                }
                let attached = info.networkSettings?.networks?.keys.map { $0 } ?? []
                var currentNetwork = attached.first
                if attached.contains(targetNetwork), attached.count > 1 {
                    currentNetwork = attached.first { $0 != targetNetwork }
                }
                if currentNetwork == nil, let oldGroup {
                    currentNetwork = Self.existingGroupNetworkName(for: oldGroup)
                }
                if currentNetwork != targetNetwork {
                    try await client.connectContainer(
                        networkID: targetNetwork,
                        containerID: oldDockerID
                    )
                    if let oldNetwork = currentNetwork,
                       !["bridge", "host", "none"].contains(oldNetwork.lowercased()) {
                        do {
                            try await client.disconnectContainer(
                                networkID: oldNetwork,
                                containerID: oldDockerID,
                                force: false
                            )
                        } catch let error as DockerClientError {
                            if case .unexpectedStatus(let code, _) = error, code == 404 {
                                // уже отключён
                            } else {
                                log.debug("сети", "приложение \(displayName) не отключён от сети \(oldNetwork): \(error.description)")
                            }
                        } catch {
                            log.debug("сети", "приложение \(displayName) не отключён от сети \(oldNetwork): \(error)")
                        }
                    }
                }
                guard var fast = currentLocal(), fast.groupID == targetGroup else { return }
                fast.networkMode = nil
                fast.dockerID = oldDockerID
                fast.error = nil
                let isRunningNow = info.state?.running == true
                if isRunningNow {
                    fast.state = .running
                } else if initial.state == .running || wasRunning {
                    fast.state = .exited
                }
                // Единое состояние группы: добавленное в работающую группу
                // приложение запускается, в остановленную — останавливается.
                var stateChanged = false
                if wasRunning && !isRunningNow {
                    do {
                        try await client.startContainer(id: oldDockerID)
                        fast.state = .running
                        stateChanged = true
                    } catch {
                        log.debug("сети", "приложение \(displayName) не запустилось после переноса в группу: \(error)")
                    }
                } else if !wasRunning && isRunningNow {
                    do {
                        try await client.stopContainer(id: oldDockerID, timeoutSeconds: 5)
                        fast.state = .exited
                        stateChanged = true
                    } catch {
                        log.debug("сети", "приложение \(displayName) не остановилось после переноса в группу: \(error)")
                    }
                }
                if info.mounts != nil {
                    fast.mounts = ContainerVolumeMounts.preservingUnlistedAnonymousVolumes(
                        existing: fast.mounts,
                        original: initial.mounts,
                        inspected: info.mounts ?? []
                    )
                }
                do {
                    try Self.updateContainer(fast, in: store)
                } catch {
                    log.debug("контейнеры", "локальная запись \(displayName) после смены сети не сохранилась: \(error)")
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.loadLocalState()
                    self.syncHostForwards(for: self.dockerContainers)
                    log.debug(
                        "контейнеры",
                        "контейнер \(displayName) перенесён в группу \(targetGroup ?? "без группы") без пересоздания (сеть \(targetNetwork))"
                    )
                    self.refreshLog()
                    if stateChanged {
                        self.syncWithDocker(reason: "состояние группы после переноса", onlyContainerID: localID)
                    }
                    if let removal = thenRemoveGroup {
                        self.removeGroupNetworkInBackground(removal.name, networkName: removal.network)
                    }
                }
            } catch {
                let reason = (error as? DockerClientError)?.description ?? String(describing: error)
                log.debug("контейнеры", "быстрый перенос \(displayName) недоступен (\(reason)) — пересоздаю контейнер")
                do {
                    guard var updated = currentLocal(), updated.groupID == targetGroup else { return }
                    if let info = try? await client.inspectContainer(id: oldDockerID) {
                        updated.mounts = ContainerVolumeMounts.preservingUnlistedAnonymousVolumes(
                            existing: updated.mounts,
                            original: initial.mounts,
                            inspected: info.mounts ?? []
                        )
                    }
                    do {
                        try await client.removeContainer(id: oldDockerID, force: true, volumes: false)
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            // уже нет
                        } else {
                            throw error
                        }
                    }
                    guard var latest = currentLocal(), latest.groupID == targetGroup else { return }
                    latest.mounts = updated.mounts
                    latest.dockerID = nil
                    latest.state = .pending
                    latest.error = nil
                    do {
                        try Self.updateContainer(latest, in: store)
                    } catch {
                        log.debug("контейнеры", "локальная запись \(displayName) не сохранилась: \(error)")
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.loadLocalState()
                        if wasRunning {
                            self.setPendingStart(localID, rowID: rowID)
                        }
                        log.debug("контейнеры", "приложение \(displayName) перенесено в группу \(targetGroup ?? "без группы") в фоне; пересоздаю его в ядре")
                        self.refreshLog()
                        self.syncWithDocker(reason: "перенос контейнера в группу", onlyContainerID: localID)
                        if let removal = thenRemoveGroup {
                            self.removeGroupNetworkInBackground(removal.name, networkName: removal.network)
                        }
                    }
                } catch {
                    log.debug("контейнеры", "сеть группы для \(displayName) не применена (\(error)): останется до следующего запуска/синхронизации")
                }
            }
        }
    }

    /// Запустить контейнеры группы. Если ВМ выключена — сначала включает её,
    /// затем последовательно создаёт недостающие контейнеры группы и запускает
    /// их (остальные контейнеры не трогает и не пересоздаёт). Возвращает `nil`
    /// или текст ошибок по контейнерам.
    @discardableResult
    func startGroup(_ group: LocalGroup) async -> String? {
        guard !busy, !operationBusy, !dockerSyncing else {
            return "Дождитесь завершения текущей операции"
        }
        let members = containers(inGroup: group.name)
        guard !members.isEmpty else { return "В группе «\(group.name)» нет приложений" }
        let memberIDs = Set(members.map(\.id))
        let runningCount = containerRows.filter { row in
            row.localID.map(memberIDs.contains) == true && row.isRunning
        }.count
        if runningCount == members.count { return nil }
        if !(status.isReady && handle.current != nil) {
            // Как и приложение, группа при выключенном/запускающемся Docker
            // встаёт в очередь: запуск участников начнётся после готовности.
            var failures: [String] = []
            var enqueued = 0
            for member in members {
                guard let row = containerRows.first(where: { $0.localID == member.id }) else { continue }
                if row.isRunning || isStartingContainer(row) { continue }
                let image = localContainer(for: row)?.imageReference ?? row.image
                if isImageDownloading(imageReference: image) {
                    failures.append("\(member.displayName): образ ещё скачивается")
                    continue
                }
                guard let key = row.localID ?? row.dockerID else {
                    failures.append("\(member.displayName): нет записи приложения")
                    continue
                }
                setPendingStart(key, rowID: row.id)
                enqueued += 1
            }
            if enqueued > 0 {
                log.debug("контейнеры", "группа \(group.name): в очереди \(enqueued)")
                refreshLog()
                startEngineIfNeeded()
            }
            return failures.isEmpty ? nil : failures.joined(separator: "; ")
        }
        guard !busy, !operationBusy, !dockerSyncing else {
            return "Дождитесь завершения текущей операции"
        }
        var failures: [String] = []
        for member in members {
            var row = containerRows.first(where: { $0.localID == member.id })
            if row?.isRunning == true { continue }
            if row?.dockerID == nil {
                if !operationBusy && !dockerSyncing {
                    syncWithDocker(
                        reason: "запуск группы \(group.name)",
                        onlyContainerID: member.id,
                        allowImagePull: true
                    )
                }
                await waitForEngineIdle(timeout: 120)
                row = containerRows.first(where: { $0.localID == member.id })
            }
            guard let row, let dockerID = row.dockerID else {
                let message = localContainers.first(where: { $0.id == member.id })?.error
                    ?? "приложение ещё не создано"
                failures.append("\(member.displayName): \(message)")
                continue
            }
            if row.isRunning { continue }
            guard canStartContainer(row) else {
                failures.append("\(member.displayName): запуск сейчас недоступен")
                continue
            }
            operationError = nil
            let attempt = UUID()
            startAttemptIDs[row.id] = attempt
            startingContainerIDs.insert(row.id)
            performStartContainer(row: row, dockerID: dockerID, attempt: attempt)
            await waitForEngineIdle(timeout: 120)
            if let error = operationError {
                failures.append("\(member.displayName): \(error)")
            }
        }
        return failures.isEmpty ? nil : failures.joined(separator: "; ")
    }

    /// Остановить контейнеры группы. Если после остановки не осталось
    /// запущенных контейнеров — выключает ВМ штатно. Возвращает `nil` или
    /// текст ошибок по контейнерам.
    @discardableResult
    func stopGroup(_ group: LocalGroup) async -> String? {
        let memberIDs = Set(containers(inGroup: group.name).map(\.id))
        guard !memberIDs.isEmpty else { return "В группе «\(group.name)» нет приложений" }
        let memberRows = containerRows.filter { row in
            row.localID.map(memberIDs.contains) == true
        }
        // Остановка группы в очереди/во время старта Docker — отменяем
        // отложенные запуски её участников, как отмена запуска приложения.
        let pendingRows = memberRows.filter { isStartingContainer($0) }
        if !pendingRows.isEmpty {
            for row in pendingRows {
                removePendingStart(for: row)
                clearStartTracking(for: row.id)
                if let localID = row.localID { startAttemptIDs.removeValue(forKey: localID) }
            }
            log.debug("контейнеры", "группа \(group.name): отменяю запуск")
            refreshLog()
        }
        let running = memberRows.filter { $0.isRunning }
        guard !running.isEmpty else { return nil }
        guard status.isReady, handle.current != nil else {
            markRunningContainersStoppedLocally()
            return nil
        }
        guard !busy, !operationBusy, !dockerSyncing else {
            return "Дождитесь завершения текущей операции"
        }
        for row in running {
            autoStartTracker.markManuallyStopped(localID: row.localID)
        }
        guard status.isReady, handle.current != nil else {
            markRunningContainersStoppedLocally()
            return nil
        }
        operationBusy = true
        operationStage = "останавливаю группу \(group.name)"
        operationError = nil
        let client = dockerClient
        let log = self.log
        let store = localStore
        log.debug("контейнеры", "остановка группы \(group.name): \(running.map(\.displayName).joined(separator: ", "))")
        refreshLog()
        var failures: [String] = []
        for row in running {
            guard let dockerID = row.dockerID else {
                failures.append("\(row.displayName): приложение не найдено")
                continue
            }
            do {
                try await client.stopContainer(id: dockerID, timeoutSeconds: 5)
                if let localID = row.localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.state = .exited
                        container.error = nil
                        if container.dockerID == nil { container.dockerID = dockerID }
                    }
                }
                log.debug("контейнеры", "приложение \(row.displayName) остановлено")
            } catch {
                let message = (error as? DockerClientError)?.description ?? error.localizedDescription
                if let localID = row.localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.error = message
                    }
                }
                failures.append("\(row.displayName): \(message)")
                log.error("контейнеры", "приложение \(row.displayName) не остановилось: \(message)")
            }
        }
        let anyRunning: Bool?
        do {
            let list = try await client.listContainers(all: true)
            anyRunning = list.contains { $0.isRunning }
        } catch {
            anyRunning = nil
            log.warn("контейнеры", "список приложений после остановки группы \(group.name) не прочитался: \(error)")
        }
        operationBusy = false
        operationStage = ""
        loadLocalState()
        refreshLog()
        let failureText = failures.isEmpty ? nil : failures.joined(separator: "; ")
        if let failureText { operationError = failureText }
        if anyRunning == false {
            if EngineLaunchMode.current == .withApp {
                deferredEngineStopReason = nil
                log.debug("engine", "группа \(group.name) остановлена; ядро остаётся включённым")
                refreshLog()
                refreshDocker(reason: "после остановки группы")
            } else {
                log.info("engine", "группа \(group.name) остановлена — выключаю ядро")
                refreshLog()
                stopEngine(reason: "остановлен последний контейнер")
            }
        } else {
            refreshDocker(reason: "после остановки группы")
        }
        return failureText
    }

    /// Перечитать список групп: при работающем Docker — из `/networks`,
    /// иначе из локального хранилища устройства.
    func refreshGroups() {
        Task { await loadGroups() }
    }

    func loadGroups() async {
        let local = (try? localStore.groups()) ?? []
        containerGroups = local.sorted { $0.name < $1.name }
        groupsKnown = true
        groupsError = nil
        // Группы 0/1 участника нормализуем локально сразу, не дожидаясь Docker
        // и не блокируя UI. Если только что шло добавление участников drop-цикла,
        // не схлопываем группу до его завершения.
        if Date().timeIntervalSince(lastGroupLocalMutationAt) > 2 {
            _ = normalizeLoneGroupsLocally()
        }
        guard status.isReady, handle.current != nil else { return }
        // Пока UI выполняет drop-цикл (create + последовательные set), не
        // подменяем его локальные группы результатом Docker-reconcile.
        guard Date().timeIntervalSince(lastGroupLocalMutationAt) > 2 else { return }
        let snapshot = (try? localStore.groups()) ?? containerGroups
        do {
            let networks = try await dockerClient.listNetworks()
            let client = dockerClient
            let infos = networks.map { GroupNetworkInfo(name: $0.name, driver: $0.driver) }
            let result = await GroupCatalogMerge.reconcile(
                local: snapshot,
                networks: infos,
                displayNameForNetwork: { Self.displayGroupName(forNetwork: $0) },
                existingNetworkNameForGroup: { Self.existingGroupNetworkName(for: $0) },
                networkNameForGroup: { Self.dockerNetworkName(for: $0) },
                createNetwork: { name in
                    do {
                        _ = try await client.createNetwork(DockerNetworkCreateRequest(name: name))
                        return nil
                    } catch {
                        return (error as? DockerClientError)?.description ?? error.localizedDescription
                    }
                }
            )
            for mapping in result.recoveredMappings {
                Self.rememberGroupNetwork(display: mapping.display, network: mapping.network)
            }
            for mapping in result.createdNetworks {
                log.debug("сети", "группа \(mapping.display) создана в ядре (\(mapping.network))")
            }
            for failure in result.creationFailures {
                // Сеть группы создать не удалось — группу всё равно оставляем,
                // иначе приложения с её groupID пропадают из UI.
                log.warn("сети", "группа \(failure.display) не создана в ядре: \(failure.message)")
            }
            for network in result.ignoredNetworks {
                // Сеть без группы (осталась от удалённой группы или чужая)
                // удаляем: владелец разрешил сетям только принадлежать группе.
                do {
                    try await client.removeNetwork(idOrName: network)
                    log.info("сети", "удалена лишняя сеть без группы: \(network)")
                } catch let error as DockerClientError {
                    if case .unexpectedStatus(let code, _) = error, code == 404 {
                        continue
                    }
                    log.warn("сети", "сеть \(network) без группы не удалена: \(error.description)")
                } catch {
                    log.warn("сети", "сеть \(network) без группы не удалена: \(error.localizedDescription)")
                }
            }
            let currentLocal = (try? localStore.groups()) ?? containerGroups
            if currentLocal != snapshot {
                // Пока шёл запрос к Docker, пользователь изменил группы
                // локально — не затираем его изменения устаревшим результатом.
                return
            }
            let sorted = result.groups.sorted { $0.name < $1.name }
            containerGroups = sorted
            groupsKnown = true
            groupsError = nil
            do {
                try localStore.saveGroups(sorted)
            } catch {
                log.warn("store", "группы не сохранились: \(error)")
            }
            if Date().timeIntervalSince(lastGroupLocalMutationAt) > 2 {
                _ = normalizeLoneGroupsLocally()
            }
        } catch {
            groupsKnown = true
            let text = (error as? DockerClientError)?.description ?? error.localizedDescription
            if CatalogError.isCancellationText(text) {
                groupsError = nil
                log.debug("сети", "список сетей не обновлён: запрос отменён")
                return
            }
            // Локальные группы остаются в UI; ошибка Docker не должна их скрывать.
            groupsError = text
            log.warn("сети", "список сетей недоступен: \(text)")
        }
    }

    /// Создать группу; `nil` — успех, иначе текст ошибки. Только локальная
    /// запись: сеть группы создаётся в фоне, если Docker готов, и не блокирует
    /// создание группы и не приводит к ошибке из-за Docker/ядра/busy.
    @discardableResult
    func createGroup(name rawName: String) async -> String? {
        if let invalid = Self.validGroupName(rawName) { return invalid }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if containerGroups.contains(where: { $0.name == name }) {
            return "Группа «\(name)» уже есть"
        }
        let localGroups = (try? localStore.groups()) ?? containerGroups
        if localGroups.contains(where: { $0.name == name }) {
            return "Группа «\(name)» уже есть"
        }
        lastGroupLocalMutationAt = Date()
        var groups = containerGroups
        groups.append(LocalGroup(name: name))
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        groupsKnown = true
        groupsError = nil
        log.debug("сети", "группа создана на устройстве: \(name)")
        if status.isReady, handle.current != nil {
            createGroupNetworkInBackground(name)
        }
        refreshLog()
        return nil
    }

    /// Удалить группу локально и сразу. Непустая группа не удаляется — сначала
    /// перенесите контейнеры. Сеть группы удаляется в фоне, без ожидания Docker;
    /// отсутствие сети (404) не считается ошибкой.
    @discardableResult
    func deleteGroup(name: String) async -> String? {
        let inGroup = containers(inGroup: name)
        if !inGroup.isEmpty {
            return "В группе «\(name)» есть приложения (\(inGroup.map(\.displayName).joined(separator: ", "))) — сначала перенесите их"
        }
        let localGroups = (try? localStore.groups()) ?? containerGroups
        let existed = containerGroups.contains(where: { $0.name == name })
            || localGroups.contains(where: { $0.name == name })
        let networkBefore = Self.existingGroupNetworkName(for: name)
        if let error = removeGroupLocally(name: name) { return error }
        if existed || networkBefore != nil {
            removeGroupNetworkInBackground(name, networkName: networkBefore)
        }
        return nil
    }

    /// Сразу убрать группу из локального состояния и UI, не дожидаясь Docker:
    /// удаление сети в работающем Docker может занимать секунды, а группа
    /// должна исчезнуть мгновенно.
    private func removeGroupLocally(name: String) -> String? {
        Self.removeGroupNetworkMapping(name)
        let groups = GroupRemovalFlow.remainingGroups(containerGroups, closing: [name])
        do {
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        groupsKnown = true
        groupsError = nil
        lastGroupLocalMutationAt = Date()
        log.debug("сети", "группа удалена: \(name)")
        return nil
    }

    /// Удалить сеть группы в фоне: локальная группа уже убрана, ошибка сети
    /// не блокирует интерфейс (лишняя сеть подчищается при синхронизации).
    /// 404 «сеть не найдена» — штатная ситуация (сети могло не быть), без
    /// предупреждения. Вызывающий не ждёт эту задачу.
    private func removeGroupNetworkInBackground(_ name: String, networkName: String? = nil) {
        guard status.isReady, handle.current != nil else { return }
        guard let network = networkName ?? Self.existingGroupNetworkName(for: name) else { return }
        let client = dockerClient
        let log = self.log
        GroupRemovalFlow.scheduleNetworkRemoval(
            networkNames: [network],
            remove: { networkName in
                do {
                    try await client.removeNetwork(idOrName: networkName)
                    return nil
                } catch let error as DockerClientError {
                    if case .unexpectedStatus(let code, _) = error, code == 404 {
                        return nil
                    }
                    return error.description
                } catch {
                    return error.localizedDescription
                }
            },
            onFailure: { _, message in
                await MainActor.run {
                    log.warn("сети", "сеть группы \(name) не удалена: \(message)")
                }
            }
        )
    }

    /// Переименовать группу. Контейнеры группы переносятся в новую сеть:
    /// при работающем Docker старые контейнеры удаляются и пересоздаются с
    /// новым `groupID`, локальные записи сохраняются.
    @discardableResult
    func renameGroup(name oldName: String, to rawNewName: String) async -> String? {
        if let invalid = Self.validGroupName(rawNewName) { return invalid }
        let newName = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard oldName != newName else { return nil }
        guard let existing = containerGroups.first(where: { $0.name == oldName }) else {
            return "Группа «\(oldName)» не найдена"
        }
        if containerGroups.contains(where: { $0.name == newName }) {
            return "Группа «\(newName)» уже есть"
        }
        lastGroupLocalMutationAt = Date()
        let dockerReady = status.isReady && handle.current != nil
        let networkFree = dockerReady && !busy && !operationBusy && !dockerSyncing
            && imageDownloadTask == nil && downloadingImageReferences.isEmpty
        let oldNetwork = Self.existingGroupNetworkName(for: oldName)
        var list = (try? localStore.containers()) ?? localContainers
        var oldDockerIDs: [String] = []
        for index in list.indices where list[index].groupID == oldName {
            list[index].groupID = newName
            list[index].error = nil
            if let id = list[index].dockerID {
                oldDockerIDs.append(id)
                list[index].dockerID = nil
                list[index].state = .pending
            }
        }
        var groups = containerGroups.filter { $0.name != oldName }
        groups.append(LocalGroup(name: newName, createdAt: existing.createdAt, lanAccess: existing.lanAccess))
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveContainers(list)
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        groupsKnown = true
        groupsError = nil
        Self.removeGroupNetworkMapping(oldName)
        for id in oldDockerIDs {
            enqueuePendingDelete(containerID: id, removeVolumes: false)
        }
        loadLocalState()
        log.debug("сети", "группа \(oldName) переименована в \(newName) на устройстве")
        let hasContainers = list.contains { $0.groupID == newName }
        if networkFree {
            if !oldDockerIDs.isEmpty {
                let client = dockerClient
                let log = self.log
                let targetName = newName
                Task.detached(priority: .utility) { [weak self] in
                    for id in oldDockerIDs {
                        do {
                            try await client.removeContainer(id: id, force: true, volumes: false)
                        } catch let error as DockerClientError {
                            if case .unexpectedStatus(let code, _) = error, code == 404 {
                                // уже нет
                            } else {
                                log.debug("сети", "старое приложение \(id) при переименовании группы \(targetName) не удалено: \(error.description)")
                            }
                        } catch {
                            log.debug("сети", "старое приложение \(id) при переименовании группы \(targetName) не удалено: \(error)")
                        }
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.removeGroupNetworkInBackground(oldName, networkName: oldNetwork)
                        self.syncWithDocker(reason: "перенос контейнеров после переименования группы")
                    }
                }
            } else {
                // Контейнеров со старыми dockerID нет — сеть старой группы
                // можно убрать сразу в фоне.
                removeGroupNetworkInBackground(oldName, networkName: oldNetwork)
                if hasContainers {
                    syncWithDocker(reason: "перенос контейнеров после переименования группы")
                } else {
                    createGroupNetworkInBackground(newName)
                }
            }
        } else if dockerReady, !hasContainers {
            createGroupNetworkInBackground(newName)
        }
        return nil
    }

    /// Клонировать группу со всеми контейнерами: новая сеть, клоны
    /// контейнеров в ней (порты не публикуются, тома общие).
    @discardableResult
    func cloneGroup(name sourceName: String, to rawNewName: String) async -> String? {
        if let invalid = Self.validGroupName(rawNewName) { return invalid }
        let newName = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let source = containerGroups.first(where: { $0.name == sourceName }) else {
            return "Группа «\(sourceName)» не найдена"
        }
        if containerGroups.contains(where: { $0.name == newName }) {
            return "Группа «\(newName)» уже есть"
        }
        let dockerReady = status.isReady && handle.current != nil
        lastGroupLocalMutationAt = Date()
        var list = (try? localStore.containers()) ?? localContainers
        var copies: [LocalContainer] = []
        for original in list where original.groupID == sourceName {
            var copy = original
            copy.id = UUID().uuidString
            copy.name = Self.clonedContainerName(from: original, existing: Set(list.map(\.name)))
            copy.dockerID = nil
            copy.state = .pending
            copy.error = nil
            copy.createdAt = Date()
            copy.groupID = newName
            copy.autoStart = false
            copy.ports = original.ports.map { mapping in
                PortMapping(hostPort: nil, containerPort: mapping.containerPort, protocol: mapping.protocol)
            }
            list.append(copy)
            copies.append(copy)
        }
        var groups = containerGroups
        groups.append(LocalGroup(name: newName, createdAt: source.createdAt, lanAccess: source.lanAccess))
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveContainers(list)
            try localStore.saveGroups(groups)
        } catch {
            return String(describing: error)
        }
        containerGroups = groups
        groupsKnown = true
        groupsError = nil
        loadLocalState()
        log.debug("сети", "группа \(sourceName) клонирована в \(newName): приложений \(copies.count)")
        if dockerReady {
            if !copies.isEmpty, !busy, !operationBusy, !dockerSyncing,
               imageDownloadTask == nil, downloadingImageReferences.isEmpty {
                syncWithDocker(reason: "клонирование группы \(sourceName)")
            } else {
                createGroupNetworkInBackground(newName)
            }
        }
        return nil
    }

    /// Имя контейнера-копии при клонировании группы: от имени оригинала
    /// (если оно латинское и осмысленное), иначе от имени образа, плюс
    /// свободный числовой суффикс «-1», «-2». Имя группы в техническое имя
    /// не подмешиваем: кириллица превращалась в одни дефисы.
    private static func clonedContainerName(from original: LocalContainer, existing: Set<String>) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        let letters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        func clean(_ raw: String) -> String {
            var value = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            while value.hasPrefix("-") || value.hasPrefix(".") { value.removeFirst() }
            while value.hasSuffix("-") || value.hasSuffix(".") { value.removeLast() }
            while value.contains("--") { value = value.replacingOccurrences(of: "--", with: "-") }
            guard value.rangeOfCharacter(from: letters) != nil else { return "" }
            return String(value.prefix(48))
        }
        var base = clean(original.name)
        if base.isEmpty {
            var image = original.imageReference
            if let at = image.firstIndex(of: "@") { image = String(image[..<at]) }
            if let slash = image.lastIndex(of: "/") { image = String(image[image.index(after: slash)...]) }
            if let colon = image.lastIndex(of: ":") { image = String(image[..<colon]) }
            base = clean(image)
        }
        if base.isEmpty { base = "app" }
        var suffix = 1
        while true {
            let candidate = base + "-" + String(suffix)
            if !existing.contains(candidate) { return candidate }
            suffix += 1
        }
    }

    private var dockerClient: DockerClient {
        DockerClient(transport: LoopbackDockerTransport(port: EngineStatus.defaultDockerPort))
    }

    /// Показать лог контейнера из Docker (stdout+stderr) и обновлять его,
    /// пока лист открыт. Это главный способ понять, запустилось ли приложение
    /// внутри контейнера, если порт молчит.
    func showContainerLogs(_ row: ContainerRow) {
        containerLogsTask?.cancel()
        containerLogsTask = nil
        containerLogsTitle = row.displayName
        containerLogsText = ""
        containerLogsError = nil
        containerLogsVisible = true
        containerLogsTarget = row.dockerID ?? row.displayName
        containerLogsSourceRow = row
        containerLogSessions = []
        containerLogsSelectedSession = nil
        guard status.isReady, handle.current != nil, let id = row.dockerID else {
            if let id = row.dockerID, localVolumeDiskAvailable {
                loadOfflineContainerLogs(id: id, selected: nil)
            } else {
                containerLogsLoading = false
                containerLogsText = "Приложение ещё не запущено: журнал появится после включения ядра."
            }
            return
        }
        containerLogsLoading = true
        beginContainerLogPolling(row: row, id: id)
    }

    /// Выбрать сеанс журнала контейнера; `nil` — последний/текущий.
    func selectContainerLogSession(_ sessionID: Int?) {
        containerLogsSelectedSession = sessionID
        guard containerLogsVisible,
              let row = containerLogsSourceRow,
              let id = row.dockerID else { return }
        if status.isReady, handle.current != nil {
            containerLogsTask?.cancel()
            containerLogsTask = nil
            containerLogsLoading = true
            beginContainerLogPolling(row: row, id: id)
        } else if localVolumeDiskAvailable {
            loadOfflineContainerLogs(id: id, selected: sessionID)
        } else {
            containerLogsLoading = false
        }
    }

    /// Прочитать сохранённые сеансы и текст с `data.img`, пока ВМ выключена:
    /// старые логи доступны без запуска Docker и без ожидания включения ВМ.
    private func loadOfflineContainerLogs(id: String, selected: Int?) {
        containerLogsTask?.cancel()
        containerLogsTask = nil
        guard localVolumeDiskAvailable else {
            containerLogsLoading = false
            return
        }
        containerLogsLoading = true
        containerLogsError = nil
        let target = containerLogsTarget ?? id
        let title = containerLogsTitle
        let disk = paths.dataDisk
        let limit = Self.containerLogSessionLimit
        let selectedAtStart = selected
        containerLogsTask = Task { [weak self] in
            let outcome: Result<(text: String, sessions: [DockerLogSession]), Error> = await Task.detached(priority: .utility) {
                do {
                    let store = LocalLogStore(disk: disk)
                    let response = try store.sessions(containerID: id)
                    let ordered = response.sessions.sorted { $0.id < $1.id }
                    let recent = Array(ordered.suffix(limit))
                    let chosen = ordered.first(where: { $0.id == selectedAtStart }) ?? ordered.last
                    var text = ""
                    if let chosen {
                        text = try store.logText(containerID: id, sessionID: chosen.id, tail: 400)
                    }
                    return .success((text, recent))
                } catch {
                    return .failure(error)
                }
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.containerLogsVisible,
                      self.containerLogsTarget == target,
                      self.containerLogsTitle == title else { return }
                switch outcome {
                case .success(let result):
                    self.containerLogsError = nil
                    self.containerLogSessions = result.sessions
                    if let selected = self.containerLogsSelectedSession,
                       !result.sessions.contains(where: { $0.id == selected }) {
                        self.containerLogsSelectedSession = nil
                    }
                    self.containerLogsText = result.text.isEmpty
                        ? "(лог пуст — приложение ещё ничего не вывело)"
                        : result.text
                case .failure(let error):
                    let message = "Не удалось прочитать журнал с диска устройства: \(error.localizedDescription)"
                    self.containerLogsError = message
                    if self.containerLogsText.isEmpty {
                        self.containerLogsText = message
                    }
                }
                self.containerLogsLoading = false
            }
        }
    }

    private func beginContainerLogPolling(row: ContainerRow, id: String) {
        let client = dockerClient
        let target = containerLogsTarget ?? row.dockerID ?? row.displayName
        containerLogsTask = Task { [weak self] in
            var sessionCache: [Int: String] = [:]
            while !Task.isCancelled {
                let outcome: Result<(text: String, sessions: [DockerLogSession]), Error>
                do {
                    let response: DockerLogSessionsResponse?
                    do {
                        response = try await client.containerLogSessions(id: id)
                    } catch {
                        response = nil
                    }
                    if let sessions = response?.sessions, !sessions.isEmpty {
                        let ordered = sessions.sorted { $0.id < $1.id }
                        let recent = Array(ordered.suffix(Self.containerLogSessionLimit))
                        let selected = await MainActor.run { self?.containerLogsSelectedSession }
                        let chosen = ordered.first(where: { $0.id == selected }) ?? ordered.last
                        var combined = ""
                        if let chosen {
                            let isLive = chosen.id == ordered.last?.id || chosen.running
                            let text: String
                            if !isLive, let cached = sessionCache[chosen.id] {
                                text = cached
                            } else {
                                text = try await client.containerLogs(
                                    id: id, tail: 400, session: chosen.id
                                )
                                if !isLive { sessionCache[chosen.id] = text }
                            }
                            if !text.isEmpty { combined = text }
                        }
                        outcome = .success((combined, recent))
                    } else {
                        // Старый агент без списка сеансов — только текущий лог.
                        outcome = .success((try await client.containerLogs(id: id, tail: 400), []))
                    }
                } catch {
                    outcome = .failure(error)
                }
                let keepGoing: Bool = await MainActor.run {
                    guard let self,
                          self.containerLogsVisible,
                          self.containerLogsTarget == target,
                          self.containerLogsTitle == row.displayName
                    else { return false }
                    switch outcome {
                    case .success(let result):
                        if self.containerLogsError != nil { self.containerLogsError = nil }
                        if self.containerLogSessions != result.sessions {
                            self.containerLogSessions = result.sessions
                        }
                        if let selected = self.containerLogsSelectedSession,
                           !result.sessions.contains(where: { $0.id == selected }) {
                            self.containerLogsSelectedSession = nil
                        }
                        let newText = result.text.isEmpty
                            ? "(лог пуст — приложение ещё ничего не вывело)"
                            : result.text
                        if self.containerLogsText != newText { self.containerLogsText = newText }
                    case .failure(let error):
                        let message = "Не удалось получить лог: \(error.localizedDescription)"
                        if self.containerLogsError != message { self.containerLogsError = message }
                        if self.containerLogsText.isEmpty {
                            self.containerLogsText = message
                        }
                    }
                    if self.containerLogsLoading { self.containerLogsLoading = false }
                    return true
                }
                if !keepGoing { return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// Закрыть лист лога и прекратить опрос Docker.
    func stopContainerLogs() {
        containerLogsTask?.cancel()
        containerLogsTask = nil
        containerLogsTarget = nil
        containerLogsSourceRow = nil
        containerLogSessions = []
        containerLogsSelectedSession = nil
        containerLogsLoading = false
    }

    var canOperate: Bool {
        !busy && !operationBusy && status.isReady && handle.current != nil
    }

    /// Скачивание образов и создание контейнеров не требуют Docker: работают
    /// при выключенной ВМ и во время загрузки движка.
    var canLocalOperate: Bool {
        !operationBusy
    }

    /// Пока идёт скачивание/распаковка или запуск ВМ, экран не должен
    /// гаснуть сам: иначе приложение уходит в фон и iOS приостанавливает
    /// долгую запись на images.img (а при нехватке памяти — убивает процесс).
    var keepsScreenAwake: Bool {
        busy || operationBusy || !downloadingImageReferences.isEmpty || activeGuestImageJob != nil
    }

    var imageRows: [ImageRow] {
        let docker: [DockerImage]
        let known: Bool
        if dockerImagesKnown {
            docker = dockerImages
            known = true
        } else if !cachedDockerImages.isEmpty {
            // Пока Docker ещё не ответил (или ВМ выключена), показываем
            // последний известный список образов Docker — как и для
            // контейнеров, чтобы установленные образы не пропадали.
            docker = cachedDockerImages
            known = true
        } else {
            docker = dockerImages
            known = false
        }
        return CatalogMerge.images(stored: localImages, docker: docker, dockerKnown: known)
    }

    var containerRows: [ContainerRow] {
        let docker: [DockerContainer]
        let known: Bool
        if dockerContainersKnown {
            docker = dockerContainers
            known = true
        } else if !status.isReady, !cachedDockerContainers.isEmpty {
            // Пока движок выключен, показываем последний известный список
            // Docker, чтобы контейнеры не пропадали с экрана до включения ядра.
            docker = cachedDockerContainers.map { cached in
                var copy = cached
                if copy.state != "exited" {
                    copy.state = "exited"
                    copy.status = ""
                }
                return copy
            }
            known = true
        } else {
            docker = dockerContainers
            known = false
        }
        var local = localContainers
        if known {
            // Локальная запись без актуального dockerID и один-единственный
            // контейнер Docker с тем же уникальным именем — это один и тот же
            // контейнер (старая запись после сбоя/восстановления снимка).
            // Сводим их в одну строку, а не показываем два одинаковых приложения.
            local = CatalogMerge.adoptingUniqueNameDockerIDs(local: local, docker: docker)
        }
        return CatalogMerge.containers(local: local, docker: docker, dockerKnown: known)
    }

    func presentBrowser(_ url: URL) {
        browserRequest = BrowserTarget(url: url)
    }

    var vmToggleTitle: String {
        status.isReady && handle.current != nil ? "Выключить ядро" : "Включить ядро"
    }

    var canToggleVM: Bool {
        // Кнопка выключения остаётся доступной, пока ВМ запускается или
        // занята фоновой операцией: нажатие откладывает выключение.
        if busy { return true }
        if status.isReady { return handle.current != nil || operationBusy }
        return !operationBusy
    }

    /// Кнопка запуска контейнера. Доступна и при выключенной ВМ: нажатие
    /// сначала включает движок, затем запускает выбранный контейнер.
    func isStartingContainer(_ row: ContainerRow) -> Bool {
        if startingContainerIDs.contains(row.id) { return true }
        if startHoldDockerIDs[row.id] != nil { return true }
        return hasPendingStart(for: row)
    }

    func canStartContainer(_ row: ContainerRow) -> Bool {
        // Можно нажать и во время запуска ВМ: запуск встанет в очередь
        // (pendingStarts) и выполнится, когда Docker поднимется.
        // Запуск другого контейнера не блокируется: у каждого свой старт.
        let image = localContainer(for: row)?.imageReference ?? row.image
        guard !isImageDownloading(imageReference: image) else { return false }
        return !isStartingContainer(row) && !startingContainerIDs.contains(row.id)
            && !dockerSyncing && !row.isRunning
    }

    /// Скачивается ли (или готовится на images.img) образ с этой ссылкой.
    /// Сравнение идёт по правилам Docker (`nginx` == `nginx:latest`).
    func isImageDownloading(imageReference raw: String) -> Bool {
        ImageDownloadState.isDownloading(raw, in: downloadingImageReferences)
    }

    /// Кнопка остановки контейнера. Для запускающегося контейнера тоже
    /// доступна — нажатие отменяет запуск (в том числе в очереди при
    /// выключенной ВМ, пока ВМ ещё поднимается), не дожидаясь, пока он
    /// станет `running`.
    private func stopSnapshot(for row: ContainerRow) -> ContainerStopSnapshot {
        let image = localContainer(for: row)?.imageReference ?? row.image
        return ContainerStopSnapshot(
            isStarting: isStartingContainer(row),
            rowRunning: row.isRunning,
            hasDockerID: row.dockerID != nil,
            engineReady: status.isReady && handle.current != nil,
            busy: busy,
            operationBusy: operationBusy,
            dockerSyncing: dockerSyncing,
            imageDownloadActive: isImageDownloading(imageReference: image)
        )
    }

    func canStopContainer(_ row: ContainerRow) -> Bool {
        // Остановка не ждёт окончания других операций (скачивания образа,
        // синхронизации, запуска движка): у работающего контейнера она
        // доступна всегда, пока Docker готов, а запускающийся можно отменить
        // на любом этапе.
        ContainerStopFlow.gate(stopSnapshot(for: row)).isAllowed
    }

    private struct CachedDockerPort: Codable {
        var privatePort: Int
        var publicPort: Int?
        var type: String
        var hostIP: String?
    }

    private struct CachedDockerContainer: Codable {
        var id: String
        var names: [String]
        var image: String
        var state: String
        var status: String
        var ports: [CachedDockerPort]

        init(_ container: DockerContainer) {
            id = container.id
            names = container.names
            image = container.image
            state = container.state
            status = container.status
            ports = container.ports.map {
                CachedDockerPort(
                    privatePort: $0.privatePort,
                    publicPort: $0.publicPort,
                    type: $0.type,
                    hostIP: $0.hostIP
                )
            }
        }

        func dockerContainer() -> DockerContainer {
            DockerContainer(
                id: id,
                names: names,
                image: image,
                state: state,
                status: status,
                ports: ports.map {
                    DockerPort(
                        privatePort: $0.privatePort,
                        publicPort: $0.publicPort,
                        type: $0.type,
                        hostIP: $0.hostIP
                    )
                }
            )
        }
    }

    private struct CachedDockerImage: Codable {
        var references: [String]
        var id: String
        var sizeBytes: Int64
        var created: Int64

        init(_ image: DockerImage) {
            references = image.references
            id = image.id
            sizeBytes = image.sizeBytes
            created = image.created
        }

        func dockerImage() -> DockerImage {
            DockerImage(
                references: references,
                id: id,
                sizeBytes: sizeBytes,
                created: created
            )
        }
    }

    private func loadDockerImageCache() {
        guard let data = UserDefaults.standard.data(forKey: Self.cachedDockerImagesKey),
              let decoded = try? JSONDecoder().decode([CachedDockerImage].self, from: data)
        else { return }
        cachedDockerImages = decoded.map { $0.dockerImage() }
    }

    private func saveDockerImageCache(_ list: [DockerImage]) {
        cachedDockerImages = list
        guard let data = try? JSONEncoder().encode(list.map(CachedDockerImage.init)) else { return }
        UserDefaults.standard.set(data, forKey: Self.cachedDockerImagesKey)
    }

    private func loadDockerContainerCache() {
        guard let data = UserDefaults.standard.data(forKey: Self.cachedDockerContainersKey),
              let decoded = try? JSONDecoder().decode([CachedDockerContainer].self, from: data)
        else { return }
        cachedDockerContainers = decoded.map { $0.dockerContainer() }
    }

    private func saveDockerContainerCache(_ list: [DockerContainer]) {
        cachedDockerContainers = list
        guard let data = try? JSONEncoder().encode(list.map { CachedDockerContainer($0) }) else { return }
        UserDefaults.standard.set(data, forKey: Self.cachedDockerContainersKey)
    }

    /// Убрать образы из кэша списка Docker. Пока ядро не опрашивало Docker
    /// (`dockerImagesKnown == false`), `imageRows` берёт строки из кэша,
    /// поэтому без этой чистки удалённый образ (и приложение на нём) остаётся
    /// в «Библиотеке» и «Хранилище» до запуска ядра.
    private func removeCachedDockerImages(ids: Set<String>, references: [String]) {
        let kept = DockerImageCache.removing(cachedDockerImages, ids: ids, references: references)
        guard kept.count != cachedDockerImages.count else { return }
        saveDockerImageCache(kept)
    }

    /// Убрать контейнеры из локального кэша списка Docker. Пока ВМ выключена,
    /// `containerRows` берёт строки именно из кэша, поэтому без этой чистки
    /// удалённый контейнер продолжает висеть в списке до включения движка.
    private func removeCachedDockerContainers(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let kept = cachedDockerContainers.filter { !ids.contains($0.id) }
        guard kept.count != cachedDockerContainers.count else { return }
        saveDockerContainerCache(kept)
    }

    /// Перевести автоматические тома образов из прежних имён (`filebrowser`,
    /// `filebrowser-<8hex>`) в `image-XXXXXXXX`: обновляет локальные записи
    /// контейнеров и, пока ядро выключено, переименовывает каталоги томов на
    /// `data.img`. Гость делает то же для контейнеров/меток containerd.
    private func migrateImageVolumeNamesOnLaunch() {
        var list: [LocalContainer]
        do {
            list = try localStore.containers()
        } catch {
            return
        }
        var changed = false
        var recordRenames: [(from: String, to: String)] = []
        var diskPairs: [(from: String, to: String)] = []
        var seenDisk: Set<String> = []
        for index in list.indices {
            let migrated = ImageVolumeNames.migratedMounts(
                list[index].mounts,
                imageReference: list[index].imageReference
            )
            if !migrated.renames.isEmpty {
                list[index].mounts = migrated.mounts
                changed = true
                for pair in migrated.renames {
                    recordRenames.append(pair)
                    let key = pair.from + "\u{0}" + pair.to
                    if seenDisk.insert(key).inserted { diskPairs.append(pair) }
                }
            }
            // Восстановление после сбоя: запись уже в новом формате, а старый
            // каталог на data.img мог остаться — тоже пробуем перенести.
            for mount in list[index].mounts where !mount.volumeName.isEmpty {
                let auto = ImageVolumeNames.autoName(
                    imageReference: list[index].imageReference,
                    target: mount.containerPath
                )
                guard mount.volumeName == auto else { continue }
                for legacy in ImageVolumeNames.legacyCandidates(
                    imageReference: list[index].imageReference,
                    target: mount.containerPath
                ) where legacy != mount.volumeName {
                    let key = legacy + "\u{0}" + mount.volumeName
                    if seenDisk.insert(key).inserted {
                        diskPairs.append((from: legacy, to: mount.volumeName))
                    }
                }
            }
        }
        if changed {
            do {
                try localStore.saveContainers(list)
                localContainers = list
            } catch {
                log.warn("тома", "не удалось сохранить новые имена автоматических томов: \(error)")
                return
            }
            var map = Self.volumeDisplayNameMap()
            var mapChanged = false
            for pair in recordRenames {
                if let display = map.removeValue(forKey: pair.from) {
                    if map[pair.to] == nil { map[pair.to] = display }
                    mapChanged = true
                }
            }
            if mapChanged {
                UserDefaults.standard.set(map, forKey: VolumeNames.defaultsKey)
            }
        }
        guard localVolumeDiskAvailable,
              !diskPairs.isEmpty,
              FileManager.default.fileExists(atPath: paths.dataDisk.path) else { return }
        do {
            let moved = try LocalVolumeStore(disk: paths.dataDisk).migrateLegacyVolumes(diskPairs)
            if !moved.isEmpty {
                log.info("тома", "старые автоматические тома перенесены на диске: \(moved.joined(separator: ", "))")
            }
        } catch {
            log.warn("тома", "перенос старых автоматических томов на data.img: \(error)")
        }
    }

    private func loadLocalState() {
        do {
            localImages = try localStore.images()
        } catch {
            log.warn("store", "образы на устройстве не прочитались: \(error)")
        }
        do {
            let engineLive = status.isReady && handle.current != nil
            if engineLive {
                localContainers = try localStore.containers()
            } else {
                localContainers = try localStore.markRunningContainersStopped().containers
            }
        } catch {
            log.warn("store", "приложения на устройстве не прочитались: \(error)")
        }
    }

    /// Пометить локальные запущенные записи остановленными после выключения ВМ.
    private func markRunningContainersStoppedLocally() {
        do {
            localContainers = try localStore.markRunningContainersStopped().containers
        } catch {
            log.warn("store", "не удалось обновить состояния контейнеров: \(error)")
            localContainers = localContainers.map { container in
                var copy = container
                if copy.state == .running { copy.state = .exited }
                return copy
            }
        }
    }

    /// Кнопка «Включить ВМ» / «Выключить ВМ». Выключение останавливает
    /// контейнеры, сбрасывает диски и замораживает гостя на паузе (процесс
    /// QEMU остаётся жив, потому что второй `qemu_init` в том же процессе на
    /// iOS невозможен); iPhone готовит образы и контейнеры при выключенной ВМ,
    /// а включение возвращает ранний golden в том же движке через
    /// `snapshot-load` без перезапуска QEMU.
    func toggleVM() {
        if busy {
            requestEngineStop(reason: "по кнопке")
            return
        }
        if status.isReady, let instance = handle.current, QEMU.isAlive(instance) {
            requestEngineStop(reason: "по кнопке")
            return
        }
        startEngineIfNeeded()
    }

    /// Выключить ядро (кнопку «Остановить ядро»): штатная остановка, как
    /// кнопкой «Выключить ВМ». Если ВМ уже выключена — ничего не делает.
    func stopEngineNow() {
        guard busy || (status.isReady && handle.current.map { QEMU.isAlive($0) } == true) else { return }
        requestEngineStop(reason: "по кнопке")
    }

    /// Запрос выключения ВМ по кнопке или отмене запуска контейнера.
    /// Если движок занят (идёт старт ВМ, синхронизация, скачивание образа),
    /// выключение не теряется, а откладывается до конца операции.
    private func requestEngineStop(reason: String) {
        let action = EngineStopRequestFlow.decide(
            engineReady: status.isReady,
            engineStarting: busy,
            operationBusy: operationBusy,
            dockerSyncing: dockerSyncing,
            imageDownloadActive: !downloadingImageReferences.isEmpty
        )
        switch action {
        case .unavailable:
            return
        case .stopNow:
            stopEngine(reason: reason)
        case .deferStop:
            clearAllStartTracking()
            if !downloadingImageReferences.isEmpty {
                imageDownloadToken?.cancel()
                imageDownloadTask?.cancel()
                cancelAllGuestImagePreparations()
            }
            deferredEngineStopReason = reason
            operationError = nil
            log.info("engine", "выключение ядра — после текущей операции: \(reason)")
            refreshLog()
        }
    }

    /// Перезапустить ядро: выключить ВМ и дождаться остановки, затем включить
    /// её снова (восстановление golden в том же движке). При уже выключенной
    /// ВМ просто включает её. `nil` — успех, иначе текст ошибки.
    @discardableResult
    func restartEngine() async -> String? {
        guard !busy, !operationBusy else { return "Дождитесь завершения текущей операции" }
        if status.isReady, let instance = handle.current, QEMU.isAlive(instance) {
            operationError = nil
            stopEngine(reason: "перезапуск ядра")
            await waitForEngineIdle(timeout: 120)
            if let error = operationError, status.isReady {
                return "Не удалось выключить ядро: \(error)"
            }
        }
        guard !busy, !operationBusy else { return "Дождитесь завершения текущей операции" }
        if !(status.isReady && handle.current != nil) {
            startEngineIfNeeded()
            await waitForEngineIdle(timeout: EngineRunner.coldTimeout + 180)
            if status.phase == .failed { return "Ядро не запустилось: \(status.detail)" }
            guard status.isReady else { return "Ядро не готово — попробуйте ещё раз" }
        }
        return nil
    }

    /// Образ скачан на iPhone в OCI-расклад (`Store/oci`), но в гостевом Docker
    /// его ещё нет. ВМ работает — образ готовится силами ВМ: iPhone собирает
    /// OCI-архив из расклада и отдаёт его в `POST /images/load`, а гость сам
    /// раскладывает слои в containerd на images.img (снапшоты и запись образа
    /// в meta — в госте). Выключать ВМ и ждать её следующего старта не нужно,
    /// из реестра образ второй раз не скачивается. Если гость принять образ не
    /// смог, а в ВМ не запущено ни одного приложения, — прежний путь: выключить
    /// ВМ (образ разложит iPhone при выключенной ВМ), включить снова и
    /// продолжить отложенные запуски.
    private func layoutDeviceImageByEngineCycle(reference: String) {
        let waitingRowID = pendingEngineCycleRowID
        pendingEngineCycleRowID = nil
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else { return }
        guard !busy, !operationBusy, !dockerSyncing else { return }
        let key = ImageName.key(reference)
        if importedDeviceImageKeys.contains(key) {
            // Гость этот образ уже принимал, а Docker его так и не видит:
            // второй раз гнать архив по кругу нельзя.
            if let waitingRowID, let row = containerRows.first(where: { $0.id == waitingRowID }) {
                removePendingStart(for: row)
                clearStartTracking(for: row.id)
            }
            operationError = loc("образ %@ подготовлен в ядре, но Docker его не видит — проверьте имя образа", reference)
            log.error("образы", "образ \(reference) уже отдан в ядро, но не виден Docker")
            refreshLog()
            return
        }
        importDeviceImageInGuest(reference: reference, waitingRowID: waitingRowID)
    }

    /// Подготовка скачанного образа силами ВМ: OCI-архив из расклада iPhone
    /// уходит в гостевой `POST /images/load`, гость проверяет digest'ы блобов
    /// и делает снапшоты в containerd на images.img. Временный файл архива
    /// удаляется сразу после отправки.
    private func importDeviceImageInGuest(reference: String, waitingRowID: String?) {
        guard !operationBusy, !dockerSyncing else { return }
        importedDeviceImageKeys.insert(ImageName.key(reference))
        operationBusy = true
        operationStage = "готовлю образ \(reference) в ядре"
        operationError = nil
        let layout = localStore.layout
        let client = dockerClient
        let log = self.log
        refreshLog()
        Task { @MainActor [weak self] in
            let failure: String? = await Task.detached(priority: .userInitiated) {
                let archive = FileManager.default.temporaryDirectory
                    .appendingPathComponent("stead-oci-\(UUID().uuidString).tar")
                defer { try? FileManager.default.removeItem(at: archive) }
                do {
                    let contents = try OCIArchive.write(layout: layout, reference: reference, to: archive)
                    log.info(
                        "образы",
                        "образ \(reference) скачан на устройство — отдаю в ядро: гость раскладывает слоёв \(contents.layerDigests.count)"
                    )
                    try await client.loadImage(fileAt: archive)
                    return nil
                } catch {
                    return Self.describeError(error)
                }
            }.value
            guard let self else { return }
            self.operationBusy = false
            self.operationStage = ""
            if let failure {
                log.error("образы", "образ \(reference) не разложен в ядре гостем: \(failure)")
                self.importedDeviceImageKeys.remove(ImageName.key(reference))
                self.fallbackImageLayoutAfterGuestFailure(
                    reference: reference,
                    waitingRowID: waitingRowID,
                    reason: failure
                )
            } else {
                log.info("образы", "образ \(reference) разложен в ядре (гость)")
                self.refreshDocker(reason: "образ разложен в ядре")
            }
            self.refreshLog()
        }
    }

    /// Гость не смог принять образ: если в ВМ не запущено ни одного
    /// приложения, выключаем её (iPhone разложит образ в containerd при
    /// выключении) и включаем снова; иначе — ошибка без цикла.
    private func fallbackImageLayoutAfterGuestFailure(
        reference: String,
        waitingRowID: String?,
        reason: String
    ) {
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else { return }
        guard !busy, !operationBusy, !dockerSyncing else { return }
        if containerRows.contains(where: { $0.isRunning }) {
            if let waitingRowID,
               let row = containerRows.first(where: { $0.id == waitingRowID }) {
                removePendingStart(for: row)
                clearStartTracking(for: row.id)
            }
            operationError = loc("образ %@ не разложен в ядре: %@", reference, reason)
            refreshLog()
            return
        }
        let savedEntries = pendingStarts.items
        let savedAttempts = startAttemptIDs
        log.info(
            "образы",
            "образ \(reference) раскладываю силами iPhone: выключаю ВМ и включаю снова"
        )
        refreshLog()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let failure = await self.restartEngine()
            if let failure {
                self.operationError = loc("не удалось разложить образ %@ в ядре: %@", reference, failure)
                log.error("образы", "образ \(reference) не разложен в ядре: \(failure)")
                self.refreshLog()
                return
            }
            // stopEngine очищает очередь запусков — возвращаем её, чтобы
            // приложение, нажатое до перезапуска ядра, стартовало сразу.
            for entry in savedEntries where !self.pendingStarts.contains(
                key: entry.key,
                rowID: entry.rowID
            ) {
                self.pendingStarts.enqueue(key: entry.key, rowID: entry.rowID)
                if let attempt = savedAttempts[entry.rowID] ?? savedAttempts[entry.key] {
                    self.startAttemptIDs[entry.rowID] = attempt
                    self.startingContainerIDs.insert(entry.rowID)
                }
            }
            self.refreshLog()
            if !self.pendingStarts.isEmpty {
                self.continuePendingStartIfNeeded()
            }
        }
    }

    /// Включить ВМ, если она ещё не запущена: восстановить golden в живом
    /// движке или выполнить холодный запуск. Контейнеры при этом не запускаются:
    /// автозапуска нет, запуск — только вручную кнопкой ▶.
    private func startEngineIfNeeded() {
        guard !busy, !operationBusy else { return }
        if status.isReady, handle.current != nil { return }
        // Включение при живом движке (ВМ выключена на паузе): ранний golden
        // поднимается в том же QEMU через snapshot-load.
        if let instance = handle.current, QEMU.isAlive(instance) {
            guard let templates else {
                let message = "в сборке нет системных файлов"
                status.fail(message)
                failPendingStart(message)
                return
            }
            let identity = assets.guestIdentity(templates: templates)
            guard store.isUsable(guestIdentity: identity, memoryMB: resources.memoryMB, cpus: resources.cpus) else {
                let message = "снимок не готов — перезапустите приложение"
                status.fail(message)
                failPendingStart(message)
                return
            }
            resumeSuspendedVM(instance: instance)
            return
        }
        launch()
    }

    /// Выключить ВМ, когда закончится текущая операция и если не появился
    /// новый запуск контейнера. Вызывается из монитора и после синхронизации.
    private func stopEngineWhenIdleIfNeeded() {
        guard let reason = deferredEngineStopReason else { return }
        // Ручное выключение ядра (кнопка или отмена запуска) не отменяется
        // настройкой «ядро стартует вместе с приложением»: ждём только конца
        // текущей операции и останавливаем движок.
        guard !busy, !operationBusy, !dockerSyncing else { return }
        if !pendingStarts.isEmpty || !startingContainerIDs.isEmpty {
            deferredEngineStopReason = nil
            log.debug("engine", "выключение ядра отменено — запускается приложение")
            return
        }
        deferredEngineStopReason = nil
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else { return }
        stopEngine(reason: reason)
    }

    /// Выключить ВМ: остановить контейнеры в госте (quiesce), сохранить диски
    /// и поставить QEMU на паузу. Используется кнопкой и остановкой последнего
    /// запущенного контейнера.
    private func stopEngine(reason: String) {
        if !downloadingImageReferences.isEmpty {
            cancelAllGuestImagePreparations()
            deferredEngineStopReason = reason
            refreshLog()
            log.info("engine", "выключение ядра отложено: идёт подготовка образа")
            return
        }
        deferredEngineStopReason = nil
        sawRunningContainerSinceVMStart = false
        guard !busy, !operationBusy else { return }
        guard status.isReady, let instance = handle.current, QEMU.isAlive(instance) else { return }
        invalidateDockerRefresh()
        stopReadinessMonitor()
        operationBusy = true
        engineStopping = true
        operationError = nil
        operationStage = "выключаю ядро"
        let log = self.log
        let paths = self.paths
        let layout = localStore.layout
        let ports = forwardedPorts
        let portBinds = forwardedBindAddresses
        forwardedPorts = []
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        clearAllStartTracking()
        // Указатель на C-объект QEMU неизменяем; доступ к нему сериализует
        // сам QEMUKit, поэтому его можно передать фоновой задаче.
        nonisolated(unsafe) let engine = instance
        log.info("engine", "выключение ядра: \(reason)")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            for key in ports.sorted() {
                let bind = portBinds[key] ?? "0.0.0.0"
                _ = QEMU.removeForward(engine, rule: "\(key.proto):\(bind):\(key.port)")
            }
            let failure = await EngineRunner.suspendGuest(instance: engine, log: log)
            var imageFailure: String?
            if failure == nil {
                // Гость уже остановлен и ВМ на паузе: раскладываем образы в
                // containerd на images.img сейчас, пока ВМ выключена. Тогда
                // следующее включение ВМ не тратит время на распаковку слоёв
                // и Docker стартует сразу с готовыми снапшотами.
                await MainActor.run {
                    self?.operationStage = "готовлю образы на диске устройства"
                }
                log.info("образы", "готовлю образы на диске")
                let syncStart = Date()
                do {
                    let pendingCleanup = (try? LocalStore(root: paths.storeDir).pendingDeletes()) ?? PendingDeletes()
                    _ = try ContainerdStore.sync(
                        imagesDisk: paths.imagesDisk,
                        layout: layout,
                        removing: pendingCleanup.imageReferences,
                        removingContainers: pendingCleanup.containerIDs,
                        log: { message in log.info("образы", message) }
                    )
                    let seconds = String(format: "%.1f", Date().timeIntervalSince(syncStart))
                    log.info("образы", "образы готовы за \(seconds) с")
                } catch {
                    imageFailure = "подготовка образов на images.img: \(error)"
                    log.error("образы", "подготовка образов не удалась: \(error)")
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.engineStopping = false
                self.operationStage = ""
                if let failure {
                    self.operationError = failure
                    log.error("engine", "не удалось выключить ядро: \(failure)")
                    if QEMU.isAlive(engine) {
                        // Гость остался жив, а пробросы портов уже сняты перед
                        // остановкой: возвращаем служебные пробросы, иначе
                        // Docker API останется недоступным при статусе «готов».
                        self.repairHostForwardsAfterForeground(engine)
                        self.refreshDocker(reason: "после ошибки выключения ВМ")
                        log.warn("engine", "ядро осталось запущенным — служебные пробросы восстановлены")
                    }
                    self.refreshLog()
                    return
                }
                if let imageFailure {
                    self.operationError = imageFailure
                }
                self.busy = false
                self.engineStopping = false
                self.readySeconds = nil
                // Образы, скачанные гостем из реестра, лежат в containerd на
                // images.img, но не в OCI-раскладе iPhone. Оставляем их в
                // списке (в Docker) до следующего включения ВМ, чтобы они не
                // пропадали с экрана сразу после выключения; при запуске ВМ
                // список обновится из Docker заново.
                self.dockerContainers = []
                self.dockerContainersKnown = false
                self.markRunningContainersStoppedLocally()
                var idle = EngineStatus()
                idle.detail = reason == "остановлен последний контейнер"
                    ? "Ядро выключено — приложения остановлены, нажмите ▶ у приложения, чтобы включить ядро"
                    : "Ядро выключено — образы и приложения можно готовить на устройстве"
                self.status = idle
                log.info("engine", "ядро выключено")
                self.refreshLog()
            }
        }
    }

    /// Включить ВМ в уже работающем движке: `snapshot-load` раннего golden,
    /// затем обычный путь `go` → Docker. Рабочие диски остаются на месте.
    private func resumeSuspendedVM(instance: OpaquePointer) {
        guard !busy, !operationBusy else { return }
        monitorTask?.cancel()
        monitorTask = nil
        invalidateDockerRefresh()
        busy = true
        readySeconds = nil
        dockerImages = []
        dockerImagesKnown = false
        dockerContainers = []
        dockerContainersKnown = false
        operationError = nil
        if imageDownloadTask == nil {
            operationStage = ""
            pullProgress = nil
        }
        forwardedPorts = []
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        sawRunningContainerSinceVMStart = false
        let log = self.log
        let paths = self.paths
        let layout = localStore.layout
        let clock = self.clock
        clock.reset()
        nonisolated(unsafe) let engine = instance
        log.info("app", "включаю ядро")
        log.info("engine", "восстанавливаю снимок")
        Task.detached(priority: .userInitiated) { [weak self] in
            let report: @Sendable (EngineStatus) async -> Void = { status in
                await MainActor.run { self?.status = status }
            }
            let result = await EngineRunner.resumeSuspended(
                instance: engine,
                paths: paths,
                layout: layout,
                log: log,
                clock: clock,
                report: report
            )
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.endBackgroundTaskIfNeeded()
                self.status = result.status
                self.readySeconds = result.readySeconds
                self.refreshLog()
                if self.status.phase == .ready {
                    self.afterEngineReady()
                } else if !self.pendingStarts.isEmpty {
                    if self.status.phase == .idle,
                       let instance = self.handle.current, QEMU.isAlive(instance) {
                        // Первый холодный запуск снял golden и выключил ВМ —
                        // продолжаем включение, чтобы выполнить запуск контейнера.
                        self.startEngineIfNeeded()
                    } else if self.status.phase == .failed {
                        self.failPendingStart(self.status.detail.isEmpty ? "Ядро не запустилось" : self.status.detail)
                    }
                }
                self.stopEngineWhenIdleIfNeeded()
            }
        }
    }

    /// Перечитать образы и контейнеры у живого Docker API. Параллельные
    /// вызовы не запускают несколько одинаковых запросов: пока идёт один,
    /// следующий лишь ставит отметку, что после него нужен ещё один свежий
    /// ответ (с последней причиной). Устаревший ответ отбрасывается по
    /// поколению состояния.
    func refreshDocker(reason: String = "текущий список") {
        guard status.isReady, handle.current != nil,
              !backgroundSuspended else { return }
        dockerStateGeneration &+= 1
        if dockerRefreshRunning {
            dockerRefreshQueuedReason = reason
            return
        }
        startDockerRefresh(reason: reason)
    }

    private func startDockerRefresh(reason: String) {
        guard status.isReady, handle.current != nil,
              !backgroundSuspended else { return }
        dockerRefreshRunning = true
        let token = UUID()
        dockerRefreshToken = token
        let generation = dockerStateGeneration
        let client = dockerClient
        dockerRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let images: Result<[DockerImage], Error>
            do {
                images = .success(try await client.listImages())
            } catch {
                images = .failure(error)
            }
            let containers: Result<[DockerContainer], Error>
            do {
                containers = .success(try await client.listContainers(all: true))
            } catch {
                containers = .failure(error)
            }
            await MainActor.run {
                guard let self else { return }
                // Запоздалый ответ отменённого опроса (движок успели
                // выключить и включить заново) не трогает ни списки, ни
                // флаг текущего опроса.
                guard self.dockerRefreshToken == token else { return }
                if self.dockerStateGeneration == generation {
                    self.applyDockerImages(images, reason: reason)
                    self.applyDockerContainers(containers, reason: reason)
                }
                self.dockerRefreshRunning = false
                self.dockerRefreshTask = nil
                let queued = self.dockerRefreshQueuedReason
                self.dockerRefreshQueuedReason = nil
                if let queued, self.status.isReady, self.handle.current != nil,
                   !self.backgroundSuspended {
                    self.startDockerRefresh(reason: queued)
                }
            }
        }
    }

    private func invalidateDockerRefresh() {
        dockerStateGeneration &+= 1
        dockerRefreshQueuedReason = nil
        dockerRefreshTask?.cancel()
        dockerRefreshTask = nil
        dockerRefreshRunning = false
        dockerRefreshToken = UUID()
    }

    /// Краткое описание сетевой ошибки с доменом и кодом: без него
    /// «не ответил» не отличить отказ соединения (`ECONNREFUSED`) от
    /// зависшего Docker API.
    private nonisolated static func describeError(_ error: Error) -> String {
        if let registry = error as? RegistryError {
            return registry.description
        }
        if let lookup = error as? RegistryLookupError {
            return lookup.description
        }
        if let archive = error as? OCIArchiveError {
            return archive.description
        }
        if error is CancellationError {
            return "отменено"
        }
        if let client = error as? DockerClientError {
            return client.description
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return DockerErrorText.describeTransport(error)
        }
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    private func applyDockerImages(_ images: Result<[DockerImage], Error>, reason: String) {
        let list: [DockerImage]
        switch images {
        case .success(let value):
            list = value
        case .failure(let error):
            // @Published без изменения значения шлёт objectWillChange всем
            // экранам (readiness-тик опрашивает Docker каждые 3 с) — не делаем
            // этого, если флаг уже false.
            if dockerImagesKnown { dockerImagesKnown = false }
            log.warn("образы", "список образов недоступен: \(Self.describeError(error))")
            return
        }
        let changed = dockerImages != list
        let wasKnown = dockerImagesKnown
        if changed { dockerImages = list }
        if !wasKnown { dockerImagesKnown = true }
        if changed || !wasKnown { saveDockerImageCache(list) }
        let signature = list
            .map { "\($0.id)|\($0.references.sorted().joined(separator: ","))" }
            .sorted()
            .joined(separator: "|")
        guard signature != lastLoggedImagesSignature else { return }
        lastLoggedImagesSignature = signature
        log.debug("образы", "ядро (\(reason)): образов \(list.count)")
        refreshLog()
    }

    private func applyDockerContainers(_ containers: Result<[DockerContainer], Error>, reason: String) {
        let list: [DockerContainer]
        switch containers {
        case .success(let value):
            list = value
        case .failure(let error):
            if dockerContainersKnown { dockerContainersKnown = false }
            log.warn("контейнеры", "список приложений недоступен: \(Self.describeError(error))")
            return
        }
        let changed = dockerContainers != list
        let wasKnown = dockerContainersKnown
        if changed { dockerContainers = list }
        if !wasKnown { dockerContainersKnown = true }
        if changed || !wasKnown { saveDockerContainerCache(list) }
        if !startHoldDockerIDs.isEmpty {
            // Docker уже подтвердил запуск — снимаем удержание; для остальных
            // строк оно сохраняется до первого ответа со статусом running.
            let runningIDs = Set(list.filter { $0.isRunning }.map(\.id))
            startHoldDockerIDs = startHoldDockerIDs.filter { !runningIDs.contains($0.value) }
        }
        let anyRunning = list.contains { $0.isRunning }
        let transition = ContainerEngineStopFlow.runningTransition(
            sawRunning: sawRunningContainerSinceVMStart,
            anyRunning: anyRunning
        )
        switch transition {
        case .runningObserved:
            sawRunningContainerSinceVMStart = true
        case .lastRunningStopped:
            sawRunningContainerSinceVMStart = false
            if EngineLaunchMode.current == .withApp {
                log.debug("engine", "приложения остановленоы; ядро остаётся включённым")
            } else if status.isReady, handle.current != nil {
                let decision = ContainerEngineStopFlow.afterStop(
                    anyRunning: false,
                    busy: busy,
                    operationBusy: operationBusy,
                    dockerSyncing: dockerSyncing,
                    imageDownloadActive: !downloadingImageReferences.isEmpty,
                    pendingStart: !pendingStarts.isEmpty || !startingContainerIDs.isEmpty
                )
                switch decision {
                case .stopNow:
                    log.info("engine", "приложения остановленоы — выключаю ядро")
                    refreshLog()
                    stopEngine(reason: "остановлен последний контейнер")
                case .deferStop:
                    log.debug("engine", "приложения остановленоы; выключение ядра — после текущей операции")
                    deferredEngineStopReason = "остановлен последний контейнер"
                case .cancelDeferred:
                    deferredEngineStopReason = nil
                case .none:
                    break
                }
            }
        case .idle:
            break
        }
        let signature = list
            .map { item in
                let names = item.names.sorted().joined(separator: ",")
                let ports = item.ports
                    .map { "\($0.privatePort):\($0.publicPort ?? 0):\($0.type)" }
                    .sorted()
                    .joined(separator: ",")
                return "\(item.id)|\(item.state)|\(names)|\(item.image)|\(ports)"
            }
            .sorted()
            .joined(separator: "|")
        if signature != lastLoggedContainersSignature {
            lastLoggedContainersSignature = signature
            let running = list.filter { $0.isRunning }.map(\.displayName)
            let summary: String
            if list.isEmpty {
                summary = "пусто"
            } else if running.isEmpty {
                summary = "всего \(list.count), запущенных нет"
            } else {
                summary = "запущено \(running.count) (\(running.joined(separator: ", "))), всего \(list.count)"
            }
            log.debug("контейнеры", "приложения (\(reason)): \(summary)")
            refreshLog()
        }
        syncHostForwards(for: list)
    }

    /// Проброс портов опубликованных контейнеров с устройства в гостя. После
    /// холодной загрузки и восстановления снапшота таблица hostfwd у QEMU
    /// пустая (кроме служебных портов Docker API), поэтому её нужно собрать
    /// заново по живому списку контейнеров. Пробрасываются только порты
    /// реально запущенных контейнеров: остановленным и ожидающим порты не
    /// нужны, а лишние слушающие порты на устройстве только мешают.
    private func syncHostForwards(for containers: [DockerContainer]) {
        guard let instance = handle.current, QEMU.isAlive(instance) else { return }
        var reserved: Set<Int> = Set([
            Int(SteadConfig.Ports.hostDocker),
            Int(SteadConfig.Ports.hostMonitor),
            Int(SteadConfig.Ports.hostControl),
        ])
        // Зарезервированные порты гостя (Docker API 2375, управление 2376 и 2377)
        // не пробрасываем никогда, даже если контейнер создан в обход приложения:
        // hostfwd на этот порт открыл бы API движка снаружи.
        reserved.formUnion(SteadConfig.Ports.reserved.map(Int.init))
        // Порт -> адрес привязки на устройстве. Если контейнер есть в локальных
        // записях, адрес берётся из его `lanAccess`; у контейнеров из Docker
        // API/группы — из переключателя (по умолчанию выключен, только
        // 127.0.0.1). `HostIP` из ответа Docker на устройство не влияет: наружу
        // публикуется только при явно включённом `lanAccess` или доступе
        // группы (групповой переключатель приоритетнее индивидуального).
        // Протокол учитывается: `8080/tcp` и `8080/udp` — разные пробросы,
        // оба могут существовать одновременно (UDP — для DNS, игровых и
        // прочих серверов; протокол в hostfwd QEMU: `tcp:`/`udp:`).
        var wanted: [HostForwardKey: String] = [:]
        for container in containers where container.isRunning {
            let local = localContainers.first { item in
                item.dockerID == container.id
            }
            let individual = local?.lanAccess
                ?? storedLanAccessOverride(dockerID: container.id, name: container.displayName)
                ?? false
            let group = groupLanGroup(named: local?.groupID)
            let lan = ContainerNetworkAccess.effective(individual: individual, group: group)
            for port in container.ports {
                guard let publicPort = port.publicPort, !reserved.contains(publicPort) else { continue }
                let proto = port.type.lowercased()
                guard proto == "tcp" || proto == "udp" else { continue }
                wanted[HostForwardKey(port: publicPort, proto: proto)] = ContainerLanAccessFlow.bindAddress(lanAccess: lan)
            }
        }
        var added: [String] = []
        var removed: [String] = []
        var rebound: [String] = []
        for key in Set(wanted.keys).subtracting(forwardedPorts).sorted() {
            let bind = wanted[key] ?? "0.0.0.0"
            let rule = "\(key.proto):\(bind):\(key.port)-:\(key.port)"
            if QEMU.addForward(instance, rule: rule) == 0 {
                forwardedPorts.insert(key)
                forwardedBindAddresses[key] = bind
                warnedForwardPorts.remove(key)
                added.append(bind == "127.0.0.1"
                    ? "\(key.label) (127.0.0.1, только это устройство)"
                    : "\(key.label) (0.0.0.0, LAN и это устройство)")
            } else if warnedForwardPorts.insert(key).inserted {
                log.warn("порты", "проброс порта \(key.label) не добавлен: \(QEMU.lastError)")
            }
        }
        let stale = forwardedPorts.subtracting(wanted.keys)
        for key in stale.sorted() {
            let bind = forwardedBindAddresses[key] ?? "0.0.0.0"
            let rule = "\(key.proto):\(bind):\(key.port)"
            if QEMU.removeForward(instance, rule: rule) == 0 {
                removed.append(key.label)
            }
            forwardedPorts.remove(key)
            forwardedBindAddresses.removeValue(forKey: key)
            warnedForwardPorts.remove(key)
        }
        for key in Set(wanted.keys).intersection(forwardedPorts).sorted() {
            let newBind = wanted[key] ?? "0.0.0.0"
            let oldBind = forwardedBindAddresses[key] ?? "0.0.0.0"
            guard oldBind != newBind else { continue }
            _ = QEMU.removeForward(instance, rule: "\(key.proto):\(oldBind):\(key.port)")
            let rule = "\(key.proto):\(newBind):\(key.port)-:\(key.port)"
            if QEMU.addForward(instance, rule: rule) == 0 {
                forwardedBindAddresses[key] = newBind
                rebound.append("\(key.label) (\(oldBind)→\(newBind))")
            } else {
                // Старое правило стараемся вернуть, чтобы не потерять проброс.
                if QEMU.addForward(instance, rule: "\(key.proto):\(oldBind):\(key.port)-:\(key.port)") != 0 {
                    forwardedPorts.remove(key)
                    forwardedBindAddresses.removeValue(forKey: key)
                }
                log.warn("порты", "переоформление проброса \(key.label) на \(newBind) не удалось: \(QEMU.lastError)")
            }
        }
        if !added.isEmpty || !removed.isEmpty || !rebound.isEmpty {
            var parts: [String] = []
            if !added.isEmpty { parts.append("добавлены \(added.joined(separator: ", "))") }
            if !removed.isEmpty { parts.append("сняты \(removed.joined(separator: ", "))") }
            if !rebound.isEmpty { parts.append("переоформлены \(rebound.joined(separator: ", "))") }
            log.info("порты", "пробросы портов (\(parts.joined(separator: "; ")))")
            refreshLog()
        }
    }

    /// Ключ UserDefaults с реестрами без входа (адрес + «Без TLS»): это не
    /// секреты, в Keychain им нечего делать. Формат — JSON `[host: allowInsecure]`.
    private static let anonymousRegistriesDefaultsKey = "stead.anonymousRegistries.v1"

    private func anonymousRegistrySettings() -> [String: Bool] {
        guard let data = UserDefaults.standard.data(forKey: Self.anonymousRegistriesDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: Bool].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func storeAnonymousRegistrySettings(_ map: [String: Bool]) {
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.anonymousRegistriesDefaultsKey)
        } else if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: Self.anonymousRegistriesDefaultsKey)
        }
    }

    /// Ключ UserDefaults с порядком реестров (JSON `[host]`).
    private func storedRegistryOrder() -> [String] {
        guard let data = UserDefaults.standard.data(forKey: RegistryPriority.defaultsKey),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return decoded
    }

    private func storeRegistryOrder(_ order: [String]) {
        if order.isEmpty {
            UserDefaults.standard.removeObject(forKey: RegistryPriority.defaultsKey)
        } else if let data = try? JSONEncoder().encode(order) {
            UserDefaults.standard.set(data, forKey: RegistryPriority.defaultsKey)
        }
    }

    /// Снимок настроек поиска образов для фоновых задач (порядок реестров,
    /// учётные данные из Keychain, «Без TLS»).
    private func registrySearchContext() -> RegistrySearchContext {
        let context = RegistrySearchContext(
            orderedHosts: registryOrder,
            credentials: registryCredentials,
            insecureHosts: Set(anonymousRegistrySettings().filter { $0.value }.keys)
        )
        return context
    }

    /// Перечитать список сохранённых реестров: Keychain плюс реестры без входа.
    /// Список упорядочен по `registryOrder` (Docker Hub всегда в списке, даже
    /// без входа), порядок сохраняется в UserDefaults.
    func refreshRegistryAccounts() {
        var accounts = registryCredentials.accounts()
        let knownHosts = Set(accounts.map(\.host))
        for (host, allowInsecure) in anonymousRegistrySettings() where !knownHosts.contains(host) {
            accounts.append(
                RegistryAccount(
                    host: host,
                    login: "",
                    maskedToken: "",
                    isDockerHub: false,
                    allowInsecure: allowInsecure
                )
            )
        }
        let order = RegistryPriority.orderedHosts(
            available: accounts.map(\.host),
            saved: storedRegistryOrder()
        )
        if order != storedRegistryOrder() {
            storeRegistryOrder(order)
        }
        registryOrder = order
        let indexByHost = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        accounts.sort { lhs, rhs in
            let li = indexByHost[lhs.host] ?? Int.max
            let ri = indexByHost[rhs.host] ?? Int.max
            if li != ri { return li < ri }
            return lhs.host < rhs.host
        }
        registryAccounts = accounts
    }

    /// Задать порядок реестров (верхний — приоритетный). Возвращает `nil` при
    /// успехе или текст ошибки. UI двигает строки, включая Docker Hub.
    @discardableResult
    func reorderRegistries(_ hosts: [String]) async -> String? {
        let canonical = hosts.map { RegistryPriority.canonicalHost($0) }
        let current = Set(registryOrder)
        let requested = Set(canonical)
        guard requested == current, canonical.count == hosts.count else {
            return "список реестров изменился — обновите экран"
        }
        guard canonical != registryOrder else { return nil }
        storeRegistryOrder(canonical)
        refreshRegistryAccounts()
        log.debug("реестры", "порядок поиска образов: \(registryOrder.joined(separator: " → "))")
        refreshLog()
        return nil
    }

    /// Переставить реестры местами (вызов для SwiftUI `.onMove`): индексы
    /// относятся к `registryOrder`. Возвращает `nil` при успехе или текст
    /// ошибки.
    @discardableResult
    func moveRegistry(fromOffsets source: IndexSet, toOffset destination: Int) async -> String? {
        let moved = RegistryPriority.moved(
            registryOrder,
            fromOffsets: source,
            toOffset: destination
        )
        return await reorderRegistries(moved)
    }

    /// Текст ошибки входа для экрана: единый и без привязки к конкретному
    /// реестру (провайдеру). Конкретные причины (лимит, недоступность,
    /// неожиданный ответ) показываем как есть, а любую ошибку учётных данных —
    /// общим текстом про логин, токен и его права.
    private func registryVerificationMessage(for error: RegistryVerificationError) -> String {
        switch error {
        case .rateLimited, .unreachable, .unexpectedStatus:
            return error.description
        default:
            return "Неверный логин или токен, либо у токена недостаточно прав"
        }
    }

    /// Проверить вход запросом `GET /v2/` с Basic и сохранить в Keychain.
    /// Возвращает `nil` при успехе или понятный текст ошибки для экрана.
    /// Токен не пишется в журнал и не возвращается в UI.
    @discardableResult
    func saveRegistryCredential(
        server: String,
        login: String,
        token: String,
        allowInsecure: Bool = false
    ) async -> String? {
        let serverText = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RegistryCredentials.isValidServer(serverText) else {
            return "Укажите адрес реестра, например registry.example.com или 10.0.0.5:5000"
        }
        let loginText = login.trimmingCharacters(in: .whitespacesAndNewlines)
        var tokenText = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = RegistryCredentials.host(for: serverText)
        let storedCredential = registryCredentials.credentials(for: host)
        // Логин и токен необязательны: реестр без входа сохраняем как запись
        // «адрес + Без TLS», образы из него качаются анонимно (так работает
        // ghcr.io для публичных образов). Docker Hub без входа не сохраняем —
        // у него своя карточка и вход нужен только ради лимита.
        if loginText.isEmpty && tokenText.isEmpty {
            // Сохранённый вход не затираем пустой формой: удалить его можно
            // только явной кнопкой «Удалить».
            if let storedCredential, !storedCredential.login.isEmpty {
                return "Укажите логин — или удалите вход кнопкой «Удалить»"
            }
            if RegistryCredentials.isDockerHub(host) {
                return "Для Docker Hub укажите логин и токен"
            }
            do {
                try registryCredentials.remove(server: serverText)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? "не удалось сохранить реестр"
                log.warn("реестры", "сохранение реестра без входа \(host) не удалось: \(message)")
                return message
            }
            var map = anonymousRegistrySettings()
            map[host] = allowInsecure
            storeAnonymousRegistrySettings(map)
            refreshRegistryAccounts()
            log.info("реестры", "реестр сохранён без входа: \(host)")
            return nil
        }
        guard !loginText.isEmpty else { return "Укажите логин — или оставьте оба поля входа пустыми" }
        // Пустое поле токена при редактировании сохранённого входа означает
        // «оставить прежний токен»: в UI токен не возвращается, только маска.
        var reusedStoredToken = false
        if tokenText.isEmpty, let storedCredential, !storedCredential.token.isEmpty {
            tokenText = storedCredential.token
            reusedStoredToken = true
        }
        guard !tokenText.isEmpty else { return "Укажите токен" }
        let credentials = RegistryCredentials(
            server: serverText,
            login: loginText,
            token: tokenText,
            allowInsecure: allowInsecure
        )
        // Если логин и токен не менялись, повторно проверять вход не нужно
        // (например, при смене только «Без TLS»). Сменили логин со старым
        // токеном — проверяем новую пару.
        if !(reusedStoredToken && storedCredential?.login == loginText) {
            do {
                try await RegistryCredentialVerifier(
                    transport: URLSessionRegistryTransport()
                ).verify(credentials)
            } catch let error as RegistryVerificationError {
                log.warn("реестры", "проверка входа в \(credentials.host) не прошла: \(error.description)")
                return registryVerificationMessage(for: error)
            } catch {
                return "не удалось проверить вход: \(error.localizedDescription)"
            }
        }
        do {
            try registryCredentials.save(credentials)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "не удалось сохранить вход"
            log.warn("реестры", "сохранение входа в \(credentials.host) не удалось: \(message)")
            return message
        }
        var anonymousMap = anonymousRegistrySettings()
        if anonymousMap.removeValue(forKey: credentials.host) != nil {
            storeAnonymousRegistrySettings(anonymousMap)
        }
        refreshRegistryAccounts()
        log.info("реестры", "вход сохранён: \(credentials.host) — \(loginText)")
        return nil
    }

    /// Удалить сохранённый вход или реестр без входа. Возвращает `nil` при
    /// успехе или текст ошибки.
    @discardableResult
    func removeRegistryCredential(server: String) -> String? {
        let host = RegistryCredentials.host(for: server)
        var anonymousMap = anonymousRegistrySettings()
        let removedAnonymous = anonymousMap.removeValue(forKey: host) != nil
        if removedAnonymous {
            storeAnonymousRegistrySettings(anonymousMap)
        }
        do {
            try registryCredentials.remove(server: server)
        } catch {
            if removedAnonymous {
                refreshRegistryAccounts()
                return nil
            }
            let message = (error as? LocalizedError)?.errorDescription ?? "не удалось удалить вход"
            log.warn("реестры", "удаление входа в \(host) не удалось: \(message)")
            return message
        }
        refreshRegistryAccounts()
        log.info("реестры", removedAnonymous ? "реестр без входа удалён: \(host)" : "вход удалён: \(host)")
        return nil
    }

    /// Скачать образ напрямую из реестра в OCI-хранилище на устройстве: это не
    /// требует Docker. При выключенной ВМ образ сразу раскладывается в
    /// containerd на images.img силами iPhone; гость для этого не запускается.
    /// Учётные данные берутся из Keychain.
    func downloadImage(reference rawReference: String) {
        guard canLocalOperate else { return }
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else {
            operationError = "введите имя образа, например nextcloud:29"
            return
        }
        guard imageDownloadTask == nil else {
            operationError = loc("Сейчас скачивается образ %@ — дождитесь окончания или отмените", imageDownloadReference ?? "—")
            return
        }
        operationError = nil
        cancelledImageDownloadReference = nil
        pullDebugPhase = nil
        pullDebugLayers = -1
        pullProgress = DockerPullProgress(statusText: "получаю описание образа")
        operationStage = "скачиваю \(reference)"
        downloadingImageReferences = ImageDownloadState.started(reference)
        if imageDownloadReference != reference {
            imageDownloadReference = reference
        }
        let initialHost = initialImageDownloadHost(for: reference)
        if imageDownloadRegistryHost != initialHost {
            imageDownloadRegistryHost = initialHost
        }
        let layout = localStore.layout
        let paths = self.paths
        let log = self.log
        let registryCredentials = self.registryCredentials
        let anonymousInsecureHosts = Set(anonymousRegistrySettings().filter { $0.value }.keys)
        let registryOrder = self.registryOrder
        let pendingCleanup = (try? localStore.pendingDeletes()) ?? PendingDeletes()
        let pendingRemovals = pendingCleanup.imageReferences
        let pendingContainerRemovals = pendingCleanup.containerIDs
        let token = ImageDownloadToken()
        imageDownloadToken = token
        log.info("образы", "скачиваю образ \(reference) из реестра")
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let client = RegistryClient(
                transport: URLSessionRegistryTransport(),
                availableBytes: { Self.availableDiskBytes() },
                credentials: registryCredentials,
                insecureHosts: anonymousInsecureHosts
            )
            var pulledReference: String?
            var hadImageBefore = false
            var preparedInContainerd = false
            do {
                // Образ ищется во всех реестрах по приоритету (верхний в
                // списке — главный), берётся первый, где он доступен.
                let resolved = try await RegistrySearch.resolve(
                    reference: reference,
                    orderedHosts: registryOrder,
                    client: client,
                    log: { message in log.info("образы", message) }
                )
                let targetReference = resolved.reference
                let resolvedHost = RegistryPriority.canonicalHost(resolved.host)
                await MainActor.run { [weak self] in
                    guard let self, self.imageDownloadToken === token, !token.isCancelled else { return }
                    if self.imageDownloadReference != reference {
                        self.imageDownloadReference = reference
                    }
                    if self.imageDownloadRegistryHost != resolvedHost {
                        self.imageDownloadRegistryHost = resolvedHost
                    }
                }
                pulledReference = targetReference
                hadImageBefore = (try? layout.image(reference: targetReference)) != nil
                let stored = try await client.pull(reference: targetReference, into: layout) { progress in
                    let mapped = Self.mapPullProgress(progress)
                    Task { @MainActor in
                        guard let self, self.imageDownloadToken === token, !token.isCancelled else { return }
                        self.pullProgress = mapped
                        if self.pullDebugPhase != progress.phase || self.pullDebugLayers != progress.layersDone {
                            self.pullDebugPhase = progress.phase
                            self.pullDebugLayers = progress.layersDone
                            log.debug(
                                "образы",
                                "скачиваю \(targetReference): \(progress.phase) · \(progress.downloadedBytes)/\(progress.totalBytes) Б · слоёв \(progress.layersDone)/\(progress.layersKnown)"
                            )
                        }
                    }
                }
                if token.isCancelled || Task.isCancelled {
                    if !hadImageBefore { try? layout.removeImage(reference: stored.reference) }
                    layout.cleanTemporaryFiles()
                    throw CancellationError()
                }
                // images.img можно править только когда гость точно не исполняется.
                // Пока образ качался, пользователь мог запустить другой контейнер
                // и включить ВМ: тогда образ остаётся в OCI-раскладе и попадёт в
                // containerd при штатном выключении ВМ (stopEngine синхронизирует
                // раскладку). Если ВМ выключена, раскидываем сразу; operationBusy
                // на этот короткий шаг забираем сами и ждём, если его заняла
                // другая операция (например, удаление контейнера).
                var waitLogged = false
                while true {
                    if token.isCancelled || Task.isCancelled {
                        throw CancellationError()
                    }
                    let step = await MainActor.run { [weak self] () -> (offline: Bool, claimed: Bool) in
                        guard let self else { return (false, false) }
                        guard !self.busy, self.localVolumeDiskAvailable else { return (false, false) }
                        if self.operationBusy || self.dockerSyncing { return (true, false) }
                        self.operationBusy = true
                        self.operationStage = "готовлю образ на устройстве"
                        let previous = self.pullProgress
                        self.pullProgress = DockerPullProgress(
                            downloadedBytes: previous?.downloadedBytes ?? 0,
                            totalBytes: previous?.totalBytes ?? 0,
                            fraction: previous?.fraction ?? 0,
                            layersDone: previous?.layersDone ?? 0,
                            layersKnown: previous?.layersKnown ?? 0,
                            statusText: "раскладываю образ на устройстве"
                        )
                        return (true, true)
                    }
                    if !step.offline {
                        log.debug("образы", "образ \(reference) сохранён на устройстве (ВМ работает)")
                        break
                    }
                    if step.claimed {
                        do {
                            let syncReport = try ContainerdStore.sync(
                                imagesDisk: paths.imagesDisk,
                                layout: layout,
                                removing: pendingRemovals,
                                removingContainers: pendingContainerRemovals,
                                isCancelled: { token.isCancelled },
                                log: { message in log.info("образы", message) }
                            )
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                self.operationBusy = false
                                if self.operationStage == "готовлю образ на устройстве" {
                                    self.operationStage = "скачиваю \(reference)"
                                }
                            }
                            log.info(
                                "образы",
                                "образ подготовлен: новых слоёв \(syncReport.addedLayers), изменено \(syncReport.changed)"
                            )
                            preparedInContainerd = true
                        } catch {
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                self.operationBusy = false
                                if self.operationStage == "готовлю образ на устройстве" {
                                    self.operationStage = "скачиваю \(reference)"
                                }
                            }
                            throw error
                        }
                        break
                    }
                    if !waitLogged {
                        waitLogged = true
                        log.debug("образы", "образ \(reference) скачан; жду окончания другой операции")
                    }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                if token.isCancelled || Task.isCancelled {
                    if !preparedInContainerd, !hadImageBefore {
                        try? layout.removeImage(reference: stored.reference)
                    }
                    layout.cleanTemporaryFiles()
                    throw CancellationError()
                }
                // Раскладку в containerd сделал не iPhone (ВМ работает):
                // образ отдаётся в ядро, гость раскладывает слои сам.
                let needsGuestImport = !preparedInContainerd
                let storedReference = stored.reference
                await MainActor.run {
                    guard let self, self.imageDownloadToken === token else { return }
                    self.imageDownloadTask = nil
                    self.imageDownloadToken = nil
                    self.pendingStartImagePreparation = nil
                    ImageDownloadState.finish(reference, active: &self.downloadingImageReferences)
                    if self.imageDownloadReference == reference {
                        self.imageDownloadReference = nil
                    }
                    if self.imageDownloadRegistryHost != nil {
                        self.imageDownloadRegistryHost = nil
                    }
                    self.loadLocalState()
                    let size = ByteCountFormatter.string(fromByteCount: stored.sizeBytes, countStyle: .file)
                    log.info("образы", "образ скачан: \(stored.reference) · \(size) · \(stored.digest)")
                    if self.operationStage == "скачиваю \(reference)"
                        || self.operationStage == "готовлю образ на устройстве" {
                        self.operationStage = ""
                    }
                    if self.downloadingImageReferences.isEmpty {
                        self.pullProgress = DockerPullProgress(
                            downloadedBytes: stored.sizeBytes,
                            totalBytes: stored.sizeBytes,
                            fraction: 1,
                            statusText: "скачано на устройство"
                        )
                    }
                    self.refreshLog()
                    if self.status.isReady, self.handle.current != nil {
                        if needsGuestImport, !self.busy, !self.operationBusy, !self.dockerSyncing {
                            // ВМ работает: образ готовит гость (`POST /images/load`),
                            // а не ждём выключения ВМ. Синхронизацию запустит
                            // refreshDocker после импорта.
                            self.importDeviceImageInGuest(reference: storedReference, waitingRowID: nil)
                        } else {
                            self.syncWithDocker(reason: "после скачивания образа")
                        }
                    } else {
                        self.offlineImageFailures.remove(ImageName.key(reference))
                        // Ядро выключено: остальные отложенные запуски сначала
                        // готовят свой образ на устройстве, и только потом
                        // включается ядро.
                        self.resumePendingStartsWhileEngineOff()
                    }
                    self.stopEngineWhenIdleIfNeeded()
                }
            } catch {
                let lookupError = error as? RegistryLookupError
                let registryError = lookupError?.error ?? (error as? RegistryError)
                let message = registryError?.description ?? String(describing: error)
                let cancelled = token.isCancelled || Self.isCancellationError(error)
                await MainActor.run {
                    guard let self, self.imageDownloadToken === token else { return }
                    let preparation = self.pendingStartImagePreparation
                    self.pendingStartImagePreparation = nil
                    self.imageDownloadTask = nil
                    self.imageDownloadToken = nil
                    ImageDownloadState.finish(reference, active: &self.downloadingImageReferences)
                    if self.imageDownloadReference == reference {
                        self.imageDownloadReference = nil
                    }
                    if self.imageDownloadRegistryHost != nil {
                        self.imageDownloadRegistryHost = nil
                    }
                    if self.operationStage == "скачиваю \(reference)"
                        || self.operationStage == "готовлю образ на устройстве"
                        || self.operationStage == "отменяю скачивание" {
                        self.operationStage = ""
                    }
                    self.pullProgress = nil
                    if let preparation, ImageName.same(preparation.reference, reference) {
                        // Запуск контейнера не должен остаться в «стартует»:
                        // без образа он не начнётся, повтор — по ▶.
                        self.pendingStarts.remove(rowID: preparation.rowID, keys: [preparation.localID])
                        self.startAttemptIDs.removeValue(forKey: preparation.rowID)
                        self.startingContainerIDs.remove(preparation.rowID)
                        self.startHoldDockerIDs.removeValue(forKey: preparation.rowID)
                        if let localID = preparation.localID {
                            self.startAttemptIDs.removeValue(forKey: localID)
                            self.startingContainerIDs.remove(localID)
                            self.startHoldDockerIDs.removeValue(forKey: localID)
                        }
                        self.loadLocalState()
                    }
                    if cancelled {
                        self.operationError = nil
                        // Отменённый образ не остаётся «скачанным»: если
                        // раскладка в containerd не успела завершиться, убираем
                        // копию из OCI-расклада (снапшоты откачены отменой sync).
                        if !preparedInContainerd, !hadImageBefore, let pulledReference {
                            try? layout.removeImage(reference: pulledReference)
                        }
                        layout.cleanTemporaryFiles()
                        log.info("образы", "скачивание \(reference) отменено")
                        self.offlineImageFailures.insert(ImageName.key(reference))
                        self.dropPendingStarts(forFailedImage: reference)
                        self.refreshLog()
                        self.resumePendingStartsWhileEngineOff()
                        self.stopEngineWhenIdleIfNeeded()
                        return
                    }
                    if !cancelled {
                        // Скачивание могло успеть зарегистрировать образ в
                        // OCI-раскладе, а раскладка в containerd — упасть.
                        // Не оставляем такой образ «доступным офлайн», иначе
                        // следующий ▶ решит, что он уже на устройстве, и
                        // попытается запустить контейнер без снапшота.
                        if let pulledReference, !hadImageBefore {
                            try? layout.removeImage(reference: pulledReference)
                        }
                        layout.cleanTemporaryFiles()
                    }
                    self.operationError = message
                    self.offlineImageFailures.insert(ImageName.key(reference))
                    self.dropPendingStarts(forFailedImage: reference)
                    self.refreshLog()
                    self.resumePendingStartsWhileEngineOff()
                    self.stopEngineWhenIdleIfNeeded()
                    log.error("образы", "скачивание \(reference) не удалось: \(message)")
                }
            }
        }
        imageDownloadTask = task
    }

    /// Отменить текущее скачивание образа. Недокачанные файлы и регистрация
    /// убираются, ошибка «отменено» не показывается, повторное скачивание
    /// работает. UI вызывает по кнопке «Отменить» в баннере прогресса.
    func cancelImageDownload() {
        let hasOffline = imageDownloadToken != nil && imageDownloadTask != nil
        let hasGuest = activeGuestImageJob != nil || !queuedGuestImageJobs.isEmpty
        guard hasOffline || hasGuest else { return }
        // Отмена должна дойти и до цикла «создать и запустить»: иначе он
        // видит, что образ не готов, и тут же запускает скачивание заново.
        if let preparation = pendingStartImagePreparation, let localID = preparation.localID {
            cancelledAfterCreateLocalIDs.insert(localID)
        }
        if let reference = imageDownloadReference {
            cancelledImageDownloadReference = reference
        } else if let active = activeGuestImageJob {
            cancelledImageDownloadReference = active.reference
        } else if let first = queuedGuestImageJobs.first {
            cancelledImageDownloadReference = first.reference
        }
        if hasOffline, let token = imageDownloadToken {
            // Только просим задачу остановиться. Флаги скачивания, временные
            // файлы и registry-подсказки убирает сама задача при выходе: если
            // сбросить их и почистить каталог раньше, новая загрузка могла
            // начаться поверх ещё пишущейся.
            token.cancel()
            imageDownloadTask?.cancel()
            pullDebugPhase = nil
            pullDebugLayers = -1
        }
        let reference = imageDownloadReference
        if let active = activeGuestImageJob {
            cancelGuestImageJob(active)
        } else if !queuedGuestImageJobs.isEmpty {
            for job in queuedGuestImageJobs {
                cancelGuestImageJob(job)
            }
        }
        pullProgress = nil
        operationError = nil
        operationStage = "отменяю скачивание"
        if hasOffline {
            log.info("образы", "отменяю скачивание образа")
        } else if let reference {
            log.info("образы", "отменяю подготовку образа: \(reference)")
        }
        refreshLog()
    }

    func cancelDownloadImage() {
        cancelImageDownload()
    }

    private nonisolated static func isCancellationError(_ error: Error) -> Bool {
        RequestCancellation.isCancellation(error)
    }

    private nonisolated static func availableDiskBytes() -> Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private nonisolated static func mapPullProgress(_ progress: PullProgress) -> DockerPullProgress {
        let phase: String
        switch progress.phase {
        case .starting: phase = "получаю манифест"
        case .downloading: phase = "скачиваю слои"
        case .extracting: phase = "распаковываю"
        case .verifying: phase = "проверяю sha256"
        case .registering: phase = "сохраняю образ"
        }
        var parts = ["\(phase)"]
        if progress.activeLayers > 1 {
            parts.append("параллельно слоёв: \(progress.activeLayers)")
        }
        if progress.bytesPerSecond > 0 {
            parts.append(String(format: "%.1f МБ/с", progress.bytesPerSecond / 1_048_576))
        }
        if let remaining = progress.secondsRemaining {
            parts.append("осталось ~\(remaining) с")
        }
        return DockerPullProgress(
            downloadedBytes: progress.downloadedBytes,
            totalBytes: progress.totalBytes,
            fraction: progress.fraction,
            layersDone: progress.layersDone,
            layersKnown: progress.layersKnown,
            statusText: parts.joined(separator: " · ")
        )
    }

    func clearOperationError() {
        operationError = nil
    }

    /// Создать контейнер из локального образа с пробросом порта на устройство
    /// (порт устройства = порт, опубликованный Docker в госте). Контейнер не
    /// запускается: запуск — отдельной кнопкой ▶ у строки контейнера.
    func createContainer(
        image rawImage: String,
        name rawName: String,
        containerPort rawContainerPort: String,
        hostPort rawHostPort: String,
        command rawCommand: String,
        arguments rawArguments: String = "",
        environment rawEnvironment: String = "",
        shmSizeMB rawShmSizeMB: String = "",
        mounts: [ContainerMount] = [],
        ports rawPorts: [PortMapping] = [],
        lanAccess: Bool = false,
        autoStart: Bool = false,
        restartPolicy: ContainerRestartPolicy = ContainerRestartPolicy(),
        memoryLimitMB: Int? = nil,
        nanoCpus: Int64? = nil,
        user rawUser: String = "",
        privileged: Bool = false,
        labels: [String: String] = [:],
        groupID: String? = nil,
        logConfig: ContainerLogConfig = ContainerLogConfig(),
        entrypoint rawEntrypoint: String = "",
        hostname rawHostname: String = "",
        workingDir rawWorkingDir: String = "",
        extraHosts rawExtraHosts: [String] = [],
        dns rawDns: [String] = [],
        dnsSearch rawDnsSearch: [String] = [],
        dnsOptions rawDnsOptions: [String] = [],
        capAdd rawCapAdd: [String] = [],
        capDrop rawCapDrop: [String] = [],
        devices rawDevices: [ContainerDevice] = [],
        readonlyRootfs: Bool = false,
        pidsLimit: Int? = nil,
        ulimits rawUlimits: [ContainerUlimit] = [],
        memorySwapMB: Int? = nil,
        cpuShares: Int? = nil,
        stopSignal rawStopSignal: String = "",
        stopTimeout: Int? = nil,
        healthcheck rawHealthcheck: ContainerHealthcheck? = nil,
        initProcess: Bool = false,
        exposedPorts rawExposedPorts: [PortMapping] = [],
        tty: Bool = false,
        ipcMode rawIpcMode: String = "",
        pidMode rawPidMode: String = "",
        networkMode rawNetworkMode: String = ""
    ) {
        guard canLocalOperate else { return }
        let image = rawImage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty else {
            operationError = "укажите образ, из которого создать приложение"
            return
        }
        let environment: [String]
        do {
            environment = try ContainerEnvironment.parse(rawEnvironment)
        } catch {
            operationError = String(describing: error)
            return
        }
        let containerPortText = rawContainerPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostPortText = rawHostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        var ports = rawPorts
        if ports.isEmpty {
            // Протокол можно указать суффиксом, как в docker run: `53/udp`;
            // без суффикса порт TCP. UI передаёт готовый `PortMapping` в
            // `rawPorts`, а суффикс держит совместимость строкового вызова.
            var portNumber = containerPortText
            var portProtocol = "tcp"
            if let slash = containerPortText.firstIndex(of: "/") {
                portNumber = String(containerPortText[..<slash]).trimmingCharacters(in: .whitespacesAndNewlines)
                let suffix = String(containerPortText[containerPortText.index(after: slash)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !suffix.isEmpty {
                    portProtocol = suffix
                }
            }
            let containerPort = Int(portNumber)
            let hostPort = Int(hostPortText)
            if portNumber.isEmpty != hostPortText.isEmpty {
                operationError = "для проброса порта укажите оба порта: приложения и устройства"
                return
            }
            if let containerPort, containerPort < 1 || containerPort > 65535 {
                operationError = "порт приложения должен быть от 1 до 65535"
                return
            }
            if containerPort == nil && hostPort != nil {
                operationError = "для проброса порта укажите оба порта"
                return
            }
            if let containerPort {
                ports = [PortMapping(hostPort: hostPort, containerPort: containerPort, protocol: portProtocol)]
            }
        }
        if let error = ContainerPortRules.validationError(
            ports: ports,
            reservedPorts: Self.reservedHostPorts(),
            reservedDescription: Self.reservedHostPortsDescription()
        ) {
            operationError = error
            return
        }
        var cleanMounts: [ContainerMount] = []
        for mount in mounts {
            let rawVolume = mount.volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let internalVolume = volumeInternalName(forDisplayName: rawVolume) else {
                operationError = rawVolume.isEmpty
                    ? "укажите имя тома для монтирования"
                    : "том «\(rawVolume)» не найден"
                return
            }
            cleanMounts.append(ContainerMount(
                volumeName: internalVolume,
                containerPath: mount.containerPath.trimmingCharacters(in: .whitespacesAndNewlines),
                readOnly: mount.readOnly
            ))
        }
        if let error = Self.mountsValidationError(cleanMounts) {
            operationError = error
            return
        }
        if let memoryLimitMB, memoryLimitMB < 16 || memoryLimitMB > 65_536 {
            operationError = "лимит памяти должен быть от 16 до 65536 МБ"
            return
        }
        if let nanoCpus, nanoCpus < 1_000_000 || nanoCpus > 16_000_000_000 {
            operationError = "лимит процессора должен быть от 0.001 до 16 CPU"
            return
        }
        let cleanUser = rawUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanUser.contains(where: { $0.isWhitespace }) {
            operationError = "имя пользователя не должно содержать пробелы"
            return
        }
        let cleanLogConfig = ContainerLogConfig(
            driver: logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "json-file" : logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines),
            maxSize: logConfig.maxSize?.trimmingCharacters(in: .whitespacesAndNewlines),
            maxFile: logConfig.maxFile
        )
        if let maxFile = cleanLogConfig.maxFile, maxFile < 1 || maxFile > 100 {
            operationError = "число файлов журнала должно быть от 1 до 100"
            return
        }
        let entrypointText = rawEntrypoint.trimmingCharacters(in: .whitespacesAndNewlines)
        var entrypoint: [String]?
        if !entrypointText.isEmpty {
            do {
                entrypoint = try ContainerCommandLine.parse(entrypointText)
            } catch {
                operationError = String(describing: error)
                return
            }
        }
        let cleanHostname = rawHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWorkingDir = rawWorkingDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExtraHosts = Self.cleanedRunList(rawExtraHosts)
        let cleanDns = Self.cleanedRunList(rawDns)
        let cleanDnsSearch = Self.cleanedRunList(rawDnsSearch)
        let cleanDnsOptions = Self.cleanedRunList(rawDnsOptions)
        let cleanCapAdd = Self.normalizedCapabilityList(rawCapAdd)
        let cleanCapDrop = Self.normalizedCapabilityList(rawCapDrop)
        let cleanDevices = rawDevices.map { device in
            let target = device.containerPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ContainerDevice(
                hostPath: device.hostPath.trimmingCharacters(in: .whitespacesAndNewlines),
                containerPath: (target?.isEmpty ?? true) ? nil : target,
                permissions: device.permissions.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
        }
        let cleanUlimits = rawUlimits.map { limit in
            ContainerUlimit(
                name: limit.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                soft: limit.soft,
                hard: limit.hard
            )
        }
        let cleanStopSignal = rawStopSignal.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedStopSignal = cleanStopSignal.isEmpty
            ? nil : (ContainerRunRules.normalizedSignal(cleanStopSignal) ?? cleanStopSignal)
        let cleanHealthcheck = Self.normalizedHealthcheck(rawHealthcheck)
        let cleanExposedPorts = rawExposedPorts.map { mapping in
            let proto = mapping.protocol.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return PortMapping(
                hostPort: mapping.hostPort,
                containerPort: mapping.containerPort,
                protocol: proto.isEmpty ? "tcp" : proto
            )
        }
        if let error = ContainerRunRules.exposeValidationError(cleanExposedPorts) {
            operationError = error
            return
        }
        let cleanIpcMode = rawIpcMode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPidMode = rawPidMode.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNetworkMode = rawNetworkMode.trimmingCharacters(in: .whitespacesAndNewlines)
        let flagErrors = ContainerRunRules.unsupportedFlagErrors(
            ipcMode: cleanIpcMode,
            pidMode: cleanPidMode,
            networkMode: cleanNetworkMode,
            groupID: groupID
        )
        if !flagErrors.isEmpty {
            operationError = flagErrors.joined(separator: "; ")
            return
        }
        if let error = ContainerRunRules.validationError(
            entrypoint: entrypoint,
            hostname: cleanHostname.isEmpty ? nil : cleanHostname,
            workingDir: cleanWorkingDir.isEmpty ? nil : cleanWorkingDir,
            extraHosts: cleanExtraHosts,
            dns: cleanDns,
            dnsSearch: cleanDnsSearch,
            dnsOptions: cleanDnsOptions,
            capAdd: cleanCapAdd,
            capDrop: cleanCapDrop,
            devices: cleanDevices,
            pidsLimit: pidsLimit,
            ulimits: cleanUlimits,
            memoryLimitMB: memoryLimitMB,
            memorySwapMB: memorySwapMB,
            cpuShares: cpuShares,
            stopSignal: normalizedStopSignal,
            stopTimeout: stopTimeout,
            healthcheck: cleanHealthcheck,
            ipcMode: cleanIpcMode,
            pidMode: cleanPidMode,
            networkMode: cleanNetworkMode,
            groupID: groupID
        ) {
            operationError = error
            return
        }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = name.isEmpty
            ? "\(SteadConfig.Naming.temporaryContainerPrefix)\(String(UUID().uuidString.prefix(6)).lowercased())"
            : name
        let shmText = rawShmSizeMB.trimmingCharacters(in: .whitespacesAndNewlines)
        var shmSizeBytes: Int64?
        if !shmText.isEmpty {
            guard let megabytes = Int(shmText), megabytes >= 1, megabytes <= 4096 else {
                operationError = "размер /dev/shm должен быть целым числом мегабайт от 1 до 4096"
                return
            }
            shmSizeBytes = Int64(megabytes) * 1_048_576
        }
        let command: [String]
        let arguments: [String]
        do {
            command = try ContainerCommandLine.parse(rawCommand)
            arguments = try ContainerCommandLine.parse(rawArguments)
        } catch {
            operationError = String(describing: error)
            return
        }
        let container = LocalContainer(
            name: displayName,
            imageReference: image,
            command: command,
            arguments: arguments,
            environment: environment,
            shmSizeBytes: shmSizeBytes,
            state: .pending,
            mounts: cleanMounts,
            ports: ports,
            lanAccess: lanAccess,
            autoStart: autoStart,
            restartPolicy: restartPolicy,
            memoryLimitMB: memoryLimitMB,
            nanoCpus: nanoCpus,
            user: cleanUser,
            privileged: privileged,
            labels: labels,
            groupID: groupID,
            logConfig: cleanLogConfig,
            entrypoint: entrypoint,
            hostname: cleanHostname.isEmpty ? nil : cleanHostname,
            workingDir: cleanWorkingDir.isEmpty ? nil : cleanWorkingDir,
            extraHosts: cleanExtraHosts,
            dns: cleanDns,
            dnsSearch: cleanDnsSearch,
            dnsOptions: cleanDnsOptions,
            capAdd: cleanCapAdd,
            capDrop: cleanCapDrop,
            devices: cleanDevices,
            readonlyRootfs: readonlyRootfs,
            pidsLimit: pidsLimit,
            ulimits: cleanUlimits,
            memorySwapMB: memorySwapMB,
            cpuShares: cpuShares,
            stopSignal: normalizedStopSignal,
            stopTimeout: stopTimeout,
            healthcheck: cleanHealthcheck,
            initProcess: initProcess,
            exposedPorts: cleanExposedPorts,
            tty: tty,
            ipcMode: cleanIpcMode.isEmpty ? nil : cleanIpcMode,
            pidMode: cleanPidMode.isEmpty ? nil : cleanPidMode,
            networkMode: cleanNetworkMode.isEmpty ? nil : cleanNetworkMode
        )
        var listSnapshot: [LocalContainer] = []
        do {
            listSnapshot = try localStore.updateContainers { list in
                list.append(container)
            }
            localContainers = listSnapshot
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "приложение \(displayName) не сохранился на устройстве: \(message)")
            return
        }
        operationError = nil
        let conflictMessages = ContainerPortRules.conflicts(
            ports: ports,
            against: listSnapshot.filter { $0.id != container.id }.map {
                (id: $0.id, name: $0.displayName, ports: $0.ports)
            }
        )
        log.debug(
            "контейнеры",
            "контейнер создан: \(displayName) · образ \(image)"
        )
        for message in conflictMessages {
            log.warn("контейнеры", "\(displayName): \(message)")
        }
        refreshLog()
        if status.isReady, handle.current != nil {
            syncWithDocker(reason: "после создания контейнера")
        } else {
            log.debug("контейнеры", "ядро выключено — приложение \(displayName) создам при включении")
        }
    }

    /// Создать контейнер и сразу довести его до `running`: скачать образ,
    /// если его нет, при выключенной ВМ поднять движок, дождаться
    /// синхронизации с Docker и запустить контейнер. `nil` — успех, иначе
    /// текст ошибки (он же устанавливается в `operationError`).
    @discardableResult
    func createAndStartContainer(
        image rawImage: String,
        name rawName: String,
        containerPort rawContainerPort: String,
        hostPort rawHostPort: String,
        command rawCommand: String,
        arguments rawArguments: String = "",
        environment rawEnvironment: String = "",
        shmSizeMB rawShmSizeMB: String = "",
        mounts: [ContainerMount] = [],
        ports rawPorts: [PortMapping] = [],
        lanAccess: Bool = false,
        autoStart: Bool = false,
        restartPolicy: ContainerRestartPolicy = ContainerRestartPolicy(),
        memoryLimitMB: Int? = nil,
        nanoCpus: Int64? = nil,
        user rawUser: String = "",
        privileged: Bool = false,
        labels: [String: String] = [:],
        groupID: String? = nil,
        logConfig: ContainerLogConfig = ContainerLogConfig(),
        entrypoint rawEntrypoint: String = "",
        hostname rawHostname: String = "",
        workingDir rawWorkingDir: String = "",
        extraHosts rawExtraHosts: [String] = [],
        dns rawDns: [String] = [],
        dnsSearch rawDnsSearch: [String] = [],
        dnsOptions rawDnsOptions: [String] = [],
        capAdd rawCapAdd: [String] = [],
        capDrop rawCapDrop: [String] = [],
        devices rawDevices: [ContainerDevice] = [],
        readonlyRootfs: Bool = false,
        pidsLimit: Int? = nil,
        ulimits rawUlimits: [ContainerUlimit] = [],
        memorySwapMB: Int? = nil,
        cpuShares: Int? = nil,
        stopSignal rawStopSignal: String = "",
        stopTimeout: Int? = nil,
        healthcheck rawHealthcheck: ContainerHealthcheck? = nil,
        initProcess: Bool = false,
        exposedPorts rawExposedPorts: [PortMapping] = [],
        tty: Bool = false,
        ipcMode rawIpcMode: String = "",
        pidMode rawPidMode: String = "",
        networkMode rawNetworkMode: String = ""
    ) async -> String? {
        guard canLocalOperate else { return "Дождитесь завершения текущей операции" }
        let beforeIDs = Set(localContainers.map(\.id))
        createContainer(
            image: rawImage,
            name: rawName,
            containerPort: rawContainerPort,
            hostPort: rawHostPort,
            command: rawCommand,
            arguments: rawArguments,
            environment: rawEnvironment,
            shmSizeMB: rawShmSizeMB,
            mounts: mounts,
            ports: rawPorts,
            lanAccess: lanAccess,
            autoStart: autoStart,
            restartPolicy: restartPolicy,
            memoryLimitMB: memoryLimitMB,
            nanoCpus: nanoCpus,
            user: rawUser,
            privileged: privileged,
            labels: labels,
            groupID: groupID,
            logConfig: logConfig,
            entrypoint: rawEntrypoint,
            hostname: rawHostname,
            workingDir: rawWorkingDir,
            extraHosts: rawExtraHosts,
            dns: rawDns,
            dnsSearch: rawDnsSearch,
            dnsOptions: rawDnsOptions,
            capAdd: rawCapAdd,
            capDrop: rawCapDrop,
            devices: rawDevices,
            readonlyRootfs: readonlyRootfs,
            pidsLimit: pidsLimit,
            ulimits: rawUlimits,
            memorySwapMB: memorySwapMB,
            cpuShares: cpuShares,
            stopSignal: rawStopSignal,
            stopTimeout: stopTimeout,
            healthcheck: rawHealthcheck,
            initProcess: initProcess,
            exposedPorts: rawExposedPorts,
            tty: tty,
            ipcMode: rawIpcMode,
            pidMode: rawPidMode,
            networkMode: rawNetworkMode
        )
        if let error = operationError { return error }
        let created: LocalContainer? = localContainers.first(where: { !beforeIDs.contains($0.id) })
        guard let created else {
            let message = "Приложение не создано"
            operationError = message
            log.error("контейнеры", message)
            refreshLog()
            return message
        }
        return await startContainerAfterCreate(localID: created.id)
    }

    /// Довести только что созданный контейнер до запуска: дождаться
    /// синхронизации/скачивания, если их запустил `createContainer`, скачать
    /// образ при выключенной ВМ и выполнить обычный `startContainer`
    /// (он поднимает ВМ и ставит запуск в очередь `pendingStarts`).
    private func startContainerAfterCreate(localID: String) async -> String? {
        let log = self.log
        let deadline = Date().addingTimeInterval(EngineRunner.coldTimeout + 600)

        func sleepStep() async -> Bool {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 200_000_000)
            return !Task.isCancelled
        }

        func failure(_ message: String) -> String? {
            operationError = message
            log.error("контейнеры", "запуск после создания не выполнен: \(message)")
            refreshLog()
            return message
        }

        let initialRow = containerRows.first(where: { $0.localID == localID })
        let initialLocal = localContainers.first(where: { $0.id == localID })
        var imageTried = initialRow?.dockerID != nil
            || imageRows.contains { ImageNameMatch.same($0.reference, initialLocal?.imageReference ?? "") }
            || isImageAvailableOffline(reference: initialLocal?.imageReference ?? "")
        var startRequested = false
        // Новая попытка «создать и запустить»: старая отмена не действует.
        cancelledAfterCreateLocalIDs.remove(localID)
        cancelledImageDownloadReference = nil

        while Date() < deadline {
            let local = localContainers.first(where: { $0.id == localID })
            let row = containerRows.first(where: { $0.localID == localID })
            let pendingStartForContainer = pendingStarts.contains(
                rowID: row?.id ?? "",
                keys: [localID, row?.dockerID, row?.id]
            )
            let reference = local?.imageReference ?? initialLocal?.imageReference ?? ""
            let imageKnown = imageRows.contains {
                ImageNameMatch.same($0.reference, reference)
            }
            let hasDockerID = row?.dockerID != nil
            // Ожидание чужого скачивания нужно только если образ этого
            // контейнера ещё неизвестен: иначе его можно запускать/останавливать
            // параллельно со скачиванием другого образа.
            let imageDownloadActive = ImageDownloadConcurrency.waitsForImageDownload(
                reference: reference,
                activeDownloads: downloadingImageReferences,
                offlineDownloadActive: imageDownloadTask != nil,
                imageKnown: imageKnown,
                hasDockerID: hasDockerID
            )
            let snapshot = ContainerStartSnapshot(
                busy: busy,
                operationBusy: operationBusy,
                dockerSyncing: dockerSyncing,
                imageDownloadActive: imageDownloadActive,
                localState: local?.state,
                localError: local?.error,
                hasDockerID: hasDockerID,
                imageKnown: imageKnown,
                imageTried: imageTried,
                startRequested: startRequested,
                isStarting: row.map { isStartingContainer($0) } ?? false,
                canStart: row.map { canStartContainer($0) } ?? false,
                pendingStartForContainer: pendingStartForContainer,
                rowRunning: row?.isRunning ?? false,
                operationError: operationError,
                engineFailed: status.phase == .failed
                    ? (status.detail.isEmpty ? "Ядро не запустилось" : status.detail)
                    : nil,
                cancelled: cancelledAfterCreateLocalIDs.contains(localID)
                    || (!reference.isEmpty && cancelledImageDownloadReference.map {
                        ImageName.same($0, reference)
                    } == true)
            )
            switch ContainerStartFlow.next(snapshot) {
            case .done:
                log.debug("контейнеры", "приложение \(local?.name ?? localID) запущено после создания")
                return nil
            case .fail(let message):
                return failure(message)
            case .cancelled:
                cancelledAfterCreateLocalIDs.remove(localID)
                log.debug("контейнеры", "запуск после создания отменён: \(local?.name ?? localID)")
                refreshLog()
                stopEngineWhenIdleIfNeeded()
                return nil
            case .downloadImage:
                imageTried = true
                if let local {
                    let reference = local.imageReference
                    if !isImageSavedOnDevice(reference: reference) {
                        downloadImage(reference: reference)
                    } else if status.isReady, handle.current != nil,
                              !busy, !operationBusy, !dockerSyncing {
                        // Образ уже в OCI-раскладе iPhone (скачан ранее): в реестр
                        // второй раз не идём, готовый образ отдаём гостевому Docker.
                        importDeviceImageInGuest(reference: reference, waitingRowID: nil)
                    }
                    // При выключенном ядре образ из OCI-расклада разложится в
                    // containerd при включении (ContainerdStore.sync перед стартом
                    // ВМ), поэтому дальше — обычный запуск без скачивания.
                }
                if let error = operationError {
                    return failure(error)
                }
            case .requestStart:
                guard let row else { return failure("Приложение не найдено") }
                startRequested = true
                log.debug("контейнеры", "запуск после создания: запускаю \(row.displayName)")
                startContainer(row)
            case .wait:
                break
            }
            guard await sleepStep() else { return nil }
        }
        return failure("Приложение не запустилось")
    }

    /// Служебные порты устройства, которые нельзя публиковать контейнерам.
    nonisolated static func reservedHostPorts() -> Set<Int> {
        var result: Set<Int> = [
            Int(SteadConfig.Ports.hostDocker),
            Int(SteadConfig.Ports.hostMonitor),
            Int(SteadConfig.Ports.hostControl),
        ]
        result.formUnion(SteadConfig.Ports.reserved.map(Int.init))
        return result
    }

    nonisolated static func reservedHostPortsDescription() -> String {
        "\(SteadConfig.Ports.reservedRange), \(SteadConfig.Ports.hostDocker)–\(SteadConfig.Ports.hostControl)"
    }

    nonisolated private static func isDockerNameConflict(_ error: DockerClientError) -> Bool {
        guard case .unexpectedStatus(let code, let message) = error, code == 409 else { return false }
        let lower = message.lowercased()
        return lower.contains("имя") || lower.contains("name")
            || lower.contains("already in use") || lower.contains("уже")
    }

    nonisolated static func mountsValidationError(_ mounts: [ContainerMount]) -> String? {
        var seen = Set<String>()
        for mount in mounts {
            guard !mount.volumeName.isEmpty else { return "укажите имя тома для монтирования" }
            if mount.volumeName == "." || mount.volumeName == ".."
                || mount.volumeName.contains("/") || mount.volumeName.contains("\\")
                || mount.volumeName.contains(where: { $0.isWhitespace }) {
                return "недопустимое имя тома «\(mount.volumeName)»"
            }
            guard mount.containerPath.hasPrefix("/"), mount.containerPath.count > 1 else {
                return "путь внутри приложения должен быть абсолютным: «\(mount.containerPath)»"
            }
            let cleaned = (mount.containerPath as NSString).standardizingPath
            if cleaned == "/etc/hosts" || cleaned == "/etc/hostname" || cleaned == "/etc/resolv.conf" {
                return "путь \(cleaned) занят системным файлом приложения"
            }
            if !seen.insert(cleaned).inserted {
                return "путь \(cleaned) смонтирован дважды"
            }
        }
        return nil
    }

    nonisolated static func cleanedRunList(_ values: [String]) -> [String] {
        values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    nonisolated static func normalizedCapabilityList(_ values: [String]) -> [String] {
        cleanedRunList(values).map { raw in
            guard let name = ContainerRunRules.normalizedCapability(raw) else { return raw }
            return name == "ALL" ? "ALL" : "CAP_" + name
        }
    }

    nonisolated static func normalizedHealthcheck(_ healthcheck: ContainerHealthcheck?) -> ContainerHealthcheck? {
        guard var check = healthcheck else { return nil }
        check.test = check.test.map { part in
            part.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let first = check.test.first, !first.isEmpty {
            check.test[0] = first.uppercased()
        }
        if check.isDisabled {
            check.test = ["NONE"]
            return check
        }
        return check
    }

    nonisolated static func normalizeRunOptions(_ container: inout LocalContainer) {
        if let hostname = container.hostname?.trimmingCharacters(in: .whitespacesAndNewlines) {
            container.hostname = hostname.isEmpty ? nil : hostname
        }
        if let workingDir = container.workingDir?.trimmingCharacters(in: .whitespacesAndNewlines) {
            container.workingDir = workingDir.isEmpty ? nil : workingDir
        }
        if let entrypoint = container.entrypoint, entrypoint.isEmpty {
            container.entrypoint = nil
        }
        container.extraHosts = cleanedRunList(container.extraHosts)
        container.dns = cleanedRunList(container.dns)
        container.dnsSearch = cleanedRunList(container.dnsSearch)
        container.dnsOptions = cleanedRunList(container.dnsOptions)
        container.capAdd = normalizedCapabilityList(container.capAdd)
        container.capDrop = normalizedCapabilityList(container.capDrop)
        container.devices = container.devices.map { device in
            let target = device.containerPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ContainerDevice(
                hostPath: device.hostPath.trimmingCharacters(in: .whitespacesAndNewlines),
                containerPath: (target?.isEmpty ?? true) ? nil : target,
                permissions: device.permissions.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
        }
        container.ulimits = container.ulimits.map { limit in
            ContainerUlimit(
                name: limit.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                soft: limit.soft,
                hard: limit.hard
            )
        }
        if let signal = container.stopSignal?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if signal.isEmpty {
                container.stopSignal = nil
            } else {
                container.stopSignal = ContainerRunRules.normalizedSignal(signal) ?? signal
            }
        }
        container.healthcheck = normalizedHealthcheck(container.healthcheck)
        container.exposedPorts = container.exposedPorts.map { mapping in
            let proto = mapping.protocol.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return PortMapping(
                hostPort: mapping.hostPort,
                containerPort: mapping.containerPort,
                protocol: proto.isEmpty ? "tcp" : proto
            )
        }
        if let ipc = container.ipcMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            container.ipcMode = ipc.isEmpty ? nil : ipc
        }
        if let pid = container.pidMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            container.pidMode = pid.isEmpty ? nil : pid
        }
        if let network = container.networkMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            container.networkMode = network.isEmpty ? nil : network
        }
    }

    nonisolated static func runOptionsValidationError(_ container: LocalContainer) -> String? {
        ContainerRunRules.validationError(
            entrypoint: container.entrypoint,
            hostname: container.hostname,
            workingDir: container.workingDir,
            extraHosts: container.extraHosts,
            dns: container.dns,
            dnsSearch: container.dnsSearch,
            dnsOptions: container.dnsOptions,
            capAdd: container.capAdd,
            capDrop: container.capDrop,
            devices: container.devices,
            pidsLimit: container.pidsLimit,
            ulimits: container.ulimits,
            memoryLimitMB: container.memoryLimitMB,
            memorySwapMB: container.memorySwapMB,
            cpuShares: container.cpuShares,
            stopSignal: container.stopSignal,
            stopTimeout: container.stopTimeout,
            healthcheck: container.healthcheck,
            ipcMode: container.ipcMode,
            pidMode: container.pidMode,
            networkMode: container.networkMode,
            groupID: container.groupID
        )
    }

    /// Конфликты опубликованных портов с другими локальными контейнерами —
    /// для предупреждения в интерфейсе (создать можно, запустить вместе — нет).
    func portConflicts(forPorts ports: [PortMapping], excludingLocalID: String? = nil) -> [String] {
        ContainerPortRules.conflicts(
            ports: ports,
            against: localContainers.map { (id: $0.id, name: $0.displayName, ports: $0.ports) },
            excludingID: excludingLocalID
        )
    }

    /// Один раз за запуск процесса поднять локальные приложения с
    /// `autoStart == true`: через обычный `startContainer` (очередь сама
    /// включит ядро и дождётся готовности Docker, в том числе после холодного
    /// снятия снимка). Вручную остановленные в этом сеансе не поднимаются.
    func runAutoStartOnLaunchIfNeeded() {
        let candidates = autoStartTracker.candidates(from: localContainers)
        guard !candidates.isEmpty else { return }
        let rows = containerRows
        for container in candidates {
            guard let row = rows.first(where: { $0.localID == container.id }) else {
                log.warn("контейнеры", "автозапуск \(container.displayName): строка не найдена")
                continue
            }
            log.debug("контейнеры", "автозапуск приложения \(row.displayName)")
            startContainer(row)
        }
    }

    /// Запустить контейнер. Если движок выключен, сначала включить ВМ, затем
    /// создать недостающие контейнеры и запустить выбранный.
    func startContainer(_ row: ContainerRow) {
        startHoldDockerIDs.removeValue(forKey: row.id)
        guard canStartContainer(row) else { return }
        deferredEngineStopReason = nil
        operationError = nil
        let attempt = UUID()
        startAttemptIDs[row.id] = attempt
        startingContainerIDs.insert(row.id)
        if status.isReady, handle.current != nil {
            if let dockerID = row.dockerID {
                performStartContainer(row: row, dockerID: dockerID, attempt: attempt)
            } else if let localID = row.localID {
                pendingStarts.enqueue(key: localID, rowID: row.id)
                log.debug("контейнеры", "запуск приложения \(row.displayName): приложение ещё не создано в ядре — синхронизирую")
                refreshLog()
                syncWithDocker(
                    reason: "перед запуском контейнера",
                    onlyContainerID: localID,
                    allowImagePull: true
                )
            } else {
                clearStartTracking(for: row.id)
                let message = "у приложения \(row.displayName) нет идентификатора"
                operationError = message
                log.error("контейнеры", message)
                refreshLog()
            }
            return
        }
        guard let key = row.localID ?? row.dockerID else {
            clearStartTracking(for: row.id)
            let message = "у приложения \(row.displayName) нет локальной записи — включите ядро вручную"
            operationError = message
            log.error("контейнеры", message)
            refreshLog()
            return
        }
        pendingStarts.enqueue(key: key, rowID: row.id)
        let local = localContainer(for: row)
        let reference = (local?.imageReference ?? row.image)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !reference.isEmpty {
            offlineImageFailures.remove(ImageName.key(reference))
        }
        // При выключенной ВМ образ сначала готовится на iPhone: скачивается
        // напрямую из реестра (с прогрессом) и раскладывается в containerd на
        // images.img, и только потом включается ВМ. Иначе гость тянул бы образ
        // под TCI минутами и без всякого прогресса в интерфейсе.
        if let localID = row.localID, !reference.isEmpty,
           !isImageAvailableOffline(reference: reference) {
            pendingStartImagePreparation = PendingStartImagePreparation(
                rowID: row.id,
                localID: localID,
                reference: reference,
                attempt: attempt
            )
            if !busy, localVolumeDiskAvailable, imageDownloadTask == nil, !operationBusy {
                log.debug(
                    "контейнеры",
                    "запуск контейнера \(row.displayName): образа \(reference) нет на устройстве — скачиваю при выключенной ВМ"
                )
                refreshLog()
                downloadImage(reference: reference)
            } else {
                // Другой образ ещё скачивается, идёт операция или ядро уже
                // поднимается: ядро до готовности этого образа не включаем,
                // подготовку продолжим при первой возможности.
                log.debug(
                    "контейнеры",
                    "запуск контейнера \(row.displayName): образа \(reference) нет на устройстве — жду окончания подготовки"
                )
                refreshLog()
                schedulePendingStartResumeIfNeeded()
            }
            return
        }
        log.debug("контейнеры", "запуск \(row.displayName): ядро выключено — включаю ядро")
        refreshLog()
        startEngineIfNeeded()
    }

    /// Начало реального скачивания в гостевой Docker: запоминаем ссылку,
    /// реестр и этап для UI (Docker-путь).
    private nonisolated static func pullStartedHandler(
        owner: EngineController?,
        reference: String
    ) -> @Sendable (String) -> Void {
        { host in
            Task { @MainActor in
                guard let owner else { return }
                owner.beginDockerImagePull(reference: reference, host: host)
            }
        }
    }

    /// Обновляет этап и прогресс при скачивании образа гостевым Docker:
    /// строки NDJSON от агента приходят с транспортного потока, поэтому
    /// состояние интерфейса меняем на MainActor. Устаревшие колбэки после
    /// окончания/отмены скачивания игнорируются.
    private nonisolated static func pullProgressHandler(
        owner: EngineController?,
        reference: String
    ) -> @Sendable (DockerPullProgress) -> Void {
        { value in
            Task { @MainActor in
                guard let owner,
                      ImageDownloadState.isDownloading(reference, in: owner.downloadingImageReferences)
                else { return }
                let display = GuestImageProgressPolicy.display(value, reference: reference)
                if owner.imageDownloadReference != reference {
                    owner.imageDownloadReference = reference
                }
                if owner.operationStage != display.operationStage {
                    owner.operationStage = display.operationStage
                }
                if owner.pullProgress != display.progress {
                    owner.pullProgress = display.progress
                }
                if display.isUnpacking,
                   let job = owner.activeGuestImageJob,
                   ImageName.key(job.reference) == ImageName.key(reference),
                   !job.loggedUnpack {
                    job.loggedUnpack = true
                    owner.log.info(
                        "образы",
                        GuestImageProgressPolicy.unpackStartLog(reference: reference, display: display)
                    )
                }
            }
        }
    }

    /// Начальный хост для баннера до поиска по реестрам: явный хост из
    /// ссылки, иначе Docker Hub (первый по умолчанию).
    private func initialImageDownloadHost(for rawReference: String) -> String {
        if let explicit = RegistryPriority.explicitRegistry(in: rawReference) {
            return RegistryPriority.canonicalHost(explicit)
        }
        return RegistryPriority.dockerHubHost
    }

    private func beginDockerImagePull(reference: String, host: String) {
        ImageDownloadState.add(reference, active: &downloadingImageReferences)
        if imageDownloadReference != reference {
            imageDownloadReference = reference
        }
        let canonical = RegistryPriority.canonicalHost(host)
        if !canonical.isEmpty, imageDownloadRegistryHost != canonical {
            imageDownloadRegistryHost = canonical
        }
        let stage = "скачиваю \(reference)"
        if operationStage != stage {
            operationStage = stage
        }
        if pullProgress == nil {
            pullProgress = DockerPullProgress(statusText: "скачиваю \(reference)")
        }
    }

    /// Завершить/снять состояние Docker-скачивания для UI. `operationBusy`
    /// скачивание не занимает: пока качается образ, другие контейнеры можно
    /// запускать и останавливать. Если в работе осталось другое скачивание,
    /// возвращаем его ссылку и этап в баннер.
    private func finishDockerImagePull(reference: String) {
        ImageDownloadState.finish(reference, active: &downloadingImageReferences)
        if imageDownloadReference == reference {
            if let active = downloadingImageReferences.first {
                imageDownloadReference = active
                let stage = "скачиваю \(active)"
                if operationStage != stage {
                    operationStage = stage
                }
            } else {
                imageDownloadReference = nil
                imageDownloadRegistryHost = nil
            }
        }
        if downloadingImageReferences.isEmpty {
            if imageDownloadReference != nil { imageDownloadReference = nil }
            if imageDownloadRegistryHost != nil { imageDownloadRegistryHost = nil }
            if pullProgress != nil { pullProgress = nil }
            if operationStage == "скачиваю \(reference)"
                || operationStage == "распаковываю \(reference)" {
                operationStage = ""
            }
        }
    }

    /// Дождаться, пока образ будет скачан и распакован в госте. Подготовка не
    /// занимает `operationBusy`; `owner` позволяет отменить только это ожидание.
    private func prepareGuestImage(reference: String, owner: String?) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            enqueueGuestImageWaiter(reference: reference, owner: owner, continuation: continuation)
        }
    }

    private func enqueueGuestImageWaiter(
        reference: String,
        owner: String?,
        continuation: CheckedContinuation<String, Error>
    ) {
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            continuation.resume(returning: "")
            return
        }
        let key = ImageName.key(clean)
        let waiter = GuestImageWaiter(owner: owner, continuation: continuation)
        if let active = activeGuestImageJob, active.key == key {
            active.waiters[UUID()] = waiter
            return
        }
        if let queued = queuedGuestImageJobs.first(where: { $0.key == key }) {
            queued.waiters[UUID()] = waiter
            return
        }
        let job = GuestImagePreparationJob(
            key: key,
            reference: clean,
            token: ImageDownloadToken(),
            needsSync: false
        )
        job.waiters[UUID()] = waiter
        if activeGuestImageJob == nil {
            startGuestImageJob(job)
        } else {
            ImageDownloadState.add(clean, active: &downloadingImageReferences)
            queuedGuestImageJobs.append(job)
        }
    }

    /// Поставить подготовку образа в фон (для синхронизации записей). Возвращает
    /// сразу: контейнер остаётся pending и будет создан после готовности образа.
    private func scheduleGuestImagePreparation(reference: String) {
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let key = ImageName.key(clean)
        if activeGuestImageJob?.key == key || queuedGuestImageJobs.contains(where: { $0.key == key }) {
            return
        }
        let job = GuestImagePreparationJob(
            key: key,
            reference: clean,
            token: ImageDownloadToken(),
            needsSync: true
        )
        if activeGuestImageJob == nil {
            startGuestImageJob(job)
        } else {
            ImageDownloadState.add(clean, active: &downloadingImageReferences)
            queuedGuestImageJobs.append(job)
        }
    }

    private func startGuestImageJob(_ job: GuestImagePreparationJob) {
        activeGuestImageJob = job
        guestPullLogStage = ""
        beginDockerImagePull(
            reference: job.reference,
            host: initialImageDownloadHost(for: job.reference)
        )
        let key = job.key
        let reference = job.reference
        let token = job.token
        let client = dockerClient
        let registry = registrySearchContext()
        let log = self.log
        let task = Task.detached(priority: .userInitiated) { [weak self] () -> String in
            try await Self.ensureImageInDocker(
                reference: reference,
                client: client,
                registry: registry,
                log: log,
                token: token,
                onPullStarted: Self.pullStartedHandler(owner: self, reference: reference),
                onProgress: Self.pullProgressHandler(owner: self, reference: reference)
            )
        }
        job.task = task
        Task.detached { [weak self] in
            let result = await task.result
            await MainActor.run { [weak self] in
                self?.finishGuestImageJob(key: key, token: token, result: result)
            }
        }
    }

    private func finishGuestImageJob(
        key: String,
        token: ImageDownloadToken,
        result: Result<String, Error>
    ) {
        guard let job = activeGuestImageJob, job.token === token else { return }
        activeGuestImageJob = nil
        if queuedGuestImageJobs.isEmpty {
            finishDockerImagePull(reference: job.reference)
        } else {
            ImageDownloadState.finish(job.reference, active: &downloadingImageReferences)
            if imageDownloadReference == job.reference {
                imageDownloadReference = queuedGuestImageJobs.first?.reference
            }
            if operationStage.hasPrefix("распаковываю ") || operationStage.hasPrefix("скачиваю ") {
                operationStage = ""
            }
            if pullProgress != nil { pullProgress = nil }
        }
        if downloadingImageReferences.isEmpty {
            if imageDownloadReference != nil { imageDownloadReference = nil }
            if imageDownloadRegistryHost != nil { imageDownloadRegistryHost = nil }
            if pullProgress != nil { pullProgress = nil }
            if operationStage.hasPrefix("скачиваю ")
                || operationStage.hasPrefix("распаковываю ")
                || operationStage == "отменяю скачивание" {
                operationStage = ""
            }
        }
        guestPullLogStage = ""
        let seconds = String(format: "%.1f", max(0, Date().timeIntervalSince(job.startedAt)))
        switch result {
        case .success:
            log.info("образы", "образ готов за \(seconds) с: \(job.reference)")
        case .failure(let error):
            if Self.isCancellationError(error) {
                log.info("образы", "подготовка образа отменена: \(job.reference)")
            } else {
                log.error(
                    "образы",
                    "образ \(job.reference) не подготовлен: \(Self.describeError(error))"
                )
            }
        }
        let waiters = Array(job.waiters.values)
        job.waiters.removeAll()
        for waiter in waiters {
            switch result {
            case .success(let resolved):
                waiter.continuation.resume(returning: resolved)
            case .failure(let error):
                waiter.continuation.resume(throwing: error)
            }
        }
        if case .success = result {
            if job.needsSync {
                syncAfterGuestImageReady()
            }
        } else if case .failure(let error) = result, job.needsSync {
            handleSyncGuestImageFailure(reference: job.reference, error: error)
        }
        if !queuedGuestImageJobs.isEmpty {
            let next = queuedGuestImageJobs.removeFirst()
            startGuestImageJob(next)
        }
        refreshLog()
        stopEngineWhenIdleIfNeeded()
    }

    private func cancelGuestImageJob(_ job: GuestImagePreparationJob) {
        if job === activeGuestImageJob {
            job.token.cancel()
            job.task?.cancel()
            return
        }
        guard let index = queuedGuestImageJobs.firstIndex(where: { $0 === job }) else { return }
        queuedGuestImageJobs.remove(at: index)
        ImageDownloadState.finish(job.reference, active: &downloadingImageReferences)
        if downloadingImageReferences.isEmpty {
            imageDownloadReference = nil
            imageDownloadRegistryHost = nil
            operationStage = ""
            pullProgress = nil
        } else if let active = activeGuestImageJob, imageDownloadReference == job.reference {
            imageDownloadReference = active.reference
            operationStage = "скачиваю \(active.reference)"
        }
        let waiters = Array(job.waiters.values)
        job.waiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(throwing: CancellationError())
        }
        stopEngineWhenIdleIfNeeded()
    }

    /// Отменить ожидание конкретного запуска/правки. Если для образа больше
    /// никто не ждёт, отменяется и сама скачивание/распаковка.
    @discardableResult
    private func cancelGuestImageWaiter(reference: String, owner: String) -> Bool {
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        let key = ImageName.key(clean)
        guard let job = (activeGuestImageJob?.key == key ? activeGuestImageJob : nil)
            ?? queuedGuestImageJobs.first(where: { $0.key == key })
        else { return false }
        let ids = job.waiters.filter { $0.value.owner == owner }.map(\.key)
        guard !ids.isEmpty else { return false }
        for id in ids {
            if let waiter = job.waiters.removeValue(forKey: id) {
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
        if job.waiters.isEmpty {
            cancelGuestImageJob(job)
        }
        return true
    }

    private func cancelGuestImagePreparation(forReference reference: String) {
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let key = ImageName.key(clean)
        if let active = activeGuestImageJob, active.key == key {
            cancelGuestImageJob(active)
            return
        }
        if let queued = queuedGuestImageJobs.first(where: { $0.key == key }) {
            cancelGuestImageJob(queued)
        }
    }

    private func cancelAllGuestImagePreparations() {
        if let active = activeGuestImageJob {
            active.token.cancel()
            active.task?.cancel()
        }
        let queued = queuedGuestImageJobs
        queuedGuestImageJobs.removeAll()
        for job in queued {
            ImageDownloadState.finish(job.reference, active: &downloadingImageReferences)
            let waiters = Array(job.waiters.values)
            job.waiters.removeAll()
            for waiter in waiters {
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
        if queuedGuestImageJobs.isEmpty {
            if imageDownloadReference != nil { imageDownloadReference = nil }
            if imageDownloadRegistryHost != nil { imageDownloadRegistryHost = nil }
            if pullProgress != nil { pullProgress = nil }
            if operationStage.hasPrefix("скачиваю ") || operationStage.hasPrefix("распаковываю ") {
                operationStage = ""
            }
        }
    }

    /// После готовности образа создать ожидающие контейнеры, не мешая другим
    /// операциям: ждём, пока текущая операция закончится.
    private func syncAfterGuestImageReady() {
        Task { @MainActor [weak self] in
            while let self {
                if Task.isCancelled { return }
                if !(self.operationBusy || self.dockerSyncing || self.busy) { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard let self,
                  self.status.isReady,
                  self.handle.current != nil,
                  !(self.operationBusy || self.dockerSyncing || self.busy)
            else { return }
            self.syncWithDocker(reason: "образ готов")
        }
    }

    private func handleSyncGuestImageFailure(reference: String, error: Error) {
        let cancelled = Self.isCancellationError(error)
        let message = cancelled ? nil : Self.describeError(error)
        let store = localStore
        let containers = (try? store.containers()) ?? []
        var affected: [String] = []
        for container in containers
        where container.isPending && ImageName.same(container.imageReference, reference) {
            if cancelled {
                affected.append(container.id)
                continue
            }
            var updated = container
            updated.state = .failed
            updated.error = message
            if (try? Self.updateContainer(updated, in: store)) != nil {
                affected.append(container.id)
            }
        }
        for localID in affected {
            let row = containerRows.first(where: { $0.localID == localID })
            let rowID = row?.id ?? localID
            pendingStarts.remove(rowID: rowID, keys: [localID])
            startAttemptIDs.removeValue(forKey: rowID)
            startAttemptIDs.removeValue(forKey: localID)
            startingContainerIDs.remove(rowID)
            startingContainerIDs.remove(localID)
            startHoldDockerIDs.removeValue(forKey: rowID)
            startHoldDockerIDs.removeValue(forKey: localID)
        }
        if let message { operationError = message }
        loadLocalState()
        refreshLog()
    }

    /// Захватить `operationBusy` для короткого пересоздания контейнера после
    /// того, как образ готов: пока качался образ, операция не занималась.
    private func acquireOperationBusyForRecreate(stage: String) async -> Bool {
        while operationBusy || dockerSyncing || busy {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { return false }
        }
        operationBusy = true
        operationStage = stage
        return true
    }

    /// Найти образ в Docker по быстрой проверке списка, без обращения к реестрам.
    private nonisolated static func existingImageInDocker(
        reference: String,
        client: DockerClient,
        registry: RegistrySearchContext
    ) async -> String? {
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let candidates = RegistryPriority.candidates(
            for: clean,
            orderedHosts: registry.orderedHosts
        )
        guard !candidates.isEmpty,
              let images = try? await client.listImages()
        else { return nil }
        for candidate in candidates where images.contains(where: { image in
            image.references.contains { ImageName.same($0, candidate.reference) }
        }) {
            return candidate.reference
        }
        return nil
    }

    /// Есть ли образ уже на устройстве (в OCI-раскладе iPhone или в последнем
    /// известном списке Docker): тогда при выключенной ВМ скачивать его заново
    /// не нужно.
    private func isImageAvailableOffline(reference raw: String) -> Bool {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return true }
        let candidates = RegistryPriority.candidates(for: clean, orderedHosts: registryOrder)
        let refs = candidates.map(\.reference) + [clean]
        for ref in refs where (try? localStore.layout.image(reference: ref)) != nil {
            return true
        }
        return cachedDockerImages.contains { image in
            image.references.contains { existing in
                refs.contains { ImageName.same(existing, $0) }
            }
        }
    }

    /// Образ скачан на устройство в OCI-расклад iPhone (лежит в `Store/oci`).
    /// В гостевой Docker он попадает только при выключенной ВМ (раскладка в
    /// containerd на images.img), поэтому пока ВМ работает, такого образа в
    /// списке Docker нет — но скачивать его из реестра второй раз нельзя.
    private func isImageSavedOnDevice(reference raw: String) -> Bool {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        let candidates = RegistryPriority.candidates(for: clean, orderedHosts: registryOrder)
        let refs = candidates.map(\.reference) + [clean]
        return refs.contains { (try? localStore.layout.image(reference: $0)) != nil }
    }

    /// Пометить запуск как отложенный (ждёт Docker/ВМ) и сразу показать его
    /// стартующим в UI.
    private func setPendingStart(_ key: String, rowID: String) {
        deferredEngineStopReason = nil
        pendingStarts.enqueue(key: key, rowID: rowID)
        if startAttemptIDs[rowID] == nil {
            startAttemptIDs[rowID] = UUID()
        }
        startingContainerIDs.insert(rowID)
    }

    private func hasPendingStart(for row: ContainerRow) -> Bool {
        pendingStarts.contains(rowID: row.id, keys: [row.localID, row.dockerID, row.id])
    }

    private func removePendingStart(for row: ContainerRow) {
        pendingStarts.remove(rowID: row.id, keys: [row.localID, row.dockerID, row.id])
    }

    /// Снять признаки запуска строки (attempt и лампу), не трогая другие строки.
    private func clearStartTracking(for rowID: String) {
        startAttemptIDs.removeValue(forKey: rowID)
        startingContainerIDs.remove(rowID)
        startHoldDockerIDs.removeValue(forKey: rowID)
        pendingStarts.remove(key: rowID, rowID: rowID)
    }

    private func clearAllStartTracking() {
        pendingStarts.removeAll()
        startAttemptIDs.removeAll()
        startingContainerIDs.removeAll()
        startHoldDockerIDs.removeAll()
        pendingStartImagePreparation = nil
    }

    /// Страховка на случай, если Docker так и не пришлёт `running`:
    /// через 6 секунд снимаем удержание, чтобы ошибка/остановка не залипли
    /// в оранжевом «Запускается…».
    private func scheduleStartHoldCleanup(rowID: String, dockerID: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.startHoldDockerIDs[rowID] == dockerID else { return }
            self.startHoldDockerIDs.removeValue(forKey: rowID)
        }
    }

    /// Остановить контейнер; если после этого не осталось запущенных
    /// контейнеров — выключить ВМ.
    func stopContainer(_ row: ContainerRow) {
        let snapshot = stopSnapshot(for: row)
        let gate = ContainerStopFlow.gate(snapshot)
        guard gate.isAllowed else { return }
        autoStartTracker.markManuallyStopped(localID: row.localID)
        operationError = nil
        switch gate {
        case .cancelStart, .cancelStartAndStop:
            cancelStartingContainer(row)
            if !snapshot.rowRunning { return }
            // Контейнер уже успел стать running, но запуск ещё числился
            // идущим — отменяем отметку и штатно останавливаем ниже.
        case .stopContainer, .unavailable:
            break
        }
        guard let dockerID = row.dockerID else {
            operationError = loc("у приложения %@ нет идентификатора", row.displayName)
            return
        }
        // Если идёт скачивание образа, синхронизация или запуск ВМ, не трогаем
        // общий operationBusy/этап: остановка работает параллельно, а не
        // перетирает чужую операцию.
        let ownsBusy = gate.takesOperationBusy
        if ownsBusy {
            operationBusy = true
            operationStage = "останавливаю приложение \(row.displayName)"
        }
        let client = dockerClient
        let log = self.log
        let store = localStore
        let localID = row.localID
        log.debug("контейнеры", "остановка приложения \(row.displayName)")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.stopContainer(id: dockerID, timeoutSeconds: 5)
                // Свежий список нужен, чтобы понять, остался ли хоть один
                // запущенный контейнер; ошибка чтения не выключает ВМ.
                let anyRunning: Bool?
                do {
                    let list = try await client.listContainers(all: true)
                    anyRunning = list.contains { $0.isRunning }
                } catch {
                    anyRunning = nil
                    let message = (error as? DockerClientError)?.description ?? String(describing: error)
                    log.warn("контейнеры", "список приложений после остановки \(row.displayName) не прочитался: \(message)")
                }
                if let localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.state = .exited
                        container.error = nil
                        if container.dockerID == nil { container.dockerID = dockerID }
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    if ownsBusy {
                        self.operationBusy = false
                        self.operationStage = ""
                    }
                    self.loadLocalState()
                    log.debug("контейнеры", "приложение \(row.displayName) остановлено")
                    self.refreshLog()
                    if EngineLaunchMode.current == .withApp {
                        self.deferredEngineStopReason = nil
                        log.debug("engine", "приложения остановленоы; ядро остаётся включённым")
                        self.refreshDocker(reason: "после остановки контейнера")
                    } else {
                        let decision = ContainerEngineStopFlow.afterStop(
                            anyRunning: anyRunning ?? true,
                            busy: self.busy,
                            operationBusy: self.operationBusy,
                            dockerSyncing: self.dockerSyncing,
                            imageDownloadActive: !self.downloadingImageReferences.isEmpty,
                            pendingStart: !self.pendingStarts.isEmpty
                                || !self.startingContainerIDs.isEmpty
                        )
                        switch decision {
                        case .stopNow:
                            log.info("engine", "приложения остановленоы — выключаю ядро")
                            self.refreshLog()
                            self.stopEngine(reason: "остановлен последний контейнер")
                        case .deferStop:
                            log.debug("engine", "приложения остановленоы; выключение ядра — после текущей операции")
                            self.deferredEngineStopReason = "остановлен последний контейнер"
                            self.refreshDocker(reason: "после остановки контейнера")
                        case .cancelDeferred:
                            self.deferredEngineStopReason = nil
                            self.refreshDocker(reason: "после остановки контейнера")
                        case .none:
                            self.refreshDocker(reason: "после остановки контейнера")
                        }
                    }
                }
            } catch {
                let message = String(describing: error)
                if let localID {
                    Self.updateLocalContainer(localID, in: store) { container in
                        container.error = message
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    if ownsBusy {
                        self.operationBusy = false
                        self.operationStage = ""
                    }
                    self.operationError = message
                    self.loadLocalState()
                    log.error("контейнеры", "приложение \(row.displayName) не остановилось: \(message)")
                    self.refreshLog()
                }
            }
        }
    }

    /// Отменить запуск контейнера кнопкой «Остановить», пока он ещё
    /// стартует: снять из очереди, убрать отметку «стартует» и сделать так,
    /// чтобы `performStartContainer` уже не смог его запустить или
    /// перезаписать состояние. Если Docker успел запустить контейнер,
    /// `performStartContainer` сам остановит его (см. проверку attempt).
    private func cancelStartingContainer(_ row: ContainerRow) {
        removePendingStart(for: row)
        startAttemptIDs.removeValue(forKey: row.id)
        startingContainerIDs.remove(row.id)
        // Цикл «создать и запустить» должен выйти, а не просить запуск заново.
        if let localID = row.localID {
            cancelledAfterCreateLocalIDs.insert(localID)
        }
        if let preparation = pendingStartImagePreparation, preparation.rowID == row.id {
            pendingStartImagePreparation = nil
            if imageDownloadTask != nil {
                cancelImageDownload()
            }
        }
        if !row.image.isEmpty {
            let canceledWaiter = cancelGuestImageWaiter(reference: row.image, owner: "start:\(row.id)")
            if !canceledWaiter {
                let otherWaiting = containerRows.contains { other in
                    guard other.id != row.id,
                          !other.image.isEmpty,
                          ImageName.same(other.image, row.image)
                    else { return false }
                    return startingContainerIDs.contains(other.id)
                        || pendingStarts.contains(rowID: other.id, keys: [other.localID])
                }
                if !otherWaiting {
                    cancelGuestImagePreparation(forReference: row.image)
                }
            }
        }
        if let localID = row.localID {
            Self.updateLocalContainer(localID, in: localStore) { container in
                if container.state != .running {
                    container.state = .exited
                }
                container.error = nil
            }
        }
        operationError = nil
        log.debug("контейнеры", "запуск приложения \(row.displayName) отменён")
        loadLocalState()
        refreshLog()
        if status.isReady, handle.current != nil, !pendingStarts.isEmpty {
            continuePendingStartIfNeeded()
        }
        // Если отменён единственный запуск, ради которого поднималась ВМ,
        // выключаем её (или откладываем выключение до готовности движка).
        let anyRunning = localContainers.contains {
            $0.id != row.localID && $0.id != row.id && $0.state == .running
        }
        let otherStartsPending = !pendingStarts.isEmpty || !startingContainerIDs.isEmpty
        let engineAliveOrStarting = busy || (handle.current.map { QEMU.isAlive($0) } ?? false)
        switch EngineStopRequestFlow.afterCancelledStart(
            anyRunning: anyRunning,
            otherStartsPending: otherStartsPending,
            engineReady: status.isReady,
            engineAliveOrStarting: engineAliveOrStarting
        ) {
        case .unavailable:
            break
        case .stopNow, .deferStop:
            requestEngineStop(reason: "запуск контейнера отменён")
        }
    }

    private func performStartContainer(row: ContainerRow, dockerID: String, attempt: UUID) {
        guard ContainerStartAttemptFlow.canBeginInDocker(
            attemptActive: startAttemptIDs[row.id] == attempt,
            dockerSyncing: dockerSyncing
        ) else { return }
        startingContainerIDs.insert(row.id)
        let client = dockerClient
        let log = self.log
        let store = localStore
        let localID = row.localID
        let registry = registrySearchContext()
        log.debug("контейнеры", "запуск приложения \(row.displayName) в ядре")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // Два контейнера на одном порту устройства одновременно
                // запускать нельзя — проверяем до обращения к Docker.
                if let localID, let local = (try? store.containers())?.first(where: { $0.id == localID }) {
                    let containers = (try? await client.listContainers(all: true)) ?? []
                    let occupied = ContainerPortRules.occupiedHostPorts(containers: containers, excludingID: dockerID)
                    if let conflict = ContainerPortRules.startConflict(ports: local.ports, occupied: occupied) {
                        throw ContainerStartError(description: conflict)
                    }
                }
                // Образ мог быть удалён, пока контейнер остался: тогда он
                // скачивается из реестра в ядро заново до запуска. Подготовка
                // идёт фоном и не занимает operationBusy: остальное приложение
                // в это время управляется как обычно.
                if !row.image.isEmpty,
                   await Self.existingImageInDocker(
                       reference: row.image,
                       client: client,
                       registry: registry
                   ) == nil {
                    _ = try await self?.prepareGuestImage(
                        reference: row.image,
                        owner: "start:\(row.id)"
                    )
                }
                // Запуск могли отменить кнопкой «Остановить», пока качался
                // образ: тогда не стартуем контейнер.
                let stillStarted = await MainActor.run { [weak self] in
                    self?.startAttemptIDs[row.id] == attempt
                }
                guard ContainerStartAttemptFlow.shouldContinueAfterImagePreparation(
                    attemptActive: stillStarted
                ) else { return }
                try await client.startContainer(id: dockerID)
                // Атомарная проверка после старта: либо фиксируем успех,
                // либо, если запуск отменили/перезапустили, не трогаем
                // состояние новой попытки и останавливаем контейнер.
                let applied = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.startAttemptIDs[row.id] == attempt else { return false }
                    self.startAttemptIDs.removeValue(forKey: row.id)
                    self.startingContainerIDs.remove(row.id)
                    // До первого ответа Docker, где контейнер уже `running`,
                    // держим строку в состоянии «Запускается…», иначе карточка
                    // успевает мигнуть серым с треугольником.
                    self.startHoldDockerIDs[row.id] = dockerID
                    self.scheduleStartHoldCleanup(rowID: row.id, dockerID: dockerID)
                    self.resetContainerReadiness(rowID: row.id)
                    if let localID {
                        Self.updateLocalContainer(localID, in: store) { container in
                            container.dockerID = dockerID
                            container.state = .running
                            container.error = nil
                        }
                    }
                    self.deferredEngineStopReason = nil
                    self.loadLocalState()
                    log.debug("контейнеры", "приложение \(row.displayName) запущено")
                    self.refreshLog()
                    self.refreshDocker(reason: "после запуска контейнера")
                    self.refreshContainerReadiness()
                    return true
                }
                if !applied {
                    let hasNewer = await MainActor.run { [weak self] in
                        self?.startAttemptIDs[row.id] != nil
                    }
                    if ContainerStartAttemptFlow.shouldStopAfterCancelledLateStart(
                        attemptActive: false,
                        hasNewerAttempt: hasNewer
                    ) {
                        try? await client.stopContainer(id: dockerID, timeoutSeconds: 5)
                        if let localID {
                            Self.updateLocalContainer(localID, in: store) { container in
                                if container.state != .running {
                                    container.state = .exited
                                }
                                container.error = nil
                            }
                        }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            guard self.startAttemptIDs[row.id] == nil else { return }
                            self.loadLocalState()
                            log.debug("контейнеры", "запуск приложения \(row.displayName) отменён")
                            self.refreshLog()
                            self.refreshDocker(reason: "после отмены запуска контейнера")
                        }
                    }
                }
            } catch {
                if Self.isCancellationError(error) {
                    await MainActor.run { [weak self] in
                        guard let self, self.startAttemptIDs[row.id] == attempt else { return }
                        self.startAttemptIDs.removeValue(forKey: row.id)
                        self.startingContainerIDs.remove(row.id)
                        self.startHoldDockerIDs.removeValue(forKey: row.id)
                        if let localID {
                            Self.updateLocalContainer(localID, in: store) { container in
                                if container.state != .running {
                                    container.state = .exited
                                }
                                container.error = nil
                            }
                        }
                        self.operationError = nil
                        self.loadLocalState()
                        log.debug("контейнеры", "подготовка образа отменена — запуск \(row.displayName) отменён")
                        self.refreshLog()
                        self.stopEngineWhenIdleIfNeeded()
                    }
                    return
                }
                let message = String(describing: error)
                var missing = false
                if case DockerClientError.unexpectedStatus(let code, _) = error, code == 404 {
                    missing = true
                }
                let applied = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.startAttemptIDs[row.id] == attempt else { return false }
                    self.startAttemptIDs.removeValue(forKey: row.id)
                    self.startingContainerIDs.remove(row.id)
                    self.startHoldDockerIDs.removeValue(forKey: row.id)
                    if let localID {
                        Self.updateLocalContainer(localID, in: store) { container in
                            container.error = message
                            if missing {
                                container.state = .pending
                                container.dockerID = nil
                            }
                        }
                    }
                    self.operationError = message
                    if missing, let localID {
                        self.setPendingStart(localID, rowID: row.id)
                    }
                    self.loadLocalState()
                    log.error("контейнеры", "приложение \(row.displayName) не запустилось: \(message)")
                    self.refreshLog()
                    if !missing {
                        self.stopEngineWhenIdleIfNeeded()
                    }
                    if missing, let localID {
                        self.syncWithDocker(
                            reason: "контейнер не найден в Docker — ищу по имени",
                            onlyContainerID: localID
                        )
                    }
                    return true
                }
                if !applied {
                    // Запуск отменён — ошибку отмены не показываем и
                    // оставляем контейнер в спокойном состоянии.
                    let hasNewer = await MainActor.run { [weak self] in
                        self?.startAttemptIDs[row.id] != nil
                    }
                    if !hasNewer {
                        if let localID {
                            Self.updateLocalContainer(localID, in: store) { container in
                                if container.state != .running {
                                    container.state = .exited
                                }
                                container.error = nil
                            }
                        }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            guard self.startAttemptIDs[row.id] == nil else { return }
                            self.operationError = nil
                            self.loadLocalState()
                            self.refreshLog()
                        }
                    }
                }
            }
        }
    }

    /// Отложенный запуск контейнеров после готовности Docker/синхронизации.
    /// Очередь обходится в порядке нажатия: контейнеры с готовым Docker Id
    /// запускаются сразу, остальные по одному синхронизируются (создаётся
    /// только выбранный), и цикл продолжается.
    private func continuePendingStartIfNeeded() {
        guard status.isReady, handle.current != nil else { return }
        // Контейнеры, чей образ ещё скачивается, откладываем и идём дальше:
        // остальные из очереди должны запускаться, не дожидаясь чужого
        // скачивания. Отложенные возвращаем в начало очереди в прежнем порядке.
        var skippedDownloading: [PendingContainerStart] = []
        defer {
            if !skippedDownloading.isEmpty {
                pendingStarts = ContainerPendingStartQueue(skippedDownloading + pendingStarts.items)
            }
        }
        while let entry = pendingStarts.first {
            let pendingAttemptActive = startAttemptIDs[entry.rowID] != nil
            guard ContainerStartAttemptFlow.canContinuePendingStart(
                attemptActive: pendingAttemptActive,
                pendingStart: true,
                engineReady: true,
                busy: busy,
                operationBusy: operationBusy,
                dockerSyncing: dockerSyncing,
                imageDownloadActive: false
            ) else { return }
            guard let row = containerRows.first(where: {
                $0.id == entry.rowID
                    || $0.localID == entry.key
                    || $0.dockerID == entry.key
            }) else {
                pendingStarts.removeFirst()
                clearStartTracking(for: entry.rowID)
                let message = "приложение для отложенного запуска не найдено"
                operationError = message
                log.error("контейнеры", message)
                refreshLog()
                continue
            }
            let image = localContainer(for: row)?.imageReference ?? row.image
            if isImageDownloading(imageReference: image) {
                log.debug("контейнеры", "запуск \(row.displayName) отложен: образ \(image) ещё скачивается")
                skippedDownloading.append(entry)
                _ = pendingStarts.removeFirst()
                continue
            }
            let local = localContainer(for: row)
            if row.dockerID == nil || (local?.isPending ?? false) {
                guard let localID = row.localID ?? local?.id else {
                    pendingStarts.removeFirst()
                    clearStartTracking(for: row.id)
                    let message = "у приложения \(row.displayName) нет локальной записи — включите ядро вручную"
                    operationError = message
                    log.error("контейнеры", message)
                    refreshLog()
                    continue
                }
                log.debug("контейнеры", "запуск приложения \(row.displayName): приложение ещё не создано в ядре — синхронизирую")
                refreshLog()
                syncWithDocker(
                    reason: "перед запуском контейнера",
                    onlyContainerID: localID,
                    allowImagePull: true
                )
                return
            }
            deferredEngineStopReason = nil
            pendingStarts.removeFirst()
            guard !row.isRunning else {
                clearStartTracking(for: row.id)
                log.debug("контейнеры", "приложение \(row.displayName) уже запущено")
                refreshLog()
                continue
            }
            guard let dockerID = row.dockerID else { continue }
            let attempt = startAttemptIDs[row.id] ?? UUID()
            startAttemptIDs[row.id] = attempt
            startingContainerIDs.insert(row.id)
            performStartContainer(row: row, dockerID: dockerID, attempt: attempt)
        }
    }

    /// Отложенные запуски при выключенном ядре: сначала готовим их образы на
    /// устройстве (скачивание в OCI-расклад и раскладка в containerd на
    /// images.img), и только когда образы всех отложенных запусков уже на
    /// iPhone — включаем ядро. Иначе гость пошёл бы в реестр сам, под TCI и без
    /// прогресса в интерфейсе.
    private func resumePendingStartsWhileEngineOff() {
        guard !(status.isReady && handle.current != nil) else {
            offlineImageFailures.removeAll()
            return
        }
        guard !busy, !operationBusy else {
            schedulePendingStartResumeIfNeeded()
            return
        }
        var items: [(entry: PendingContainerStart, pending: PendingStartEngineFlow.Pending)] = []
        for entry in pendingStarts.items {
            let local = localContainers.first { $0.id == entry.key }
            let row = containerRows.first(where: {
                $0.id == entry.rowID || $0.localID == entry.key || $0.dockerID == entry.key
            })
            let reference = (local?.imageReference ?? row?.image ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let ready = reference.isEmpty || isImageAvailableOffline(reference: reference)
            items.append((
                entry,
                PendingStartEngineFlow.Pending(
                    reference: reference,
                    imageReady: ready,
                    blocked: !reference.isEmpty && offlineImageFailures.contains(ImageName.key(reference))
                )
            ))
        }
        switch PendingStartEngineFlow.decide(
            items.map(\.pending),
            downloadActive: imageDownloadTask != nil
        ) {
        case .wait:
            return
        case .startEngine:
            log.debug("контейнеры", "отложенный запуск: образы на устройстве — включаю ядро")
            refreshLog()
            startEngineIfNeeded()
        case .prepareImage(let reference):
            guard let target = items.first(where: { $0.pending.reference == reference }) else { return }
            let localID: String? = localContainers.contains { $0.id == target.entry.key }
                ? target.entry.key
                : nil
            pendingStartImagePreparation = PendingStartImagePreparation(
                rowID: target.entry.rowID,
                localID: localID,
                reference: reference,
                attempt: startAttemptIDs[target.entry.rowID] ?? UUID()
            )
            log.debug(
                "контейнеры",
                "отложенный запуск: сначала готовлю образ \(reference) на устройстве"
            )
            refreshLog()
            downloadImage(reference: reference)
            if imageDownloadTask == nil {
                offlineImageFailures.insert(ImageName.key(reference))
            }
        }
    }

    /// Снять из очереди отложенные запуски, которым нужен этот образ: без него
    /// они не начнутся, и строка не должна висеть в «запускается». Повтор — по ▶.
    private func dropPendingStarts(forFailedImage reference: String) {
        let doomed = pendingStarts.items.filter { entry in
            let local = localContainers.first { $0.id == entry.key }
            let row = containerRows.first(where: {
                $0.id == entry.rowID || $0.localID == entry.key || $0.dockerID == entry.key
            })
            let image = (local?.imageReference ?? row?.image ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return !image.isEmpty && ImageName.same(image, reference)
        }
        guard !doomed.isEmpty else { return }
        for entry in doomed {
            let row = containerRows.first(where: {
                $0.id == entry.rowID || $0.localID == entry.key || $0.dockerID == entry.key
            })
            let local = localContainers.first { $0.id == entry.key }
            pendingStarts.remove(rowID: entry.rowID, keys: [entry.key, local?.dockerID, row?.dockerID])
            for key in [entry.rowID, entry.key, local?.dockerID, row?.dockerID].compactMap({ $0 }) {
                startAttemptIDs.removeValue(forKey: key)
                startingContainerIDs.remove(key)
                startHoldDockerIDs.removeValue(forKey: key)
            }
        }
        loadLocalState()
    }

    /// Повторить проверку отложенных запусков через короткую паузу: так она
    /// дождётся конца чужой операции и не поднимет ядро раньше образа.
    private func schedulePendingStartResumeIfNeeded() {
        guard !pendingStartResumeScheduled, !pendingStarts.isEmpty else { return }
        pendingStartResumeScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self else { return }
            self.pendingStartResumeScheduled = false
            self.resumePendingStartsWhileEngineOff()
        }
    }

    /// Запуск не удался (движок не поднялся): снимаем из очереди все
    /// отложенные запуски, чтобы строки не висели в «запускается».
    private func failPendingStart(_ reason: String) {
        guard !pendingStarts.isEmpty else { return }
        let entries = pendingStarts.items
        pendingStarts.removeAll()
        for entry in entries {
            clearStartTracking(for: entry.rowID)
            startAttemptIDs.removeValue(forKey: entry.rowID)
            startAttemptIDs.removeValue(forKey: entry.key)
            startingContainerIDs.remove(entry.rowID)
            startingContainerIDs.remove(entry.key)
        }
        operationError = reason
        for entry in entries {
            let name = localContainers.first {
                $0.id == entry.key || $0.dockerID == entry.key || $0.id == entry.rowID
            }?.displayName ?? entry.key
            log.error("контейнеры", "запуск приложения \(name) не выполнен: \(reason)")
        }
        refreshLog()
    }

    private nonisolated static func updateLocalContainer(
        _ localID: String,
        in store: LocalStore,
        _ body: (inout LocalContainer) -> Void
    ) {
        _ = try? store.updateContainers { list in
            guard let index = list.firstIndex(where: { $0.id == localID }) else { return }
            body(&list[index])
        }
    }

    private nonisolated static func containerUsesImage(
        _ container: DockerContainer,
        reference: String,
        dockerID: String?
    ) -> Bool {
        if let dockerID, !dockerID.isEmpty, container.image == dockerID { return true }
        return ImageName.same(container.image, reference)
    }

    private nonisolated static func markLocalContainerStopped(dockerID: String, in store: LocalStore) {
        _ = try? store.updateContainers { list in
            for index in list.indices where list[index].dockerID == dockerID {
                if list[index].state == .running {
                    list[index].state = .exited
                }
                list[index].error = nil
            }
        }
    }

    /// Удалить образ: из хранилища устройства и/или из Docker. Если Docker
    /// выключен, удаление из Docker ставится в очередь и выполняется при
    /// включении ВМ. Контейнер, созданный из образа, не мешает удалению: если
    /// он запущен, он останавливается, его запись и снапшот остаются в
    /// containerd, а при следующем запуске недостающий образ скачается заново.
    /// Удалить образ по имени (обёртка для UI и кнопки «Удалить выбранное»):
    /// ищет строку образа и вызывает то же удаление, что и у строки. `nil` —
    /// успех, иначе текст ошибки.
    @discardableResult
    func removeImage(reference raw: String) async -> String? {
        let reference = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else { return "не указан образ" }
        guard !operationBusy else { return "Дождитесь завершения текущей операции" }
        guard let row = imageRows.first(where: { image in
            ImageName.same(image.reference, reference)
                || image.reference == reference
                || image.id == reference
        }) else {
            return "Образ «\(reference)» не найден"
        }
        return await removeImageRow(row)
    }

    /// Удалить образ: из хранилища устройства и/или из Docker. Если Docker
    /// выключен, удаление из Docker ставится в очередь и выполняется при
    /// включении ВМ. Контейнер, созданный из образа, не мешает удалению: если
    /// он запущен, он останавливается, его запись и снапшот остаются в
    /// containerd, а при следующем запуске недостающий образ скачается заново.
    func deleteImageRow(_ row: ImageRow) {
        guard !operationBusy else { return }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.removeImageRow(row)
        }
    }

    private struct ImageLocalRemovalOutcome: Sendable {
        let reference: String
        let error: String?
    }

    /// Удалить несколько выбранных образов одним пакетом: занимает
    /// `operationBusy` один раз (ждёт чужую операцию, а не отказывает своим
    /// же вызовам), при готовом Docker параллельно снимает образы в TaskGroup
    /// и последовательно чистит хранилище устройства, при выключенной ВМ убирает
    /// все образы с дисков устройства одним `ContainerdStore.sync`. В конце один
    /// `refreshDocker`/`syncWithDocker`. Возвращает `nil` или текст ошибок
    /// через `"; "` (он же публикуется в `operationError`).
    @discardableResult
    func removeImages(_ rows: [ImageRow]) async -> String? {
        operationError = nil
        var seen = Set<String>()
        let targets = rows.filter { row in
            let reference = row.reference.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reference.isEmpty else { return false }
            return seen.insert(reference.lowercased()).inserted
        }
        guard !targets.isEmpty else { return nil }
        if let downloading = targets.first(where: { isImageDownloading(imageReference: $0.reference) }) {
            let message = "Образ «\(downloading.reference)» сейчас скачивается"
            operationError = message
            return message
        }
        if imageDownloadTask != nil {
            let message = "Дождитесь окончания скачивания образа"
            operationError = message
            return message
        }
        for target in targets {
            importedDeviceImageKeys.remove(ImageName.key(target.reference))
        }
        // Не отказываем «своим же» из-за параллельной операции: ждём, пока
        // завершится текущая (как пакетное удаление контейнеров).
        var waited = 0
        while operationBusy && waited < 300 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        guard !operationBusy else { return "Дождитесь завершения текущей операции" }
        operationBusy = true
        operationStage = targets.count == 1
            ? "удаляю образ \(targets[0].reference)"
            : "удаляю образы (\(targets.count))"
        let dockerReady = status.isReady && handle.current != nil
        let client = dockerClient
        let store = localStore
        let logRef = log
        let references = targets.map(\.reference)
        var errors: [String] = []
        var failedReferences = Set<String>()

        if dockerReady {
            logRef.info("образы", "удаляю образы (устройство и Docker): \(references.joined(separator: ", "))")
            do {
                let containers = try await client.listContainers(all: true)
                let dockerImagesList = try await client.listImages()
                var resolved: [(row: ImageRow, dockerID: String?)] = []
                for row in targets {
                    var dockerID = row.dockerID.flatMap { id in
                        dockerImagesList.first(where: { $0.id == id })?.id
                    }
                    if dockerID == nil {
                        dockerID = dockerImagesList.first { image in
                            image.references.contains { ImageName.same($0, row.reference) }
                        }?.id
                    }
                    if dockerID == nil, let known = row.dockerID, !known.isEmpty {
                        // Устаревший ID: Docker ответит 404 — считаем уже удалённым.
                        dockerID = known
                    }
                    resolved.append((row, dockerID))
                }
                var stopped = Set<String>()
                for container in containers where container.isRunning {
                    let uses = resolved.contains { entry in
                        Self.containerUsesImage(
                            container,
                            reference: entry.row.reference,
                            dockerID: entry.dockerID
                        )
                    }
                    guard uses, stopped.insert(container.id).inserted else { continue }
                    logRef.info(
                        "образы",
                        "останавливаю приложение \(container.displayName) перед удалением образов"
                    )
                    do {
                        try await client.stopContainer(id: container.id, timeoutSeconds: 5)
                        Self.markLocalContainerStopped(dockerID: container.id, in: store)
                    } catch {
                        let message = "остановка приложения \(container.displayName): \(error)"
                        errors.append(message)
                        failedReferences.formUnion(
                            resolved.filter {
                                Self.containerUsesImage(
                                    container,
                                    reference: $0.row.reference,
                                    dockerID: $0.dockerID
                                )
                            }.map(\.row.reference)
                        )
                        logRef.error("образы", message)
                    }
                }
                let jobs: [(id: String, name: String)] = resolved.compactMap { entry in
                    guard let id = entry.dockerID, !id.isEmpty else { return nil }
                    return (id, entry.row.reference)
                }
                await withTaskGroup(of: (String, String?).self) { group in
                    for job in jobs {
                        let id = job.id
                        let name = job.name
                        let c = client
                        group.addTask {
                            do {
                                try await c.removeImage(id: id)
                                return (name, nil)
                            } catch let error as DockerClientError {
                                if case .unexpectedStatus(let code, _) = error, code == 404 {
                                    return (name, nil)
                                }
                                return (name, String(describing: error))
                            } catch {
                                return (name, String(describing: error))
                            }
                        }
                    }
                    for await outcome in group {
                        if let message = outcome.1 {
                            errors.append("\(outcome.0): \(message)")
                            failedReferences.insert(outcome.0)
                            logRef.error("образы", "удаление \(outcome.0) в ядре не удалось: \(message)")
                        }
                    }
                }
            } catch {
                let message = String(describing: error)
                errors.append(message)
                failedReferences.formUnion(references)
                logRef.error("образы", "удаление образов в ядре не удалось: \(message)")
            }
        } else {
            logRef.info("образы", "удаляю образы с устройства без ядро: \(references.joined(separator: ", "))")
        }

        // Хранилище iPhone чистим в фоне и всегда для всех выбранных имён:
        // отсутствующий в раскладе образ — не ошибка.
        let localOutcomes = await Task.detached(priority: .userInitiated) {
            Self.removeLocalImages(references: references, store: store)
        }.value
        for outcome in localOutcomes {
            if let error = outcome.error {
                errors.append("\(outcome.reference): \(error)")
                failedReferences.insert(outcome.reference)
                logRef.error("образы", "удаление \(outcome.reference) с устройства не удалось: \(error)")
            }
        }

        if !dockerReady {
            do {
                try store.updatePendingDeletes { pending in
                    for reference in references
                    where !pending.imageReferences.contains(where: { ImageName.same($0, reference) }) {
                        pending.imageReferences.append(reference)
                    }
                }
            } catch {
                logRef.warn("store", "очередь удалений не сохранилась: \(error)")
            }
            if !busy && localVolumeDiskAvailable {
                let pendingCleanup = (try? store.pendingDeletes()) ?? PendingDeletes()
                let pendingRemovals = pendingCleanup.imageReferences
                let pendingContainerRemovals = pendingCleanup.containerIDs
                let layout = store.layout
                let paths = self.paths
                do {
                    let syncReport = try await Task.detached(priority: .userInitiated) {
                        try ContainerdStore.sync(
                            imagesDisk: paths.imagesDisk,
                            layout: layout,
                            removing: pendingRemovals,
                            removingContainers: pendingContainerRemovals,
                            log: { message in logRef.info("образы", message) }
                        )
                    }.value
                    logRef.info(
                        "образы",
                        "образы удалены и с диска: образов \(syncReport.removedImages.count), слоёв \(syncReport.removedContent.count), снапшотов \(syncReport.removedSnapshots.count)"
                    )
                } catch {
                    let message = String(describing: error)
                    errors.append(message)
                    failedReferences.formUnion(references)
                    logRef.error("образы", "удаление образов с диска устройства не удалось: \(message)")
                }
            }
            let targetIDs = Set(targets.compactMap(\.dockerID))
            dockerImages.removeAll { image in
                if targetIDs.contains(image.id) { return true }
                return image.references.contains { reference in
                    references.contains { ImageName.same(reference, $0) }
                }
            }
            if dockerImagesKnown {
                saveDockerImageCache(dockerImages)
            } else {
                removeCachedDockerImages(ids: targetIDs, references: references)
            }
        }

        operationBusy = false
        operationStage = ""
        for reference in references where !failedReferences.contains(reference) {
            logRef.info("образы", "образ удалён: \(reference)")
        }
        loadLocalState()
        refreshLog()
        if dockerReady {
            refreshDocker(reason: "после удаления образов")
            syncWithDocker(reason: "после удаления образов")
        }
        if errors.isEmpty {
            operationError = nil
            return nil
        }
        let summary = errors.joined(separator: "; ")
        operationError = summary
        return summary
    }

    private nonisolated static func removeLocalImages(
        references: [String],
        store: LocalStore
    ) -> [ImageLocalRemovalOutcome] {
        references.map { reference in
            do {
                try store.removeImage(reference: reference)
                return ImageLocalRemovalOutcome(reference: reference, error: nil)
            } catch {
                return ImageLocalRemovalOutcome(reference: reference, error: String(describing: error))
            }
        }
    }

    @discardableResult
    private func removeImageRow(_ row: ImageRow) async -> String? {
        guard !operationBusy else { return "Дождитесь завершения текущей операции" }
        let name = row.reference
        if isImageDownloading(imageReference: name) {
            let message = "Образ «\(name)» сейчас скачивается"
            operationError = message
            return message
        }
        if imageDownloadTask != nil {
            let message = "Дождитесь окончания скачивания образа"
            operationError = message
            return message
        }
        operationError = nil
        importedDeviceImageKeys.remove(ImageName.key(name))
        let dockerReady = status.isReady && handle.current != nil
        if dockerReady {
            operationBusy = true
            operationStage = "удаляю образ \(name)"
            let client = dockerClient
            let log = self.log
            let store = localStore
            let knownDockerID = row.dockerID
            log.info("образы", "удаляю образ с устройства и из ядра: \(name)")
            do {
                // Если список Docker устарел или образа не было в нём,
                // всё равно проверяем Docker по имени: удаление должно
                // убрать образ из обоих мест.
                var dockerID = knownDockerID
                if dockerID == nil {
                    dockerID = try await client.findImage(reference: name)?.id
                }
                // Запущенные контейнеры из удаляемого образа сначала
                // останавливаются: контейнер остаётся в списке, но не
                // работает с образом, которого больше не будет.
                let containers = try await client.listContainers(all: true)
                for container in containers where container.isRunning
                    && Self.containerUsesImage(container, reference: name, dockerID: dockerID) {
                    log.info("образы", "останавливаю приложение \(container.displayName) перед удалением образа \(name)")
                    try await client.stopContainer(id: container.id, timeoutSeconds: 5)
                    Self.markLocalContainerStopped(dockerID: container.id, in: store)
                }
                if let dockerID {
                    try await client.removeImage(id: dockerID)
                }
                // iPhone всегда убирает образ у себя: при включённой ВМ
                // образ удаляют и ВМ, и локальное хранилище устройства.
                try store.removeImage(reference: name)
                operationBusy = false
                operationStage = ""
                loadLocalState()
                log.info("образы", "образ удалён: \(name)")
                refreshLog()
                refreshDocker(reason: "после удаления образа")
                syncWithDocker(reason: "после удаления образа")
                return nil
            } catch {
                let message = String(describing: error)
                operationBusy = false
                operationStage = ""
                operationError = message
                log.error("образы", "удаление \(name) не удалось: \(message)")
                refreshLog()
                return message
            }
        }
        if row.inStore {
            do {
                try localStore.removeImage(reference: row.reference)
                log.info("образы", "образ удалён с устройства: \(name)")
            } catch {
                let message = String(describing: error)
                operationError = message
                log.error("образы", "удаление \(name) не удалось: \(message)")
                return message
            }
        }
        enqueuePendingDelete(imageReference: name)
        // ВМ выключена: убираем образ и его блобы/снапшоты из containerd на
        // images.img силами iPhone, не запуская гостя. Список удаления
        // передаём явно: образы, скачанные гостем из реестра, в OCI-раскладе
        // iPhone не значатся и должны сохраняться до явного удаления.
        let pendingCleanup = (try? localStore.pendingDeletes()) ?? PendingDeletes()
        let pendingRemovals = pendingCleanup.imageReferences
        let pendingContainerRemovals = pendingCleanup.containerIDs
        operationBusy = true
        operationStage = "убираю образ с диска устройства"
        let layout = localStore.layout
        let paths = self.paths
        // Править images.img можно только когда ВМ точно не исполняется и не
        // запускается: иначе пойдёт второй ContainerdStore.sync поверх
        // раскладки, которую делает старт/остановка ВМ.
        let vmOffline = !busy && localVolumeDiskAvailable
        let logRef = log
        var failure: String?
        if vmOffline {
            do {
                let syncReport = try await Task.detached(priority: .userInitiated) {
                    try ContainerdStore.sync(
                        imagesDisk: paths.imagesDisk,
                        layout: layout,
                        removing: pendingRemovals,
                        removingContainers: pendingContainerRemovals,
                        log: { message in logRef.info("образы", message) }
                    )
                }.value
                logRef.info("образы", "образ удалён и с диска: образов \(syncReport.removedImages.count), слоёв \(syncReport.removedContent.count), снапшотов \(syncReport.removedSnapshots.count)")
            } catch {
                failure = String(describing: error)
            }
        }
        operationBusy = false
        operationStage = ""
        if let failure {
            operationError = failure
            log.error("образы", "удаление \(name) с диска устройства не удалось: \(failure)")
        }
        if let dockerID = row.dockerID {
            dockerImages.removeAll { $0.id == dockerID }
        }
        dockerImages.removeAll { image in
            image.references.contains { ImageName.same($0, row.reference) }
        }
        if dockerImagesKnown {
            saveDockerImageCache(dockerImages)
        } else {
            removeCachedDockerImages(ids: row.dockerID.map { [$0] } ?? [], references: [row.reference])
        }
        loadLocalState()
        refreshLog()
        return failure
    }

    /// Итог удаления контейнеров прямо на дисках устройства (без запущенной ВМ).
    private struct OfflineContainerRemovalOutcome: Sendable {
        var removedContainers = 0
        var removedStates = 0
        var removedVolumes: [String] = []
        var failedIDs: Set<String> = []
        var failures: [String] = []
        var isSuccess: Bool { failures.isEmpty }
    }

    /// Имена томов удаляемых контейнеров: из локальных записей и из карты
    /// томов, снятой с Docker (там могут быть тома, созданные самим Docker).
    private nonisolated static func volumeNamesForRemoval(
        local: [LocalContainer],
        dockerMounts: [ContainerMount]
    ) -> [String] {
        var names = Set<String>()
        for container in local {
            for mount in container.mounts where !mount.volumeName.isEmpty {
                names.insert(mount.volumeName)
            }
        }
        for mount in dockerMounts where !mount.volumeName.isEmpty {
            names.insert(mount.volumeName)
        }
        return names.sorted()
    }

    /// Убрать контейнеры из containerd на `images.img` (`meta.db` и снапшоты)
    /// и их каталоги из `/var/lib/stead/containers/<id>` на `data.img`, а при
    /// `removeVolumes` — и незанятые тома. Выполняется при выключенной ВМ.
    private nonisolated static func removeContainersOffline(
        dockerIDs: [String],
        volumeNames: [String],
        refCounts: [String: Int],
        removeVolumes: Bool,
        imagesDisk: URL,
        dataDisk: URL,
        layout: ImageLayout,
        pendingImageRemovals: [String],
        log: @escaping @Sendable (String) -> Void
    ) -> OfflineContainerRemovalOutcome {
        var outcome = OfflineContainerRemovalOutcome()
        if !dockerIDs.isEmpty {
            do {
                let report = try ContainerdStore.sync(
                    imagesDisk: imagesDisk,
                    layout: layout,
                    removing: pendingImageRemovals,
                    removingContainers: dockerIDs,
                    log: { message in log(message) }
                )
                outcome.removedContainers = report.removedContainers.count
            } catch {
                outcome.failedIDs.formUnion(dockerIDs)
                outcome.failures.append("хранилище образов: \(error)")
            }
            let logs = LocalLogStore(disk: dataDisk)
            for id in dockerIDs {
                do {
                    if try logs.removeContainerState(containerID: id) {
                        outcome.removedStates += 1
                    }
                } catch {
                    outcome.failedIDs.insert(id)
                    outcome.failures.append("папка приложения \(id.prefix(12)): \(error)")
                }
            }
        }
        if removeVolumes {
            let store = LocalVolumeStore(disk: dataDisk)
            for name in volumeNames where (refCounts[name] ?? 0) == 0 {
                do {
                    try store.removeVolume(name: name, force: false, refCounts: refCounts)
                    outcome.removedVolumes.append(name)
                } catch let error as LocalVolumeError {
                    if case .notFound = error { continue }
                    outcome.failures.append("том \(name): \(error)")
                } catch {
                    outcome.failures.append("том \(name): \(error)")
                }
            }
        }
        return outcome
    }

    /// Очистить данные приложения: удалить записываемый слой (rootfs)
    /// и тома, которые не используются другими приложениями, затем
    /// пересоздать контейнер из образа с прежними настройками. Приложение
    /// остаётся остановленным; работает и при выключенном ядре (контейнер
    /// убирается с дисков устройства и пересоздастся при включении ядра), и при
    /// готовом Docker. Общие тома других приложений не удаляются.
    /// `nil` — успех, иначе текст ошибки.
    @discardableResult
    func clearContainerData(_ row: ContainerRow) async -> String? {
        guard canLocalOperate else { return "Дождитесь завершения текущей операции" }
        if busy { return "Дождитесь завершения запуска ядра и повторите" }
        guard let localID = row.localID,
              let original = localContainers.first(where: { $0.id == localID }) else {
            return "очистить данные можно только у приложения, созданного в Stead"
        }
        let dockerReady = status.isReady && handle.current != nil
        if !dockerReady, !localVolumeDiskAvailable {
            return "Дождитесь остановки ядра и повторите"
        }
        let displayName = row.displayName
        let dockerID = original.dockerID
        let cachedMounts = dockerID.flatMap { containerDockerMounts[$0] } ?? []
        let othersUsed = ContainerDataClear.usedByOthers(localContainers, excludingID: localID)
        removePendingStart(for: row)
        clearStartTracking(for: row.id)
        containerReadinessByRowID.removeValue(forKey: row.id)
        operationError = nil
        operationBusy = true
        operationStage = "очищаю данные приложения \(displayName)"
        log.debug(
            "контейнеры",
            "очищаю данные \(displayName)"
        )
        refreshLog()
        let client = dockerClient
        let store = localStore
        let log = self.log
        let result: (saved: LocalContainer?, error: String?)
        if dockerReady {
            result = await Task.detached(priority: .userInitiated) { [client] in
                var failures: [String] = []
                var inspected = cachedMounts
                if let dockerID {
                    if let info = try? await client.inspectContainer(id: dockerID) {
                        inspected += ContainerVolumeMounts.mounts(from: info.mounts ?? [])
                    }
                    do {
                        try await client.removeContainer(id: dockerID, force: true, volumes: false)
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            // Уже удалён — это не ошибка очистки.
                        } else {
                            return (nil, error.description)
                        }
                    } catch {
                        return (nil, error.localizedDescription)
                    }
                }
                let volumeNames = ContainerDataClear.volumesToRemove(
                    local: original.mounts,
                    inspected: inspected,
                    usedByOthers: othersUsed
                )
                for name in volumeNames {
                    do {
                        try await client.removeVolume(name: name, force: false)
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 || code == 409 {
                            // 404 — тома уже нет, 409 — том занят другим приложением.
                            continue
                        }
                        failures.append("том \(name): \(error.description)")
                    } catch {
                        failures.append("том \(name): \(error.localizedDescription)")
                    }
                }
                var saved = original
                saved.dockerID = nil
                saved.state = .pending
                saved.error = nil
                do {
                    try Self.updateContainer(saved, in: store)
                } catch {
                    return (nil, "запись приложения не сохранилась: \(error)")
                }
                return (saved, failures.isEmpty ? nil : failures.joined(separator: "; "))
            }.value
        } else {
            var refCounts: [String: Int] = [:]
            for container in localContainers where container.id != localID {
                var seen = Set<String>()
                for mount in container.mounts where !mount.volumeName.isEmpty {
                    guard seen.insert(mount.volumeName).inserted else { continue }
                    refCounts[mount.volumeName, default: 0] += 1
                }
            }
            let volumeNames = ContainerDataClear.volumesToRemove(
                local: original.mounts,
                inspected: cachedMounts,
                usedByOthers: []
            )
            let imagesDisk = paths.imagesDisk
            let dataDisk = paths.dataDisk
            let layout = localStore.layout
            let pendingImages = ((try? localStore.pendingDeletes()) ?? PendingDeletes()).imageReferences
            let logRef = log
            result = await Task.detached(priority: .userInitiated) {
                var failures: [String] = []
                if let dockerID {
                    let removal = EngineController.removeContainersOffline(
                        dockerIDs: [dockerID],
                        volumeNames: [],
                        refCounts: refCounts,
                        removeVolumes: false,
                        imagesDisk: imagesDisk,
                        dataDisk: dataDisk,
                        layout: layout,
                        pendingImageRemovals: pendingImages,
                        log: { message in logRef.info("образы", message) }
                    )
                    if removal.failedIDs.contains(dockerID) {
                        return (nil, removal.failures.joined(separator: "; "))
                    }
                    failures += removal.failures
                }
                if !volumeNames.isEmpty {
                    let volumes = EngineController.removeContainersOffline(
                        dockerIDs: [],
                        volumeNames: volumeNames,
                        refCounts: refCounts,
                        removeVolumes: true,
                        imagesDisk: imagesDisk,
                        dataDisk: dataDisk,
                        layout: layout,
                        pendingImageRemovals: pendingImages,
                        log: { message in logRef.info("образы", message) }
                    )
                    failures += volumes.failures
                }
                var saved = original
                saved.dockerID = nil
                saved.state = .pending
                saved.error = nil
                do {
                    try Self.updateContainer(saved, in: store)
                } catch {
                    return (nil, "запись приложения не сохранилась: \(error)")
                }
                return (saved, failures.isEmpty ? nil : failures.joined(separator: "; "))
            }.value
        }
        operationBusy = false
        operationStage = ""
        if let dockerID {
            containerDockerMounts.removeValue(forKey: dockerID)
            removeCachedDockerContainers([dockerID])
            dockerContainers.removeAll { $0.id == dockerID }
        }
        guard result.saved != nil else {
            let message = result.error ?? "не удалось очистить данные приложения"
            operationError = message
            log.error("контейнеры", "данные приложения \(displayName) не очищены: \(message)")
            refreshLog()
            return message
        }
        loadLocalState()
        if let error = result.error {
            operationError = error
            log.error("контейнеры", "данные приложения \(displayName) очищены не полностью: \(error)")
            refreshLog()
            return error
        }
        operationError = nil
        log.debug("контейнеры", "данные приложения \(displayName) очищены; приложение пересоздаётся из образа")
        refreshLog()
        if status.isReady, handle.current != nil {
            syncWithDocker(reason: "после очистки данных", onlyContainerID: localID)
        }
        return nil
    }

    /// Удалить контейнер: локальную запись и/или контейнер Docker. При
    /// выключенной ВМ запись и контейнер убираются сразу силами iPhone
    /// (containerd на `images.img` и каталог контейнера на `data.img`), без
    /// ожидания запуска ядра.
    /// `removeVolumes` — удалить и тома контейнера (`v=1` в Docker API).
    func deleteContainerRow(_ row: ContainerRow, removeVolumes: Bool = false) {
        guard !operationBusy else { return }
        operationError = nil
        let displayName = row.displayName
        var groupBefore: String?
        var removedLocal: LocalContainer?
        if let localID = row.localID {
            removedLocal = localContainers.first(where: { $0.id == localID })
            groupBefore = removedLocal?.groupID
            do {
                let list = try localStore.updateContainers { list in
                    list.removeAll { $0.id == localID }
                }
                localContainers = list
            } catch {
                let message = String(describing: error)
                operationError = message
                log.error("контейнеры", "приложение \(displayName) не удалилось с устройства: \(message)")
                return
            }
            if groupBefore != nil {
                // Группа из 0/1 приложения сворачивается локально сразу, не
                // дожидаясь удаления в Docker и простоя ядра.
                Task { @MainActor [weak self] in await self?.collapseLoneGroups() }
            }
        }
        guard let dockerID = row.dockerID else {
            log.debug("контейнеры", "приложение удалено с устройства: \(displayName)")
            refreshLog()
            if groupBefore != nil {
                Task { @MainActor [weak self] in await self?.collapseLoneGroups() }
            }
            return
        }
        let dockerReady = status.isReady && handle.current != nil
        if !dockerReady {
            enqueuePendingDelete(containerID: dockerID, removeVolumes: removeVolumes)
            let cachedMounts = containerDockerMounts[dockerID] ?? []
            localContainers.removeAll { $0.dockerID == dockerID }
            dockerContainers.removeAll { $0.id == dockerID }
            removeCachedDockerContainers([dockerID])
            guard localVolumeDiskAvailable else {
                // ВМ ещё жива (идёт остановка/пауза) — диск занят гостем,
                // удаление выполнится после её остановки.
                log.debug("контейнеры", "удалю приложение \(displayName) после остановки ядра")
                refreshLog()
                if groupBefore != nil {
                    Task { @MainActor [weak self] in await self?.collapseLoneGroups() }
                }
                return
            }
            let volumeNames = Self.volumeNamesForRemoval(
                local: removedLocal.map { [$0] } ?? [],
                dockerMounts: cachedMounts
            )
            let refCounts = localVolumeRefCounts()
            let pendingImages = ((try? localStore.pendingDeletes()) ?? PendingDeletes()).imageReferences
            let imagesDisk = paths.imagesDisk
            let dataDisk = paths.dataDisk
            let layout = localStore.layout
            let logRef = log
            operationBusy = true
            operationStage = "удаляю приложение \(displayName) с дисков устройства"
            logRef.debug("контейнеры", "убираю приложение \(displayName) с диска\(removeVolumes ? " вместе с томами" : "")")
            Task.detached(priority: .userInitiated) {
                let outcome = EngineController.removeContainersOffline(
                    dockerIDs: [dockerID],
                    volumeNames: volumeNames,
                    refCounts: refCounts,
                    removeVolumes: removeVolumes,
                    imagesDisk: imagesDisk,
                    dataDisk: dataDisk,
                    layout: layout,
                    pendingImageRemovals: pendingImages,
                    log: { message in logRef.info("образы", message) }
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    var pending = (try? self.localStore.pendingDeletes()) ?? PendingDeletes()
                    if !outcome.failedIDs.contains(dockerID) {
                        pending = ContainerDeletionFlow.applyingDeleteResult(
                            pending,
                            dockerID: dockerID,
                            succeeded: true
                        )
                    }
                    do {
                        try self.localStore.savePendingDeletes(pending)
                    } catch {
                        self.log.warn("store", "очередь удалений не сохранилась: \(error)")
                    }
                    self.operationBusy = false
                    self.operationStage = ""
                    if outcome.isSuccess {
                        self.log.debug(
                            "контейнеры",
                            "контейнер удалён: \(displayName) (записей: \(outcome.removedContainers), состояний: \(outcome.removedStates))\(outcome.removedVolumes.isEmpty ? "" : ", томов \(outcome.removedVolumes.joined(separator: ", "))")"
                        )
                    } else {
                        let message = outcome.failures.joined(separator: "; ")
                        self.operationError = message
                        self.log.error("контейнеры", "удаление \(displayName) с дисков устройства не удалось: \(message)")
                    }
                    self.refreshLog()
                    if groupBefore != nil {
                        Task { @MainActor [weak self] in await self?.collapseLoneGroups() }
                    }
                }
            }
            return
        }
        operationBusy = true
        operationStage = "удаляю приложение \(displayName)"
        let client = dockerClient
        let log = self.log
        log.debug("контейнеры", "удаляю приложение \(displayName)\(removeVolumes ? " вместе с томами" : "")")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.removeContainer(id: dockerID, force: true, volumes: removeVolumes)
                await MainActor.run {
                    guard let self else { return }
                    self.loadLocalState()
                    self.operationBusy = false
                    self.operationStage = ""
                    self.log.debug("контейнеры", "приложение удалено: \(displayName)")
                    self.refreshLog()
                    self.refreshDocker(reason: "после удаления контейнера")
                    self.syncWithDocker(reason: "после удаления контейнера")
                    if self.containerGroups.contains(where: { group in
                        self.containers(inGroup: group.name).count <= 1
                    }) {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            await self.collapseLoneGroups()
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let message = String(describing: error)
                    self.operationBusy = false
                    self.operationStage = ""
                    self.operationError = message
                    self.log.error("контейнеры", "удаление \(displayName) не удалось: \(message)")
                }
            }
        }
    }

    /// Фоновое удаление нескольких контейнеров: локальные записи и строки
    /// исчезают сразу; при готовом Docker удаление идёт через Docker API, при
    /// выключенной ВМ контейнеры убираются сразу на дисках устройства (containerd
    /// и `data.img`). Удаление в Docker — параллельно в `TaskGroup` (без
    /// `operationBusy` по одному), в конце один раз обновляется Docker.
    /// Возвращает `nil` или текст ошибок (он же публикуется в `operationError`).
    @discardableResult
    func deleteContainersInBackground(
        _ rows: [ContainerRow],
        removeVolumes: Bool = false,
        closingGroups: [String] = []
    ) async -> String? {
        guard !rows.isEmpty else { return nil }
        operationError = nil
        var affectedGroups = Set<String>()
        for row in rows {
            clearStartTracking(for: row.id)
            removePendingStart(for: row)
            startAttemptIDs.removeValue(forKey: row.id)
            startingContainerIDs.remove(row.id)
        }
        var before: [LocalContainer] = []
        var plannedDockerIDs: [String] = []
        affectedGroups = []
        let list: [LocalContainer]
        do {
            list = try localStore.updateContainers { current in
                before = current
                let plan = ContainerDeletionFlow.plan(rows: rows, local: current)
                plannedDockerIDs = plan.dockerIDs
                affectedGroups = plan.affectedGroups
                current = plan.remainingLocal
            }
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "фоновое удаление не сохранилось на устройстве: \(message)")
            return message
        }
        let dockerIDs = plannedDockerIDs
        localContainers = list
        // Группы, которые удаляются вместе с содержимым, убираем из UI и
        // groups.json сразу, не дожидаясь медленного удаления контейнеров/сетей
        // в Docker.
        let closingGroupsLocally = GroupRemovalFlow.uniqueGroupNames(closingGroups)
        var closingNetworksByName: [String: String] = [:]
        for group in closingGroupsLocally {
            if let network = Self.existingGroupNetworkName(for: group) ?? Self.dockerNetworkName(for: group) as String? {
                closingNetworksByName[group] = network
            }
        }
        for group in closingGroupsLocally where containerGroups.contains(where: { $0.name == group }) {
            if let error = removeGroupLocally(name: group) {
                log.warn("сети", "группа \(group) не удалена локально: \(error)")
            }
        }
        if !affectedGroups.isEmpty || !closingGroupsLocally.isEmpty {
            // Свёртка 0/1-групп локальная: не ждём Docker и простоя ядра.
            await collapseLoneGroups()
        }
        var cachedMounts: [ContainerMount] = []
        if !dockerIDs.isEmpty {
            let ids = Set(dockerIDs)
            for id in dockerIDs { cachedMounts.append(contentsOf: containerDockerMounts[id] ?? []) }
            dockerContainers.removeAll { ids.contains($0.id) }
            removeCachedDockerContainers(ids)
        }
        if !dockerIDs.isEmpty {
            do {
                try localStore.updatePendingDeletes { pending in
                    pending = ContainerDeletionFlow.queueingPendingDeletes(
                        pending,
                        dockerIDs: dockerIDs,
                        removeVolumes: removeVolumes
                    )
                }
            } catch {
                log.warn("store", "очередь удалений не сохранилась: \(error)")
            }
        }
        refreshLog()

        let dockerReady = status.isReady && handle.current != nil
        let closingGroupNetworks = GroupRemovalFlow.networkGroupNamesToRemove(
            dockerReady: dockerReady,
            closingGroups: closingGroupsLocally
        )
        guard dockerReady, !dockerIDs.isEmpty else {
            // Ранний выход: dockerID ещё нет (участники только в очереди
            // iPhone), но сеть закрытой группы в готовом Docker могла остаться.
            // Удаляем её так же в фоне, не ожидая ответа сети.
            for group in closingGroupNetworks {
                removeGroupNetworkInBackground(group, networkName: closingNetworksByName[group])
            }
            if dockerReady || dockerIDs.isEmpty {
                for row in rows {
                    log.debug("контейнеры", "приложение удалено с устройства: \(row.displayName)")
                }
                if !affectedGroups.isEmpty {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.collapseLoneGroups()
                    }
                }
                return nil
            }
            // ВМ выключена: убираем контейнеры из containerd на images.img и
            // их каталоги/тома на data.img силами iPhone, не запуская гостя.
            guard localVolumeDiskAvailable else {
                for row in rows {
                    log.debug("контейнеры", "удалю приложение \(row.displayName) после остановки ядра\(removeVolumes ? " вместе с томами" : "")")
                }
                if !affectedGroups.isEmpty {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.collapseLoneGroups()
                    }
                }
                return nil
            }
            let namesByID = Dictionary(uniqueKeysWithValues: dockerIDs.map { id -> (String, String) in
                let name = rows.first(where: { $0.dockerID == id })?.displayName ?? String(id.prefix(12))
                return (id, name)
            })
            let removedLocal = before.filter { container in
                guard let id = container.dockerID else { return false }
                return dockerIDs.contains(id)
            }
            let volumeNames = Self.volumeNamesForRemoval(local: removedLocal, dockerMounts: cachedMounts)
            let refCounts = localVolumeRefCounts()
            let pendingImages = ((try? localStore.pendingDeletes()) ?? PendingDeletes()).imageReferences
            let imagesDisk = paths.imagesDisk
            let dataDisk = paths.dataDisk
            let layout = localStore.layout
            let store = localStore
            let logRef = log
            // Запись в containerd на images.img и data.img нельзя совмещать с
            // другой операцией (скачивание образа, остановка ВМ, удаление):
            // занимаем общий operationBusy, чтобы второй вызов не стартовал
            // второй ContainerdStore.sync поверх того же диска.
            while operationBusy {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            operationBusy = true
            operationStage = "убираю приложения с дисков устройства"
            logRef.debug("контейнеры", "убираю \(dockerIDs.count) контейнер(ов) с диска\(removeVolumes ? " вместе с томами" : "")")
            let outcome = await Task.detached(priority: .userInitiated) {
                EngineController.removeContainersOffline(
                    dockerIDs: dockerIDs,
                    volumeNames: volumeNames,
                    refCounts: refCounts,
                    removeVolumes: removeVolumes,
                    imagesDisk: imagesDisk,
                    dataDisk: dataDisk,
                    layout: layout,
                    pendingImageRemovals: pendingImages,
                    log: { message in logRef.info("образы", message) }
                )
            }.value
            operationBusy = false
            operationStage = ""
            var jobsPending = (try? store.pendingDeletes()) ?? PendingDeletes()
            for id in dockerIDs where !outcome.failedIDs.contains(id) {
                jobsPending = ContainerDeletionFlow.applyingDeleteResult(
                    jobsPending,
                    dockerID: id,
                    succeeded: true
                )
                log.debug("контейнеры", "приложение удалено с устройства: \(namesByID[id] ?? String(id.prefix(12)))")
            }
            do {
                try store.savePendingDeletes(jobsPending)
            } catch {
                log.warn("store", "очередь удалений не сохранилась: \(error)")
            }
            for group in closingGroupNetworks {
                removeGroupNetworkInBackground(group, networkName: closingNetworksByName[group])
            }
            let failureText = outcome.isSuccess ? nil : outcome.failures.joined(separator: "; ")
            if let failureText {
                operationError = failureText
                log.error("контейнеры", "удаление контейнеров с дисков устройства не удалось: \(failureText)")
            } else {
                log.debug(
                    "контейнеры",
                    "контейнеры удалены: \(outcome.removedContainers), состояний: \(outcome.removedStates)\(outcome.removedVolumes.isEmpty ? "" : ", томов \(outcome.removedVolumes.count)")"
                )
            }
            refreshLog()
            if !affectedGroups.isEmpty {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.collapseLoneGroups()
                }
            }
            return failureText
        }

        let jobs: [(id: String, name: String)] = dockerIDs.map { id in
            let name = rows.first(where: { $0.dockerID == id })?.displayName ?? String(id.prefix(12))
            return (id, name)
        }
        let client = dockerClient
        let store = localStore
        log.debug("контейнеры", "фоновое удаление: \(jobs.count) контейнер(ов)\(removeVolumes ? " с томами" : "")")
        refreshLog()
        var results: [(id: String, message: String?)] = []
        await withTaskGroup(of: (String, String?).self) { group in
            for job in jobs {
                group.addTask {
                    do {
                        try await client.removeContainer(
                            id: job.id,
                            force: true,
                            volumes: removeVolumes
                        )
                        return (job.id, nil)
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            return (job.id, nil)
                        }
                        return (job.id, error.description)
                    } catch {
                        return (job.id, String(describing: error))
                    }
                }
            }
            for await result in group { results.append((id: result.0, message: result.1)) }
        }

        var jobsPending = (try? store.pendingDeletes()) ?? PendingDeletes()
        var failures: [String] = []
        for result in results {
            let name = jobs.first(where: { $0.id == result.id })?.name ?? String(result.id.prefix(12))
            if let message = result.message {
                failures.append("\(name): \(message)")
                log.error("контейнеры", "удаление \(name) не удалось: \(message)")
            } else {
                jobsPending = ContainerDeletionFlow.applyingDeleteResult(
                    jobsPending,
                    dockerID: result.id,
                    succeeded: true
                )
                log.debug("контейнеры", "приложение удалено: \(name)")
            }
        }
        do {
            try store.savePendingDeletes(jobsPending)
        } catch {
            log.warn("store", "очередь удалений не сохранилась: \(error)")
        }
        for group in closingGroupNetworks {
            removeGroupNetworkInBackground(group, networkName: closingNetworksByName[group])
        }
        refreshDocker(reason: "после фонового удаления")
        syncWithDocker(reason: "после фонового удаления")
        let failureText = failures.isEmpty ? nil : failures.joined(separator: "; ")
        if let failureText { operationError = failureText }
        refreshLog()
        if !affectedGroups.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.collapseLoneGroups()
            }
        }
        return failureText
    }

    private func enqueuePendingDelete(containerID: String? = nil, imageReference: String? = nil, removeVolumes: Bool = false) {
        do {
            try localStore.updatePendingDeletes { pending in
                if let containerID, !pending.containerIDs.contains(containerID) {
                    pending.containerIDs.append(containerID)
                }
                if let containerID, removeVolumes, !pending.removeVolumes.contains(containerID) {
                    pending.removeVolumes.append(containerID)
                }
                if let imageReference,
                   !pending.imageReferences.contains(where: { ImageName.same($0, imageReference) }) {
                    pending.imageReferences.append(imageReference)
                }
            }
        } catch {
            log.warn("store", "очередь удалений не сохранилась: \(error)")
        }
    }

    private func enqueuePendingRename(containerID: String, name: String) {
        do {
            try localStore.updatePendingDeletes { pending in
                pending.renames.removeAll { $0.containerID == containerID }
                pending.renames.append(PendingRename(containerID: containerID, name: name))
            }
        } catch {
            log.warn("store", "очередь переименований не сохранилась: \(error)")
        }
    }

    /// Копия локальной записи контейнера для экрана редактирования: фронт
    /// меняет поля и передаёт её в `editContainer(_:updated:)`.
    func containerDraft(for row: ContainerRow) -> LocalContainer? {
        guard let localID = row.localID else { return nil }
        return localContainers.first { $0.id == localID }
    }

    /// Фактические тома контейнеров из Docker inspect (`Mounts`), включая
    /// анонимные тома образа (например VOLUME `/var/opt/memos` у memos) и
    /// чужие тома, а не только прописанные в локальной записи.
    @Published var containerDockerMounts: [String: [ContainerMount]] = [:]

    /// Загрузить фактические тома контейнера из Docker inspect (по dockerID)
    /// и запомнить их для отображения в деталях/форме. Возвращает тома.
    @discardableResult
    func loadDockerMounts(for dockerID: String) async -> [ContainerMount] {
        guard !dockerID.isEmpty, status.isReady, handle.current != nil else { return [] }
        guard let info = try? await dockerClient.inspectContainer(id: dockerID) else { return [] }
        let infos = info.mounts ?? []
        let mounts = Self.containerMounts(from: infos)
        if containerDockerMounts[dockerID] != mounts {
            containerDockerMounts[dockerID] = mounts
        }
        let namedVolumes = Self.namedVolumeMounts(from: infos)
        if !namedVolumes.isEmpty,
           let index = localContainers.firstIndex(where: { $0.dockerID == dockerID }) {
            var updated = localContainers[index]
            var changed = false
            for mount in namedVolumes where !updated.mounts.contains(where: {
                $0.volumeName == mount.volumeName && $0.containerPath == mount.containerPath
            }) {
                updated.mounts.append(mount)
                changed = true
            }
            if changed {
                var list = localContainers
                list[index] = updated
                if (try? localStore.saveContainers(list)) != nil {
                    loadLocalState()
                }
            }
        }
        return mounts
    }

    nonisolated static func containerMounts(from infos: [DockerContainerInspect.MountInfo]) -> [ContainerMount] {
        ContainerVolumeMounts.mounts(from: infos)
    }

    nonisolated static func namedVolumeMounts(from infos: [DockerContainerInspect.MountInfo]) -> [ContainerMount] {
        ContainerVolumeMounts.namedVolumeMounts(from: infos)
    }

    /// Подхватить контейнер, который есть в Docker, но не имеет локальной
    /// записи (например, старый `containers.json` не прочитался): создаём
    /// запись по `inspect`, чтобы его можно было изменить и удалить из
    /// приложения. Возвращает id локальной записи.
    @discardableResult
    func adoptDockerContainer(_ row: ContainerRow) async -> String? {
        if let localID = row.localID { return localID }
        guard canLocalOperate else {
            operationError = "Дождитесь завершения текущей операции"
            return nil
        }
        guard let dockerID = row.dockerID else {
            operationError = "у приложения нет идентификатора"
            return nil
        }
        var local = LocalContainer(
            name: row.displayName,
            imageReference: row.image,
            dockerID: dockerID,
            state: row.isRunning ? .running : .exited
        )
        if status.isReady, handle.current != nil,
           let info = try? await dockerClient.inspectContainer(id: dockerID) {
            if let image = info.config?.image, !image.isEmpty {
                local.imageReference = image
            } else if let image = info.image, !image.isEmpty {
                local.imageReference = image
            }
            // Docker inspect контейнера отдаёт уже склеенный Env/Cmd: туда
            // подмешаны значения образа (PATH, NGINX_VERSION, …), HOSTNAME
            // движка и только потом правки пользователя. Оставляем в форме
            // лишь то, что реально отличается от образа; без inspect образа
            // лучше пусто, чем чужой мусор.
            if let imageConfig = try? await dockerClient.inspectImage(name: local.imageReference) {
                if let env = info.config?.env {
                    local.environment = AdoptedContainerDefaults.filteredEnvironment(
                        env,
                        imageEnvironment: imageConfig.config.env
                    )
                }
                if let cmd = info.config?.cmd {
                    local.command = AdoptedContainerDefaults.command(
                        cmd,
                        imageCommand: imageConfig.config.cmd
                    )
                }
                if let labels = info.config?.labels {
                    local.labels = AdoptedContainerDefaults.labels(
                        labels,
                        imageLabels: imageConfig.config.labels
                    )
                }
            }
            if let user = info.config?.user { local.user = user }
            if let memory = info.hostConfig?.memory, memory > 0 {
                local.memoryLimitMB = Int(memory / 1_048_576)
            }
            if let nano = info.hostConfig?.nanoCpus, nano > 0 {
                local.nanoCpus = nano
            }
            if let shm = info.hostConfig?.shmSize, shm > 0 {
                local.shmSizeBytes = shm
            }
            if let privileged = info.hostConfig?.privileged {
                local.privileged = privileged
            }
            if let restart = info.hostConfig?.restartPolicy?.name,
               let mode = ContainerRestartMode(rawValue: restart) {
                local.restartPolicy.mode = mode
            }
            if let network = info.hostConfig?.networkMode, network != "default",
               let display = Self.displayGroupName(forNetwork: network),
               !display.isEmpty {
                local.groupID = display
            }
            let inspectedMounts = Self.namedVolumeMounts(from: info.mounts ?? [])
            if !inspectedMounts.isEmpty { local.mounts = inspectedMounts }
            containerDockerMounts[dockerID] = Self.containerMounts(from: info.mounts ?? [])
            if let bindings = info.networkSettings?.ports {
                var mappings: [PortMapping] = []
                for (key, values) in bindings {
                    let parts = key.split(separator: "/")
                    guard let port = parts.first.flatMap({ Int($0) }) else { continue }
                    let proto = parts.count > 1 ? String(parts[1]) : "tcp"
                    let host = values.first.flatMap { $0.hostPort }.flatMap { Int($0) }
                    mappings.append(PortMapping(hostPort: host, containerPort: port, protocol: proto))
                }
                mappings.sort { $0.containerPort < $1.containerPort }
                if !mappings.isEmpty { local.ports = mappings }
            }
        }
        do {
            _ = try localStore.updateContainers { list in
                if !list.contains(where: { $0.id == local.id }) { list.append(local) }
            }
        } catch {
            operationError = String(describing: error)
            return nil
        }
        loadLocalState()
        log.debug("контейнеры", "приложение \(local.displayName) добавлено из ядра")
        refreshLog()
        return local.id
    }

    /// Изменить настройки контейнера (образ, команда, порты, тома, лимиты,
    /// перезапуск, сеть, метки, журнал). Тома не удаляются: при включённой ВМ
    /// старый контейнер снимается без `v=1` и создаётся заново с тем же именем
    /// и теми же томами; при выключенной — пересоздание откладывается до
    /// включения ВМ. Запущенный ранее контейнер запускается снова.
    func editContainer(_ row: ContainerRow, updated rawUpdated: LocalContainer) {
        guard canLocalOperate else { return }
        guard let localID = row.localID,
              let original = localContainers.first(where: { $0.id == localID }) else {
            operationError = "изменить можно только приложение, созданное в Stead"
            return
        }
        var updated = rawUpdated
        updated.id = original.id
        updated.createdAt = original.createdAt
        updated.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.name.isEmpty else {
            operationError = "укажите имя приложения"
            return
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard updated.name.count <= 64, updated.name.rangeOfCharacter(from: allowed.inverted) == nil,
              updated.name.first != "-" && updated.name.first != "." else {
            operationError = "имя приложения может содержать латинские буквы, цифры, «_», «.» и «-» и не начинаться с «-» или «.»"
            return
        }
        updated.imageReference = updated.imageReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.imageReference.isEmpty else {
            operationError = "укажите образ, из которого создать приложение"
            return
        }
        let effectivePorts = updated.ports
        if let error = ContainerPortRules.validationError(
            ports: effectivePorts,
            reservedPorts: Self.reservedHostPorts(),
            reservedDescription: Self.reservedHostPortsDescription()
        ) {
            operationError = error
            return
        }
        var resolvedMounts: [ContainerMount] = []
        for mount in updated.mounts {
            let rawVolume = mount.volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let internalVolume = volumeInternalName(forDisplayName: rawVolume) else {
                operationError = rawVolume.isEmpty
                    ? "укажите имя тома для монтирования"
                    : "том «\(rawVolume)» не найден"
                return
            }
            resolvedMounts.append(ContainerMount(
                volumeName: internalVolume,
                containerPath: mount.containerPath.trimmingCharacters(in: .whitespacesAndNewlines),
                readOnly: mount.readOnly
            ))
        }
        updated.mounts = resolvedMounts
        if let error = Self.mountsValidationError(updated.mounts) {
            operationError = error
            return
        }
        if let memory = updated.memoryLimitMB, memory < 16 || memory > 65_536 {
            operationError = "лимит памяти должен быть от 16 до 65536 МБ"
            return
        }
        if let nano = updated.nanoCpus, nano < 1_000_000 || nano > 16_000_000_000 {
            operationError = "лимит процессора должен быть от 0.001 до 16 CPU"
            return
        }
        updated.user = updated.user.trimmingCharacters(in: .whitespacesAndNewlines)
        if updated.user.contains(where: { $0.isWhitespace }) {
            operationError = "имя пользователя не должно содержать пробелы"
            return
        }
        if let shm = updated.shmSizeBytes, shm < 1_048_576 || shm > 4_294_967_296 {
            operationError = "размер /dev/shm должен быть от 1 до 4096 МБ"
            return
        }
        if let maxFile = updated.logConfig.maxFile, maxFile < 1 || maxFile > 100 {
            operationError = "число файлов журнала должно быть от 1 до 100"
            return
        }
        updated.logConfig.driver = updated.logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "json-file" : updated.logConfig.driver.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.restartPolicy.maxRetries = max(0, updated.restartPolicy.maxRetries)
        Self.normalizeRunOptions(&updated)
        if let error = Self.runOptionsValidationError(updated) {
            operationError = error
            return
        }
        if let error = ContainerRunRules.exposeValidationError(updated.exposedPorts) {
            operationError = error
            return
        }
        updated.error = nil
        updated.state = .pending
        operationError = nil
        let wasRunning = localContainers.first(where: { $0.id == localID })?.state == .running
            || row.isRunning
            || row.stateLabel == "restarting"
        let oldDockerID = original.dockerID
        let dockerReady = status.isReady && handle.current != nil
        let imageChanged = ContainerEditFlow.imageChanged(
            old: original.imageReference,
            new: updated.imageReference
        )
        let imageAvailable = imageRows.contains { ImageName.same($0.reference, updated.imageReference) }
        let snapshot = ContainerEditSnapshot(
            oldImage: original.imageReference,
            newImage: updated.imageReference,
            imageAvailable: imageAvailable,
            dockerReady: dockerReady,
            hasOldDockerContainer: oldDockerID != nil,
            wasRunning: wasRunning
        )
        switch ContainerEditFlow.next(snapshot) {
        case .prepareImageInDocker:
            // Сначала скачиваем/проверяем новый образ в ядре: старый
            // контейнер снимаем только после успешной подготовки. Пока образ
            // качается и распаковывается, operationBusy не занимаем — можно
            // продолжать управлять приложением и править другие.
            operationError = nil
            refreshLog()
            let log = self.log
            let reference = updated.imageReference
            let newLocal = updated
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    _ = try await self?.prepareGuestImage(
                        reference: reference,
                        owner: "edit:\(localID)"
                    )
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if let oldDockerID {
                            self.operationStage = "пересоздаю приложение \(newLocal.displayName)"
                            self.pullProgress = nil
                            self.recreateEditedContainer(
                                newLocal,
                                localID: localID,
                                oldDockerID: oldDockerID,
                                wasRunning: wasRunning,
                                previousMounts: original.mounts,
                                checkImageInDocker: false
                            )
                        } else {
                            self.pullProgress = nil
                            self.operationStage = ""
                            _ = self.finishLocalEditedContainerSave(
                                newLocal,
                                oldDockerID: nil,
                                logMessage: "приложение \(newLocal.displayName) изменено на устройстве"
                            )
                            self.syncWithDocker(
                                reason: "после изменения контейнера",
                                onlyContainerID: localID
                            )
                        }
                    }
                } catch {
                    if Self.isCancellationError(error) {
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            log.debug("контейнеры", "изменение приложения \(newLocal.displayName) отменено")
                            self.refreshLog()
                        }
                        return
                    }
                    let message = String(describing: error)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.pullProgress = nil
                        self.operationStage = ""
                        // Старый контейнер и запись не тронуты.
                        self.operationError = loc("не удалось подготовить образ «%@»: %@", reference, message)
                        log.error("контейнеры", "образ \(reference) для изменения приложения не подготовлен: \(message)")
                        self.refreshLog()
                    }
                }
            }
            return
        case .downloadImageOnPhone:
            // ВМ выключена: готовим образ на устройстве (OCI + containerd на
            // images.img), старый контейнер снимаем только после успеха.
            let reference = updated.imageReference
            let newLocal = updated
            let log = self.log
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.downloadImage(reference: reference)
                if let error = self.operationError {
                    log.error("контейнеры", "образ \(reference) для изменения приложения не скачан: \(error)")
                    return
                }
                while self.operationBusy || self.imageDownloadTask != nil {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if Task.isCancelled { return }
                }
                if let error = self.operationError {
                    log.error("контейнеры", "образ \(reference) для изменения приложения не скачан: \(error)")
                    return
                }
                guard self.imageRows.contains(where: { ImageName.same($0.reference, reference) }) else {
                    log.debug("контейнеры", "изменение приложения \(newLocal.displayName) отменено: образ \(reference) не готов")
                    return
                }
                if let oldDockerID, self.status.isReady, self.handle.current != nil {
                    self.recreateEditedContainer(
                        newLocal,
                        localID: localID,
                        oldDockerID: oldDockerID,
                        wasRunning: wasRunning,
                        previousMounts: original.mounts,
                        checkImageInDocker: imageChanged
                    )
                } else {
                    _ = self.finishLocalEditedContainerSave(
                        newLocal,
                        oldDockerID: oldDockerID,
                        logMessage: oldDockerID == nil
                            ? "приложение \(newLocal.displayName) изменено на устройстве"
                            : "Ядро выключено — приложение \(newLocal.displayName) изменено на устройстве; оно пересоздастся при включении ядра, тома сохранятся"
                    )
                }
            }
            return
        case .replaceOldContainer:
            if let oldDockerID {
                recreateEditedContainer(
                    updated,
                    localID: localID,
                    oldDockerID: oldDockerID,
                    wasRunning: wasRunning,
                    previousMounts: original.mounts,
                    checkImageInDocker: imageChanged
                )
                return
            }
            fallthrough
        case .saveLocallyAndQueueDelete, .saveLocally:
            let message: String
            if oldDockerID != nil {
                message = "Ядро выключено — приложение \(updated.displayName) изменено на устройстве; оно пересоздастся при включении ядра, тома сохранятся"
            } else {
                message = "приложение \(updated.displayName) изменено на устройстве"
            }
            _ = finishLocalEditedContainerSave(updated, oldDockerID: oldDockerID, logMessage: message)
            if wasRunning, dockerReady {
                setPendingStart(localID, rowID: localID)
                syncWithDocker(reason: "после изменения контейнера", onlyContainerID: localID)
            }
        }
    }

    /// Снять старый контейнер и сохранить новую запись (и образ при
    /// необходимости) одним фоновым заданием. При ошибке подготовки образа
    /// старый контейнер не снимается.
    private func recreateEditedContainer(
        _ updated: LocalContainer,
        localID: String,
        oldDockerID: String,
        wasRunning: Bool,
        previousMounts: [ContainerMount],
        checkImageInDocker: Bool
    ) {
        let ensureImage = checkImageInDocker
        if !ensureImage {
            operationBusy = true
            operationStage = "пересоздаю приложение \(updated.displayName)"
        }
        let client = dockerClient
        let log = self.log
        let store = localStore
        let registry = registrySearchContext()
        let previous = previousMounts
        let reference = updated.imageReference
        log.debug("контейнеры", "изменение приложения \(updated.displayName): снимаю прежнее приложение \(oldDockerID.prefix(12)) без удаления томов и создаю заново")
        refreshLog()
        Task.detached(priority: .userInitiated) { [weak self] in
            var newLocal = updated
            var preparingImage = ensureImage
            var didAcquireOperation = !ensureImage
            do {
                if ensureImage {
                    if await Self.existingImageInDocker(
                        reference: reference,
                        client: client,
                        registry: registry
                    ) == nil {
                        _ = try await self?.prepareGuestImage(
                            reference: reference,
                            owner: "edit:\(localID)"
                        )
                    }
                    let acquired = await self?.acquireOperationBusyForRecreate(
                        stage: "пересоздаю приложение \(updated.displayName)"
                    ) ?? false
                    guard acquired else { return }
                    didAcquireOperation = true
                    await MainActor.run { [weak self] in
                        self?.pullProgress = nil
                    }
                }
                preparingImage = false
                // Анонимный том образа (VOLUME в Dockerfile, например
                // /var/opt/memos у neosmemo/memos) не виден в локальной форме,
                // если контейнер им не пользовался через приложение. Переносим
                // его имя из inspect в новую запись до удаления старого
                // контейнера, иначе Docker при создании заведёт новый пустой том.
                if let info = try? await client.inspectContainer(id: oldDockerID) {
                    newLocal.mounts = ContainerVolumeMounts.preservingUnlistedAnonymousVolumes(
                        existing: newLocal.mounts,
                        original: previous,
                        inspected: info.mounts ?? []
                    )
                }
                try await client.removeContainer(id: oldDockerID, force: true, volumes: false)
                var saved = newLocal
                saved.dockerID = nil
                saved.state = .pending
                try Self.updateContainer(saved, in: store)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.pullProgress = nil
                    self.operationBusy = false
                    self.operationStage = ""
                    self.loadLocalState()
                    if ContainerEditFlow.shouldRestartAfterEdit(
                        wasRunning: wasRunning,
                        preparationSucceeded: true
                    ) {
                        self.setPendingStart(localID, rowID: localID)
                    }
                    log.debug("контейнеры", "приложение \(updated.displayName) изменено; старый снят, создаю новый в ядре")
                    self.refreshLog()
                    self.syncWithDocker(reason: "после изменения контейнера", onlyContainerID: localID)
                }
            } catch {
                if Self.isCancellationError(error) {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.pullProgress = nil
                        if didAcquireOperation {
                            self.operationBusy = false
                            self.operationStage = ""
                        }
                        self.refreshLog()
                    }
                    log.debug("контейнеры", "изменение приложения \(updated.displayName) отменено")
                    return
                }
                let message = String(describing: error)
                let errorText = preparingImage
                    ? "не удалось подготовить образ «\(reference)»: \(message)"
                    : message
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.pullProgress = nil
                    if didAcquireOperation {
                        self.operationBusy = false
                        self.operationStage = ""
                    }
                    self.operationError = errorText
                    log.error("контейнеры", "приложение \(updated.displayName) не изменено: \(errorText)")
                    self.refreshLog()
                }
            }
        }
    }

    /// Сохранить локальную запись после правки без Docker и отложить
    /// удаление старого контейнера. Возвращает `false`, если сохранение не
    /// удалось (тогда старое имя/запись остаются в силе).
    @discardableResult
    private func finishLocalEditedContainerSave(
        _ updated: LocalContainer,
        oldDockerID: String?,
        logMessage: String
    ) -> Bool {
        var saved = updated
        saved.dockerID = nil
        saved.state = .pending
        do {
            try Self.updateContainer(saved, in: localStore)
            loadLocalState()
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "приложение \(updated.displayName) не сохранено: \(message)")
            return false
        }
        if let oldDockerID {
            enqueuePendingDelete(containerID: oldDockerID, removeVolumes: false)
        }
        log.debug("контейнеры", logMessage)
        refreshLog()
        return true
    }

    /// Клон контейнера: копия настроек под новым именем. Опубликованные на
    /// телефоне порты снимаются (у клона будут свои, без конфликта с оригиналом),
    /// тома пока общие (копирование тома — в блоке томов). Возвращает id клона.
    @discardableResult
    func cloneContainer(_ row: ContainerRow, newName rawName: String = "") -> String? {
        guard canLocalOperate else { return nil }
        guard let source = containerDraft(for: row) else {
            operationError = "копия возможна только для приложения, созданного в Stead"
            return nil
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            // Авто-суффикс — только при клонировании без явного имени.
            let base = source.name.isEmpty ? "container" : source.name
            let existing = Set(localContainers.map(\.name))
            var index = 1
            while true {
                let tail = "-\(index)"
                let head = String(base.prefix(max(1, 64 - tail.count)))
                let candidate = head + tail
                if !existing.contains(candidate) {
                    name = candidate
                    break
                }
                index += 1
            }
        } else {
            guard name.count <= 64, name.rangeOfCharacter(from: allowed.inverted) == nil,
                  name.first != "-" && name.first != "." else {
                operationError = "имя приложения может содержать латинские буквы, цифры, «_», «.» и «-» и не начинаться с «-» или «.»"
                return nil
            }
        }
        var copy = source
        copy.id = UUID().uuidString
        copy.name = name
        copy.autoStart = false
        copy.labels = ContainerCloneRules.clonedLabels(
            source.labels,
            sourceName: source.name,
            cloneName: name
        )
        copy.dockerID = nil
        copy.state = .pending
        copy.error = nil
        copy.createdAt = Date()
        copy.ports = source.ports.map { mapping in
            PortMapping(hostPort: nil, containerPort: mapping.containerPort, protocol: mapping.protocol)
        }
        do {
            let list = try localStore.updateContainers { list in
                list.append(copy)
            }
            localContainers = list
        } catch {
            let message = String(describing: error)
            operationError = message
            log.error("контейнеры", "клон приложения \(source.displayName) не сохранился: \(message)")
            return nil
        }
        operationError = nil
        log.debug("контейнеры", "создан клон приложения \(source.displayName): \(name) (порты не публикуются, тома общие)")
        refreshLog()
        if status.isReady, handle.current != nil {
            syncWithDocker(reason: "после клонирования контейнера", onlyContainerID: copy.id)
        }
        return copy.id
    }

    /// Доступ к контейнеру из локальной сети: `false` (по умолчанию) —
    /// слушать только 127.0.0.1 (проброс hostfwd на устройстве), `true` — 0.0.0.0
    /// (LAN и это устройство). Работает и для контейнеров из Docker API/групп: для
    /// них значение хранится отдельно по Id/имени. При смене правило hostfwd
    /// переоформляется, при выключенной ВМ — при следующем запуске.
    func setContainerLanAccess(_ row: ContainerRow, enabled: Bool) {
        if let local = localContainer(for: row) {
            let before = localContainers
            let change = ContainerLanAccessFlow.applying(
                enabled: enabled,
                localID: local.id,
                to: before
            )
            guard change.changed else {
                operationError = loc("приложение %@ не найдено в записях", row.displayName)
                refreshLog()
                return
            }
            do {
                try localStore.saveContainers(change.containers)
            } catch {
                operationError = loc("не удалось сохранить доступ из локальной сети: %@", error.localizedDescription)
                log.error("порты", "доступ из локальной сети для \(row.displayName) не сохранён: \(error)")
                refreshLog()
                return
            }
            operationError = nil
            localContainers = change.containers
            syncHostForwards(for: dockerContainers)
            let address = refreshDeviceLanAddress()
            log.info("порты", "доступ с других устройств для \(row.displayName): \(enabled ? "включён" : "выключен")")
            if enabled {
                log.info("порты", "адрес устройства: \(address ?? "не определён")")
            }
            refreshLog()
            return
        }
        guard row.localID == nil, !row.displayName.isEmpty else {
            operationError = "приложение создано не в Stead — изменить доступ из сети нельзя"
            refreshLog()
            return
        }
        if let dockerID = row.dockerID, !dockerID.isEmpty {
            lanAccessOverrides["id:\(dockerID)"] = enabled
        }
        lanAccessOverrides["name:\(row.displayName)"] = enabled
        saveLanAccessOverrides()
        syncHostForwards(for: dockerContainers)
        let address = refreshDeviceLanAddress()
        log.info("порты", "доступ с других устройств для \(row.displayName): \(enabled ? "включён" : "выключен")")
        if enabled {
            log.info("порты", "адрес устройства: \(address ?? "не определён")")
        }
        refreshLog()
    }

    /// IPv4 устройства в локальной сети — тот же, что UI берёт для ссылок «Всем в
    /// локальной сети»; `nil` значит, что адрес не определён и UI покажет
    /// 127.0.0.1. Доступно как published-свойство для диагностики.
    @discardableResult
    func refreshDeviceLanAddress() -> String? {
        let address = DeviceNetwork.lanAddress()
        if deviceLanAddress != address {
            deviceLanAddress = address
        }
        return address
    }

    /// Текущее эффективное значение переключателя «Доступ из локальной сети»
    /// для строки: индивидуальное значение или включённый доступ группы, если
    /// контейнер в ней (групповой переключатель приоритетнее).
    func containerLanAccess(for row: ContainerRow) -> Bool {
        let local = localContainer(for: row)
        let individual = local?.lanAccess
            ?? storedLanAccessOverride(dockerID: row.dockerID, name: row.displayName)
            ?? false
        let group = groupLanGroup(named: local?.groupID)
        return ContainerNetworkAccess.effective(individual: individual, group: group)
    }

    /// Синоним `containerLanAccess(for:)` для UI экрана группы.
    func effectiveLanAccess(for row: ContainerRow) -> Bool {
        containerLanAccess(for: row)
    }

    /// Индивидуальный переключатель контейнера без учёта группы: именно он
    /// возвращается, когда групповой доступ выключен или контейнер вышел из
    /// группы.
    func containerIndividualLanAccess(for row: ContainerRow) -> Bool {
        if let local = localContainer(for: row) { return local.lanAccess }
        return storedLanAccessOverride(dockerID: row.dockerID, name: row.displayName) ?? false
    }

    private func localContainer(for row: ContainerRow) -> LocalContainer? {
        if let localID = row.localID,
           let match = localContainers.first(where: { $0.id == localID }) {
            return match
        }
        if let dockerID = row.dockerID,
           let match = localContainers.first(where: { $0.dockerID == dockerID }) {
            return match
        }
        return nil
    }

    private func groupLanGroup(named name: String?) -> LocalGroup? {
        guard let name, !name.isEmpty else { return nil }
        if let group = containerGroups.first(where: { $0.name == name }) { return group }
        return ((try? localStore.groups()) ?? []).first(where: { $0.name == name })
    }

    /// Переключатель «Доступ с других устройств» у группы. Групповой доступ
    /// приоритетнее индивидуального: пока включён, порты всех участников
    /// слушают 0.0.0.0 (включая уже запущенные — hostfwd переоформляется
    /// сразу); после выключения возвращается индивидуальный `lanAccess`
    /// каждого контейнера.
    func setGroupLanAccess(_ group: LocalGroup, enabled: Bool) {
        var groups = (try? localStore.groups()) ?? containerGroups
        if let index = groups.firstIndex(where: { $0.name == group.name }) {
            groups[index].lanAccess = enabled
        } else {
            var copy = group
            copy.lanAccess = enabled
            groups.append(copy)
        }
        groups.sort { $0.name < $1.name }
        do {
            try localStore.saveGroups(groups)
        } catch {
            operationError = String(describing: error)
            log.error("сети", "доступ группы \(group.name) не сохранён: \(operationError ?? "")")
            refreshLog()
            return
        }
        operationError = nil
        containerGroups = groups
        syncHostForwards(for: dockerContainers)
        log.info(
            "порты",
            "доступ с других устройств для группы \(group.name): \(enabled ? "включён" : "выключен")"
        )
        refreshLog()
    }

    private func storedLanAccessOverride(dockerID: String?, name: String) -> Bool? {
        if let dockerID, !dockerID.isEmpty, let value = lanAccessOverrides["id:\(dockerID)"] {
            return value
        }
        if !name.isEmpty, let value = lanAccessOverrides["name:\(name)"] {
            return value
        }
        return nil
    }

    private func loadLanAccessOverrides() {
        guard let data = UserDefaults.standard.data(forKey: Self.lanAccessOverridesDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: Bool].self, from: data) else { return }
        lanAccessOverrides = decoded
    }

    private func saveLanAccessOverrides() {
        guard let data = try? JSONEncoder().encode(lanAccessOverrides) else { return }
        UserDefaults.standard.set(data, forKey: Self.lanAccessOverridesDefaultsKey)
    }

    /// Переименовать контейнер: локальная запись обновляется сразу, Docker —
    /// сразу при включённой ВМ или при следующем её включении (отложенно).
    func renameContainer(_ row: ContainerRow, to rawName: String) {
        guard canLocalOperate else { return }
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else {
            operationError = "укажите имя приложения"
            return
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard newName.count <= 64, newName.rangeOfCharacter(from: allowed.inverted) == nil,
              newName.first != "-" && newName.first != "." else {
            operationError = "имя приложения может содержать латинские буквы, цифры, «_», «.» и «-» и не начинаться с «-» или «.»"
            return
        }
        operationError = nil
        let oldName = localContainers.first(where: { $0.id == row.localID })?.name
        guard row.localID != nil || row.dockerID != nil else {
            operationError = loc("у приложения %@ нет записи для переименования", row.displayName)
            return
        }
        if let localID = row.localID {
            do {
                let list = try localStore.updateContainers { list in
                    if let index = list.firstIndex(where: { $0.id == localID }) {
                        list[index].name = newName
                    }
                }
                localContainers = list
            } catch {
                let message = String(describing: error)
                operationError = message
                log.error("контейнеры", "переименование \(row.displayName) не сохранилось: \(message)")
                return
            }
        }
        guard let dockerID = row.dockerID else {
            log.debug("контейнеры", "приложение переименовано: \(row.displayName) → \(newName)")
            refreshLog()
            return
        }
        // Docker-имя должно быть уникальным: если имя уже занято другим
        // контейнером (в Docker или среди локальных записей), добавляем хвост
        // из id. Пользовательская запись при этом хранит выбранное имя.
        var takenNames = Set((dockerContainers + cachedDockerContainers).filter { $0.id != dockerID }.flatMap { container in
            container.names.map(DockerContainerNaming.normalized)
        })
        let localID = row.localID
        if localContainers.contains(where: { $0.id != localID && $0.name == newName && !newName.isEmpty }) {
            takenNames.insert(newName)
        }
        let dockerName = DockerContainerNaming.uniqueName(
            base: newName,
            localID: localID ?? dockerID,
            taken: takenNames
        )
        if status.isReady, handle.current != nil {
            operationBusy = true
            operationStage = "переименовываю приложение в \(newName)"
            let client = dockerClient
            let log = self.log
            let store = localStore
            let wallName = newName
            let fallbackName = DockerContainerNaming.uniqueName(
                base: newName,
                localID: localID ?? dockerID,
                taken: takenNames.union([dockerName])
            )
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    var applied = dockerName
                    do {
                        try await client.renameContainer(id: dockerID, name: dockerName)
                    } catch let error as DockerClientError where Self.isDockerNameConflict(error) && fallbackName != dockerName {
                        try await client.renameContainer(id: dockerID, name: fallbackName)
                        applied = fallbackName
                    }
                    await MainActor.run {
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        if applied != wallName {
                            log.debug("контейнеры", "имя в ядре \(wallName) занято — приложение переименовано как \(applied)")
                        }
                        log.debug("контейнеры", "приложение переименовано: \(row.displayName) → \(wallName)")
                        self.loadLocalState()
                        self.refreshLog()
                        self.refreshDocker(reason: "после переименования контейнера")
                    }
                } catch {
                    let message = String(describing: error)
                    // Возвращаем прежнее имя, чтобы локальная запись не
                    // разошлась с Docker.
                    if let localID, let oldName {
                        _ = try? store.updateContainers { list in
                            if let index = list.firstIndex(where: { $0.id == localID }) {
                                list[index].name = oldName
                            }
                        }
                    }
                    await MainActor.run {
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        self.operationError = message
                        self.loadLocalState()
                        log.error("контейнеры", "переименование \(row.displayName) → \(wallName) не удалось: \(message)")
                        self.refreshLog()
                    }
                }
            }
        } else {
            if busy || !localVolumeDiskAvailable {
                enqueuePendingRename(containerID: dockerID, name: dockerName)
                log.debug("контейнеры", "ядро занято — переименование \(row.displayName) → \(newName) отложено до включения ядра")
                refreshLog()
                return
            }
            // ВМ выключена: меняем имя контейнера прямо в meta.db containerd
            // на images.img — агент при следующем включении прочитает метку
            // `stead.name`. Очередь переименований нужна только как запасной
            // путь, если записи в containerd уже нет.
            operationBusy = true
            operationStage = "переименовываю приложение на диске устройства"
            let layoutStore = localStore
            let paths = self.paths
            let log = self.log
            let labelName = dockerName
            let rollbackID = localID
            let rollbackName = oldName
            let previousName = row.displayName
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let changed = try ContainerdStore.renameContainer(
                        imagesDisk: paths.imagesDisk,
                        id: dockerID,
                        name: labelName,
                        log: { message in log.info("образы", message) }
                    )
                    await MainActor.run {
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        if changed {
                            log.debug("контейнеры", "приложение переименовано: \(previousName) → \(newName)")
                        } else {
                            self.enqueuePendingRename(containerID: dockerID, name: labelName)
                            log.debug("контейнеры", "приложения \(dockerID.prefix(12)) ещё нет в ядре — переименую после включения ядра")
                        }
                        self.refreshLog()
                    }
                } catch {
                    let message = String(describing: error)
                    if let rollbackID, let rollbackName {
                        _ = try? layoutStore.updateContainers { list in
                            if let index = list.firstIndex(where: { $0.id == rollbackID }) {
                                list[index].name = rollbackName
                            }
                        }
                    }
                    await MainActor.run {
                        guard let self else { return }
                        self.operationBusy = false
                        self.operationStage = ""
                        self.operationError = message
                        self.loadLocalState()
                        log.error("контейнеры", "переименование на устройстве \(previousName) → \(newName) не удалось: \(message)")
                        self.refreshLog()
                    }
                }
            }
        }
    }

    /// Выполнить отложенные удаления и создать в Docker контейнеры, созданные
    /// на устройстве при выключенной ВМ. Образы к этому моменту уже разложены в
    /// containerd на `images.img` при выключенной ВМ; гостю остаётся только
    /// запустить контейнеры.
    /// - Parameter allowImagePull: скачивать отсутствующие в Docker образы
    ///   разрешено только явному запуску (▶ / запуск группы). Полная
    ///   синхронизация (запуск ВМ, удаление образа, «образ готов») образы не
    ///   скачивает: такой контейнер остаётся pending до нажатия ▶.
    func syncWithDocker(
        reason: String,
        onlyContainerID: String? = nil,
        allowImagePull: Bool = false
    ) {
        guard !operationBusy, !dockerSyncing,
              status.isReady, handle.current != nil else { return }
        operationBusy = true
        dockerSyncing = true
        operationError = nil
        if downloadingImageReferences.isEmpty {
            operationStage = "готовлю приложения в ядре"
        }
        let client = dockerClient
        let store = localStore
        let log = self.log
        let registry = registrySearchContext()
        let only = onlyContainerID
        let pullMissingImages = allowImagePull
        Task.detached(priority: .userInitiated) { [weak self] in
            let pending = (try? store.pendingDeletes()) ?? PendingDeletes()
            if !pending.isEmpty {
                var finishedContainers = Set<String>()
                for id in pending.containerIDs {
                    let removeVolumes = pending.removeVolumes.contains(id)
                    do {
                        try await client.removeContainer(id: id, force: true, volumes: removeVolumes)
                        finishedContainers.insert(id)
                        log.debug("контейнеры", "отложенное удаление выполнено: \(id.prefix(12))\(removeVolumes ? " (с томами)" : "")")
                    } catch let error as DockerClientError {
                        if case .unexpectedStatus(let code, _) = error, code == 404 {
                            finishedContainers.insert(id)
                            log.debug("контейнеры", "отложенное удаление \(id.prefix(12)): в ядре уже нет")
                        } else {
                            log.warn("контейнеры", "отложенное удаление \(id.prefix(12)) не удалось: \(error)")
                        }
                    } catch {
                        log.warn("контейнеры", "отложенное удаление \(id.prefix(12)) не удалось: \(error)")
                    }
                }
                var finishedRenames: [PendingRename] = []
                if !pending.renames.isEmpty {
                    for rename in pending.renames {
                        do {
                            try await client.renameContainer(id: rename.containerID, name: rename.name)
                            finishedRenames.append(rename)
                            log.debug("контейнеры", "отложенное переименование выполнено: \(rename.name)")
                        } catch let error as DockerClientError {
                            if case .unexpectedStatus(let code, _) = error, code == 404 {
                                finishedRenames.append(rename)
                                log.debug("контейнеры", "отложенное переименование \(rename.containerID.prefix(12)): в ядре уже нет")
                            } else {
                                log.warn("контейнеры", "отложенное переименование \(rename.name) не удалось: \(error)")
                            }
                        } catch {
                            log.warn("контейнеры", "отложенное переименование \(rename.name) не удалось: \(error)")
                        }
                    }
                }
                var finishedImages: [String] = []
                if !pending.imageReferences.isEmpty,
                   let images = try? await client.listImages() {
                    for reference in pending.imageReferences {
                        let matches = images.filter { image in
                            image.references.contains { ImageName.same($0, reference) }
                        }
                        if matches.isEmpty {
                            finishedImages.append(reference)
                            log.debug("образы", "отложенное удаление \(reference): в ядре уже нет")
                            continue
                        }
                        var failed = false
                        for image in matches {
                            do {
                                try await client.removeImage(id: image.id)
                            } catch {
                                failed = true
                                log.warn("образы", "отложенное удаление \(reference) не удалось: \(error)")
                            }
                        }
                        if failed {
                            log.warn("образы", "отложенное удаление \(reference) не выполнено")
                        } else {
                            finishedImages.append(reference)
                            log.debug("образы", "отложенное удаление образа выполнено: \(reference)")
                        }
                    }
                }
                // Убираем из очереди только то, что реально выполнено:
                // параллельно в очередь могли добавить новое удаление/переименование,
                // и сохранение старого снимка `pending` не должно его потерять.
                if !finishedContainers.isEmpty || !finishedRenames.isEmpty || !finishedImages.isEmpty {
                    _ = try? store.updatePendingDeletes { live in
                        live.containerIDs.removeAll { finishedContainers.contains($0) }
                        live.removeVolumes.removeAll { !live.containerIDs.contains($0) }
                        live.renames.removeAll { item in
                            finishedRenames.contains {
                                $0.containerID == item.containerID && $0.name == item.name
                            }
                        }
                        live.imageReferences.removeAll { reference in
                            finishedImages.contains { ImageName.same($0, reference) }
                        }
                    }
                }
            }

            // Записи iPhone — источник правды для контейнеров, созданных в
            // приложении. После восстановления снимка старше этих записей
            // (или потери контейнера Docker) запись возвращается в pending.
            // Сопоставление — по dockerID; по имени только однозначное
            // (уникальное имя в iPhone и в Docker), иначе дубли имён склеятся.
            var takenDockerNames = Set<String>()
            if let dockerContainers = try? await client.listContainers(all: true) {
                let ids = Set(dockerContainers.map(\.id))
                let namesByID = Dictionary(
                    uniqueKeysWithValues: dockerContainers.map { ($0.id, $0.names) }
                )
                takenDockerNames = Set(dockerContainers.flatMap { container in
                    container.names.map(DockerContainerNaming.normalized)
                })
                if let reconciled = try? store.reconcileContainers(
                    withDockerIDs: ids,
                    namesByID: namesByID
                ), reconciled.changed {
                    log.debug("контейнеры", "записи устройства синхронизированы с ядром")
                }
            }

            if let localGroups = try? store.groups(), !localGroups.isEmpty {
                let existingNetworks = (try? await client.listNetworks()) ?? []
                let existingNames = Set(existingNetworks.map(\.name))
                for group in localGroups {
                    let networkName = Self.dockerNetworkName(for: group.name)
                    if existingNames.contains(networkName) { continue }
                    do {
                        _ = try await client.createNetwork(DockerNetworkCreateRequest(name: networkName))
                        log.debug("сети", "группа \(group.name) создана в ядре")
                    } catch {
                        log.warn("сети", "группа \(group.name) не создана в ядре: \(error)")
                    }
                }
            }

            let containers = (try? store.containers()) ?? []
            let groups = (try? store.groups()) ?? []
            let selected: [LocalContainer]
            if let only {
                selected = containers.filter {
                    $0.id == only || $0.dockerID == only
                }
            } else {
                // Полная синхронизация не повторяет уже проваленные запуски:
                // ошибка образа у такого контейнера не должна крутить цикл
                // попыток — повтор только по явному ▶ или после правки записи.
                selected = containers.filter { $0.isPending && $0.state != .failed }
            }
            log.debug("docker", "синхронизация (\(reason)): записей \(containers.count), к созданию \(selected.count)")
            var failedStarts: [String: String] = [:]
            for var container in selected where container.isPending {
                // Контейнер, чей образ ещё скачивается на устройстве, не
                // дёргаем в гостевой pull: он останется в pending и
                // подхватится после окончания скачивания. Остальные создаются
                // и запускаются, не дожидаясь чужого образа.
                let imageDownloading = await MainActor.run { [weak self] in
                    self?.isImageDownloading(imageReference: container.imageReference) ?? false
                }
                if imageDownloading {
                    log.debug(
                        "docker",
                        "sync \(reason): \(container.name) ждёт окончания скачивания образа \(container.imageReference)"
                    )
                    continue
                }
                do {
                    guard !container.imageReference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw LocalStoreError.io("не указан образ")
                    }
                    // Подготовка образа (скачивание и распаковка слоёв) идёт
                    // фоном и не держит синхронизацию: остальные записи
                    // создаются сразу, а этот контейнер остаётся pending и
                    // подхватится после готовности образа.
                    let existingImage = await Self.existingImageInDocker(
                        reference: container.imageReference,
                        client: client,
                        registry: registry
                    )
                    let savedOnDevice = await MainActor.run { [weak self] in
                        self?.isImageSavedOnDevice(reference: container.imageReference) ?? false
                    }
                    let resolvedImage: String
                    switch ContainerSyncFlow.pendingImageAction(
                        imageExistsInDocker: existingImage != nil,
                        imageSavedOnDevice: savedOnDevice,
                        explicitStart: pullMissingImages
                    ) {
                    case .create:
                        resolvedImage = existingImage ?? container.imageReference
                    case .prepareImage:
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.scheduleGuestImagePreparation(reference: container.imageReference)
                            if self.operationStage.isEmpty {
                                self.operationStage = "готовлю приложения в ядре"
                            }
                        }
                        log.debug(
                            "образы",
                            "образ \(container.imageReference) готовится фоном — \(container.displayName) ждёт"
                        )
                        continue
                    case .layoutOnDevice:
                        // Образ уже скачан на iPhone в OCI-расклад, но ВМ
                        // работает и гость его ещё не видит. Второй раз из
                        // реестра не тянем: после синхронизации движок
                        // разложит образ в ядре (выключив ВМ, если она
                        // простаивает) и продолжит запуск.
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.pendingEngineCycleForImage = container.imageReference
                            if let row = self.containerRows.first(where: { $0.localID == container.id }) {
                                self.pendingEngineCycleRowID = row.id
                                if !self.hasPendingStart(for: row) {
                                    self.setPendingStart(row.localID ?? row.id, rowID: row.id)
                                }
                            }
                            if self.operationStage.isEmpty {
                                self.operationStage = "готовлю приложения в ядре"
                            }
                        }
                        log.debug(
                            "образы",
                            "образ \(container.imageReference) уже скачан на устройство — разложу в ядре без повторной загрузки, \(container.displayName) ждёт"
                        )
                        continue
                    case .wait:
                        log.debug(
                            "образы",
                            "образ \(container.imageReference) не в ядре — \(container.displayName) ждёт запуска"
                        )
                        continue
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if self.operationStage.isEmpty
                            || self.operationStage == "скачиваю \(container.imageReference)"
                            || self.operationStage == "распаковываю \(container.imageReference)" {
                            self.operationStage = "готовлю приложения в ядре"
                        }
                    }
                    let groupLanAccess = groups.first { $0.name == container.groupID }?.lanAccess ?? false
                    let request = Self.dockerCreateRequest(
                        for: container,
                        groupLanAccess: groupLanAccess,
                        resolvedImage: resolvedImage
                    )
                    let id: String
                    if let existing = container.dockerID {
                        id = existing
                    } else {
                        // Имя пользователя может совпадать с другим
                        // контейнером: Docker получает уникальное имя (при
                        // совпадении — с хвостом из LocalContainer.id).
                        let base = container.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let dockerName = DockerContainerNaming.uniqueName(
                            base: base,
                            localID: container.id,
                            taken: takenDockerNames
                        )
                        do {
                            id = try await client.createContainer(
                                name: dockerName,
                                request: request
                            )
                            takenDockerNames.insert(dockerName)
                        } catch let error as DockerClientError {
                            guard Self.isDockerNameConflict(error) else { throw error }
                            let fallback = DockerContainerNaming.uniqueName(
                                base: base,
                                localID: container.id,
                                taken: takenDockerNames.union([dockerName])
                            )
                            log.debug(
                                "контейнеры",
                                "Docker-имя \(dockerName) занято — создаю \(container.displayName) как \(fallback)"
                            )
                            id = try await client.createContainer(
                                name: fallback,
                                request: request
                            )
                            takenDockerNames.insert(fallback)
                        }
                        container.dockerID = id
                    }
                    let createdID = id
                    container.state = .created
                    container.error = nil
                    // Docker мог создать анонимные тома из VOLUME образа
                    // (например /var/opt/memos у neosmemo/memos). Сохраняем их
                    // в локальной записи, чтобы том был виден и пережил
                    // следующее пересоздание контейнера.
                    if let info = try? await client.inspectContainer(id: createdID) {
                        container.mounts = ContainerVolumeMounts.fillingMissingVolumeMounts(
                            existing: container.mounts,
                            inspected: info.mounts ?? []
                        )
                    }
                    try Self.updateContainer(container, in: store)
                    log.debug("контейнеры", "приложение \(container.displayName) создано в ядре (\(createdID.prefix(12))) и остановлено")
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if self.operationStage.isEmpty
                            || self.operationStage == "скачиваю \(container.imageReference)" {
                            self.operationStage = "готовлю приложения в ядре"
                        }
                    }
                    container.state = .failed
                    let message = String(describing: error)
                    container.error = message
                    try? Self.updateContainer(container, in: store)
                    failedStarts[container.id] = message
                    log.error("контейнеры", "приложение \(container.displayName) не создано в ядре: \(message)")
                }
            }

            // После создания контейнеров список Docker изменился: обновляем
            // его до продолжения отложенного запуска, иначе старая запись
            // (например, снятая при изменении контейнера) перекроет новый Id.
            let refreshed = try? await client.listContainers(all: true)
            await MainActor.run {
                guard let self else { return }
                self.operationBusy = false
                self.dockerSyncing = false
                if self.downloadingImageReferences.isEmpty {
                    self.imageDownloadReference = nil
                    self.imageDownloadRegistryHost = nil
                    self.operationStage = ""
                    self.pullProgress = nil
                }
                if let refreshed {
                    self.dockerStateGeneration &+= 1
                    self.applyDockerContainers(.success(refreshed), reason: reason)
                }
                self.loadLocalState()
                // Не удалось подготовить образ/создать контейнер: снимаем
                // его из очереди запуска, чтобы не было бесконечного повтора
                // (и не снять признаки запуска у соседних контейнеров очереди).
                for (localID, message) in failedStarts {
                    let row = self.containerRows.first(where: { $0.localID == localID })
                    let rowID = row?.id ?? localID
                    self.pendingStarts.remove(rowID: rowID, keys: [localID])
                    self.startAttemptIDs.removeValue(forKey: rowID)
                    self.startAttemptIDs.removeValue(forKey: localID)
                    self.startingContainerIDs.remove(rowID)
                    self.startingContainerIDs.remove(localID)
                    self.operationError = message
                }
                self.refreshLog()
                if let reference = self.pendingEngineCycleForImage {
                    self.pendingEngineCycleForImage = nil
                    self.layoutDeviceImageByEngineCycle(reference: reference)
                } else if !self.pendingStarts.isEmpty {
                    self.continuePendingStartIfNeeded()
                } else if refreshed == nil {
                    self.refreshDocker(reason: reason)
                }
                self.stopEngineWhenIdleIfNeeded()
            }
        }
    }

    private nonisolated static func updateContainer(_ container: LocalContainer, in store: LocalStore) throws {
        _ = try store.updateContainers { list in
            if let index = list.firstIndex(where: { $0.id == container.id }) {
                list[index] = container
            } else {
                list.append(container)
            }
        }
    }

    private nonisolated static func dockerCreateRequest(
        for container: LocalContainer,
        groupLanAccess: Bool = false,
        resolvedImage: String? = nil
    ) -> DockerCreateContainerRequest {
        let fullCommand = container.fullCommand
        let ports = container.ports
        var exposedPorts: [String: [String: String]] = [:]
        for mapping in container.exposedPorts where mapping.hostPort == nil {
            let key = "\(mapping.containerPort)/\(mapping.protocol.lowercased())"
            exposedPorts[key] = [:]
        }
        var portBindings: [String: [DockerCreateContainerRequest.PortBinding]] = [:]
        let bindIP = (container.lanAccess || groupLanAccess) ? "0.0.0.0" : "127.0.0.1"
        for mapping in ports {
            let proto = mapping.protocol
            let key = "\(mapping.containerPort)/\(proto)"
            exposedPorts[key] = [:]
            if let hostPort = mapping.hostPort {
                var bindings = portBindings[key] ?? []
                bindings.append(.init(hostIP: bindIP, hostPort: String(hostPort)))
                portBindings[key] = bindings
            }
        }
        let mounts = container.mounts.map { mount in
            DockerCreateContainerRequest.HostConfig.Mount(
                type: "volume",
                source: mount.volumeName,
                target: mount.containerPath,
                readOnly: mount.readOnly
            )
        }
        var logConfigDict: [String: String] = [:]
        if let maxSize = container.logConfig.maxSize, !maxSize.isEmpty {
            logConfigDict["max-size"] = maxSize
        }
        if let maxFile = container.logConfig.maxFile {
            logConfigDict["max-file"] = String(maxFile)
        }
        let logConfig = DockerCreateContainerRequest.HostConfig.LogConfig(
            type: container.logConfig.driver.isEmpty ? "json-file" : container.logConfig.driver,
            config: logConfigDict.isEmpty ? nil : logConfigDict
        )
        let memoryBytes = container.memoryLimitMB.map { Int64($0) * 1_048_576 }
        let memorySwapBytes: Int64? = container.memorySwapMB.map { $0 == -1 ? -1 : Int64($0) * 1_048_576 }
        let restart = DockerCreateContainerRequest.RestartPolicy(
            name: container.restartPolicy.mode.rawValue,
            maximumRetryCount: container.restartPolicy.mode == .onFailure
                ? container.restartPolicy.maxRetries : 0
        )
        let devices = container.devices.isEmpty ? nil : container.devices.map { device in
            DockerCreateContainerRequest.HostConfig.Device(
                pathOnHost: device.hostPath,
                pathInContainer: device.resolvedContainerPath,
                cgroupPermissions: device.permissions.isEmpty ? "rwm" : device.permissions
            )
        }
        let ulimits = container.ulimits.isEmpty ? nil : container.ulimits.map { limit in
            DockerCreateContainerRequest.HostConfig.Ulimit(
                name: limit.name,
                soft: Int64(limit.soft),
                hard: Int64(limit.hard)
            )
        }
        let healthcheck: DockerCreateContainerRequest.Healthcheck? = {
            guard let check = container.healthcheck, !check.isDisabled else { return nil }
            return DockerCreateContainerRequest.Healthcheck(
                test: check.test,
                interval: check.intervalSeconds.map { Int64($0) * 1_000_000_000 },
                timeout: check.timeoutSeconds.map { Int64($0) * 1_000_000_000 },
                retries: check.retries,
                startPeriod: check.startPeriodSeconds.map { Int64($0) * 1_000_000_000 }
            )
        }()
        let networkMode: String? = {
            if let raw = container.networkMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !raw.isEmpty, raw != "default" {
                if raw == "bridge" { return "bridge" }
                if let groupID = container.groupID, raw == groupID.lowercased() {
                    return Self.dockerNetworkName(for: groupID)
                }
                return raw
            }
            return container.groupID.flatMap { $0.isEmpty ? nil : Self.dockerNetworkName(for: $0) }
        }()
        let request = DockerCreateContainerRequest(
            image: resolvedImage ?? container.imageReference,
            cmd: fullCommand.isEmpty ? nil : fullCommand,
            entrypoint: container.entrypoint.flatMap { $0.isEmpty ? nil : $0 },
            hostname: container.hostname,
            tty: container.tty ? true : nil,
            openStdin: container.tty ? true : nil,
            workingDir: container.workingDir,
            stopSignal: container.stopSignal,
            stopTimeout: container.stopTimeout.map(Int64.init),
            healthcheck: healthcheck,
            env: container.environment.isEmpty ? nil : container.environment,
            exposedPorts: exposedPorts.isEmpty ? nil : exposedPorts,
            user: container.user.isEmpty ? nil : container.user,
            labels: container.labels.isEmpty ? nil : container.labels,
            hostConfig: .init(
                portBindings: portBindings.isEmpty ? nil : portBindings,
                restartPolicy: restart,
                shmSize: container.shmSizeBytes,
                networkMode: networkMode,
                dns: container.dns.isEmpty ? nil : container.dns,
                dnsSearch: container.dnsSearch.isEmpty ? nil : container.dnsSearch,
                dnsOptions: container.dnsOptions.isEmpty ? nil : container.dnsOptions,
                extraHosts: container.extraHosts.isEmpty ? nil : container.extraHosts,
                privileged: container.privileged,
                initProcess: container.initProcess ? true : nil,
                ipcMode: container.ipcMode?.isEmpty == false ? container.ipcMode : nil,
                pidMode: container.pidMode?.isEmpty == false ? container.pidMode : nil,
                capAdd: container.capAdd.isEmpty ? nil : container.capAdd,
                capDrop: container.capDrop.isEmpty ? nil : container.capDrop,
                devices: devices,
                readonlyRootfs: container.readonlyRootfs ? true : nil,
                pidsLimit: container.pidsLimit.map(Int64.init),
                ulimits: ulimits,
                mounts: mounts.isEmpty ? nil : mounts,
                memory: memoryBytes,
                memorySwap: memorySwapBytes,
                nanoCpus: container.nanoCpus,
                cpuShares: container.cpuShares.map(Int64.init),
                logConfig: logConfig
            )
        )
        return request
    }

    private nonisolated static func tokenCancelled(_ token: ImageDownloadToken?) -> Bool {
        token?.isCancelled ?? false
    }

    /// Убедиться, что образ есть в Docker. Образ ищется во всех реестрах в
    /// порядке приоритета (`registry.orderedHosts`): берётся первый реестр,
    /// где он есть, и скачивается в containerd гостя вместе с распаковкой
    /// слоёв в снапшоты (`POST /images/create`). Возвращает имя образа, под
    /// которым он реально есть в Docker (оно может отличаться от короткого
    /// имени в записи — например `ghcr.io/...`).
    @discardableResult
    private nonisolated static func ensureImageInDocker(
        reference: String,
        client: DockerClient,
        registry: RegistrySearchContext,
        log: EngineLog,
        token: ImageDownloadToken? = nil,
        onPullStarted: (@Sendable (String) -> Void)? = nil,
        onProgress: (@Sendable (DockerPullProgress) -> Void)? = nil
    ) async throws -> String {
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw LocalStoreError.io("не указан образ")
        }
        let candidates = RegistryPriority.candidates(
            for: clean,
            orderedHosts: registry.orderedHosts
        )
        guard !candidates.isEmpty else {
            throw RegistryError.badReference(clean)
        }
        if Task.isCancelled || tokenCancelled(token) {
            throw CancellationError()
        }
        // Образ уже есть в Docker под одним из имён (в том числе под полным
        // именем реестра, если он был скачан оттуда ранее).
        let images = try await client.listImages()
        for candidate in candidates where images.contains(where: { image in
            image.references.contains { ImageName.same($0, candidate.reference) }
        }) {
            return candidate.reference
        }
        if Task.isCancelled || tokenCancelled(token) {
            throw CancellationError()
        }
        log.info(
            "образы",
            "образа \(clean) нет в ядре — ищу в реестрах по порядку: "
                + candidates.map(\.host).joined(separator: ", ")
        )
        let resolved = try await RegistrySearch.resolve(
            reference: clean,
            orderedHosts: registry.orderedHosts,
            client: registry.makeClient(transport: URLSessionRegistryTransport()),
            log: { message in log.info("образы", message) }
        )
        if Task.isCancelled || tokenCancelled(token) {
            throw CancellationError()
        }
        log.info(
            "образы",
            "скачиваю образ \(resolved.reference) из реестра \(resolved.host)"
        )
        let resolvedHost = RegistryPriority.canonicalHost(resolved.host)
        onPullStarted?(resolvedHost)
        do {
            try await client.pullImage(
                reference: resolved.reference,
                platform: "linux/arm64",
                registryAuth: registry.dockerAuthHeader(for: resolved.host),
                progress: { value in
                    onProgress?(value)
                }
            )
        } catch {
            if Self.isCancellationError(error) || Task.isCancelled || tokenCancelled(token) {
                // Закрытый HTTP-поток запускает отмену в госте, но агент
                // может дописывать текущий слой. Дожидаемся, пока он
                // подтвердит остановку, чтобы не выключить ядро посреди
                // записи на images.img.
                let cancelClient = client
                let resolvedRef = resolved.reference
                _ = await Task.detached {
                    await cancelClient.cancelImagePull(reference: resolvedRef)
                }.value
            }
            throw error
        }
        if Task.isCancelled || tokenCancelled(token) {
            throw CancellationError()
        }
        return resolved.reference
    }

    /// Уход приложения в фон: QMP не трогаем — iOS сам приостанавливает процесс
    /// вместе с движком QEMU, а после возврата ВМ продолжает работу с того же
    /// места. Пауза через QMP в фоне приводила к тому, что монитор после
    /// заморозки приложения переставал принимать подключения, и «снять паузу»
    /// было уже нечем. Замирают только таймауты ожидания на хосте
    /// (`ActiveTimeClock`) и опрос Docker. Флаг фона ставится всегда, даже
    /// посреди операции: иначе после возврата не запускается восстановление
    /// QMP/пробросов, и Docker API остаётся недоступным.
    func enterBackground() {
        let wasOperationBusy = operationBusy
        if wasOperationBusy {
            log.warn("app", "уход в фон во время операции «\(operationStage)» — iOS может приостановить работу")
        }
        guard !backgroundSuspended else { return }
        foregroundRefreshTask?.cancel()
        foregroundRefreshTask = nil
        // Опрос Docker, начатый перед уходом в фон, может зависнуть на
        // замороженном процессе/ВМ до таймаута URLSession; на возврате
        // нужен свежий запрос, иначе список контейнеров и порты не обновятся.
        invalidateDockerRefresh()
        backgroundSuspended = true
        clock.suspend()
        let hasBackgroundTime = beginBackgroundTaskForEngineIfNeeded()
        if !wasOperationBusy {
            if hasBackgroundTime {
                log.info("app", "приложение в фоне — дано фоновое время на текущую операцию")
            } else {
                log.info("app", "приложение в фоне — iOS может приостановить ядро")
            }
        }
    }

    /// Взять у iOS короткое фоновое время на текущую операцию: запуск движка
    /// (холодная загрузка + ранний golden), скачивание образа или запуск
    /// контейнера. Без него сворачивание приложения замораживает гостя и
    /// обрывает сеть: скачивание слоя падает, а запуск контейнера «зависает».
    @discardableResult
    private func beginBackgroundTaskForEngineIfNeeded() -> Bool {
        guard backgroundTaskID == .invalid else { return false }
        let downloading = !downloadingImageReferences.isEmpty
            || activeGuestImageJob != nil
            || imageDownloadTask != nil
        let starting = !startingContainerIDs.isEmpty
        guard busy || operationBusy || downloading || starting else { return false }
        let taskName = busy ? "stead-engine-boot" : "stead-background-work"
        let log = self.log
        let taskID = UIApplication.shared.beginBackgroundTask(withName: taskName) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                log.warn("app", "фоновое время истекло — текущая операция может не успеть завершиться")
                self.endBackgroundTaskIfNeeded()
            }
        }
        guard taskID != .invalid else { return false }
        backgroundTaskID = taskID
        return true
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        let taskID = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
    }

    func enterForeground() {
        if operationBusy {
            log.info("app", "вернулись на экран во время операции «\(operationStage)»")
        }
        let returnedFromBackground = backgroundSuspended
        if backgroundSuspended {
            backgroundSuspended = false
            clock.resume()
            endBackgroundTaskIfNeeded()
            log.info("engine", "проверяю связь с ядром")
            // Служебные пробросы (Docker API и контрольный канал) после паузы
            // процесса мертвы. Восстанавливаем их сразу, ещё до ожидания
            // окончания операции: иначе холодная загрузка, замороженная на
            // раннем шлагбауме, не дожидается `ping` и не снимает golden.
            if let instance = handle.current, QEMU.isAlive(instance) {
                if busy || operationBusy {
                    repairServiceForwardsAfterForeground(instance)
                }
            }
        }
        guard let instance = handle.current, QEMU.isAlive(instance) else { return }
        guard returnedFromBackground || status.isReady else { return }
        if status.isReady {
            if readinessTask == nil {
                startReadinessMonitor()
            }
            refreshContainerReadiness()
        }
        if busy || operationBusy {
            if returnedFromBackground {
                log.info(
                    "engine",
                    "жду окончания операции «\(operationStage)», затем проверю связь"
                )
                scheduleForegroundRecovery(instance: instance, wasReady: status.isReady)
            }
            return
        }
        scheduleForegroundRecovery(instance: instance, wasReady: status.isReady)
    }

    /// После возврата из фона QMP-канал мог быть оборван, а слушающие
    /// TCP-пробросы на loopback — мертвы. Сначала проверяем QMP (через
    /// Unix-сокет он переживает паузу процесса), затем восстанавливаем
    /// служебные пробросы и проверяем Docker API. Если гость не отвечает —
    /// восстанавливаем ранний golden в том же QEMU без перезапуска приложения.
    /// Если в момент возврата шла операция, дожидаемся её окончания: сетевой
    /// запрос к Docker в этот момент падает с -1004, и после операции
    /// пробросы и Docker API нужно починить, а не оставлять экран с ошибкой.
    private func scheduleForegroundRecovery(instance: OpaquePointer, wasReady: Bool) {
        foregroundRefreshTask?.cancel()
        foregroundRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled, !self.backgroundSuspended else { return }
            let deadline = Date().addingTimeInterval(60)
            while !Task.isCancelled, !self.backgroundSuspended,
                  self.busy || self.operationBusy, Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, !self.backgroundSuspended,
                  !self.busy, !self.operationBusy,
                  let current = self.handle.current,
                  current == instance, QEMU.isAlive(current) else { return }
            let log = self.log
            nonisolated(unsafe) let engine = instance
            let probe: (guest: String?, error: String) = await Task.detached(priority: .userInitiated) {
                if let guest = QEMU.guestStatus(engine) {
                    return (guest, "")
                }
                return (nil, QEMU.lastError)
            }.value
            guard !Task.isCancelled else { return }
            if let guest = probe.guest {
                log.info("engine", "связь с ядром есть (гость: \(guest))")
                self.repairHostForwardsAfterForeground(engine)
            } else {
                log.warn("engine", "ядро не отвечает после возврата: \(probe.error)")
            }
            guard wasReady else { return }
            let port = EngineStatus.defaultDockerPort
            let outcome: (reachable: Bool, guest: String) = await Task.detached(priority: .userInitiated) {
                var reachable = false
                if probe.guest != nil {
                    for attempt in 0..<4 {
                        if DockerProbe.ping(port: port, timeout: 1.5) {
                            reachable = true
                            break
                        }
                        if !QEMU.isAlive(engine) { break }
                        if attempt < 3 {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                        }
                    }
                    if !reachable, probe.guest == "paused" {
                        _ = QEMU.resume(engine)
                        for _ in 0..<6 {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            if DockerProbe.ping(port: port, timeout: 1.5) {
                                reachable = true
                                break
                            }
                        }
                    }
                }
                let guest = QEMU.guestStatus(engine) ?? probe.guest ?? "ядро не ответило"
                return (reachable, guest)
            }.value
            guard !Task.isCancelled else { return }
            if outcome.reachable {
                self.operationError = nil
                self.refreshDocker(reason: "после возврата на экран")
                if self.readinessTask == nil {
                    self.startReadinessMonitor()
                }
                self.refreshContainerReadiness()
                return
            }
            guard self.status.isReady, self.handle.current != nil,
                  !self.busy, !self.operationBusy else { return }
            if !QEMU.isAlive(engine) {
                log.error("engine", "ядро остановилось — перезапустите Stead")
                return
            }
            if probe.guest == nil {
                log.error("engine", "ядро не отвечает — перезапустите Stead")
                return
            }
            log.warn(
                "engine",
                "Docker не отвечает после возврата — восстанавливаю снимок"
            )
            self.resumeSuspendedVM(instance: instance)
        }
    }

    /// Восстановить служебные TCP-пробросы и снять старые опубликованные
    /// порты после возврата из фона: iOS мог закрыть слушающие loopback-сокеты
    /// во время паузы процесса. Опубликованные порты заново соберёт
    /// `syncHostForwards` по свежему списку контейнеров.
    private func repairHostForwardsAfterForeground(_ instance: OpaquePointer) {
        let old = forwardedPorts
        let oldBinds = forwardedBindAddresses
        for key in old.sorted() {
            let bind = oldBinds[key] ?? "0.0.0.0"
            _ = QEMU.removeForward(instance, rule: "\(key.proto):\(bind):\(key.port)")
        }
        forwardedPorts.removeAll()
        forwardedBindAddresses.removeAll()
        repairServiceForwardsAfterForeground(instance)
    }

    /// Пересоздать служебные пробросы Docker API и контрольного канала гостя.
    /// Нужно и после обычного возврата из фона, и сразу при возврате во время
    /// запуска ВМ: без рабочего контрольного порта холодная загрузка не видит
    /// ранний шлагбаум и не снимает golden.
    private func repairServiceForwardsAfterForeground(_ instance: OpaquePointer) {
        let hostDocker = Int(SteadConfig.Ports.hostDocker)
        let hostControl = Int(SteadConfig.Ports.hostControl)
        let guestDocker = Int(SteadConfig.Ports.guestDocker)
        let guestControl = Int(SteadConfig.Ports.guestControl)
        let base: [(remove: String, add: String)] = [
            ("tcp:127.0.0.1:\(hostDocker)", "tcp:127.0.0.1:\(hostDocker)-:\(guestDocker)"),
            ("tcp:127.0.0.1:\(hostControl)", "tcp:127.0.0.1:\(hostControl)-:\(guestControl)"),
        ]
        for entry in base {
            _ = QEMU.removeForward(instance, rule: entry.remove)
            if QEMU.addForward(instance, rule: entry.add) == 0 {
                log.info("порты", "служебный проброс \(entry.add) восстановлен после фона")
            } else {
                log.warn("порты", "служебный проброс \(entry.add) не восстановлен: \(QEMU.lastError)")
            }
        }
    }

    private func launch() {
        guard !busy, !operationBusy else { return }
        guard let templates else {
            status.fail("в сборке нет системных файлов")
            return
        }
        monitorTask?.cancel()
        monitorTask = nil
        invalidateDockerRefresh()
        busy = true
        readySeconds = nil
        dockerImages = []
        dockerImagesKnown = false
        dockerContainers = []
        dockerContainersKnown = false
        operationError = nil
        if imageDownloadTask == nil {
            operationStage = ""
            pullProgress = nil
        }
        forwardedPorts = []
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        sawRunningContainerSinceVMStart = false
        let log = self.log
        log.info("app", "включаю ядро")

        let paths = self.paths
        let assets = self.assets
        let store = self.store
        let layout = localStore.layout
        let handle = self.handle
        let clock = self.clock
        let monitorSocketPath = self.monitorSocketPath
        let plan = self.resources
        clock.reset()
        Task.detached(priority: .userInitiated) { [weak self] in
            let report: @Sendable (EngineStatus) async -> Void = { status in
                await MainActor.run { self?.status = status }
            }
            let result = await EngineRunner.run(
                paths: paths,
                assets: assets,
                store: store,
                templates: templates,
                layout: layout,
                handle: handle,
                log: log,
                clock: clock,
                monitorSocketPath: monitorSocketPath,
                plan: plan,
                report: report
            )
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.endBackgroundTaskIfNeeded()
                self.status = result.status
                self.readySeconds = result.readySeconds
                self.refreshLog()
                if self.status.phase == .ready {
                    self.afterEngineReady()
                } else if !self.pendingStarts.isEmpty {
                    if self.status.phase == .idle,
                       let instance = self.handle.current, QEMU.isAlive(instance) {
                        // Первый холодный запуск снял golden и выключил ВМ —
                        // продолжаем включение, чтобы выполнить запуск контейнера.
                        self.startEngineIfNeeded()
                    } else if self.status.phase == .failed {
                        self.failPendingStart(self.status.detail.isEmpty ? "Ядро не запустилось" : self.status.detail)
                    }
                }
                // Запрос «выключить ВМ», нажатый во время холодного запуска,
                // не должен пережить его: ВМ уже выключена (idle) или запуск
                // не удался. Иначе он сработал бы сразу после следующего
                // включения и мгновенно погасил бы только что поднятую ВМ.
                self.stopEngineWhenIdleIfNeeded()
            }
        }
    }

    /// Движок готов. Обычный путь — синхронизация всех записей с Docker. Если
    /// владелец нажал ▶ у одного контейнера при выключенной ВМ, запускаем
    /// именно его сразу: если он уже создан в Docker — без синхронизации
    /// остальных контейнеров; если ещё ждёт Docker — создаём только его.
    private func afterEngineReady() {
        startMonitor()
        startReadinessMonitor()
        // Свежий список контейнеров нужен сразу после восстановления ВМ:
        // по нему заново собираются пробросы опубликованных портов и
        // запускается проверка доступности, даже если контейнеры стартуют
        // из очереди pendingStarts.
        refreshDocker(reason: "после запуска")
        guard !pendingStarts.isEmpty else {
            syncWithDocker(reason: "после запуска")
            return
        }
        loadLocalState()
        let count = pendingStarts.items.count
        if count == 1 {
            log.debug("контейнеры", "ядро готово — запускаю выбранный приложение без ожидания остальных")
        } else {
            log.debug("контейнеры", "ядро готово — запускаю выбранные контейнеры (\(count)) без ожидания остальных")
        }
        refreshLog()
        continuePendingStartIfNeeded()
    }

    // MARK: - Готовность контейнеров (доступность адреса)

    /// Текущая готовность контейнера для строки списка: остановлен,
    /// запускается (порт ещё не отвечает / healthcheck идёт), готов
    /// (адрес отвечает) или не отвечает после таймаута.
    func containerReadiness(for row: ContainerRow) -> ContainerReadiness {
        guard row.isRunning else {
            return ContainerReadiness(state: .stopped, detail: "приложение остановлено")
        }
        return containerReadinessByRowID[row.id]
            ?? ContainerReadiness(state: .starting, detail: "проверяю доступность…")
    }

    /// Можно ли уже открывать адрес контейнера.
    func isContainerReady(_ row: ContainerRow) -> Bool {
        containerReadiness(for: row).isReady
    }

    /// Проверить готовность контейнеров сейчас (не дожидаясь фонового тика).
    func refreshContainerReadiness() {
        guard status.isReady, handle.current != nil else { return }
        if readinessTask == nil {
            startReadinessMonitor()
        }
        Task { await refreshContainerReadinessTick() }
    }

    private func resetContainerReadiness(rowID: String) {
        readinessStartedAt.removeValue(forKey: rowID)
        readinessLastProbe.removeValue(forKey: rowID)
        readinessLastReachable.removeValue(forKey: rowID)
        containerReadinessByRowID[rowID] = ContainerReadiness(
            state: .starting,
            detail: "проверяю доступность…"
        )
    }

    /// Живая проверка адреса прямо перед открытием в браузере: не даёт
    /// открыть Safari по устаревшему «готов» (например, приложение уже
    /// перезапустилось или сервис внутри ещё не поднялся).
    func confirmContainerWebReachable(_ row: ContainerRow) async -> Bool {
        guard status.isReady, handle.current != nil, !backgroundSuspended else { return false }
        let local = localContainer(for: row)
        let localPorts = local?.ports.compactMap(\.hostPort) ?? []
        let containerPorts = dockerContainers.first(where: { $0.id == row.dockerID })?.ports ?? []
        let reserved = Self.reservedHostPorts()
        let port: Int? = {
            if let web = localPorts.first(where: { ContainerReadinessPolicy.webPorts.contains($0) }) {
                return web
            }
            if let first = localPorts.first { return first }
            return ContainerReadinessPolicy.primaryPublishedTCPPort(ports: containerPorts, excluding: reserved)
        }()
        guard let port else { return false }
        let reachable = await Task.detached(priority: .userInitiated) {
            await HTTPPortProbe.isStablyResponding(port: port, timeout: 0.9, confirmDelay: 0.2)
        }.value
        guard status.isReady, handle.current != nil, !backgroundSuspended else { return false }
        let now = Date()
        let value: ContainerReadiness
        if reachable {
            readinessStartedAt[row.id] = readinessStartedAt[row.id] ?? now
            readinessLastReachable[row.id] = now
            value = ContainerReadiness(
                state: .ready,
                detail: "порт \(port) отвечает",
                port: port,
                checkedAt: now
            )
        } else {
            value = ContainerReadiness(
                state: .starting,
                detail: "жду ответа на порту \(port)",
                port: port,
                checkedAt: now
            )
        }
        if containerReadinessByRowID[row.id] != value {
            containerReadinessByRowID[row.id] = value
        }
        return reachable
    }

    private func startReadinessMonitor() {
        readinessTask?.cancel()
        readinessTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if self.backgroundSuspended { continue }
                guard self.status.isReady, self.handle.current != nil else {
                    if !self.containerReadinessByRowID.isEmpty
                        || !self.readinessStartedAt.isEmpty
                        || !self.readinessLastProbe.isEmpty {
                        self.clearContainerReadiness()
                    }
                    continue
                }
                if self.busy || self.operationBusy || self.dockerSyncing { continue }
                await self.refreshContainerReadinessTick()
            }
        }
    }

    private func stopReadinessMonitor() {
        readinessTask?.cancel()
        readinessTask = nil
        clearContainerReadiness()
    }

    private func clearContainerReadiness() {
        readinessStartedAt.removeAll()
        readinessLastProbe.removeAll()
        readinessLastReachable.removeAll()
        readinessTick = 0
        readinessRefreshing = false
        if !containerReadinessByRowID.isEmpty {
            containerReadinessByRowID = [:]
        }
    }

    private func refreshContainerReadinessTick() async {
        guard !readinessRefreshing else { return }
        guard status.isReady, handle.current != nil, !backgroundSuspended else { return }
        readinessRefreshing = true
        defer { readinessRefreshing = false }
        readinessTick &+= 1
        if readinessTick % 3 == 0 {
            refreshDocker(reason: "статус контейнеров")
        }
        let now = Date()
        let reserved = Self.reservedHostPorts()
        let rows = containerRows
        let running = dockerContainers.filter(\.isRunning)
        var active = Set<String>()
        var next: [String: ContainerReadiness] = [:]
        var probeTargets: [ReadinessProbeTarget] = []
        var pendingInputs: [String: ContainerReadinessInput] = [:]
        for container in running {
            let rowID = rows.first(where: { $0.dockerID == container.id })?.id
                ?? "docker:\(container.id)"
            active.insert(rowID)
            let started = readinessStartedAt[rowID] ?? now
            readinessStartedAt[rowID] = started
            let health = ContainerReadinessPolicy.healthStatus(fromDockerStatus: container.status)
            let primary = ContainerReadinessPolicy.primaryPublishedTCPPort(
                ports: container.ports,
                excluding: reserved
            )
            let input = ContainerReadinessInput(
                running: true,
                healthStatus: health,
                primaryPort: primary,
                primaryReachable: false,
                runningSince: started,
                now: now,
                portTimeout: ContainerReadinessPolicy.portProbeTimeout
            )
            if primary == nil {
                // Без опубликованного TCP-порта проверять нечего: приложение
                // запущено, доступно через терминал; состояние — `.unknown`.
                next[rowID] = ContainerReadinessPolicy.evaluate(input)
                continue
            }
            let known = containerReadinessByRowID[rowID]
            let interval: TimeInterval = known?.isReady == true ? 3 : 1
            if let last = readinessLastProbe[rowID],
               now.timeIntervalSince(last) < interval {
                if let known { next[rowID] = known }
                continue
            }
            readinessLastProbe[rowID] = now
            pendingInputs[rowID] = input
            if let primary {
                probeTargets.append(ReadinessProbeTarget(id: rowID, port: primary))
            }
        }
        if !probeTargets.isEmpty {
            let targets = probeTargets
            let results: [String: Bool] = await Task.detached(priority: .utility) {
                await withTaskGroup(of: (String, Bool).self) { group in
                    for target in targets {
                        group.addTask {
                            (target.id, await HTTPPortProbe.isStablyResponding(port: target.port, timeout: 0.7))
                        }
                    }
                    var out: [String: Bool] = [:]
                    for await (id, reachable) in group {
                        out[id] = reachable
                    }
                    return out
                }
            }.value
            guard status.isReady, handle.current != nil, !backgroundSuspended else { return }
            let checkedAt = Date()
            for target in targets {
                guard var input = pendingInputs[target.id] else { continue }
                let reachable = results[target.id] ?? false
                input.primaryReachable = reachable
                input.now = checkedAt
                if reachable {
                    readinessLastReachable[target.id] = checkedAt
                } else if let lastSuccess = readinessLastReachable[target.id] {
                    // Короткий сбой после готовности — не ошибка: остаёмся в
                    // «запускается…»/зелёном мигании, окно ожидания — от
                    // последнего успешного ответа.
                    input.runningSince = lastSuccess
                }
                next[target.id] = ContainerReadinessPolicy.evaluate(input)
            }
        }
        let stale = containerReadinessByRowID.keys.filter { !active.contains($0) }
            + readinessStartedAt.keys.filter { !active.contains($0) }
            + readinessLastProbe.keys.filter { !active.contains($0) }
            + readinessLastReachable.keys.filter { !active.contains($0) }
        for id in Set(stale) {
            readinessStartedAt.removeValue(forKey: id)
            readinessLastProbe.removeValue(forKey: id)
            readinessLastReachable.removeValue(forKey: id)
        }
        for (id, value) in next {
            let previous = containerReadinessByRowID[id]
            if previous?.state != value.state {
                let name = rows.first(where: { $0.id == id })?.displayName ?? id
                log.debug(
                    "контейнеры",
                    "состояние \(name): \(previous?.state.rawValue ?? "нет") → \(value.state.rawValue)"
                )
            }
        }
        // `checkedAt` меняется на каждом тике опроса — без его исключения
        // словарь публиковался бы каждую секунду и перерисовывал весь экран
        // (меню шапки при этом закрывается и открывается — «мигает»).
        func stable(_ value: ContainerReadiness) -> ContainerReadiness {
            var copy = value
            copy.checkedAt = nil
            return copy
        }
        if next.mapValues(stable) != containerReadinessByRowID.mapValues(stable) {
            containerReadinessByRowID = next
        }
    }

    /// Следит за живым движком: если QEMU завершился сам в текущем процессе,
    /// честно сообщает, что нужен перезапуск приложения (второй `qemu_init`
    /// в этом процессе невозможен).
    private func startMonitor() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.stopEngineWhenIdleIfNeeded()
                guard !self.busy, !self.operationBusy, self.status.phase == .ready else { continue }
                guard let instance = self.handle.current else { continue }
                if !QEMU.isAlive(instance) {
                    self.log.error("engine", "ядро неожиданно остановилось — перезапустите Stead")
                    self.stopReadinessMonitor()
                    self.handle.set(nil)
                    self.handle.stopConsole()
                    self.dockerImages = []
                    self.dockerImagesKnown = false
                    self.dockerContainers = []
                    self.dockerContainersKnown = false
                    self.sawRunningContainerSinceVMStart = false
                    self.clearAllStartTracking()
                    self.markRunningContainersStoppedLocally()
                    self.status.fail("Ядро неожиданно остановилось — перезапустите Stead")
                    self.refreshLog()
                    return
                }
            }
        }
    }

    // MARK: - Логи

    private func refreshLog() {
        let text = log.currentText()
        logText = text
        if viewedSession == nil {
            viewedText = text
        }
    }

    var viewedTitle: String {
        guard let url = viewedSession else { return "Текущий запуск" }
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM HH:mm:ss"
        if let started = SessionLog.sessions(in: paths.logsDir).first(where: { $0.url == url })?.startedAt {
            return formatter.string(from: started)
        }
        return url.lastPathComponent
    }

    func viewSession(_ url: URL?) {
        viewedSession = url
        if let url {
            viewedText = SessionLog.readText(at: url)
            log.debug("журнал", "прочитана сессия \(url.lastPathComponent): \(viewedText.split(separator: "\n").count) строк")
        } else {
            viewedText = logText
            log.debug("журнал", "показан текущий журнал")
        }
    }

    func copyViewed() {
        log.debug("журнал", "копирую просматриваемый журнал")
        if let url = viewedSession {
            viewedText = SessionLog.readText(at: url)
        } else {
            refreshLog()
        }
        UIPasteboard.general.string = viewedText
        copied = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run { self?.copied = false }
        }
    }
}

// MARK: - Терминал, сборка образов и расширенные операции Docker

@MainActor
extension EngineController {
    // MARK: Терминал (exec)

    /// Запустить терминал в контейнере (по умолчанию `/bin/sh` с TTY).
    /// Вывод дополнительно приходит в `onOutput`, полный текст — в
    /// `terminalOutput`; `nil` — успех, иначе текст ошибки.
    @discardableResult
    func startTerminal(
        containerID: String,
        command: [String] = ["/bin/sh"],
        tty: Bool = true,
        rows: Int = 24,
        cols: Int = 80,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async -> String? {
        closeTerminal()
        guard status.isReady, handle.current != nil else {
            let message = "Включите ядро, чтобы открыть терминал"
            terminalError = message
            return message
        }
        let resolved: String
        if let local = localContainers.first(where: { $0.id == containerID || $0.dockerID == containerID }) {
            guard let dockerID = local.dockerID, !dockerID.isEmpty else {
                let message = "Приложение «\(local.displayName)» ещё не создано"
                terminalError = message
                return message
            }
            resolved = dockerID
            terminalContainerName = local.displayName
        } else {
            resolved = containerID
            terminalContainerName = containerID
        }
        let actualCommand = command.isEmpty ? ["/bin/sh"] : command
        do {
            let session = try await dockerClient.startExecStream(
                containerID: resolved,
                command: actualCommand,
                tty: tty,
                rows: tty ? rows : nil,
                cols: tty ? cols : nil
            )
            terminalSession = session
            terminalActive = true
            terminalRunning = true
            terminalOutput = ""
            terminalChunk = ""
            terminalPendingBytes.removeAll()
            terminalFlushTask?.cancel()
            terminalFlushTask = nil
            terminalInputBuffer.removeAll()
            terminalInputTask?.cancel()
            terminalInputTask = nil
            terminalResetSeq &+= 1
            terminalError = nil
            terminalExitCode = nil
            terminalOutputTask = Task { [weak self] in
                for await chunk in session.output {
                    onOutput?(chunk)
                    guard let self else { break }
                    self.terminalPendingBytes.append(chunk)
                    self.scheduleTerminalFlush()
                }
                guard let self else { return }
                // Дописываем остаток до inspect/смены состояния, чтобы
                // последние байты приглашения не остались в буфере.
                self.flushTerminalPending(final: true)
                if let info = try? await session.inspect() {
                    self.terminalExitCode = info.exitCode
                    self.terminalRunning = info.running
                } else {
                    self.terminalRunning = false
                }
                if let message = session.errorMessage, !message.isEmpty {
                    self.terminalError = message
                }
                if self.terminalSession === session {
                    self.terminalActive = false
                }
            }
            return nil
        } catch {
            if Self.isCancellationError(error) { return nil }
            let message = String(describing: error)
            terminalError = message
            terminalActive = false
            terminalRunning = false
            return message
        }
    }

    /// Запустить терминал в контейнере из строки списка.
    @discardableResult
    func startTerminal(
        for row: ContainerRow,
        command: [String] = ["/bin/sh"],
        tty: Bool = true,
        rows: Int = 24,
        cols: Int = 80,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async -> String? {
        guard status.isReady, handle.current != nil else {
            let message = "Включите ядро, чтобы открыть терминал"
            terminalError = message
            return message
        }
        guard let dockerID = row.dockerID, !dockerID.isEmpty else {
            let message = "Приложение «\(row.displayName)» ещё не создано"
            terminalError = message
            return message
        }
        let result = await startTerminal(
            containerID: dockerID,
            command: command,
            tty: tty,
            rows: rows,
            cols: cols,
            onOutput: onOutput
        )
        if result == nil { terminalContainerName = row.displayName }
        return result
    }

    /// Отправить ввод в терминал (UTF-8).
    @discardableResult
    func sendTerminalInput(_ text: String) async -> String? {
        await sendTerminalInput(Data(text.utf8))
    }

    /// Отправить ввод в терминал (байты).
    @discardableResult
    func sendTerminalInput(_ data: Data) async -> String? {
        guard let session = terminalSession else { return "Терминал не запущен" }
        do {
            try await session.send(data)
            return nil
        } catch {
            if Self.isCancellationError(error) { return nil }
            let message = String(describing: error)
            terminalError = message
            return message
        }
    }

    /// Поставить ввод в последовательную очередь: нажатия клавиш/вставка
    /// уходят в PTY строго по порядку, без параллельных HTTP-запросов и
    /// гонки между символами. Ошибка отправки не роняет терминал.
    func sendTerminalInputQueued(_ data: Data) {
        guard !data.isEmpty, terminalSession != nil else { return }
        terminalInputBuffer.append(data)
        guard terminalInputTask == nil else { return }
        terminalInputTask = Task { [weak self] in
            await self?.drainTerminalInput()
        }
    }

    private func drainTerminalInput() async {
        defer { terminalInputTask = nil }
        while !terminalInputBuffer.isEmpty {
            guard let session = terminalSession else {
                terminalInputBuffer.removeAll()
                return
            }
            let data = terminalInputBuffer
            terminalInputBuffer.removeAll(keepingCapacity: true)
            do {
                try await session.send(data)
            } catch {
                if Self.isCancellationError(error) { return }
                terminalError = String(describing: error)
                terminalInputBuffer.removeAll()
                return
            }
        }
    }

    /// Батчинг вывода PTY: копим байты и отдаём в UI раз в ~16 мс, а не на
    /// каждый однобайтовый chunk эха (иначе SwiftUI перерисовывает экран
    /// на каждый символ и терминал «печатает по букве»).
    private func scheduleTerminalFlush() {
        guard terminalFlushTask == nil else { return }
        terminalFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 16_000_000)
            guard !Task.isCancelled, let self else { return }
            self.terminalFlushTask = nil
            self.flushTerminalPending(final: false)
        }
    }

    private func flushTerminalPending(final: Bool) {
        guard !terminalPendingBytes.isEmpty else { return }
        let (text, tail) = Self.decodeTerminalBytes(terminalPendingBytes, final: final)
        terminalPendingBytes = tail
        guard !text.isEmpty else { return }
        terminalOutput += text
        if terminalOutput.count > 400_000 {
            terminalOutput = String(terminalOutput.suffix(200_000))
        }
        terminalChunk = text
        terminalChunkSeq &+= 1
    }

    /// Декодирует UTF-8 из потока, перенося недописанный многобайтовый
    /// символ в следующий батч (кириллица/эмодзи на границе чанков).
    nonisolated static func decodeTerminalBytes(_ data: Data, final: Bool) -> (String, Data) {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return ("", Data()) }
        if final {
            return (String(decoding: bytes, as: UTF8.self), Data())
        }
        var i = bytes.count - 1
        var continuation = 0
        while i >= 0, (bytes[i] & 0xC0) == 0x80 {
            continuation += 1
            i -= 1
        }
        guard i >= 0 else { return ("", data) }
        let lead = bytes[i]
        let needed: Int
        if lead < 0x80 {
            needed = 1
        } else if (lead & 0xE0) == 0xC0 {
            needed = 2
        } else if (lead & 0xF0) == 0xE0 {
            needed = 3
        } else if (lead & 0xF8) == 0xF0 {
            needed = 4
        } else {
            needed = 1
        }
        let have = continuation + 1
        if needed > have {
            let upto = i
            let text = String(decoding: bytes[0..<upto], as: UTF8.self)
            return (text, Data(bytes[upto...]))
        }
        return (String(decoding: bytes, as: UTF8.self), Data())
    }

    /// Изменить размер TTY активного терминала.
    @discardableResult
    func resizeTerminal(rows: Int, cols: Int) async -> String? {
        guard let session = terminalSession else { return "Терминал не запущен" }
        if Task.isCancelled { return nil }
        do {
            try await session.resize(rows: rows, cols: cols)
            return nil
        } catch {
            // UI отменяет устаревший resizeTask при смене размера сетки:
            // URLSession отдаёт NSURLErrorDomain -999. Это не ошибка
            // терминала — новый resize уже отправлен, баннер не показываем.
            if Self.isCancellationError(error) { return nil }
            let message = String(describing: error)
            terminalError = message
            return message
        }
    }

    /// Закрыть терминал; процесс exec завершается, вывод остаётся в
    /// `terminalOutput` до следующего запуска.
    func closeTerminal() {
        terminalOutputTask?.cancel()
        terminalOutputTask = nil
        terminalFlushTask?.cancel()
        terminalFlushTask = nil
        flushTerminalPending(final: true)
        terminalInputTask?.cancel()
        terminalInputTask = nil
        terminalInputBuffer.removeAll()
        terminalSession?.close()
        terminalSession = nil
        terminalActive = false
        terminalRunning = false
    }

    /// Очистить текст терминала (кнопка «Очистить»); сессия не прерывается.
    func clearTerminal() {
        terminalFlushTask?.cancel()
        terminalFlushTask = nil
        terminalPendingBytes.removeAll()
        terminalOutput = ""
        terminalChunk = ""
        terminalChunkSeq &+= 1
        terminalResetSeq &+= 1
        terminalError = nil
    }

    /// Дождаться завершения контейнера и записать код возврата в
    /// `lastContainerWaitCode` (`nil` — ошибка, её текст возвращается).
    @discardableResult
    func waitForContainerExit(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы ждать завершения приложения" }
        guard let id = row.dockerID else { return "Приложение «\(row.displayName)» ещё не создано" }
        do {
            let code = try await dockerClient.waitContainer(id: id)
            lastContainerWaitCode = code
            refreshDocker(reason: "остановка контейнера \(row.displayName)")
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Поставить контейнер на паузу.
    @discardableResult
    func pauseContainer(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы управлять паузой приложения" }
        guard let id = row.dockerID else { return "Приложение «\(row.displayName)» ещё не создано" }
        do {
            try await dockerClient.pauseContainer(id: id)
            log.debug("контейнеры", "приложение \(row.displayName) поставлен на паузу")
            refreshDocker(reason: "пауза контейнера \(row.displayName)")
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Снять контейнер с паузы.
    @discardableResult
    func unpauseContainer(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы управлять паузой приложения" }
        guard let id = row.dockerID else { return "Приложение «\(row.displayName)» ещё не создано" }
        do {
            try await dockerClient.unpauseContainer(id: id)
            log.debug("контейнеры", "приложение \(row.displayName) возобновлён")
            refreshDocker(reason: "возобновление контейнера \(row.displayName)")
            return nil
        } catch {
            return String(describing: error)
        }
    }

    /// Список процессов контейнера (`GET /containers/<id>/top`).
    @discardableResult
    func loadContainerProcesses(_ row: ContainerRow) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы посмотреть процессы приложения" }
        guard let id = row.dockerID else { return "Приложение «\(row.displayName)» ещё не создано" }
        do {
            containerProcesses = try await dockerClient.containerTop(id: id)
            containerProcessesError = nil
            return nil
        } catch {
            let message = String(describing: error)
            containerProcessesError = message
            return message
        }
    }

    /// Создать образ из файловой системы контейнера (`docker commit`).
    /// При успехе `lastCommittedImageID` содержит id нового образа.
    @discardableResult
    func commitContainer(
        _ row: ContainerRow,
        repo: String,
        tag: String = "latest",
        comment: String? = nil,
        author: String? = nil
    ) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы сохранить образ из приложения" }
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRepo.isEmpty else { return "Укажите имя образа (repo)" }
        guard let id = row.dockerID else { return "Приложение «\(row.displayName)» ещё не создано" }
        do {
            let digest = try await dockerClient.commitContainer(
                id: id,
                repo: cleanRepo,
                tag: tag,
                comment: comment,
                author: author
            )
            lastCommittedImageID = digest
            imageActionError = nil
            log.info("образы", "создан образ \(cleanRepo):\(tag) из приложения \(row.displayName)")
            refreshDocker(reason: "коммит контейнера \(row.displayName)")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    // MARK: Сборка образов

    /// Собрать образ из каталога с Dockerfile (контекст упаковывается в tar
    /// и уходит в `POST /build` гостевого агента). `imageBuildLog` обновляется
    /// построчно; `imageBuildResultID` — id собранного образа.
    @discardableResult
    func buildImage(
        directory: URL,
        tags: [String],
        dockerfile: String = "Dockerfile",
        buildArgs: [String: String] = [:]
    ) async -> String? {
        await performBuild(tags: tags) { client, progress in
            try await client.buildImage(
                directory: directory,
                tags: tags,
                dockerfile: dockerfile,
                buildArgs: buildArgs,
                progress: progress
            )
        }
    }

    /// Собрать образ из файлов контекста (`[путь: содержимое]`).
    @discardableResult
    func buildImage(
        files: [String: Data],
        tags: [String],
        dockerfile: String = "Dockerfile",
        buildArgs: [String: String] = [:]
    ) async -> String? {
        await performBuild(tags: tags) { client, progress in
            try await client.buildImage(
                files: files,
                tags: tags,
                dockerfile: dockerfile,
                buildArgs: buildArgs,
                progress: progress
            )
        }
    }

    /// Собрать образ из готового tar-контекста.
    @discardableResult
    func buildImage(
        contextTar: URL,
        tags: [String],
        dockerfile: String = "Dockerfile",
        buildArgs: [String: String] = [:]
    ) async -> String? {
        await performBuild(tags: tags) { client, progress in
            try await client.buildImage(
                contextTar: contextTar,
                tags: tags,
                dockerfile: dockerfile,
                buildArgs: buildArgs,
                progress: progress
            )
        }
    }

    private func performBuild(
        tags: [String],
        operation: (DockerClient, @escaping @Sendable (String) -> Void) async throws -> DockerBuildResult
    ) async -> String? {
        guard status.isReady, handle.current != nil else {
            let message = "Включите ядро, чтобы собрать образ"
            imageBuildError = message
            return message
        }
        guard !imageBuildActive else { return "Сборка образа уже идёт" }
        guard !tags.isEmpty else {
            imageBuildError = "Укажите тег образа"
            return imageBuildError
        }
        imageBuildActive = true
        imageBuildLog = ""
        imageBuildError = nil
        imageBuildResultID = nil
        defer { imageBuildActive = false }
        let client = dockerClient
        do {
            let result = try await operation(client) { [weak self] line in
                Task { @MainActor [weak self] in
                    self?.imageBuildLog += line + "\n"
                    if let self, self.imageBuildLog.count > 300_000 {
                        self.imageBuildLog = String(self.imageBuildLog.suffix(300_000))
                    }
                }
            }
            imageBuildLog = result.log
            imageBuildResultID = result.imageID
            log.info("образы", "образ \(tags.first ?? "") собран: \(result.imageID.prefix(19))")
            refreshDocker(reason: "сборка образа")
            return nil
        } catch {
            let message = (error as? DockerBuildError)?.description ?? String(describing: error)
            imageBuildError = message
            imageBuildLog += "\nОШИБКА: " + message + "\n"
            log.warn("образы", "сборка не удалась: \(message)")
            return message
        }
    }

    // MARK: Образы: инспекция, теги, очистка, сохранение и загрузка

    @discardableResult
    func inspectImage(_ nameOrID: String) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы открыть сведения об образе" }
        do {
            let details = try await dockerClient.inspectImage(name: nameOrID)
            imageInspectDetails[nameOrID] = details
            imageInspectError = nil
            return nil
        } catch {
            let message = String(describing: error)
            imageInspectError = message
            return message
        }
    }

    @discardableResult
    func tagImage(name: String, repo: String, tag: String = "latest") async -> String? {
        guard canOperate else { return "Включите ядро, чтобы изменить тег образа" }
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRepo.isEmpty else { return "Укажите repo" }
        do {
            try await dockerClient.tagImage(name: name, repo: cleanRepo, tag: tag)
            imageActionError = nil
            log.info("образы", "образу \(name) поставлен тег \(cleanRepo):\(tag)")
            refreshDocker(reason: "тег образа")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    @discardableResult
    func pruneImages() async -> String? {
        guard canOperate else { return "Включите ядро, чтобы очистить образы" }
        do {
            let result = try await dockerClient.pruneImages()
            lastPrunedBytes = result.spaceReclaimed
            lastPrunedImages = result.deleted
            imageActionError = nil
            log.info("образы", "очистка: удалено \(result.deleted.count), освобождено \(result.spaceReclaimed) Б")
            refreshDocker(reason: "очистка образов")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    /// Сохранить образы в OCI image layout tar (файл пишется потоково,
    /// прогресс — в `imageSaveProgress`).
    @discardableResult
    func saveImages(names: [String], to url: URL) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы сохранить образы" }
        guard !names.isEmpty else { return "Не выбраны образы" }
        imageSaveProgress = 0
        do {
            try await dockerClient.saveImages(names: names, to: url) { [weak self] bytes in
                Task { @MainActor in self?.imageSaveProgress = bytes }
            }
            imageActionError = nil
            log.info("образы", "сохранено образов: \(names.count) → \(url.lastPathComponent)")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    /// Загрузить образы из OCI-архива (`POST /images/load`).
    @discardableResult
    func loadImage(fileAt url: URL) async -> String? {
        guard canOperate else { return "Включите ядро, чтобы загрузить образы" }
        do {
            try await dockerClient.loadImage(fileAt: url)
            imageActionError = nil
            log.info("образы", "образы загружены из \(url.lastPathComponent)")
            refreshDocker(reason: "загрузка образов")
            return nil
        } catch {
            let message = String(describing: error)
            imageActionError = message
            return message
        }
    }

    // MARK: Система (info/df)

    func refreshSystemInfo() {
        Task { await loadSystemInfo() }
    }

    func loadSystemInfo() async {
        guard status.isReady, handle.current != nil else {
            systemInfo = localSystemInfo()
            systemInfoError = nil
            systemInfoLoading = false
            return
        }
        systemInfoLoading = true
        defer { systemInfoLoading = false }
        do {
            systemInfo = try await dockerClient.systemInfo()
            systemInfoError = nil
        } catch {
            systemInfo = localSystemInfo()
            systemInfoError = nil
        }
    }

    /// Сводка для экрана «Система» без запущенного ядра: ресурсы из плана,
    /// приложения и образы — из локального хранилища устройства.
    private func localSystemInfo() -> DockerSystemInfo {
        let memoryMB = plannedMemoryMB > 0 ? plannedMemoryMB : SteadConfig.VM.memoryMB
        let cpus = plannedCPUs > 0 ? plannedCPUs : SteadConfig.VM.cpus
        let running = localContainers.filter { $0.state == .running }.count
        let total = localContainers.count
        return DockerSystemInfo(
            id: "stead-local",
            name: "stead",
            ncpu: cpus,
            memTotal: Int64(memoryMB) * 1024 * 1024,
            containers: total,
            containersRunning: running,
            containersPaused: 0,
            containersStopped: max(0, total - running),
            images: localImages.count
        )
    }

    func refreshDiskUsage() {
        Task { await loadDiskUsage() }
    }

    func loadDiskUsage() async {
        guard status.isReady, handle.current != nil else {
            diskUsage = nil
            diskUsageError = nil
            diskUsageLoading = false
            refreshDiskSpace()
            return
        }
        diskUsageLoading = true
        defer { diskUsageLoading = false }
        do {
            diskUsage = try await dockerClient.diskUsage()
            diskUsageError = nil
        } catch {
            // Опрос экрана регулярно перезапускается/отменяется при уходе с
            // экрана — отмена URLSession это не ошибка, не показываем
            // «NSURLErrorDomain -999 отменено» под кнопкой диска.
            if Self.isCancellationError(error) { return }
            diskUsageError = String(describing: error)
        }
        // Занятое/свободное место на data.img и images.img, пока ВМ запущена:
        // напрямую ext4 занят гостем, статистику отдаёт гостевой агент.
        do {
            let space = try await dockerClient.diskSpace()
            applyGuestDiskSpace(space)
            diskSpaceError = nil
        } catch {
            if Self.isCancellationError(error) { return }
            if dataDiskSpace == nil {
                diskSpaceError = "Не удалось прочитать статистику диска"
            }
        }
    }
}

// MARK: - Рецепт, диагностика, каталог и расширение диска

@MainActor
extension EngineController {
    // MARK: Рецепт

    /// Экспортировать контейнер в текст рецепта (`compact` — для QR/буфера,
    /// `standard` — читаемый JSON). Секреты окружения вырезаются по умолчанию.
    func exportRecipe(
        for row: ContainerRow,
        format: RecipeFormat = .compact,
        includeSecrets: Bool = false
    ) -> String? {
        let container: LocalContainer?
        if let localID = row.localID {
            container = localContainers.first { $0.id == localID }
        } else {
            container = localContainers.first { $0.dockerID == row.dockerID && row.dockerID != nil }
        }
        guard let container else {
            recipeError = "Приложение «\(row.displayName)» не найдено в хранилище"
            return nil
        }
        do {
            let text = try ContainerRecipe(container: container, includeSecrets: includeSecrets).encode(to: format)
            recipeError = nil
            return text
        } catch {
            recipeError = String(describing: error)
            return nil
        }
    }

    /// Экспортировать группу со всеми её контейнерами.
    func exportRecipe(
        for group: LocalGroup,
        format: RecipeFormat = .compact,
        includeSecrets: Bool = false
    ) -> String? {
        let members = localContainers.filter { $0.groupID == group.name }
        guard !members.isEmpty else {
            recipeError = "В группе «\(group.name)» нет приложений"
            return nil
        }
        do {
            let text = try ContainerRecipe(group: group, containers: members, includeSecrets: includeSecrets).encode(to: format)
            recipeError = nil
            return text
        } catch {
            recipeError = String(describing: error)
            return nil
        }
    }

    /// Импортировать рецепт из текста (стандартный JSON или `stead1:…`).
    /// Контейнеры сохраняются локально в состоянии `pending`, группа
    /// создаётся при необходимости; при работающем Docker идёт синхронизация.
    @discardableResult
    func importRecipe(_ text: String) async -> String? {
        let recipe: ContainerRecipe
        do {
            recipe = try ContainerRecipe.parse(from: text)
        } catch {
            let message = String(describing: error)
            recipeError = message
            return message
        }
        var list = (try? localStore.containers()) ?? localContainers
        var groups = (try? localStore.groups()) ?? containerGroups
        let imported = recipe.makeLocalContainers()
        if let group = imported.group, !groups.contains(where: { $0.name == group.name }) {
            if status.isReady, handle.current != nil {
                if let error = await createGroup(name: group.name) {
                    recipeError = error
                    return error
                }
                groups = containerGroups
            } else {
                groups.append(group)
                groups.sort { $0.name < $1.name }
                do {
                    try localStore.saveGroups(groups)
                } catch {
                    let message = String(describing: error)
                    recipeError = message
                    return message
                }
                containerGroups = groups
                groupsKnown = true
            }
        }
        var added: [LocalContainer] = []
        for container in imported.containers {
            // Имя не уникально: LocalContainer.id новый, а Docker-имя
            // подберётся при синхронизации (с хвостом из id при совпадении).
            added.append(container)
            list.append(container)
        }
        do {
            try localStore.saveContainers(list)
        } catch {
            let message = String(describing: error)
            recipeError = message
            return message
        }
        loadLocalState()
        recipeError = nil
        log.info("рецепт", "импортировано контейнеров: \(added.count)\(recipe.group.map { ", группа \($0)" } ?? "")")
        if canOperate {
            syncWithDocker(reason: "импорт рецепта")
        }
        return nil
    }

    // MARK: Диагностика

    /// Собрать zip с диагностикой (журнал движка, сессии, qemu/console,
    /// состояние, версия, модель устройства, реестры без токенов) и вернуть
    /// путь к готовому файлу. Готовый URL также лежит в `diagnosticsBundleURL`.
    @discardableResult
    func makeDiagnosticsBundle() -> URL? {
        guard !diagnosticsBuilding else { return diagnosticsBundleURL }
        diagnosticsBuilding = true
        diagnosticsError = nil
        defer { diagnosticsBuilding = false }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let infoMap: [String: String] = [
            "app": SteadConfig.App.displayName,
            "bundleID": SteadConfig.App.bundleID,
            "version": version,
            "build": build,
            "deviceModel": DiagnosticsInfo.deviceModel(),
            "osVersion": DiagnosticsInfo.osVersion(),
            "enginePhase": status.phase.rawValue,
            "engineDetail": status.detail,
            "plannedMemoryMB": String(plannedMemoryMB),
            "plannedCPUs": String(plannedCPUs),
            "swapMB": String(swapMB),
            "dataDiskBytes": String(GuestAssets.fileSize(paths.dataDisk)),
            "imagesDiskBytes": String(GuestAssets.fileSize(paths.imagesDisk)),
            "masterDiskBytes": String(GuestAssets.fileSize(paths.guestDisk)),
            "goldenPresent": store.filesPresent ? "yes" : "no",
            "registryAccounts": registryAccounts.map(\.displayHost).joined(separator: ", "),
        ]
        let statusText = [
            "phase=\(status.phase.rawValue)",
            "detail=\(status.detail)",
            "source=\(status.source?.rawValue ?? "-")",
            "dockerPort=\(status.dockerPort)",
            "busy=\(busy)",
            "operationBusy=\(operationBusy)",
            "containers=\(localContainers.count)",
            "images=\(localImages.count)",
        ].joined(separator: "\n")
        let bundle = DiagnosticsBundle.collect(
            engineLog: log.currentText(),
            qemuLog: paths.qemuLog,
            consoleLog: paths.consoleLog,
            sessionsDirectory: paths.logsDir,
            statusText: statusText,
            info: infoMap,
            registryAccounts: registryAccounts
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let directory = paths.root.appendingPathComponent("Diagnostics", isDirectory: true)
        let url = directory.appendingPathComponent("stead-diagnostics-\(formatter.string(from: Date())).zip")
        do {
            try bundle.writeZip(to: url)
            diagnosticsBundleURL = url
            log.info("диагностика", "собран архив \(url.lastPathComponent): \(bundle.files.count) файлов, \(bundle.totalBytes) Б")
            return url
        } catch {
            diagnosticsError = String(describing: error)
            log.warn("диагностика", "архив не собран: \(diagnosticsError ?? "")")
            return nil
        }
    }

    func clearDiagnosticsBundle() {
        diagnosticsBundleURL = nil
        diagnosticsError = nil
    }

    // MARK: Каталог Docker Hub

    /// Загрузить динамические категории с Docker Hub (кэш с TTL, офлайн-фолбэк).
    func loadCatalogCategories(refresh: Bool = false) async {
        catalogCategoriesLoading = true
        defer { catalogCategoriesLoading = false }
        let result = await catalogClient.loadCategories(refresh: refresh)
        if !result.categories.isEmpty {
            catalogCategories = result.categories
        }
        catalogOffline = result.offline
        catalogError = result.error
        if let cache = await catalogClient.readCache() {
            catalogUpdatedAt = cache.categoriesUpdatedAt ?? catalogUpdatedAt
        }
    }

    /// Загрузить категорию каталога: свежий кэш, сеть или офлайн-фолбэк.
    func loadCatalog(categoryID: String, refresh: Bool = false) async {
        if categoryID.isEmpty {
            if catalogCategories.isEmpty {
                await loadCatalogCategories(refresh: false)
            }
            if let first = catalogCategories.first {
                await loadCatalog(category: first, refresh: refresh)
            }
            return
        }
        if catalogCategories.isEmpty {
            await loadCatalogCategories(refresh: false)
        }
        guard let category = catalogCategories.first(where: { $0.id == categoryID }) else {
            catalogError = "Неизвестная категория «\(categoryID)»"
            return
        }
        await loadCatalog(category: category, refresh: refresh)
    }

    /// Первая страница категории: сбрасывает накопленные страницы, ошибку
    /// догрузки и ставит `catalogHasMore[category.id]`.
    func loadCatalog(category: CatalogCategory, refresh: Bool = false) async {
        let sequence = (catalogSequences[category.id] ?? 0) + 1
        catalogSequences[category.id] = sequence
        catalogPages[category.id] = 1
        catalogHasMore[category.id] = false
        catalogLoadingMore = false
        catalogMoreError = nil
        catalogLoading = true
        let result = await catalogClient.load(category: category, page: 1, refresh: refresh)
        guard catalogSequences[category.id] == sequence else { return }
        catalogLoading = false
        catalogRepositories[category.id] = result.repositories
        catalogPageBoundaries[category.id] = result.repositories.isEmpty ? [] : [result.repositories.count]
        catalogHasMore[category.id] = result.hasMore
        catalogPages[category.id] = result.page > 0 ? result.page : 1
        catalogOffline = result.offline
        catalogError = result.error
        if let cache = await catalogClient.readCache() {
            catalogUpdatedAt = cache.updatedAt
        }
    }

    /// Догрузка страницы > 1 с повторами при сетевом сбое/429: одиночный
    /// сбой сети не должен сразу показывать «Не удалось загрузить ещё».
    /// Отмена (новый запрос/уход) — не ошибка, повторять нечего.
    private func loadCatalogPageWithRetry(
        category: CatalogCategory,
        page: Int,
        attempts: Int = 3
    ) async -> CatalogLoadResult {
        var result = await catalogClient.load(category: category, page: page, refresh: false)
        var attempt = 1
        while attempt < max(1, attempts),
              let error = result.error,
              !CatalogError.isCancellationText(error),
              !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
            if Task.isCancelled { break }
            result = await catalogClient.load(category: category, page: page, refresh: false)
            attempt += 1
        }
        return result
    }

    private func searchCatalogPageWithRetry(
        query: String,
        page: Int,
        attempts: Int = 3
    ) async -> CatalogSearchResult {
        var result = await catalogClient.search(query: query, page: page, refresh: false)
        var attempt = 1
        while attempt < max(1, attempts),
              let error = result.error,
              !CatalogError.isCancellationText(error),
              !Task.isCancelled {
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 600_000_000)
            if Task.isCancelled { break }
            result = await catalogClient.search(query: query, page: page, refresh: false)
            attempt += 1
        }
        return result
    }

    /// Догрузить следующую страницу категории. Повторный вызов во время
    /// загрузки — no-op; при ошибке уже показанный список не меняется,
    /// текст ошибки остаётся в `catalogMoreError` для кнопки «Повторить».
    func loadMoreCatalog(categoryID: String) async {
        guard !catalogLoadingMore, !catalogLoading else { return }
        guard catalogHasMore[categoryID] == true else { return }
        guard let category = catalogCategories.first(where: { $0.id == categoryID }) else {
            catalogMoreError = "Неизвестная категория «\(categoryID)»"
            return
        }
        let sequence = catalogSequences[categoryID] ?? 0
        let nextPage = (catalogPages[categoryID] ?? 1) + 1
        catalogLoadingMore = true
        catalogMoreError = nil
        let result = await loadCatalogPageWithRetry(category: category, page: nextPage)
        guard catalogSequences[categoryID] == sequence else { return }
        catalogLoadingMore = false
        if let error = result.error {
            if CatalogError.isCancellationText(error) { return }
            log.warn("каталог", "категория «\(categoryID)» стр. \(nextPage) не удалась: \(error)")
            catalogMoreError = error
            return
        }
        let existing = catalogRepositories[categoryID] ?? []
        let merged = CatalogPaging.merge(
            existing: existing,
            incoming: result.repositories
        )
        if merged != existing {
            catalogRepositories[categoryID] = merged
            var bounds = catalogPageBoundaries[categoryID] ?? (existing.isEmpty ? [] : [existing.count])
            if bounds.isEmpty { bounds = [existing.count] }
            if bounds.last != merged.count { bounds.append(merged.count) }
            catalogPageBoundaries[categoryID] = bounds
        }
        catalogPages[categoryID] = result.page > 0 ? result.page : nextPage
        catalogHasMore[categoryID] = result.hasMore
        catalogMoreError = nil
    }

    /// Поднять каталог и категории из кэша без сети. Кэш хранит первые
    /// страницы, поэтому для непустых категорий `catalogHasMore = true` —
    /// следующая страница запросится из сети при прокрутке.
    func loadCachedCatalog() async {
        catalogLoadingMore = false
        catalogMoreError = nil
        if let cache = await catalogClient.readCache() {
            catalogRepositories = cache.repositories
            catalogPageBoundaries = cache.repositories.mapValues {
                $0.isEmpty ? [] : [$0.count]
            }
            catalogSearchPageBoundaries = []
            catalogHasMore = [:]
            catalogPages = [:]
            for (id, repositories) in cache.repositories where !repositories.isEmpty {
                catalogHasMore[id] = true
                catalogPages[id] = 1
            }
            if !cache.categories.isEmpty {
                catalogCategories = cache.categories
            }
            catalogUpdatedAt = cache.updatedAt
            catalogOffline = false
            catalogError = nil
        } else {
            catalogRepositories = [:]
            catalogPageBoundaries = [:]
            catalogSearchPageBoundaries = []
            catalogHasMore = [:]
            catalogPages = [:]
            catalogUpdatedAt = nil
            catalogOffline = true
            catalogError = nil
        }
    }

    /// Поиск по всем образам Docker Hub. Устаревший ответ игнорируется, если
    /// за время запроса начат более новый поиск.
    func searchCatalog(query rawQuery: String, refresh: Bool = false) async {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        catalogSearchSequence &+= 1
        let sequence = catalogSearchSequence
        catalogSearchQuery = query
        catalogSearchPage = 1
        catalogSearchHasMore = false
        catalogSearchMoreError = nil
        catalogSearchLoadingMore = false
        guard !query.isEmpty else {
            catalogSearchResults = []
            catalogSearchPageBoundaries = []
            catalogSearchLoading = false
            catalogSearchError = nil
            return
        }
        catalogSearchLoading = true
        catalogSearchError = nil
        let result = await catalogClient.search(query: query, page: 1, refresh: refresh)
        guard sequence == catalogSearchSequence else { return }
        if let error = result.error {
            catalogSearchLoading = false
            if CatalogError.isCancellationText(error) { return }
            log.warn("каталог", "поиск «\(query)» не удался: \(error)")
        } else {
            log.info("каталог", "поиск «\(query)»: \(result.repositories.count) результатов, стр. \(result.page), есть ещё: \(result.hasMore)")
        }
        catalogSearchResults = result.repositories
        catalogSearchPageBoundaries = result.repositories.isEmpty ? [] : [result.repositories.count]
        catalogSearchError = result.error
        catalogSearchHasMore = result.hasMore
        catalogSearchPage = result.page > 0 ? result.page : 1
        catalogSearchLoading = false
    }

    /// Догрузить следующую страницу поиска. При смене запроса/очистке/refresh
    /// старый ответ отбрасывается по `catalogSearchSequence`; при ошибке
    /// показанные результаты остаются, ошибка — в `catalogSearchMoreError`.
    func loadMoreCatalogSearch() async {
        guard !catalogSearchLoadingMore, !catalogSearchLoading else { return }
        guard catalogSearchHasMore else { return }
        let query = catalogSearchQuery
        guard !query.isEmpty else { return }
        let sequence = catalogSearchSequence
        let nextPage = catalogSearchPage + 1
        catalogSearchLoadingMore = true
        catalogSearchMoreError = nil
        let result = await searchCatalogPageWithRetry(query: query, page: nextPage)
        guard sequence == catalogSearchSequence, query == catalogSearchQuery else { return }
        catalogSearchLoadingMore = false
        if let error = result.error {
            if CatalogError.isCancellationText(error) { return }
            log.warn("каталог", "поиск «\(query)» стр. \(nextPage) не удался: \(error)")
            catalogSearchMoreError = error
            return
        }
        let existing = catalogSearchResults
        let merged = CatalogPaging.merge(
            existing: existing,
            incoming: result.repositories
        )
        if merged != existing {
            catalogSearchResults = merged
            var bounds = catalogSearchPageBoundaries
            if bounds.isEmpty { bounds = [existing.count] }
            if bounds.last != merged.count { bounds.append(merged.count) }
            catalogSearchPageBoundaries = bounds
        }
        catalogSearchPage = result.page > 0 ? result.page : nextPage
        catalogSearchHasMore = result.hasMore
        catalogSearchMoreError = nil
    }

    /// Полное описание образа с Docker Hub (английский README целиком).
    /// Результат кладётся в `catalogImageInfo[reference]`, ошибка — в
    /// `catalogImageInfoErrors[reference]`.
    @discardableResult
    func fetchCatalogImageInfo(reference rawReference: String, refresh: Bool = false) async -> CatalogImageInfo? {
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else { return nil }
        let sequence = (catalogImageInfoSequences[reference] ?? 0) + 1
        catalogImageInfoSequences[reference] = sequence
        catalogImageInfoLoading.insert(reference)
        catalogImageInfoErrors[reference] = nil
        let result = await catalogClient.imageInfo(reference: reference, refresh: refresh)
        guard catalogImageInfoSequences[reference] == sequence else {
            return catalogImageInfo[reference]
        }
        catalogImageInfoLoading.remove(reference)
        if let info = result.info {
            if info.tags.isEmpty,
               let existing = catalogImageInfo[reference],
               !existing.tags.isEmpty {
                // Описание обновилось, а теги не пришли — сохраняем прежние
                // теги, но не теряем свежее описание репозитория.
                var merged = info
                merged.tags = existing.tags
                merged.tagCount = existing.tagCount
                catalogImageInfo[reference] = merged
            } else {
                // Описание публикуем даже с ошибкой тегов: карточка не должна
                // ждать список тегов и пустеть, если он не загрузился. Пустой
                // список не кэшируется на диск в DockerHubCatalogClient.
                catalogImageInfo[reference] = info
            }
        }
        if let error = result.error {
            catalogImageInfoErrors[reference] = error
        } else {
            catalogImageInfoErrors[reference] = nil
        }
        return catalogImageInfo[reference] ?? result.info
    }

    // MARK: Диск данных, golden и сброс движка

    /// Перечитать размер `data.img` с диска и статистику файловых систем.
    func refreshDataDiskSize() {
        dataDiskSizeBytes = GuestAssets.fileSize(paths.dataDisk)
        refreshDiskSpace()
    }

    /// Прочитать занятое/свободное место в `data.img` и `images.img`.
    /// Пока ВМ запущена, образы смонтированы гостем — статистику отдаёт
    /// гостевой агент (`GET /_stead/diskspace`); без ВМ читаем ext4 напрямую.
    func refreshDiskSpace() {
        if status.isReady, handle.current != nil {
            Task { [weak self] in
                guard let self else { return }
                do {
                    let space = try await self.dockerClient.diskSpace()
                    guard !Task.isCancelled,
                          self.status.isReady,
                          self.handle.current != nil else { return }
                    self.applyGuestDiskSpace(space)
                    self.diskSpaceError = nil
                } catch {
                    if Self.isCancellationError(error) { return }
                    if self.dataDiskSpace == nil {
                        self.diskSpaceError = "Не удалось прочитать статистику диска"
                    }
                }
            }
            return
        }
        guard localVolumeDiskAvailable else { return }
        let dataDisk = paths.dataDisk
        let imagesDisk = paths.imagesDisk
        Task { [weak self] in
            typealias Result = (
                data: DiskSpaceInfo?,
                images: DiskSpaceInfo?,
                error: String?
            )
            let value = await Task.detached(priority: .utility) { () -> Result in
                var error: String?
                let data = try? LocalDiskSpace.read(image: dataDisk)
                if data == nil {
                    error = "Не удалось прочитать статистику диска данных"
                }
                let images = try? LocalDiskSpace.read(image: imagesDisk)
                return (data, images, error)
            }.value
            guard let self else { return }
            self.dataDiskSpace = value.data
            self.imagesDiskSpace = value.images
            self.diskSpaceError = value.error
            if let data = value.data { self.dataDiskSizeBytes = data.capacityBytes }
        }
    }

    private func applyGuestDiskSpace(_ space: DockerDiskSpace) {
        dataDiskSpace = DiskSpaceInfo(
            capacityBytes: space.data.capacityBytes,
            usedBytes: space.data.usedBytes,
            freeBytes: space.data.freeBytes
        )
        imagesDiskSpace = DiskSpaceInfo(
            capacityBytes: space.images.capacityBytes,
            usedBytes: space.images.usedBytes,
            freeBytes: space.images.freeBytes
        )
        dataDiskSizeBytes = space.data.capacityBytes
    }

    /// Остановить QEMU и сбросить состояние приложения для пересоздания
    /// движка/снимка. Возвращает текст ошибки, если QEMU не удалось снять.
    private func stopEngineForReset() -> String? {
        monitorTask?.cancel()
        monitorTask = nil
        foregroundRefreshTask?.cancel()
        foregroundRefreshTask = nil
        invalidateDockerRefresh()
        stopReadinessMonitor()
        if let instance = handle.current {
            if QEMU.isAlive(instance) {
                _ = QEMU.pause(instance)
                let rc = QEMU.stop(instance)
                if rc != 0, QEMU.isAlive(instance) {
                    return "Ядро не остановилось"
                }
            }
            handle.set(nil)
            handle.stopConsole()
        }
        forwardedPorts = []
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        sawRunningContainerSinceVMStart = false
        clearAllStartTracking()
        dockerImages = []
        dockerImagesKnown = false
        dockerContainers = []
        dockerContainersKnown = false
        markRunningContainersStoppedLocally()
        busy = false
        operationBusy = false
        operationStage = ""
        readySeconds = nil
        status = EngineStatus()
        return nil
    }

    private func removeGoldenDirectory() {
        let manager = FileManager.default
        for url in [paths.goldenDir, paths.snapshotsDir.appendingPathComponent("golden.tmp", isDirectory: true)] {
            try? manager.removeItem(at: url)
        }
        try? manager.removeItem(at: paths.stateWork)
    }

    /// Ждать окончания запуска/остановки движка.
    private func waitForEngineIdle(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while (busy || operationBusy || dockerSyncing) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Пересоздать золотой снимок: в живом QEMU — перезагрузкой гостя через
    /// `system_reset` без второго `qemu_init` (иначе движок падает на статике
    /// QEMU); если QEMU в этом процессе ещё не поднимался — обычный холодный
    /// запуск.
    @discardableResult
    func recreateGoldenSnapshot() async -> String? {
        guard !busy, !operationBusy, !engineResetActive else {
            return "Дождитесь завершения текущей операции"
        }
        guard imageDownloadTask == nil, downloadingImageReferences.isEmpty else {
            return "Дождитесь окончания скачивания образа"
        }
        guard let templates else { return "В сборке нет системных файлов" }
        if let instance = handle.current {
            guard QEMU.isAlive(instance) else {
                return "Ядро неожиданно остановилось — перезапустите Stead"
            }
            return await recreateGoldenInCurrentEngine(instance: instance, templates: templates)
        }
        engineResetActive = true
        defer { engineResetActive = false }
        if let error = stopEngineForReset() {
            return error
        }
        log.info("golden", "пересоздаю снимок")
        removeGoldenDirectory()
        launch()
        await waitForEngineIdle(timeout: EngineRunner.coldTimeout + 180)
        if status.phase == .failed {
            return "Золотой снимок не пересоздан: \(status.detail)"
        }
        if !status.isGoldenRecreateComplete {
            return "Docker не запустился после сброса"
        }
        if status.phase == .idle {
            let identity = assets.guestIdentity(templates: templates)
            guard store.isUsable(
                guestIdentity: identity,
                memoryMB: resources.memoryMB,
                cpus: resources.cpus
            ) else {
                return "Золотой снимок не пересоздан: файлы снимка не готовы"
            }
        }
        return nil
    }

    /// Пересоздание golden в уже работающем QEMU: без остановки движка и без
    /// второго `qemu_init`. Гость останавливается, снимок переснимается на
    /// раннем шлагбауме после `system_reset`, ВМ остаётся на паузе.
    private func recreateGoldenInCurrentEngine(
        instance: OpaquePointer,
        templates: GuestTemplates,
        dataDiskTargetBytes: UInt64? = nil,
        failureLabel: String = "Золотой снимок не пересоздан"
    ) async -> String? {
        guard !busy, !operationBusy, !engineResetActive else {
            return "Дождитесь завершения текущей операции"
        }
        engineResetActive = true
        defer { engineResetActive = false }
        monitorTask?.cancel()
        monitorTask = nil
        invalidateDockerRefresh()
        stopReadinessMonitor()
        let guestWasRunning = status.isReady
        busy = true
        readySeconds = nil
        dockerImages = []
        dockerImagesKnown = false
        dockerContainers = []
        dockerContainersKnown = false
        operationError = nil
        operationStage = ""
        pullProgress = nil
        forwardedPorts = []
        forwardedBindAddresses = [:]
        warnedForwardPorts.removeAll()
        lastLoggedImagesSignature = nil
        lastLoggedContainersSignature = nil
        sawRunningContainerSinceVMStart = false
        clearAllStartTracking()
        markRunningContainersStoppedLocally()
        let log = self.log
        let paths = self.paths
        let store = self.store
        let plan = self.resources
        let identity = assets.guestIdentity(templates: templates)
        let clock = self.clock
        clock.reset()
        log.info("golden", "пересоздаю снимок")
        nonisolated(unsafe) let engine = instance
        let result = await Task.detached(priority: .userInitiated) { [weak self] in
            let report: @Sendable (EngineStatus) async -> Void = { status in
                await MainActor.run { self?.status = status }
            }
            return await EngineRunner.recreateGolden(
                instance: engine,
                paths: paths,
                store: store,
                identity: identity,
                log: log,
                plan: plan,
                guestWasRunning: guestWasRunning,
                dataDiskTargetBytes: dataDiskTargetBytes,
                clock: clock,
                report: report
            )
        }.value
        busy = false
        endBackgroundTaskIfNeeded()
        status = result.status
        readySeconds = result.readySeconds
        refreshLog()
        loadLocalState()
        if status.phase == .failed {
            return "\(failureLabel): \(status.detail)"
        }
        if status.phase != .idle {
            return "\(failureLabel): Docker не запустился"
        }
        return nil
    }

    /// Сбросить движок и пересоздать золотой снимок (кнопка «Сбросить движок»).
    @discardableResult
    func resetEngine() async -> String? {
        await recreateGoldenSnapshot()
    }

    /// Расширить `data.img` до `gigabytes` гигабайт, пересоздать golden и
    /// сбросить движок; после старта гость расширяет файловую систему
    /// (`resize2fs /dev/vdb`), `dataDiskSizeBytes` получает новый размер.
    @discardableResult
    func extendDataDisk(toGB gigabytes: Int) async -> String? {
        guard !busy, !operationBusy, !dataDiskResizeActive else {
            return "Дождитесь завершения текущей операции"
        }
        guard imageDownloadTask == nil, downloadingImageReferences.isEmpty else {
            return "Дождитесь окончания скачивания образа"
        }
        guard gigabytes > 0, gigabytes <= 4096 else {
            return "Недопустимый размер диска: \(gigabytes) ГБ"
        }
        guard let templates else { return "В сборке нет системных файлов" }
        let target = UInt64(gigabytes) * 1024 * 1024 * 1024
        let current = GuestAssets.fileSize(paths.dataDisk)
        guard UInt64(max(0, current)) < target else {
            return "Диск данных уже не меньше \(gigabytes) ГБ"
        }
        let oldMB = current / (1024 * 1024)
        if let instance = handle.current {
            guard QEMU.isAlive(instance) else {
                return "Ядро неожиданно остановилось — перезапустите Stead"
            }
            dataDiskResizeActive = true
            dataDiskResizeError = nil
            defer { dataDiskResizeActive = false }
            log.info("диск", "расширяю data.img: \(oldMB) → \(target / (1024 * 1024)) МБ")
            if let error = await recreateGoldenInCurrentEngine(
                instance: instance,
                templates: templates,
                dataDiskTargetBytes: target,
                failureLabel: "Не удалось расширить data.img"
            ) {
                dataDiskResizeError = error
                return error
            }
            let newBytes = GuestAssets.fileSize(paths.dataDisk)
            dataDiskSizeBytes = Int64(newBytes)
            log.info(
                "диск",
                "data.img расширен: \(oldMB) → \(newBytes / (1024 * 1024)) МБ"
            )
            return nil
        }
        dataDiskResizeActive = true
        dataDiskResizeError = nil
        defer { dataDiskResizeActive = false }
        if let error = stopEngineForReset() {
            dataDiskResizeError = error
            return error
        }
        do {
            let newBytes = try StateDisk.resize(paths.dataDisk, toBytes: target)
            dataDiskSizeBytes = Int64(newBytes)
            log.info("диск", "data.img расширен: \(oldMB) → \(newBytes / (1024 * 1024)) МБ")
        } catch {
            let message = String(describing: error)
            dataDiskResizeError = message
            log.error("диск", "расширение data.img не удалось: \(message)")
            return message
        }
        removeGoldenDirectory()
        log.info("golden", "пересоздаю снимок под новый размер data.img")
        launch()
        await waitForEngineIdle(timeout: EngineRunner.coldTimeout + 180)
        if status.phase == .failed {
            let message = "Диск расширен, но ядро не запустилось: \(status.detail)"
            dataDiskResizeError = message
            return message
        }
        return nil
    }
}
