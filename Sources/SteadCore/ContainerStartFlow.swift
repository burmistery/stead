import Foundation

/// Снимок состояния для запуска контейнера сразу после создания.
/// Чистая логика вынесена в ядро, чтобы сценарий «создан при выключенной ВМ
/// без образа → скачали → подняли ВМ → запустили» проверялся юнит-тестом.
public struct ContainerStartSnapshot: Equatable, Sendable {
    public var busy: Bool
    public var operationBusy: Bool
    public var dockerSyncing: Bool
    public var imageDownloadActive: Bool
    public var localState: LocalContainerState?
    public var localError: String?
    public var hasDockerID: Bool
    public var imageKnown: Bool
    public var imageTried: Bool
    public var startRequested: Bool
    public var isStarting: Bool
    public var canStart: Bool
    public var pendingStartForContainer: Bool
    public var rowRunning: Bool
    public var operationError: String?
    public var engineFailed: String?
    /// Пользователь отменил запуск (кнопка ■ или «Отменить» у скачивания)
    /// после нажатия «Создать и запустить»: цикл запуска после создания
    /// обязан выйти, а не просить запуск/скачивание заново.
    public var cancelled: Bool

    public init(
        busy: Bool = false,
        operationBusy: Bool = false,
        dockerSyncing: Bool = false,
        imageDownloadActive: Bool = false,
        localState: LocalContainerState? = nil,
        localError: String? = nil,
        hasDockerID: Bool = false,
        imageKnown: Bool = false,
        imageTried: Bool = false,
        startRequested: Bool = false,
        isStarting: Bool = false,
        canStart: Bool = false,
        pendingStartForContainer: Bool = false,
        rowRunning: Bool = false,
        operationError: String? = nil,
        engineFailed: String? = nil,
        cancelled: Bool = false
    ) {
        self.busy = busy
        self.operationBusy = operationBusy
        self.dockerSyncing = dockerSyncing
        self.imageDownloadActive = imageDownloadActive
        self.localState = localState
        self.localError = localError
        self.hasDockerID = hasDockerID
        self.imageKnown = imageKnown
        self.imageTried = imageTried
        self.startRequested = startRequested
        self.isStarting = isStarting
        self.canStart = canStart
        self.pendingStartForContainer = pendingStartForContainer
        self.rowRunning = rowRunning
        self.operationError = operationError
        self.engineFailed = engineFailed
        self.cancelled = cancelled
    }
}

public enum ContainerStartAction: Equatable, Sendable {
    case wait
    case downloadImage
    case requestStart
    case done
    case fail(String)
    /// Запуск отменён пользователем: цикл выходит без ошибки и без повтора.
    case cancelled
}

/// Планировщик шагов запуска после создания контейнера.
public enum ContainerStartFlow {
    public static func next(_ snapshot: ContainerStartSnapshot) -> ContainerStartAction {
        let s = snapshot
        if s.rowRunning || s.localState == .running {
            return .done
        }
        if s.localState == nil {
            return .fail("Приложение не найдено")
        }
        if s.localState == .failed {
            return .fail(s.localError ?? s.operationError ?? "Приложение не создано")
        }
        if s.cancelled {
            return .cancelled
        }
        if s.busy || s.operationBusy || s.dockerSyncing || s.imageDownloadActive {
            return .wait
        }
        // Ошибка, не связанная с идущим запуском: показываем её, а не крутим
        // ожидание до таймаута.
        if let error = s.operationError, !s.isStarting, !s.pendingStartForContainer {
            return .fail(error)
        }
        if let engineFailed = s.engineFailed, !s.isStarting, !s.pendingStartForContainer {
            return .fail(engineFailed)
        }
        if !s.startRequested,
           !s.imageKnown, !s.hasDockerID, !s.imageTried {
            return .downloadImage
        }
        if !s.startRequested {
            return s.canStart ? .requestStart : .wait
        }
        if s.canStart, !s.isStarting {
            return .requestStart
        }
        return .wait
    }
}
