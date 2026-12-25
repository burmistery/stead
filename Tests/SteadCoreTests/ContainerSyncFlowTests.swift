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
}
