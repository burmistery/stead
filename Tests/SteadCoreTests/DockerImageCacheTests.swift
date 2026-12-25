// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
import DockerAPIKit
@testable import SteadCore

final class DockerImageCacheTests: XCTestCase {
    private func image(_ references: [String], id: String) -> DockerImage {
        DockerImage(references: references, id: id, sizeBytes: 1024, created: 0)
    }

    func testRemovingByReferenceDropsDeletedImageOnly() {
        let cache = [
            image(["kasmweb/doom:1.18.0"], id: "sha256:a1"),
            image(["amir20/dozzle:latest"], id: "sha256:a2"),
        ]
        let kept = DockerImageCache.removing(
            cache,
            ids: [],
            references: ["kasmweb/doom:1.18.0"]
        )
        XCTAssertEqual(kept.map(\.id), ["sha256:a2"])
    }

    func testRemovingComparesReferencesLikeDocker() {
        let cache = [
            image(["itzg/minecraft-server"], id: "sha256:b1"),
            image(["amir20/dozzle:latest"], id: "sha256:b2"),
        ]
        // `itzg/minecraft-server` и `itzg/minecraft-server:latest` — одна ссылка.
        let kept = DockerImageCache.removing(
            cache,
            ids: [],
            references: ["itzg/minecraft-server:latest"]
        )
        XCTAssertEqual(kept.map(\.id), ["sha256:b2"])
    }

    func testRemovingByIDDropsImageWithSeveralReferences() {
        let cache = [
            image(["portainer/portainer-ce:lts", "portainer/portainer-ce:latest"], id: "sha256:c1"),
            image(["amir20/dozzle:latest"], id: "sha256:c2"),
        ]
        let kept = DockerImageCache.removing(cache, ids: ["sha256:c1"], references: [])
        XCTAssertEqual(kept.map(\.id), ["sha256:c2"])
    }

    func testRemovingWithNothingToRemoveKeepsCache() {
        let cache = [image(["amir20/dozzle:latest"], id: "sha256:d1")]
        XCTAssertEqual(DockerImageCache.removing(cache, ids: [], references: []), cache)
        XCTAssertEqual(
            DockerImageCache.removing(cache, ids: [], references: ["nginx:latest"]),
            cache
        )
    }
}
