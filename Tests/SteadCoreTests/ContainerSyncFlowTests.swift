import XCTest
@testable import SteadCore

final class ContainerSyncFlowTests: XCTestCase {
    /// Полная синхронизация (запуск ВМ, удаление образа, «образ готов») не
    /// скачивает образы: pending-запись без образа в Docker остаётся ждать ▶.
    func testFullSyncDoesNotPullMissingImage() {
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(imageExistsInDocker: false, explicitStart: false),
            .wait
        )
    }

    /// Явный запуск (▶ / запуск группы) скачивает отсутствующий образ.
    func testExplicitStartPullsMissingImage() {
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(imageExistsInDocker: false, explicitStart: true),
            .prepareImage
        )
    }

    /// Если образ уже в Docker, контейнер создаётся в обеих ветках без pull.
    func testCreatesContainerWhenImageIsAlreadyInDocker() {
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(imageExistsInDocker: true, explicitStart: false),
            .create
        )
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(imageExistsInDocker: true, explicitStart: true),
            .create
        )
    }

    /// Образ уже скачан на устройство в OCI-расклад и при явном запуске
    /// повторно из реестра не тянется: движок раскладывает готовый образ.
    func testExplicitStartUsesImageSavedOnDeviceWithoutSecondPull() {
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(
                imageExistsInDocker: false,
                imageSavedOnDevice: true,
                explicitStart: true
            ),
            .layoutOnDevice
        )
    }

    /// Образ, скачанный на устройство, при полной синхронизации так же ждёт:
    /// раскладка в containerd — только по явному запуску или при выключении ВМ.
    func testFullSyncDoesNotLayoutSavedImage() {
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(
                imageExistsInDocker: false,
                imageSavedOnDevice: true,
                explicitStart: false
            ),
            .wait
        )
    }

    /// Сохранённый образ не отменяет главное правило: если образа в Docker нет
    /// и на устройстве его нет, явный запуск по-прежнему скачивает его.
    func testExplicitStartPullsWhenImageIsNotSavedOnDevice() {
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(
                imageExistsInDocker: false,
                imageSavedOnDevice: false,
                explicitStart: true
            ),
            .prepareImage
        )
    }

    /// Живой Docker авторитетнее расклада: если образ уже в Docker, контейнер
    /// создаётся, даже когда копия лежит и в OCI-раскладе.
    func testDockerImageWinsOverSavedOnDevice() {
        XCTAssertEqual(
            ContainerSyncFlow.pendingImageAction(
                imageExistsInDocker: true,
                imageSavedOnDevice: true,
                explicitStart: true
            ),
            .create
        )
    }
}
