// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import XCTest
import CodecKit
import OCIKit
@testable import SteadCore

final class RegistrySearchTests: XCTestCase {
    /// Docker Hub отдаёт индекс только с amd64, ghcr на несуществующий
    /// репозиторий отвечает 401 без challenge.
    struct Amd64OnlyHubTransport: RegistryTransport {
        let manifest: Data

        init() {
            let digest = SHA256.hex(Data("amd64-only-manifest".utf8))
            let json = """
            {"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:\(digest)","size":123,"platform":{"architecture":"amd64","os":"linux"}}]}
            """
            manifest = Data(json.utf8)
        }

        func get(_ request: RegistryRequest) async throws -> RegistryResponse {
            let host = request.url.host ?? ""
            if host == "ghcr.io" {
                return RegistryResponse(status: 401, headers: [:], body: Data())
            }
            if request.url.path == "/v2/" || request.url.path == "/v2" {
                return RegistryResponse(status: 200, headers: [:], body: Data())
            }
            if request.url.path.contains("/manifests/") {
                return RegistryResponse(
                    status: 200,
                    headers: ["Content-Type": "application/vnd.oci.image.index.v1+json"],
                    body: manifest
                )
            }
            return RegistryResponse(status: 404, headers: [:], body: Data())
        }
    }

    func testUnsupportedPlatformWinsOverUnauthorizedFromOtherHost() async throws {
        let client = RegistryClient(transport: Amd64OnlyHubTransport())
        do {
            _ = try await RegistrySearch.resolve(
                reference: "mattipaksula/http-doom",
                orderedHosts: ["ghcr.io", "registry-1.docker.io"],
                client: client
            )
            XCTFail("amd64-only образ не должен считаться найденным")
        } catch let error as RegistryLookupError {
            guard case .unsupportedPlatform = error.error else {
                return XCTFail("ожидалась unsupportedPlatform, получено: \(error.error)")
            }
            XCTAssertEqual(error.host, "registry-1.docker.io")
            XCTAssertFalse(error.needsRegistrySignIn)
            XCTAssertFalse(error.description.contains("iPhone"))
            XCTAssertTrue(error.description.contains("устройства"))
        } catch {
            XCTFail("неожиданная ошибка: \(error)")
        }
    }

    func testUnsupportedPlatformDescriptionUsesDeviceTerminology() {
        let error = RegistryError.unsupportedPlatform("mattipaksula/http-doom:latest")
        XCTAssertEqual(
            error.description,
            "образ «mattipaksula/http-doom:latest»: нет версии для устройства (arm64)"
        )
        XCTAssertFalse(error.needsRegistrySignIn)
    }
}
