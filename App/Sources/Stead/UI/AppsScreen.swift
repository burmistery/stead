import SwiftUI
import UIKit
import SteadCore

// Вкладка «Приложения» (макет `s-apps`): сетка блоков по правилу макета
// (auto-fill, плитка от 113pt, отступы 10/26 — колонок столько, сколько влезает
// по ширине экрана), секции «Работают» и «Остановлены», поиск, «+» и капсула ядра.
// Блок — квадрат как в макете: крупная иконка 60% слева сверху, точка состояния
// справа сверху, нижняя полоса 40% — питание слева и «открыть в браузере» справа,
// подпись под блоком. Долгое нажатие открывает меню действий (нативное
// контекстное меню), «Выбрать несколько» включает режим выбора.

private struct GridWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

enum AppRoute: Hashable {
    case detail(String)
    case edit(String)
    case create(image: String, name: String)
    case engineSettings
    case engineLog
    case about
    case imageDetail(String)
    case registries
    case registry(String?)
    case terminal(String)
    case group(String)
    case cloneGroup(String)
    case cloneItem(String)
    case volumes
    case volumeFiles(volume: String, path: String)
    case volumeEdit(volume: String, path: String)
}

/// История открытий приложений (последний раз, когда пользователь открыл
/// карточку/браузер/терминал или запустил приложение). Хранится локально в
/// UserDefaults: это UI-состояние сортировки, бэкенд-модель менять не нужно.
enum AppOpenHistory {
    private static let key = "stead.apps.lastOpenedAt.v1"

    static func load() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
    }

    static func mark(_ id: String) {
        guard !id.isEmpty else { return }
        var dates = load()
        dates[id] = Date().timeIntervalSince1970
        UserDefaults.standard.set(dates, forKey: key)
    }
}

/// Варианты сортировки списка приложений (кнопка сортировки в шапке «Приложений»).
enum AppsSort: String, CaseIterable {
    case name
    case lastOpened
    case added

    var title: String {
        switch self {
        case .name: return loc("По имени")
        case .lastOpened: return loc("По дате открытия")
        case .added: return loc("По дате добавления")
        }
    }
}

/// Одна строка приложения: контейнер приложения (локальная запись) и живое
/// состояние из Docker.
struct AppItem: Identifiable, Equatable {
    let row: ContainerRow
    let local: LocalContainer?
    /// Движок сейчас действительно работает; без него контейнер не может быть
    /// запущен, даже если в старой записи остался state=running/pending.
    let engineReady: Bool
    /// Живой список Docker прочитан — только он подтверждает, что контейнер
    /// действительно работает; локальной записи без контейнера в Docker мало.
    let dockerKnown: Bool
    /// Фактическое состояние контейнера в живом списке Docker (`nil` — списка
    /// нет или контейнер в нём не найден).
    let dockerState: String?

    var id: String { row.id }
    var image: String { row.image.isEmpty ? (local?.imageReference ?? "") : row.image }
    var labels: [String: String] { local?.labels ?? [:] }

    var displayName: String {
        AppCatalog.displayName(name: row.displayName, image: image, labels: labels)
    }

    var glyph: Glyph { AppCatalog.glyph(for: image) }
    var tint: GlyphTint { AppCatalog.tint(for: image) }

    /// Код выхода, который Docker пишет в статусе («Exited (1) 5 seconds ago»),
    /// или `nil`, если контейнер не завершался.
    var exitCode: Int? {
        let details = row.details
        guard let start = details.range(of: "Exited (") else { return nil }
        let rest = details[start.upperBound...]
        guard let close = rest.firstIndex(of: ")") else { return nil }
        let codeText = rest[..<close].trimmingCharacters(in: .whitespaces)
        return Int(codeText)
    }

    /// Контейнер завершился сам с ненулевым кодом (Docker пишет статус вида
    /// «Exited (1) 5 seconds ago»).
    var exitedWithError: Bool {
        guard let code = exitCode, code != 0 else { return false }
        // 143/137 — обычный код выхода при ручной остановке через `docker stop`
        // (SIGTERM/SIGKILL после таймаута): такой остановленный контейнер не
        // должен выглядеть упавшим, пока пользователь не запустит его снова.
        if code == 143 || code == 137 { return false }
        return true
    }

    /// Красный индикатор ошибки: показываем, пока ошибка не замечена
    /// пользователем (он не запустил приложение заново и не открыл его
    /// настройки). Учитывает и ошибку запуска без кода выхода (например,
    /// образ не найден). Запись из `ExitNoticeStore` переживает выключение
    /// ядра и исчезновение строки `Exited (N)` из кэша Docker.
    @MainActor
    var hasUnseenError: Bool {
        if RecentErrorStopStore.shared.suppressRecentError(id) { return false }
        if let notice = ExitNoticeStore.shared.notice(for: id) {
            return !notice.acknowledged
        }
        return hasError || exitedWithError
    }

    /// Код выхода для баннера «Приложение вылетело» в деталях: из текущего
    /// статуса Docker или из сохранённого уведомления, если кэш потерял строку.
    @MainActor
    var exitErrorCodeForBanner: Int? {
        if let notice = ExitNoticeStore.shared.notice(for: id), let code = notice.code {
            return code
        }
        return exitedWithError ? exitCode : nil
    }

    var hostPorts: [Int] {
        if let local {
            let ports = local.ports.compactMap { $0.hostPort }
            if !ports.isEmpty { return ports }
        }
        // Контейнер известен только по Docker: порты есть в строке деталей
        // («порты 8080→80/tcp, ...»).
        guard let range = row.details.range(of: "порты ") else { return [] }
        let tail = row.details[range.upperBound...]
        let chunk = tail.split(separator: "·").first.map(String.init) ?? String(tail)
        var result: [Int] = []
        for piece in chunk.split(separator: ",") {
            let left = piece.split(separator: "→").first?.trimmingCharacters(in: .whitespaces) ?? ""
            if let port = Int(left), !result.contains(port) { result.append(port) }
        }
        return result
    }

    var webPort: Int? {
        WebPorts.webHostPort(ports: hostPorts, image: image)
    }

    /// Приложение работает, только когда движок готов и Docker реально
    /// подтверждает запущенный контейнер; готовность движка сама по себе,
    /// локальная запись `running` или ожидание создания — не работа.
    var isRunning: Bool {
        guard engineReady else { return false }
        if dockerKnown {
            guard let dockerState else { return false }
            return dockerState == "running" || dockerState == "restarting"
        }
        return row.isRunning
    }
    /// Запись ждёт создания в Docker: это не активное приложение, в секцию
    /// «Работают» такие не попадают.
    var isBusyPending: Bool { row.isPending && engineReady && row.stateLabel != "ошибка" }

    var shortNote: String { AppCatalog.shortNote(for: image) }

    var statusText: String {
        if isRunning { return loc("Работает") }
        if isBusyPending { return loc("Создаётся…") }
        if let error = row.error, !error.isEmpty { return loc("Не запустилось") }
        return loc("Остановлено")
    }

    var hasError: Bool {
        if let local, let error = local.error, !error.isEmpty { return true }
        let state = row.stateLabel.lowercased()
        if let error = row.error, !error.isEmpty { return true }
        return state == "exited" && local?.state == .failed
    }

    /// Адрес для открытия в браузере. Если приложение доступно только с
    /// этого iPhone, используем 127.0.0.1; если всем в локальной сети —
    /// локальный IP телефона.
    var webScheme: AppWebScheme {
        AppCatalog.webScheme(labels: local?.labels ?? [:])
    }

    func browserURL(lanAddress: String?, localOnly: Bool, scheme: String? = nil) -> URL? {
        guard let port = webPort else { return nil }
        let proto = scheme ?? webScheme.rawValue
        if lanAddress != nil && !localOnly {
            return AppEndpoint.browserURL(port: port, lanAccess: true, scheme: proto)
        }
        return AppEndpoint.browserURL(port: port, lanAccess: false, scheme: proto)
    }
}

/// Подпись готовности приложения для строки/деталей (состояние — из движка).
func appReadinessText(_ readiness: ContainerReadiness) -> String {
    switch readiness.state {
    case .stopped: return loc("Остановлено")
    case .starting: return loc("запускается…")
    case .ready: return loc("адрес отвечает")
    case .unhealthy: return loc("не отвечает")
    case .unknown: return loc("запущен")
    }
}

func appReadinessColor(_ readiness: ContainerReadiness) -> Color {
    switch readiness.state {
    case .starting: return SteadColors.orange
    case .ready, .unknown: return SteadColors.green
    case .unhealthy: return SteadColors.red
    case .stopped: return SteadColors.label2
    }
}

