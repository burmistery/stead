import Foundation

/// Откуда пришёл готовый Docker: из золотого снапшота или с холодной загрузки.
public enum ReadySource: String, Sendable, Equatable {
    case golden
    case cold
}

public enum EnginePhase: String, Sendable, Equatable {
    case idle
    case preparing
    case restoring
    case booting
    case waitingDocker
    case savingGolden
    case ready
    case failed
}

/// Индикатор для интерфейса (цвет/вид точки).
public enum Indicator: String, Sendable, Equatable {
    case idle
    case busy
    case ready
    case failed
}

/// Чистое состояние движка для экрана: фаза, подробность, источник готовности.
public struct EngineStatus: Equatable, Sendable {
    public var phase: EnginePhase
    public var detail: String
    public var source: ReadySource?
    public var dockerPort: UInt16

    public init(
        phase: EnginePhase = .idle,
        detail: String = "",
        source: ReadySource? = nil,
        dockerPort: UInt16 = EngineStatus.defaultDockerPort
    ) {
        self.phase = phase
        self.detail = detail
        self.source = source
        self.dockerPort = dockerPort
    }

    public static let defaultDockerPort: UInt16 = SteadConfig.Ports.hostDocker
    /// Порт QMP-монитора QEMU: всегда следующий за Docker-портом.
    public static var defaultMonitorPort: UInt16 { SteadConfig.Ports.hostMonitor }

    public var isReady: Bool { phase == .ready }

    /// Первичный холодный запуск: однократная подготовка системного снимка,
    /// после которой ядро останавливается и не запускается автоматически.
    public var isFirstRunSetup: Bool {
        phase == .booting || phase == .savingGolden
    }

    /// Пересоздание системного снимка завершено: движок или готов
    /// (`.ready`), или холодный запуск снял снимок и выключил ВМ (`.idle`).
    public var isGoldenRecreateComplete: Bool {
        phase == .idle || phase == .ready
    }

    public var isBusy: Bool {
        switch phase {
        case .preparing, .restoring, .booting, .waitingDocker, .savingGolden:
            return true
        case .idle, .ready, .failed:
            return false
        }
    }

    public var indicator: Indicator {
        switch phase {
        case .idle: return .idle
        case .preparing, .restoring, .booting, .waitingDocker, .savingGolden: return .busy
        case .ready: return .ready
        case .failed: return .failed
        }
    }

    public var title: String {
        switch phase {
        case .idle: return "Ядро выключено"
        case .preparing: return "Подготовка"
        case .restoring: return "Запускаю ядро"
        case .booting: return "Первичная настройка"
        case .waitingDocker: return "Запускаю ядро"
        case .savingGolden: return "Готовлю быстрый запуск"
        case .ready: return "Ядро готово"
        case .failed: return "Ошибка"
        }
    }

    public mutating func markReady(_ source: ReadySource) {
        phase = .ready
        self.source = source
        detail = ""
    }

    public mutating func fail(_ reason: String) {
        phase = .failed
        detail = reason
    }
}
