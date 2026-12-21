// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ImageDownloadConcurrencyTests: XCTestCase {
    func testWaitsOnlyForSameImageDownload() {
        let active = ImageDownloadState.started("nextcloud")
        XCTAssertTrue(
            ImageDownloadConcurrency.waitsForImageDownload(
                reference: "nextcloud:latest",
                activeDownloads: active,
                offlineDownloadActive: true,
                imageKnown: true,
                hasDockerID: true
            ),
            "запуск контейнера с тем же образом ждёт окончания его скачивания"
        )
        XCTAssertFalse(
            ImageDownloadConcurrency.waitsForImageDownload(
                reference: "redis:7",
                activeDownloads: active,
                offlineDownloadActive: true,
                imageKnown: true,
                hasDockerID: true
            ),
            "другой контейнер с готовым образом запускается во время скачивания"
        )
    }

    func testMissingImageWaitsForAnotherOfflineDownload() {
        XCTAssertTrue(
            ImageDownloadConcurrency.waitsForImageDownload(
                reference: "redis:7",
                activeDownloads: ImageDownloadState.started("nextcloud"),
                offlineDownloadActive: true,
                imageKnown: false,
                hasDockerID: false
            ),
            "новый контейнер без образа ждёт окончания текущего скачивания"
        )
        XCTAssertFalse(
            ImageDownloadConcurrency.waitsForImageDownload(
                reference: "redis:7",
                activeDownloads: ImageDownloadState.started("nextcloud"),
                offlineDownloadActive: false,
                imageKnown: false,
                hasDockerID: false
            ),
            "если скачивания на устройстве нет, запуск идёт обычным путём"
        )
        XCTAssertFalse(
            ImageDownloadConcurrency.waitsForImageDownload(
                reference: "redis:7",
                activeDownloads: ImageDownloadState.started("nextcloud"),
                offlineDownloadActive: true,
                imageKnown: false,
                hasDockerID: true
            ),
            "контейнер, уже созданный в Docker, не ждёт чужого скачивания"
        )
    }
}