func appReadinessDot(_ readiness: ContainerReadiness) -> StatusDot.State {
    switch readiness.state {
    case .starting: return .busy
    case .ready, .unknown: return .ok
    case .unhealthy: return .error
    case .stopped: return .off
    }
}

/// Фаза запуска приложения для индикатора:
/// оранжевое мигание — контейнер ещё запускается,
/// зелёное мигание — контейнер работает, но приложение ещё не готово
/// принимать соединения; сплошной зелёный — полностью запущено и можно
/// открыть в браузере (или в терминале, если проброса в сеть нет);
/// красный — проверка не прошла/ошибка, серый — остановлено.
enum AppLaunchPhase: Equatable {
    case off
    case downloading
    case starting
    case waiting
    case ready
    case failed
}

/// Ручные остановки из UI: чтобы приложение, остановленное самим
/// пользователем (Docker может выставить код выхода 143/137), не мигало
/// красным как «само остановилось с ошибкой».
@MainActor
final class RecentErrorStopStore {
    static let shared = RecentErrorStopStore()
    private var manualStopAt: [String: Date] = [:]
    private let suppressWindow: TimeInterval = 180

    func markManualStop(_ ids: [String]) {
        let now = Date()
        for id in ids { manualStopAt[id] = now }
    }

    func markManualStart(_ ids: [String]) {
        for id in ids { manualStopAt.removeValue(forKey: id) }
        // Запуск приложения — пользователь заметил ошибку; новый выход с
        // ненулевым кодом снова поднимет красный индикатор.
        ExitNoticeStore.shared.resolve(ids)
    }

    func suppressRecentError(_ id: String, now: Date = Date()) -> Bool {
        guard let at = manualStopAt[id] else { return false }
        if now.timeIntervalSince(at) > suppressWindow {
            manualStopAt.removeValue(forKey: id)
            return false
        }
        return true
    }
}

@MainActor
func appLaunchPhase(
    for item: AppItem,
    readiness: ContainerReadiness,
    controller: EngineController,
    downloading: Bool = false
) -> AppLaunchPhase {
    if downloading && !item.isRunning { return .downloading }
    if controller.isStartingContainer(item.row) { return .starting }
    // Ядро после самостоятельного выхода последнего контейнера может уже
    // выключиться, а кэш Docker потерять код выхода — ошибка (выхода или
    // запуска) остаётся красной по сохранённой записи, пока пользователь её
    // не заметит (запустит приложение или откроет его настройки).
    if item.hasUnseenError { return .failed }
    guard item.isRunning else { return .off }
    // Без проброса порта приложение считается запущенным, как только
    // контейнер работает и доступен терминал.
    if item.webPort == nil {
        return item.row.dockerID == nil ? .waiting : .ready
    }
    switch readiness.state {
    case .ready: return .ready
    // Контейнер работает, но страница ещё не отвечает (или ответила
    // ошибкой): индикатор мигает зелёным, пока адрес не откроется
    // стабильно. Красный остаётся только для реальной ошибки запуска.
    case .starting, .unhealthy, .unknown: return .waiting
    case .stopped: return .off
    }
}

func appLaunchDotState(_ phase: AppLaunchPhase) -> StatusDot.State {
    switch phase {
    case .downloading, .starting: return .busy
    case .waiting: return .ok
    case .ready: return .ok
    case .failed: return .error
    case .off: return .off
    }
}

func appLaunchPulse(_ phase: AppLaunchPhase) -> Bool {
    phase == .downloading || phase == .starting || phase == .waiting
}

@MainActor
func appLaunchText(_ phase: AppLaunchPhase, readiness: ContainerReadiness) -> String {
    switch phase {
    case .downloading: return loc("Скачивается…")
    case .starting: return loc("Запускается…")
    case .waiting: return loc("Проверяю доступность…")
    case .ready: return appReadinessText(readiness)
    case .failed:
        if readiness.state == .unhealthy { return appReadinessText(readiness) }
        return loc("Не отвечает")
    case .off: return loc("Остановлено")
    }
}

/// Свернуть одиночные/опустевшие папки. Группы — локальная сущность
/// (управляем ими без ядра и Docker), поэтому не ждём окончания операций
/// движка: `collapseLoneGroups()` должен убирать группу с 0/1 приложением
/// сразу, а сеть в ядре удаляется фоном.
@MainActor
func collapseLoneGroupsWhenIdle(_ controller: EngineController) async {
    await controller.collapseLoneGroups()
    // Если движок как раз применял сетевые изменения и не успел убрать
    // одиночную группу, повторяем локальную нормализацию без ожидания.
    for _ in 0..<2 {
        let hasLone = controller.containerGroups.contains { group in
            controller.containers(inGroup: group.name).count <= 1
        }
        guard hasLone else { return }
        await controller.collapseLoneGroups()
    }
}

@MainActor
extension EngineController {
    /// Идёт ли прямо сейчас скачивание образа этого приложения.
    func isImageDownloading(for row: ContainerRow) -> Bool {
        guard operationBusy, pullProgress != nil else { return false }
        let prefix = "скачиваю "
        guard operationStage.hasPrefix(prefix) else { return false }
        let downloading = String(operationStage.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !downloading.isEmpty else { return false }
        let local = row.localID.flatMap { id in localContainers.first { $0.id == id } }
        let target = (local?.imageReference ?? row.image).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        return ImageNameMatch.same(downloading, target)
            || ImageNameMatch.normalize(downloading) == ImageNameMatch.normalize(target)
    }

    /// Идёт первичная настройка: однократная подготовка системы и системного
    /// снимка. Это долго, поэтому показываем предупреждение и запрещаем
    /// запускать приложения, пока система не подготовлена.
    var isPreparingFirstRun: Bool {
        status.isFirstRunSetup
    }

    /// Запуск из UI запрещён, пока образ ещё качается или идёт первый запуск:
    /// иначе контейнер пытается создаться в Docker до появления образа и падает
    /// в логах.
    func uiCanStartContainer(_ row: ContainerRow) -> Bool {
        !isPreparingFirstRun && canStartContainer(row) && !isImageDownloading(for: row)
    }

    /// Строка приложения для UI: работает ли приложение, решает живой Docker,
    /// а не одна лишь готовность движка или локальная запись.
    func appItem(for row: ContainerRow) -> AppItem {
        let local = row.localID.flatMap { id in localContainers.first { $0.id == id } }
        let dockerState = dockerContainersKnown
            ? row.dockerID.flatMap { id in dockerContainers.first(where: { $0.id == id })?.state }
            : nil
        return AppItem(
            row: row,
            local: local,
            engineReady: status.isReady,
            dockerKnown: dockerContainersKnown,
            dockerState: dockerState
        )
    }
}

struct AppsScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var tab: SteadTab
    var resetToken: Int = 0
    @State private var path: [AppRoute] = []
    @State private var query = ""
    @AppStorage("stead.apps.sort") private var appsSortRaw: String = AppsSort.name.rawValue
    @State private var lastOpened: [String: Double] = AppOpenHistory.load()
    @State private var showPlus = false
    @State private var showScanner = false
    @State private var browser: BrowserTarget?
    @State private var toast: String?
    @State private var selection: Set<String>?
    @State private var sharePayload: SharePayload?
    @State private var dropTarget: String?
    @State private var openGroupName: String?
    @State private var removingFromGroup = false
    @State private var groupOverlayHeight: CGFloat = 0
    @State private var hiddenIDs: Set<String> = []
    @State private var hiddenGroupNames: Set<String> = []
    @State private var pendingDeleteApp: AppItem?
    @State private var pendingDeleteGroup: LocalGroup?
    @State private var pendingDeleteSelection = false
    @State private var stoppingIDs: Set<String> = []
    @State private var togglingGroups: Set<String> = []
    @Namespace private var gridNS

    private var appsSort: AppsSort {
        AppsSort(rawValue: appsSortRaw) ?? .name
    }

    private var appsSortBinding: Binding<AppsSort> {
        Binding(
            get: { appsSort },
            set: { appsSortRaw = $0.rawValue }
        )
    }

    private func compareAppNames(_ lhs: AppItem, _ rhs: AppItem) -> Bool {
        let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
        if order != .orderedSame { return order == .orderedAscending }
        return lhs.id < rhs.id
    }

    private func compareApps(_ lhs: AppItem, _ rhs: AppItem) -> Bool {
        switch appsSort {
        case .name:
            return compareAppNames(lhs, rhs)
        case .lastOpened:
            let lhsDate = lastOpened[lhs.id] ?? lhs.local?.createdAt.timeIntervalSince1970 ?? 0
            let rhsDate = lastOpened[rhs.id] ?? rhs.local?.createdAt.timeIntervalSince1970 ?? 0
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return compareAppNames(lhs, rhs)
        case .added:
            let lhsDate = lhs.local?.createdAt ?? .distantPast
            let rhsDate = rhs.local?.createdAt ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return compareAppNames(lhs, rhs)
        }
    }

    private func groupLastOpened(_ group: LocalGroup) -> Double {
        var latest = group.createdAt.timeIntervalSince1970
        for local in controller.localContainers where local.groupID == group.name {
            if let row = controller.containerRows.first(where: { $0.localID == local.id }),
               let date = lastOpened[row.id] {
                latest = max(latest, date)
            }
        }
        return latest
    }

    private func compareGroups(_ lhs: LocalGroup, _ rhs: LocalGroup) -> Bool {
        switch appsSort {
        case .name:
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.name < rhs.name
        case .lastOpened:
            let l = groupLastOpened(lhs)
            let r = groupLastOpened(rhs)
            if l != r { return l > r }
        case .added:
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    private func markOpened(_ id: String) {
        AppOpenHistory.mark(id)
        lastOpened = AppOpenHistory.load()
    }

    private func openDetail(_ item: AppItem) {
        // Свайп по плитке для смены вкладки не должен открывать приложение.
        guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
        markOpened(item.id)
        path.append(.detail(item.id))
    }

    private func groupKey(_ group: LocalGroup) -> String { "group:\(group.name)" }

    private var knownGroupNames: Set<String> {
        Set(controller.containerGroups.map(\.name))
    }

    private var groups: [LocalGroup] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return controller.containerGroups
            .filter { !hiddenGroupNames.contains($0.name) }
            .filter { needle.isEmpty || $0.name.lowercased().contains(needle) }
            .sorted(by: compareGroups)
    }

    /// В основном списке только приложения вне групп: участники группы
    /// показываются внутри её окна (папки). Если группы больше нет в списке
    /// групп, приложение не прячем — иначе оно «исчезает», продолжая работать.
    private var items: [AppItem] {
        controller.containerRows.map { controller.appItem(for: $0) }
        .filter { item in
            guard !hiddenIDs.contains(item.id) else { return false }
            if let group = item.local?.groupID, !group.isEmpty, knownGroupNames.contains(group) {
                return false
            }
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty else { return true }
            return item.displayName.lowercased().contains(needle) || item.image.lowercased().contains(needle)
        }
        .sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return compareApps(lhs, rhs)
        }
    }

    private var isEmpty: Bool {
        controller.containerRows.isEmpty && controller.containerGroups.isEmpty
    }

    private var running: [AppItem] { items.filter { $0.isRunning } }
    private var stopped: [AppItem] { items.filter { !$0.isRunning } }

    private func members(of group: LocalGroup) -> [AppItem] {
        controller.containerRows.compactMap { row in
            guard !hiddenIDs.contains(row.id),
                  let local = row.localID.flatMap({ id in controller.localContainers.first { $0.id == id } }),
                  local.groupID == group.name else { return nil }
            return controller.appItem(for: row)
        }
        .sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return compareApps(lhs, rhs)
        }
    }

    /// Активные — только реально работающие приложения; «Создаётся…» и
    /// запускающиеся остаются в «Остановлены», пока Docker не подтвердит старт.
    private var runningCells: [GridCell] {
        let cells = groups.compactMap { group -> GridCell? in
            let list = members(of: group)
            guard list.contains(where: { $0.isRunning }) else { return nil }
            return .group(group, list)
        }
        return cells + running.map { GridCell.app($0) }
    }

    private var stoppedCells: [GridCell] {
        let activeGroupNames = Set(groups.filter { group in
            members(of: group).contains { $0.isRunning }
        }.map(\.name))
        let cells = groups.compactMap { group -> GridCell? in
            guard !activeGroupNames.contains(group.name) else { return nil }
            return .group(group, members(of: group))
        }
        return cells + stopped.map { GridCell.app($0) }
    }

    private enum GridCell: Identifiable {
        case group(LocalGroup, [AppItem])
        case app(AppItem)

        var id: String {
            switch self {
            case .group(let group, _): return "group-\(group.name)"
            case .app(let item): return "app-\(item.id)"
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    if controller.isPreparingFirstRun {
                        FirstRunBanner()
                            .padding(.top, 12)
                    }
                    if isEmpty {
                        emptyState
                    } else {
                        search
                        if !runningCells.isEmpty {
                            SectionLabel(text: "Работают")
                                .padding(.bottom, 12)
                            grid(runningCells)
                        }
                        if !runningCells.isEmpty && !stoppedCells.isEmpty {
                            Rectangle()
                                .fill(SteadColors.label3.opacity(0.35))
                                .frame(height: 1)
                                .padding(.top, 26)
                                .padding(.bottom, 2)
                        }
                        if !stoppedCells.isEmpty {
                            SectionLabel(text: "Остановлены", second: !runningCells.isEmpty)
                                .padding(.bottom, 12)
                            grid(stoppedCells)
                        }
                        if runningCells.isEmpty && stoppedCells.isEmpty {
                            Text("Ничего не найдено")
                                .font(SteadFont.sub)
                                .foregroundStyle(SteadColors.label2)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 48)
                        }
                    }
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, selection == nil ? 112 : 272)
                .animation(
                    .spring(response: 0.45, dampingFraction: 0.84),
                    value: runningCells.map(\.id)
                )
            }
            .scrollIndicators(.hidden)
            .safeAreaPadding(.top, 8)
            .steadScreenBackground()
            .steadHideTopEdgeEffect()
            .overlay {
                if showPlus {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { showPlus = false } }
                }
            }
            .overlay(alignment: .topTrailing) {
                if showPlus {
                    plusMenu
                }
            }
            .overlay(alignment: .bottom) {
                if let toast { ToastView(text: toast) }
            }
            .overlay(alignment: .bottom) {
                if let selection {
                    multiBar(selection)
                }
            }
            .overlay {
                if openGroupName != nil {
                    groupOverlay
                }
            }
            .navigationDestination(for: AppRoute.self) { route in
                destination(route)
            }
            .sheet(item: $browser) { target in
                SafariSheet(url: target.url)
                    .ignoresSafeArea()
            }
            .sheet(item: $sharePayload) { payload in
                QRShareSheet(title: payload.title, text: payload.text)
                    .environmentObject(controller)
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { text in
                    importScanned(text)
                }
                .environmentObject(controller)
            }
            .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
                controller.stopContainerLogs()
            }) {
                ContainerLogsSheet()
                    .environmentObject(controller)
            }
            .confirmationDialog(
                "Удалить приложение?",
                isPresented: Binding(
                    get: { pendingDeleteApp != nil },
                    set: { if !$0 { pendingDeleteApp = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteApp
            ) { item in
                Button("Удалить", role: .destructive) { deleteApp(item) }
                Button("Отмена", role: .cancel) { pendingDeleteApp = nil }
            } message: { item in
                Text(loc("«%@» будет остановлено и удалено. Образ и данные в томах останутся.", item.displayName))
            }
            .confirmationDialog(
                "Удалить группу?",
                isPresented: Binding(
                    get: { pendingDeleteGroup != nil },
                    set: { if !$0 { pendingDeleteGroup = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteGroup
            ) { group in
                Button("Удалить", role: .destructive) { deleteGroupWithMembers(group) }
                Button("Отмена", role: .cancel) { pendingDeleteGroup = nil }
            } message: { group in
                let count = controller.localContainers.filter { $0.groupID == group.name }.count
                Text(loc("Группа «%@» и %lld приложений в ней будут остановлены и удалены. Образы и данные в томах останутся.", group.name, count))
            }
            .confirmationDialog("Удалить выбранное?", isPresented: $pendingDeleteSelection, titleVisibility: .visible) {
                Button(loc("Удалить (%lld)", selection?.count ?? 0), role: .destructive) { deleteSelectedNow() }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(selectionDeleteMessage)
            }
            .onAppear {
                let observation = exitObservation
                ExitNoticeStore.shared.apply(
                    exited: observation.exited,
                    errored: observation.errored,
                    running: Set(observation.running)
                )
            }
            .onChange(of: exitObservation) { _, observation in
                ExitNoticeStore.shared.apply(
                    exited: observation.exited,
                    errored: observation.errored,
                    running: Set(observation.running)
                )
            }
            .task {
                await controller.loadGroups()
                await collapseLoneGroupsWhenIdle(controller)
                migrateLanAccessOnce()
            }
            .onChange(of: openGroupName) { _, _ in
                groupOverlayHeight = 0
            }
            .onChange(of: path) { _, _ in
                lastOpened = AppOpenHistory.load()
            }
            .onChange(of: tab) { _, newValue in
                if newValue == .apps { lastOpened = AppOpenHistory.load() }
            }
            .pageSwipeAllowed(path.isEmpty && openGroupName == nil, for: .apps)
            .onChange(of: resetToken) { _, _ in
                withTransaction(Transaction(animation: nil)) { path.removeAll() }
                query = ""
                showPlus = false
                showScanner = false
                selection = nil
                openGroupName = nil
                groupOverlayHeight = 0
                pendingDeleteApp = nil
                pendingDeleteGroup = nil
                pendingDeleteSelection = false
            }
        }
    }

    /// Текущие самостоятельные выходы приложений для `ExitNoticeStore`:
    /// ошибка запоминается один раз и переживает выключение ядра/кэш Docker.
    private var exitObservation: ExitObservation {
        var exited: [String: Int] = [:]
        var errored: Set<String> = []
        var running: [String] = []
        for row in controller.containerRows {
            let item = controller.appItem(for: row)
            if item.isRunning {
                running.append(item.id)
            } else if item.exitedWithError, let code = item.exitCode,
                      !RecentErrorStopStore.shared.suppressRecentError(item.id) {
                exited[item.id] = code
            } else if item.hasError,
                      !RecentErrorStopStore.shared.suppressRecentError(item.id) {
                errored.insert(item.id)
            }
        }
        return ExitObservation(exited: exited, errored: errored, running: running)
    }

    private struct ExitObservation: Equatable {
        var exited: [String: Int]
        var errored: Set<String>
        var running: [String]
    }

    /// Приложения открываются и делятся адресом через локальный IP, а не
    /// localhost: у контейнеров, созданных со старым умолчанием «только
    /// iPhone», один раз включаем доступ из локальной сети.
    private func migrateLanAccessOnce() {
        let key = "stead.lanAccessDefaultOn.v1"
        guard UserDefaults.standard.object(forKey: key) == nil else { return }
        UserDefaults.standard.set(true, forKey: key)
        for local in controller.localContainers where !local.lanAccess {
            if let row = controller.containerRows.first(where: { $0.localID == local.id }) {
                controller.setContainerLanAccess(row, enabled: true)
            }
        }
    }

    private func importScanned(_ text: String) {
        Task {
            let error = await controller.importRecipe(text)
            if let error, !error.isEmpty {
                showToast(error)
            } else {
                showToast("Приложение добавлено")
            }
        }
    }

    private func importFromClipboard() {
        showPlus = false
        let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else {
            showToast("Буфер пуст")
            return
        }
        Task {
            let error = await controller.importRecipe(text)
            showToast(error ?? "Приложение добавлено из рецепта")
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation(.easeInOut(duration: 0.25)) { toast = nil }
        }
    }

    @ViewBuilder
    private func destination(_ route: AppRoute) -> some View {
        switch route {
        case .detail(let id):
            AppDetailScreen(itemID: id, path: $path)
        case .edit(let id):
            ContainerFormScreen(mode: .edit(localID: id), path: $path)
        case .create(let image, let name):
            ContainerFormScreen(mode: .create(image: image, name: name), path: $path)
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

    private var header: some View {
        LargeHeader(title: "Приложения", compact: true) {
            HStack(spacing: 10) {
                Button {
                    path.append(.engineSettings)
                } label: {
                    engineStrip
                }
                .buttonStyle(.plain)
                Menu {
                    Picker("Сортировка", selection: appsSortBinding) {
                        ForEach(AppsSort.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                        .frame(width: 40, height: 40)
                        .glassPill(radius: 20)
                }
                .buttonStyle(.plain)
                .disabled(selection != nil)
                .accessibilityLabel("Сортировка")
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        showPlus.toggle()
                    }
                } label: {
                    Image(systemName: Glyph.plus.systemName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                        .frame(width: 40, height: 40)
                        .glassPill(radius: 20)
                }
                .buttonStyle(.plain)
                .disabled(selection != nil)
                .accessibilityLabel("Добавить приложение")
            }
        }
    }

    private var engineStrip: some View {
        HStack(spacing: 8) {
            StatusDot(state: engineDotState, size: 10)
            Image(systemName: Glyph.chev.systemName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(SteadColors.label2.opacity(0.85))
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .glassPill(radius: 20)
        .accessibilityLabel("Параметры ядра")
    }

    private var engineDotState: StatusDot.State {
        switch controller.status.indicator {
        case .idle: return .off
        case .busy: return .busy
        case .ready: return .ok
        case .failed: return .error
        }
    }

    private var search: some View {
        AppsSearchBar(query: $query, tab: tab, resetToken: resetToken)
    }

    // MARK: - Сетка блоков (правило макета: .bgrid auto-fill minmax(113pt, 1fr),
    // отступы 26pt по вертикали и 10pt по горизонтали — число колонок от ширины)

    @State private var gridWidth: CGFloat = 0
    @StateObject private var dragLock = PageSwipeDragLock.shared

    private var gridColumns: [GridItem] {
        let width = gridWidth > 0 ? gridWidth : 361
        let count = max(1, Int((width + 10) / (113 + 10)))
        return Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: min(count, 8))
    }

    private func grid(_ cells: [GridCell]) -> some View {
        LazyVGrid(
            columns: gridColumns,
            spacing: 26
        ) {
            ForEach(cells) { cell in
                switch cell {
                case .group(let group, let members):
                    groupCell(group, members: members)
                case .app(let item):
                    appCell(item)
                }
            }
        }
        .padding(.top, 2)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: GridWidthKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(GridWidthKey.self) { width in
            if abs(width - gridWidth) > 0.5 { gridWidth = width }
        }
    }

    @ViewBuilder
    private func appCell(_ item: AppItem) -> some View {
        let selected = selection?.contains(item.id) ?? false
        if let selection {
            VStack(spacing: 7) {
                AppBlockView(
                    item: item,
                    onOpenDetail: {},
                    onToggle: {},
                    onOpenBrowser: {},
                    selectionMode: true
                )
                .overlay(alignment: .topTrailing) {
                    selectionBadge(selected: selected).padding(4)
                }
                .allowsHitTesting(false)
                Text(item.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .matchedGeometryEffect(id: "app-\(item.id)", in: gridNS)
            .contentShape(Rectangle())
            .onTapGesture {
                var next = selection
                if next.contains(item.id) { next.remove(item.id) } else { next.insert(item.id) }
                self.selection = next
                Haptics.tap()
            }
        } else {
            VStack(spacing: 7) {
                AppBlockView(
                    item: item,
                    onOpenDetail: { openDetail(item) },
                    onToggle: { toggle(item) },
                    onOpenBrowser: { openBrowser(item) },
                    isDropTarget: dropTarget == "app-\(item.id)",
                    isStopping: stoppingIDs.contains(item.id)
                )
                Button {
                    openDetail(item)
                } label: {
                    Text(item.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
            }
            .matchedGeometryEffect(id: "app-\(item.id)", in: gridNS)
            .contentShape(Rectangle())
            .contextMenu { appMenu(item) }
            .draggable(AppDragPayload(id: item.id, text: RecipeText.make(for: item))) {
                let width = gridWidth > 0 ? gridWidth : 361
                let count = max(1, Int((width + 10) / (113 + 10)))
                let tile = max(60, (width - CGFloat(count - 1) * 10) / CGFloat(count))
                AppDragPreview(item: item, side: tile)
                    .environmentObject(controller)
            }
            .dropDestination(for: AppDragPayload.self) { payloads, _ in
                handleDrop(payloads.map(\.id), onto: .app(item))
            } isTargeted: { targeted in
                if targeted {
                    dropTarget = "app-\(item.id)"
                } else if dropTarget == "app-\(item.id)" {
                    dropTarget = nil
                }
            }
            .opacity(dragLock.draggingItemID == item.id ? 0.35 : 1)
            .animation(.easeOut(duration: 0.15), value: dragLock.draggingItemID)
        }
    }

    @ViewBuilder
    private func groupCell(_ group: LocalGroup, members: [AppItem]) -> some View {
        let key = groupKey(group)
        let selected = selection?.contains(key) ?? false
        if selection != nil {
            VStack(spacing: 7) {
                GroupBlockView(
                    group: group,
                    members: members,
                    onOpen: {},
                    onToggle: {},
                    isDropTarget: false,
                    selectionMode: true
                )
                .allowsHitTesting(false)
                .overlay(alignment: .topTrailing) {
                    selectionBadge(selected: selected).padding(4)
                }
                Text(group.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .matchedGeometryEffect(id: "group-\(group.name)", in: gridNS)
            .contentShape(Rectangle())
            .onTapGesture {
                var next = selection ?? []
                if next.contains(key) { next.remove(key) } else { next.insert(key) }
                self.selection = next
                Haptics.tap()
            }
        } else {
            VStack(spacing: 7) {
                GroupBlockView(
                    group: group,
                    members: members,
                    onOpen: {
                        guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
                        groupOverlayHeight = 0
                        openGroupName = group.name
                    },
                    onToggle: { toggleGroup(group, members: members) },
                    isDropTarget: dropTarget == "group-\(group.name)",
                    isBusy: togglingGroups.contains(group.name)
                )
                Button {
                    guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
                    groupOverlayHeight = 0
                    openGroupName = group.name
                } label: {
                    Text(group.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
            }
            .matchedGeometryEffect(id: "group-\(group.name)", in: gridNS)
            .contextMenu { groupMenu(group, members: members) }
            .dropDestination(for: AppDragPayload.self) { payloads, _ in
                handleDrop(payloads.map(\.id), onto: .group(group))
            } isTargeted: { targeted in
                if targeted {
                    dropTarget = "group-\(group.name)"
                } else if dropTarget == "group-\(group.name)" {
                    dropTarget = nil
                }
            }
        }
    }

    private func selectionBadge(selected: Bool) -> some View {
        ZStack {
            Circle().fill(selected ? SteadColors.blue : Color.black.opacity(0.35))
            Circle().strokeBorder(Color.white, lineWidth: 2)
            if selected {
                Image(systemName: Glyph.check.systemName)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 24, height: 24)
    }

    // MARK: - Меню долгого нажатия

    @ViewBuilder
    private func appMenu(_ item: AppItem) -> some View {
        let starting = controller.isStartingContainer(item.row)
        let stopping = stoppingIDs.contains(item.id)
        let busy = starting || stopping
        if item.isRunning || starting, item.webPort != nil {
            let ready = controller.containerReadiness(for: item.row).isReady
            Button {
                openBrowser(item)
            } label: {
                Label("Открыть в браузере", systemImage: Glyph.arrowNE.systemName)
            }
            .disabled(busy || !ready)
        }
        let stopMode = item.isRunning || starting
        Button {
            toggle(item)
        } label: {
            Label(
                loc(stopping ? "Останавливается…" : (stopMode ? "Остановить" : "Запустить")),
                systemImage: (stopMode && !stopping) ? Glyph.stop.systemName : Glyph.play.systemName
            )
        }
        .disabled(stopping || (stopMode ? !controller.canStopContainer(item.row) : !controller.uiCanStartContainer(item.row)))
        Button {
            markOpened(item.id)
            path.append(.terminal(item.id))
        } label: {
            Label("Открыть терминал", systemImage: Glyph.term.systemName)
        }
        .disabled(!item.isRunning)
        if let mount = item.local?.mounts.first {
            Button {
                path.append(.volumeFiles(volume: mount.volumeName, path: "/"))
            } label: {
                Label("Файлы", systemImage: Glyph.folder.systemName)
            }
        }
        if item.local != nil || item.row.dockerID != nil {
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
        }
        if item.local != nil {
            Button {
                cloneApp(item)
            } label: {
                Label("Клонировать", systemImage: "doc.on.doc")
            }
        }
        Button {
            share(item)
        } label: {
            Label("Поделиться", systemImage: Glyph.share.systemName)
        }
        Button {
            selection = [item.id]
            Haptics.tap()
        } label: {
            Label("Выбрать несколько", systemImage: Glyph.check.systemName)
        }
        Button(role: .destructive) {
            pendingDeleteApp = item
        } label: {
            Label("Удалить", systemImage: Glyph.trash.systemName)
        }
    }

    @ViewBuilder
    private func groupMenu(_ group: LocalGroup, members: [AppItem]) -> some View {
        let anyRunning = members.contains { $0.isRunning || controller.isStartingContainer($0.row) }
        Button {
            groupOverlayHeight = 0
            openGroupName = group.name
        } label: {
            Label("Открыть папку", systemImage: Glyph.chev.systemName)
        }
        Button {
            toggleGroup(group, members: members)
        } label: {
            Label(loc(anyRunning ? "Остановить группу" : "Запустить группу"),
                  systemImage: anyRunning ? Glyph.stop.systemName : Glyph.play.systemName)
        }
        .disabled(togglingGroups.contains(group.name) || members.isEmpty || !controller.canLocalOperate || controller.isPreparingFirstRun)
        Button {
            groupOverlayHeight = 0
            openGroupName = group.name
        } label: {
            Label("Настройки группы", systemImage: Glyph.pencil.systemName)
        }
        Button {
            cloneGroup(group)
        } label: {
            Label("Клонировать группу", systemImage: "doc.on.doc")
        }
        Button {
            shareGroup(group)
        } label: {
            Label("Поделиться группой", systemImage: Glyph.share.systemName)
        }
        .disabled(!groupShareAvailable(group))
        Button {
            selection = [groupKey(group)]
            Haptics.tap()
        } label: {
            Label("Выбрать несколько", systemImage: Glyph.check.systemName)
        }
        Button(role: .destructive) {
            pendingDeleteGroup = group
        } label: {
            Label("Удалить группу", systemImage: Glyph.trash.systemName)
        }
    }

    // MARK: - Панель выбора нескольких

    private var allKeys: Set<String> {
        Set(items.map(\.id)).union(groups.map { groupKey($0) })
    }

    private func multiBar(_ selected: Set<String>) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(loc("Выбрано: %lld", selected.count))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 4)
                Button("Отмена") {
                    selection = nil
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SteadColors.label)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.12), in: Capsule())
            }
            HStack(spacing: 8) {
                Button(allSelected ? loc("Снять выбор") : loc("Выбрать все")) {
                    if allSelected {
                        selection = []
                    } else {
                        selection = allKeys
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SteadColors.label)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.12), in: Capsule())
                Spacer(minLength: 4)
                Button(loc("Клонировать (%lld)", selected.count)) {
                    cloneSelected()
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SteadColors.label)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.12), in: Capsule())
                .disabled(selected.isEmpty)
                Button(loc("Удалить (%lld)", selected.count)) {
                    pendingDeleteSelection = true
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(SteadColors.red.opacity(selected.isEmpty ? 0.45 : 1), in: Capsule())
                .disabled(selected.isEmpty)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassPill(radius: 22)
        .padding(.horizontal, 20)
        .padding(.bottom, 96)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var allSelected: Bool {
        guard let selection, !allKeys.isEmpty else { return false }
        return allKeys.isSubset(of: selection)
    }

    private var selectionDeleteMessage: String {
        let selected = selection ?? []
        let appCount = selected.filter { !$0.hasPrefix("group:") }.count
        let groupNames = Set(selected.filter { $0.hasPrefix("group:") }.map { String($0.dropFirst(6)) })
        let groups = controller.containerGroups.filter { groupNames.contains($0.name) }
        let groupApps = controller.localContainers.filter { local in
            local.groupID.map(groupNames.contains) ?? false
        }.count
        var parts: [String] = []
        if appCount > 0 { parts.append(loc("приложений: %lld", appCount)) }
        if !groups.isEmpty { parts.append(loc("групп: %lld (приложений в них: %lld)", groups.count, groupApps)) }
        return loc("Будет удалено — %@. Образы и данные в томах останутся.", parts.joined(separator: ", "))
    }

    private func deleteSelectedNow() {
        pendingDeleteSelection = false
        guard let selection, !selection.isEmpty else { return }
        let appRows = controller.containerRows.filter { selection.contains($0.id) }
        let groupNames = selection.filter { $0.hasPrefix("group:") }.map { String($0.dropFirst(6)) }
        let selectedGroups = controller.containerGroups.filter { groupNames.contains($0.name) }
        var groupRows: [ContainerRow] = []
        for group in selectedGroups {
            groupRows += controller.containerRows.filter { row in
                guard let localID = row.localID,
                      let local = controller.localContainers.first(where: { $0.id == localID }) else { return false }
                return local.groupID == group.name
            }
        }
        var seen = Set<String>()
        let allRows = (appRows + groupRows).filter { seen.insert($0.id).inserted }
        let rowIDs = Set(allRows.map(\.id))
        let groupNamesSet = Set(selectedGroups.map(\.name))
        hiddenIDs.formUnion(rowIDs)
        hiddenGroupNames.formUnion(groupNamesSet)
        self.selection = nil
        Task { @MainActor in
            let deleteError = await controller.deleteContainersInBackground(
                allRows,
                closingGroups: selectedGroups.map(\.name)
            )
            var errors: [String] = []
            if let deleteError, !deleteError.isEmpty { errors.append(deleteError) }
            for group in selectedGroups {
                if controller.containerGroups.contains(where: { $0.name == group.name }) {
                    if let error = await controller.deleteGroup(name: group.name),
                       !error.isEmpty,
                       controller.containerGroups.contains(where: { $0.name == group.name }) {
                        errors.append(error)
                    }
                }
            }
            hiddenIDs.subtract(rowIDs)
            hiddenGroupNames.subtract(groupNamesSet)
            await collapseLoneGroupsWhenIdle(controller)
            if let first = errors.first {
                showToast(first)
            } else {
                showToast(loc("Удалено: %lld", allRows.count + selectedGroups.count))
            }
        }
    }

    private func deleteApp(_ item: AppItem) {
        pendingDeleteApp = nil
        let id = item.id
        hiddenIDs.insert(id)
        Task { @MainActor in
            let deletionError = await controller.deleteContainersInBackground([item.row])
            hiddenIDs.remove(id)
            await collapseLoneGroupsWhenIdle(controller)
            if let deletionError, !deletionError.isEmpty {
                showToast(deletionError)
            } else if let error = controller.operationError, !error.isEmpty {
                showToast(error)
            } else {
                showToast("Удалено")
            }
        }
    }

    private func deleteGroupWithMembers(_ group: LocalGroup) {
        pendingDeleteGroup = nil
        let memberRows = controller.containerRows.filter { row in
            guard let localID = row.localID,
                  let local = controller.localContainers.first(where: { $0.id == localID }) else { return false }
            return local.groupID == group.name
        }
        let ids = Set(memberRows.map(\.id))
        hiddenIDs.formUnion(ids)
        hiddenGroupNames.insert(group.name)
        if openGroupName == group.name { openGroupName = nil }
        Task { @MainActor in
            var failure = await controller.deleteContainersInBackground(
                memberRows,
                closingGroups: [group.name]
            )
            if controller.containerGroups.contains(where: { $0.name == group.name }) {
                if let error = await controller.deleteGroup(name: group.name), !error.isEmpty {
                    failure = error
                }
            }
            hiddenIDs.subtract(ids)
            hiddenGroupNames.remove(group.name)
            await collapseLoneGroupsWhenIdle(controller)
            if let failure, !failure.isEmpty {
                showToast(failure)
            } else {
                showToast("Группа удалена")
            }
        }
    }

    private func cloneApp(_ item: AppItem) {
        if let error = controller.cloneContainerDirect(item.row) {
            showToast(error)
        } else {
            showToast("Создана копия")
        }
    }

    private func cloneGroup(_ group: LocalGroup) {
        Task { @MainActor in
            if let error = await controller.cloneGroupDirect(group), !error.isEmpty {
                showToast(error)
            } else {
                showToast("Создана копия группы")
            }
        }
    }

    private func cloneSelected() {
        guard let selection, !selection.isEmpty else { return }
        let apps = items.filter { selection.contains($0.id) }
        let groupNames = Set(selection.filter { $0.hasPrefix("group:") }.map { String($0.dropFirst(6)) })
        let selectedGroups = controller.containerGroups.filter { groupNames.contains($0.name) }
        Task { @MainActor in
            var done = 0
            var errors: [String] = []
            for item in apps {
                if let error = controller.cloneContainerDirect(item.row) {
                    errors.append(error)
                } else {
                    done += 1
                }
            }
            for group in selectedGroups {
                if let error = await controller.cloneGroupDirect(group), !error.isEmpty {
                    errors.append(error)
                } else {
                    done += 1
                }
            }
            self.selection = nil
            if let first = errors.first {
                showToast(first)
            } else {
                showToast(loc("Создано копий: %lld", done))
            }
        }
    }

    // MARK: - Пустое состояние и «+»

    private var emptyState: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(SteadColors.bg3)
                    .frame(width: 92, height: 92)
                Image(systemName: Glyph.box.systemName)
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(SteadColors.label2)
            }
            .padding(.top, 84)
            Text("Пока пусто")
                .font(SteadFont.headline)
                .foregroundStyle(SteadColors.label)
                .padding(.top, 18)
            Text("Установите первое приложение из библиотеки или добавьте то, которым с вами поделились: по QR-коду, из буфера или вручную.")
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.bottom, 8)
        }
        .padding(.horizontal, 6)
    }

    private var plusMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuRow(glyph: .qr, tint: .purple, title: "Сканировать QR") {
                showPlus = false
                showScanner = true
            }
            MenuRow(glyph: .clip, tint: .blue, title: "Из буфера") {
                importFromClipboard()
            }
            MenuRow(glyph: .pencil, tint: .gray, title: "Вручную") {
                showPlus = false
                path.append(.create(image: "", name: ""))
            }
        }
        .padding(5)
        .frame(width: 228, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
        .padding(.top, 50)
        .padding(.trailing, 4)
        .transition(.scale(scale: 0.85, anchor: .topTrailing).combined(with: .opacity))
    }

    // MARK: - Перетаскивание: группы создаются только здесь

    private enum DropTarget {
        case app(AppItem)
        case group(LocalGroup)
    }

    /// Бросили приложение на другое приложение — новая группа (или группа
    /// цели, если она уже есть); на папку — приложение входит в неё.
    private func handleDrop(_ ids: [String], onto target: DropTarget) -> Bool {
        let dropped = ids.compactMap { id in items.first { $0.id == id } }
        guard !dropped.isEmpty else { return false }
        switch target {
        case .group(let group):
            guard !dropped.contains(where: { $0.local?.groupID == group.name }) else { return false }
            Task { @MainActor in
                var firstError: String?
                for item in dropped {
                    if let error = await controller.setContainerGroup(item.row, to: group.name), !error.isEmpty {
                        if firstError == nil { firstError = error }
                        continue
                    }
                    if let localID = item.row.localID,
                       let local = controller.localContainers.first(where: { $0.id == localID }) {
                        // Доступ из сети — локальная настройка группы; ошибка
                        // её применения не должна отменять перенос остальных.
                        _ = GroupLanAccess.prepareAdded(local, row: item.row, group: group.name, controller: controller)
                    }
                }
                await collapseLoneGroupsWhenIdle(controller)
                if let firstError {
                    showToast(firstError)
                } else {
                    showToast(loc("В группе «%@»", group.name))
                    Haptics.success()
                }
            }
            return true
        case .app(let targetItem):
            let incoming = dropped.filter { $0.id != targetItem.id }
            guard !incoming.isEmpty else { return false }
            Task { @MainActor in
                var firstError: String?
                let groupName = targetItem.local?.groupID
                if let existing = groupName, !existing.isEmpty {
                    for item in incoming {
                        if let error = await controller.setContainerGroup(item.row, to: existing), !error.isEmpty {
                            if firstError == nil { firstError = error }
                            continue
                        }
                    }
                    await collapseLoneGroupsWhenIdle(controller)
                    if let firstError {
                        showToast(firstError)
                    } else {
                        showToast(loc("В группе «%@»", existing))
                        Haptics.success()
                    }
                } else {
                    var index = 1
                    var candidate = loc("Группа")
                    let taken = Set(controller.containerGroups.map(\.name))
                    while taken.contains(candidate) {
                        index += 1
                        candidate = loc("Группа %lld", index)
                    }
                    if let error = await controller.createGroup(name: candidate), !error.isEmpty {
                        showToast(error)
                        return
                    }
                    for item in [targetItem] + incoming {
                        if let error = await controller.setContainerGroup(item.row, to: candidate), !error.isEmpty {
                            if firstError == nil { firstError = error }
                            continue
                        }
                    }
                    // Пустая или одиночная папка существовать не должна:
                    // если перенос не удался, группа сразу схлопывается.
                    await collapseLoneGroupsWhenIdle(controller)
                    if let firstError {
                        showToast(firstError)
                    } else {
                        showToast(loc("Создана группа «%@»", candidate))
                        Haptics.success()
                    }
                }
            }
            return true
        }
    }

    /// Небольшое окно группы поверх списка приложений. Приложение, вынесенное
    /// перетаскиванием за пределы окна на затемнённый фон, выходит из группы.
    @ViewBuilder
    private var groupOverlay: some View {
        if let name = openGroupName {
            ZStack {
                Color.black.opacity(removingFromGroup ? 0.68 : 0.52)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.18)) { openGroupName = nil }
                    }
                    .dropDestination(for: AppDragPayload.self) { payloads, _ in
                        _ = removeFromOpenGroup(payloads.map(\.id), group: name)
                        return true
                    } isTargeted: { targeted in
                        withAnimation(.easeOut(duration: 0.12)) { removingFromGroup = targeted }
                    }
                if controller.containerGroups.contains(where: { $0.name == name }) {
                    GeometryReader { geo in
                        let available = max(240, geo.size.height - 72)
                        let desired = groupOverlayHeight > 0 ? groupOverlayHeight : 320
                        GroupFolderView(
                            groupName: name,
                            onClose: {
                                withAnimation(.easeOut(duration: 0.18)) { openGroupName = nil }
                            },
                            onOpenDetail: { id in
                                markOpened(id)
                                openGroupName = nil
                                path.append(.detail(id))
                            },
                            onOpenTerminal: { id in
                                markOpened(id)
                                openGroupName = nil
                                path.append(.terminal(id))
                            },
                            onOpenFiles: { volume in
                                openGroupName = nil
                                path.append(.volumeFiles(volume: volume, path: "/"))
                            },
                            onEdit: { localID in
                                openGroupName = nil
                                path.append(.edit(localID))
                            },
                            onNotify: { showToast($0) },
                            measuredHeight: { height in
                                if abs(height - groupOverlayHeight) > 0.5 {
                                    groupOverlayHeight = height
                                }
                            },
                            isOverlay: true
                        )
                        .frame(width: min(geo.size.width - 24, 420), height: min(desired, available))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                    }
                }
            }
            .transition(.opacity)
            .zIndex(10)
        }
    }

    private func removeFromOpenGroup(_ ids: [String], group: String) -> Bool {
        let dropped = ids.compactMap { id in controller.containerRows.first { $0.id == id } }
        guard !dropped.isEmpty else { return false }
        Task { @MainActor in
            var removed = 0
            for row in dropped {
                guard let localID = row.localID,
                      let local = controller.localContainers.first(where: { $0.id == localID }),
                      local.groupID == group else { continue }
                if let error = await controller.setContainerGroup(row, to: nil), !error.isEmpty {
                    showToast(error)
                    continue
                }
                GroupLanAccess.restoreRemoved(localID: localID, group: group, row: row, controller: controller)
                removed += 1
            }
            if removed > 0 {
                await collapseLoneGroupsWhenIdle(controller)
                if controller.containerGroups.contains(where: { $0.name == group }) {
                    showToast("Приложение убрано из группы")
                } else if openGroupName == group {
                    openGroupName = nil
                }
                Haptics.success()
            }
        }
        return true
    }

    // MARK: - Действия

    private func toggle(_ item: AppItem) {
        // Свайп по плитке для смены вкладки не должен нажимать питание.
        guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
        // Пока идёт остановка, повторные нажатия не нужны. Запускающееся
        // приложение можно остановить (отменить запуск) — гейт движка это
        // разрешает для любого этапа запуска.
        if stoppingIDs.contains(item.id) { return }
        if item.isRunning || controller.isStartingContainer(item.row) {
            guard controller.canStopContainer(item.row) else { return }
            stoppingIDs.insert(item.id)
            Haptics.tap()
            RecentErrorStopStore.shared.markManualStop([item.id])
            controller.stopContainer(item.row)
            clearStoppingSoon(item)
        } else {
            guard controller.uiCanStartContainer(item.row) else { return }
            markOpened(item.id)
            Haptics.tap()
            RecentErrorStopStore.shared.markManualStart([item.id])
            controller.startContainer(item.row)
        }
    }

    /// Снять признак остановки, когда контейнер реально остановился (или
    /// операция завершилась ошибкой/истёк таймаут, чтобы кнопка не залипла).
    private func clearStoppingSoon(_ item: AppItem) {
        let id = item.id
        Task { @MainActor in
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let row = controller.containerRows.first { $0.id == id }
                let stillRunning = row.map { controller.appItem(for: $0).isRunning } ?? false
                if !stillRunning { break }
                if let error = controller.operationError, !error.isEmpty { break }
            }
            stoppingIDs.remove(id)
        }
    }

    private func toggleGroup(_ group: LocalGroup, members: [AppItem]) {
        guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
        guard !togglingGroups.contains(group.name), !controller.isPreparingFirstRun else { return }
        togglingGroups.insert(group.name)
        Haptics.tap()
        Task { @MainActor in
            let anyRunning = members.contains { $0.isRunning || controller.isStartingContainer($0.row) }
            let error: String?
            if anyRunning {
                RecentErrorStopStore.shared.markManualStop(members.map(\.id))
                error = await controller.stopGroup(group)
            } else {
                RecentErrorStopStore.shared.markManualStart(members.map(\.id))
                error = await controller.startGroup(group)
            }
            togglingGroups.remove(group.name)
            if let error, !error.isEmpty { showToast(error) }
        }
    }

    private func share(_ item: AppItem) {
        sharePayload = SharePayload(title: item.displayName, text: RecipeText.make(for: item))
    }

    /// Поделиться группой можно, только если все её приложения доступны
    /// из локальной сети.
    private func groupShareAvailable(_ group: LocalGroup) -> Bool {
        let members = controller.localContainers.filter { $0.groupID == group.name }
        guard !members.isEmpty else { return false }
        return members.allSatisfy { $0.lanAccess }
    }

    private func shareGroup(_ group: LocalGroup) {
        guard let text = controller.exportRecipe(for: group), !text.isEmpty else {
            showToast(controller.recipeError ?? "Не удалось собрать рецепт группы")
            return
        }
        sharePayload = SharePayload(title: group.name, text: text)
    }

    private func openBrowser(_ item: AppItem) {
        guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
        guard controller.containerReadiness(for: item.row).isReady else { return }
        let localOnly = !controller.containerLanAccess(for: item.row)
        guard let url = item.browserURL(lanAddress: DeviceNetwork.lanAddress(), localOnly: localOnly) else { return }
        Task { @MainActor in
            // Перед открытием Safari убеждаемся, что страница отвечает прямо
            // сейчас: иначе показывается «страница недоступна», хотя
            // индикатор ещё должен мигать зелёным.
            guard await controller.confirmContainerWebReachable(item.row) else { return }
            markOpened(item.id)
            browser = BrowserTarget(url: url)
        }
    }
}

/// Строка поиска «Приложений» с собственным `FocusState`: фокус/клавиатура
/// перерисовывают только эту строку, а не всю сетку приложений, поэтому
/// первое открытие поиска не подвисает.
private struct AppsSearchBar: View {
    @Binding var query: String
    let tab: SteadTab
    let resetToken: Int
    @FocusState private var focused: Bool
    @State private var frame: CGRect = .null

    var body: some View {
        HStack(spacing: 8) {
            SearchField(placeholder: "Поиск по приложениям", text: $query, focus: $focused)
            if focused || !query.isEmpty {
                Button("Отмена") {
                    query = ""
                    focused = false
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(SteadColors.blue)
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Отменить поиск")
            }
        }
        .padding(.top, 12)
        .trackSearchRowFrame($frame)
        .background(
            OutsideTapDismiss(
                isEnabled: tab == .apps && focused,
                ignoringFrame: frame
            ) {
                focused = false
            }
        )
        .onChange(of: tab) { _, newValue in
            if newValue != .apps { focused = false }
        }
        .onChange(of: resetToken) { _, _ in
            query = ""
            focused = false
        }
    }
}

struct MenuRow: View {
    let glyph: Glyph
    let tint: GlyphTint
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.gradient)
                    .frame(width: 26, height: 26)
                    .overlay(
                        Image(systemName: glyph.systemName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                    )
                Text(loc(title))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Блок приложения (макет `s-apps`: квадрат, иконка 60%, полоса 40%)

/// Превью перетаскивания приложения (long-press → в группу): повторяет
/// плитку и помечает drag-сессию для `PageSwipeDragLock`, чтобы свайп
/// вкладок не срабатывал во время переноса.
struct AppDragPreview: View {
    let item: AppItem
    let side: CGFloat

    var body: some View {
        VStack(spacing: 7) {
            AppBlockView(
                item: item,
                onOpenDetail: {},
                onToggle: {},
                onOpenBrowser: {}
            )
            .frame(width: side, height: side)
            Text(item.displayName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SteadColors.label)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: side)
        }
        .allowsHitTesting(false)
        .onAppear {
            PageSwipeDragLock.shared.isDraggingItem = true
            PageSwipeDragLock.shared.draggingItemID = item.id
        }
        .onDisappear {
            PageSwipeDragLock.shared.isDraggingItem = false
            if PageSwipeDragLock.shared.draggingItemID == item.id {
                PageSwipeDragLock.shared.draggingItemID = nil
            }
        }
    }
}

struct AppBlockView: View {
    let item: AppItem
    let onOpenDetail: () -> Void
    let onToggle: () -> Void
    let onOpenBrowser: () -> Void
    var selectionMode = false
    var isDropTarget = false
    var groupMode = false
    var isStopping = false

    @EnvironmentObject private var controller: EngineController
    @StateObject private var icons = RemoteIconStore.shared
    @StateObject private var exitNotices = ExitNoticeStore.shared
    /// Короткий «якорь» после старта: движок уже снял `startingContainerIDs`,
    /// а живой список Docker ещё не успел показать `running` — без него
    /// квадрат остановки на мгновение превращается в треугольник «Запустить».
    @State private var startHold = false
    @State private var startHoldTask: Task<Void, Never>?

    private var tintColor: Color { item.tint.blockColor }

    /// Запуск или остановка прямо сейчас: кнопка питания показывает
    /// спиннер и неактивна, чтобы повторные нажатия не слались в движок.
    private var transitioning: Bool {
        controller.isStartingContainer(item.row) || isStopping
    }

    private var isStarting: Bool {
        controller.isStartingContainer(item.row)
    }

    private var readiness: ContainerReadiness {
        controller.containerReadiness(for: item.row)
    }

    private var launchPhase: AppLaunchPhase {
        appLaunchPhase(
            for: item,
            readiness: readiness,
            controller: controller,
            downloading: controller.isImageDownloading(for: item.row)
        )
    }

    private var indicator: (state: StatusDot.State, pulse: Bool) {
        if isStopping { return (.busy, false) }
        if startHold && !item.isRunning && !isStarting { return (.busy, true) }
        let phase = launchPhase
        return (appLaunchDotState(phase), appLaunchPulse(phase))
    }

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width
            VStack(spacing: 0) {
                // Верхние 60%: крупная иконка слева сверху + точка состояния справа сверху.
                // В режиме выбора картинка остаётся видна, а нажатия обрабатывает
                // ячейка с бейджем-галочкой (см. `.allowsHitTesting(false)` в сетках).
                ZStack(alignment: .topLeading) {
                    Button(action: onOpenDetail) {
                        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button(action: onOpenDetail) {
                        UnevenRoundedRectangle(
                            topLeadingRadius: 20,
                            bottomLeadingRadius: 0,
                            bottomTrailingRadius: 20,
                            topTrailingRadius: 0,
                            style: .continuous
                        )
                        .fill(item.tint.gradient)
                        .frame(width: s * 0.6, height: s * 0.6)
                        .overlay {
                            if let icon = icons.image(for: item.image) {
                                Image(uiImage: icon)
                                    .resizable()
                                    .scaledToFit()
                                    .padding(s * 0.07)
                            } else {
                                Image(systemName: item.glyph.systemName)
                                    .font(.system(size: s * 0.29, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.displayName)
                    Button(action: onOpenDetail) {
                        StatusDot(
                            state: indicator.state,
                            size: 11,
                            pulse: indicator.pulse
                        )
                    }
                    .buttonStyle(.plain)
                    // Центр на 86% ширины и 14% высоты квадратной плитки:
                    // отступы от верхнего и правого края одинаковые
                    // (0.14·s − радиус), индикатор не занижен.
                    .position(x: s * 0.86, y: s * 0.14)
                }
                .frame(width: s, height: s * 0.6)

                // Нижние 40%: питание слева, «открыть в браузере» справа.
                // Внутри группы питание заблокировано (управляет группа).
                HStack(spacing: 0) {
                    if groupMode {
                        blockDash(size: s)
                    } else {
                        let stopMode = item.isRunning || isStarting || startHold
                        blockButton(
                            glyph: (stopMode && !isStopping) ? .stop : .play,
                            enabled: canToggle,
                            size: s,
                            label: isStopping
                                ? "Останавливается…"
                                : (stopMode ? "Остановить" : "Запустить"),
                            action: onToggle,
                            busy: isStopping
                        )
                    }
                    blockButton(
                        glyph: .arrowNE,
                        enabled: canOpenBrowser,
                        size: s,
                        label: "Открыть в браузере",
                        action: onOpenBrowser,
                        divider: true,
                        glyphScale: 0.56
                    )
                }
                .frame(width: s, height: s * 0.4)
            }
            .frame(width: s, height: s)
        }
        .aspectRatio(1, contentMode: .fit)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.white.opacity(0.05))
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tintColor.opacity(0.28), tintColor.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(isDropTarget ? SteadColors.blue : tintColor.opacity(0.5), lineWidth: isDropTarget ? 2 : 1)
        )
        .scaleEffect(isDropTarget ? 1.04 : 1)
        .animation(.easeOut(duration: 0.15), value: isDropTarget)
        .onAppear {
            icons.load(item.image)
        }
        .onChange(of: isStarting) { _, now in
            startHoldTask?.cancel()
            if now {
                startHold = true
            } else if !item.isRunning && !isStopping {
                startHold = true
                let row = item.row
                startHoldTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    if !controller.isStartingContainer(row) {
                        startHold = false
                    }
                }
            }
        }
        .onChange(of: isStopping) { _, stopping in
            if stopping {
                startHoldTask?.cancel()
                startHold = false
            }
        }
        .onChange(of: item.isRunning) { _, running in
            if running {
                startHoldTask?.cancel()
                startHold = false
            }
        }
        .onChange(of: item.hasError) { _, failed in
            if failed {
                startHoldTask?.cancel()
                startHold = false
            }
        }
    }

    private var canToggle: Bool {
        if selectionMode || isStopping { return false }
        if startHold && !item.isRunning && !isStarting { return false }
        if item.isRunning || isStarting {
            return controller.canStopContainer(item.row)
        }
        return controller.uiCanStartContainer(item.row)
    }

    private var canOpenBrowser: Bool {
        !selectionMode && item.isRunning && item.webPort != nil && !transitioning && readiness.isReady
    }

    @ViewBuilder
    private func blockDash(size s: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color.black.opacity(0.42))
            Image(systemName: Glyph.dash.systemName)
                .font(.system(size: s * 0.4 * 0.42, weight: .bold))
                .foregroundStyle(Color.white.opacity(0.25))
        }
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.16)).frame(height: 0.5)
        }
        .accessibilityLabel("Управляется группой")
    }

    private func blockButton(glyph: Glyph, enabled: Bool, size s: CGFloat, label: String, action: @escaping () -> Void, divider: Bool = false, glyphScale: CGFloat = 0.42, busy: Bool = false) -> some View {
        Button(action: action) {
            ZStack {
                Rectangle()
                    .fill(Color.black.opacity(enabled ? 0.5 : 0.42))
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .scaleEffect(max(0.7, s / 140))
                } else {
                    Image(systemName: glyph.systemName)
                        .font(.system(size: s * 0.4 * glyphScale, weight: .bold))
                        .foregroundStyle(enabled ? Color.white : Color.white.opacity(0.25))
                }
            }
            .overlay(alignment: .top) {
                Rectangle().fill(Color.white.opacity(0.16)).frame(height: 0.5)
            }
            .overlay(alignment: .leading) {
                if divider {
                    Rectangle()
                        .fill(Color.white.opacity(0.14))
                        .frame(width: 0.5)
                        .padding(.vertical, s * 0.4 * 0.2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

// MARK: - Сеть iPhone

enum DeviceNetwork {
    /// IPv4-адрес устройства в локальной сети (Wi-Fi или режим модема/раздача
    /// интернета, где адрес живёт на `bridge100`) — для адреса приложения.
    /// Служебные интерфейсы (utun/VPN, сотовый pdp_ip, awdl/llw, loopback)
    /// пропускаем: их адрес недоступен из браузера на устройстве и с других
    /// устройств. `bridge*` не пропускаем: на устройстве раздача интернета
    /// (Personal Hotspot / USB-модем) — это `bridge100` с адресом 172.20.10.x,
    /// и это единственный локальный интерфейс без Wi-Fi.
    static func lanAddress() -> String? {
        var candidates: [(name: String, address: String)] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        let skipped: Set<String> = ["utun", "ipsec", "ppp", "pdp_ip", "awdl", "llw", "lo"]
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(item.pointee.ifa_flags)
            guard let addr = item.pointee.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == UInt8(AF_INET),
                  (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
                  (flags & IFF_LOOPBACK) == 0 else { continue }
            let interface = String(cString: item.pointee.ifa_name)
            if skipped.contains(where: { interface.hasPrefix($0) }) { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let bytes = hostname.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let value = String(decoding: bytes, as: UTF8.self)
                guard !value.isEmpty, !value.hasPrefix("169.254.") else { continue }
                candidates.append((interface, value))
            }
        }
        func isPrivate(_ value: String) -> Bool {
            if value.hasPrefix("192.168.") || value.hasPrefix("10.") { return true }
            if value.hasPrefix("172.") {
                let octet = value.split(separator: ".").dropFirst().first.flatMap { Int($0) } ?? 0
                return (16...31).contains(octet)
            }
            return false
        }
        if let wifi = candidates.first(where: { ($0.name == "en0" || $0.name.hasPrefix("en")) && isPrivate($0.address) }) {
            return wifi.address
        }
        if let wifi = candidates.first(where: { $0.name == "en0" || $0.name.hasPrefix("en") }) {
            return wifi.address
        }
        if let local = candidates.first(where: { isPrivate($0.address) }) {
            return local.address
        }
        return candidates.first?.address
    }
}
