import XCTest
import DockerAPIKit
import OCIKit
@testable import SteadCore

final class OwnerFeedbackDec20Tests: XCTestCase {
    // MARK: 1. ID вместо имени

    func testDockerNamingUsesFreeNameAndFallsBackToID() {
        XCTAssertEqual(
            DockerContainerNaming.uniqueName(base: "web", localID: "abc12345", taken: ["other"]),
            "web"
        )
        let fallback = DockerContainerNaming.uniqueName(
            base: "web",
            localID: "A1B2C3D4-0000",
            taken: ["web"]
        )
        XCTAssertEqual(fallback, "web-a1b2c3d4")
        let second = DockerContainerNaming.uniqueName(
            base: "web",
            localID: "ffff0000-0000",
            taken: ["web", fallback]
        )
        XCTAssertEqual(second, "web-ffff0000")
        XCTAssertNotEqual(second, fallback)
        XCTAssertEqual(DockerContainerNaming.normalized("/web"), "web")

        let longBase = String(repeating: "a", count: 64)
        let shortened = DockerContainerNaming.uniqueName(
            base: longBase,
            localID: "abcdef12",
            taken: [longBase]
        )
        XCTAssertLessThanOrEqual(shortened.count, DockerContainerNaming.maxLength)
        XCTAssertTrue(shortened.hasSuffix("-abcdef12"))
        XCTAssertEqual(
            DockerContainerNaming.uniqueName(base: "  ", localID: "abc", taken: []),
            "container"
        )
    }

    func testTwoContainersMayShareNameWithDistinctDockerIDs() {
        let local1 = LocalContainer(
            id: "local-1",
            name: "web",
            imageReference: "nginx:alpine",
            dockerID: "cid-1",
            state: .running
        )
        let local2 = LocalContainer(
            id: "local-2",
            name: "web",
            imageReference: "nginx:alpine",
            dockerID: "cid-2",
            state: .running
        )
        let docker = [
            DockerContainer(
                id: "cid-1",
                names: ["/web"],
                image: "nginx:alpine",
                state: "running",
                status: "Up 1 minute",
                ports: []
            ),
            DockerContainer(
                id: "cid-2",
                names: ["/web-0002abcd"],
                image: "nginx:alpine",
                state: "running",
                status: "Up 10 seconds",
                ports: []
            ),
        ]
        let rows = CatalogMerge.containers(local: [local1, local2], docker: docker, dockerKnown: true)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.compactMap(\.localID)), ["local-1", "local-2"])
        for row in rows {
            XCTAssertEqual(row.displayName, "web")
            XCTAssertTrue(row.isRunning)
            if row.localID == "local-1" {
                XCTAssertEqual(row.dockerID, "cid-1")
            } else {
                XCTAssertEqual(row.dockerID, "cid-2")
            }
        }
    }

    func testRenameToOccupiedNameKeepsBothRecords() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-rename-dup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalStore(root: root)
        var list = [
            LocalContainer(id: "local-1", name: "web", imageReference: "nginx:alpine", state: .created),
            LocalContainer(id: "local-2", name: "api", imageReference: "nginx:alpine", state: .created),
        ]
        try store.saveContainers(list)
        list[1].name = "web"
        try store.saveContainers(list)
        let reloaded = try store.containers()
        XCTAssertEqual(reloaded.map(\.name), ["web", "web"])
        XCTAssertEqual(Set(reloaded.map(\.id)), ["local-1", "local-2"])
    }

    func testReconcileDoesNotAdoptAmbiguousDuplicateNames() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-reconcile-dup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalStore(root: root)
        try store.saveContainers([
            LocalContainer(id: "local-1", name: "web", imageReference: "nginx:alpine", state: .pending),
            LocalContainer(id: "local-2", name: "web", imageReference: "nginx:alpine", state: .pending),
        ])
        let result = try store.reconcileContainers(
            withDockerIDs: ["cid-1", "cid-2"],
            namesByID: ["cid-1": ["/web"], "cid-2": ["/web-0002"]]
        )
        XCTAssertFalse(result.changed)
        let reloaded = try store.containers()
        XCTAssertTrue(reloaded.allSatisfy { $0.dockerID == nil })
        XCTAssertTrue(reloaded.allSatisfy { $0.isPending })
    }

    func testImportRecipeWithOccupiedNameCreatesNewID() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-import-dup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalStore(root: root)
        let existing = LocalContainer(
            id: "existing-id",
            name: "web",
            imageReference: "nginx:1.27",
            state: .created
        )
        try store.saveContainers([existing])
        let original = LocalContainer(
            id: "source-id",
            name: "web",
            imageReference: "nginx:1.27",
            labels: ["stead.scheme": "https"]
        )
        let text = try ContainerRecipe(container: original).encode()
        let recipe = try ContainerRecipe.parse(from: text)
        let imported = recipe.makeLocalContainers().containers
        XCTAssertEqual(imported.count, 1)
        XCTAssertEqual(imported[0].name, "web")
        XCTAssertNotEqual(imported[0].id, existing.id)
        XCTAssertEqual(imported[0].labels["stead.scheme"], "https")
        var list = try store.containers()
        list.append(contentsOf: imported)
        try store.saveContainers(list)
        let reloaded = try store.containers()
        XCTAssertEqual(reloaded.filter { $0.name == "web" }.count, 2)
        XCTAssertEqual(Set(reloaded.map(\.id)).count, 2)
    }

    // MARK: 2. Смена образа

    func testContainerEditFlowPreparesMissingImageBeforeRemovingOldContainer() {
        let snapshot = ContainerEditSnapshot(
            oldImage: "nginx:1.27",
            newImage: "nginx:1.28",
            imageAvailable: false,
            dockerReady: true,
            hasOldDockerContainer: true,
            wasRunning: true
        )
        XCTAssertEqual(ContainerEditFlow.next(snapshot), .prepareImageInDocker)
        var offline = snapshot
        offline.dockerReady = false
        XCTAssertEqual(ContainerEditFlow.next(offline), .downloadImageOnPhone)

        // Ошибка подготовки: старый контейнер не снимаем и не перезапускаем.
        XCTAssertFalse(ContainerEditFlow.canApplyEdit(preparationSucceeded: false))
        XCTAssertFalse(ContainerEditFlow.shouldRestartAfterEdit(wasRunning: true, preparationSucceeded: false))
        XCTAssertTrue(ContainerEditFlow.shouldRestartAfterEdit(wasRunning: true, preparationSucceeded: true))
        XCTAssertFalse(ContainerEditFlow.shouldRestartAfterEdit(wasRunning: false, preparationSucceeded: true))

        var available = snapshot
        available.imageAvailable = true
        XCTAssertEqual(ContainerEditFlow.next(available), .replaceOldContainer)
        var unchanged = snapshot
        unchanged.newImage = "nginx:1.27"
        unchanged.imageAvailable = false
        XCTAssertEqual(ContainerEditFlow.next(unchanged), .replaceOldContainer)
        var vmOff = snapshot
        vmOff.dockerReady = false
        vmOff.newImage = "nginx:1.27"
        XCTAssertEqual(ContainerEditFlow.next(vmOff), .saveLocallyAndQueueDelete)
    }

    // MARK: 3. Запуск при скачивающемся образе

    func testImageDownloadStateBlocksStartUntilFinished() {
        var active = ImageDownloadState.started("nginx")
        XCTAssertTrue(ImageDownloadState.isDownloading("nginx:latest", in: active))
        XCTAssertTrue(ImageDownloadState.isDownloading("docker.io/library/nginx", in: active))
        XCTAssertFalse(ImageDownloadState.isDownloading("it-tools", in: active))
        // Гейт canStartContainer: пока образ качается, запуск недоступен.
        XCTAssertTrue(ImageDownloadState.isDownloading("nginx:latest", in: active))

        ImageDownloadState.finish("nginx:latest", active: &active)
        XCTAssertFalse(ImageDownloadState.isDownloading("nginx", in: active))
        // После готовности образа запуск снова доступен.
        XCTAssertTrue(active.isEmpty)

        ImageDownloadState.add("kasmweb/doom:1.18.0", active: &active)
        ImageDownloadState.add("kasmweb/doom:1.18.0", active: &active)
        XCTAssertEqual(active, ["kasmweb/doom:1.18.0"])
        ImageDownloadState.clear(active: &active)
        XCTAssertTrue(active.isEmpty)
    }

    // MARK: 5. Метка stead.scheme

    func testRecipeAndClonePreserveSteadSchemeLabel() throws {
        let source = LocalContainer(
            id: "local-1",
            name: "web",
            imageReference: "nginx:1.27",
            labels: ["stead.name": "Web", "stead.scheme": "https", "stead.port": "8080"]
        )
        let recipe = ContainerRecipe(container: source)
        XCTAssertEqual(recipe.containers[0].labels["stead.scheme"], "https")
        let text = try recipe.encode()
        let parsed = try ContainerRecipe.parse(from: text)
        let imported = parsed.makeLocalContainers().containers[0]
        XCTAssertEqual(imported.labels["stead.scheme"], "https")
        XCTAssertEqual(imported.labels["stead.port"], "8080")

        let cloned = ContainerCloneRules.clonedLabels(
            source.labels,
            sourceName: source.name,
            cloneName: "web-1"
        )
        XCTAssertEqual(cloned["stead.scheme"], "https")
        XCTAssertEqual(cloned["stead.port"], "8080")
        XCTAssertEqual(cloned["stead.name"], "Web-1")
    }

    // MARK: 6. Отменённые запросы не выглядят ошибкой

    func testCatalogCancellationIsReadableAndNotAnError() {
        XCTAssertTrue(CatalogError.network("отменено").isCancellation)
        XCTAssertTrue(CatalogError.network("NSURLErrorCancelled").isCancellation)
        XCTAssertEqual(CatalogError.network("отменено").description, "запрос отменён")
        XCTAssertFalse(CatalogError.network("HTTP 503").isCancellation)
        XCTAssertEqual(CatalogError.network("HTTP 503").description, "сеть каталога: HTTP 503")
    }

    // MARK: 4. Теги при отсутствующем теге

    @MainActor
    func testImageInfoMissingTagStillReturnsTagsAndCachesThem() async throws {
        final class RoutingHTTP: CatalogHTTPClient, @unchecked Sendable {
            var routes: [String: Data] = [:]
            private var calls: [String] = []
            private let lock = NSLock()
            func get(_ url: String) async throws -> Data {
                lock.withLock { calls.append(url) }
                if let data = routes[url] { return data }
                throw CatalogError.network("HTTP 404")
            }
            func callCount() -> Int {
                lock.withLock { calls.count }
            }
        }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-catalog-missing-tag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let repoURL = "https://hub.docker.com/v2/repositories/kasmweb/doom/"
        let tagsURL = DockerHubCatalog.repositoryTagsURL(owner: "kasmweb", name: "doom")
        let repoJSON = """
        {"name":"doom","namespace":"kasmweb","description":"Doom","full_description":"DOOM",
         "pull_count":10,"star_count":2,"last_updated":"2026-12-14T19:52:22.854967Z","is_automated":false}
        """
        let tagsJSON = """
        {"count":2,"results":[
          {"name":"1.18.0","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","full_size":100},
          {"name":"develop","digest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","full_size":200}
        ]}
        """
        let http = RoutingHTTP()
        http.routes[repoURL] = Data(repoJSON.utf8)
        http.routes[tagsURL] = Data(tagsJSON.utf8)
        // /tags/latest/ отвечает 404 — тега нет, но список тегов получен.
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)

        let result = await client.imageInfo(reference: "kasmweb/doom:latest")
        let info = try XCTUnwrap(result.info)
        XCTAssertNil(result.error)
        XCTAssertEqual(info.tags.map(\.name), ["1.18.0", "develop"])
        XCTAssertEqual(info.tagCount, 2)
        XCTAssertNil(info.digest)
        let cachedInfo = await client.readCache()?.imageInfo["kasmweb/doom:latest"]
        XCTAssertNotNil(cachedInfo)
        XCTAssertEqual(cachedInfo?.tags.map(\.name), ["1.18.0", "develop"])

        // Повторное открытие берёт карточку с тегами из кэша, без сети.
        let callsBefore = http.callCount()
        let cached = await client.imageInfo(reference: "kasmweb/doom:latest")
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(cached.info?.tags.map(\.name), ["1.18.0", "develop"])
        XCTAssertEqual(http.callCount(), callsBefore)
    }

    @MainActor
    func testImageInfoTagsFailureIsNotCachedAsEmpty() async throws {
        final class FailingTagsHTTP: CatalogHTTPClient, @unchecked Sendable {
            var routes: [String: Data] = [:]
            private var calls = 0
            private let lock = NSLock()
            func get(_ url: String) async throws -> Data {
                lock.withLock { calls += 1 }
                if let data = routes[url] { return data }
                throw CatalogError.network("HTTP 503")
            }
            func callCount() -> Int {
                lock.withLock { calls }
            }
        }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-catalog-tags-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let repoURL = "https://hub.docker.com/v2/repositories/kasmweb/doom/"
        let http = FailingTagsHTTP()
        http.routes[repoURL] = Data("""
        {"name":"doom","namespace":"kasmweb","description":"Doom","full_description":"DOOM",
         "pull_count":10,"star_count":2,"is_automated":false}
        """.utf8)
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let first = await client.imageInfo(reference: "kasmweb/doom:latest")
        XCTAssertNotNil(first.info)
        XCTAssertNotNil(first.error)
        XCTAssertTrue(first.info?.tags.isEmpty ?? false)
        let cachedFailure = await client.readCache()?.imageInfo["kasmweb/doom:latest"]
        XCTAssertNil(cachedFailure)

        let countAfterFirst = http.callCount()
        _ = await client.imageInfo(reference: "kasmweb/doom:latest")
        XCTAssertEqual(http.callCount(), countAfterFirst * 2, "неудачу не кэшируем, повтор снова идёт в сеть")
    }
}

/// Теги больших репозиториев (Envoy/Cilium), короткий таймаут и повтор при 429.
final class DockerHubImageTagsStabilityTests: XCTestCase {
    final class RoutingHTTP: CatalogHTTPClient, @unchecked Sendable {
        var routes: [String: Data] = [:]
        var rateLimitedOnce: Set<String> = []
        private var calls: [String] = []
        private let lock = NSLock()

        func get(_ url: String) async throws -> Data {
            let attempt: (Int, Bool, Data?) = lock.withLock {
                calls.append(url)
                let count = calls.filter { $0 == url }.count
                let limited = rateLimitedOnce.contains(url) && count == 1
                return (count, limited, routes[url])
            }
            if attempt.1 { throw CatalogError.network("HTTP 429") }
            if let data = attempt.2 { return data }
            throw CatalogError.network("HTTP 404")
        }

        func callCount(for url: String) -> Int {
            lock.withLock { calls.filter { $0 == url }.count }
        }

        func allCalls() -> [String] { lock.withLock { calls } }
    }

    final class SlowTagsHTTP: CatalogHTTPClient, @unchecked Sendable {
        let repoURL: String
        let repoData: Data
        init(repoURL: String, repoData: Data) {
            self.repoURL = repoURL
            self.repoData = repoData
        }
        func get(_ url: String) async throws -> Data {
            if url == repoURL { return repoData }
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CatalogError.network("HTTP 504")
        }
    }

    private func repoJSON(name: String, namespace: String) -> Data {
        Data("""
        {"name":"\(name)","namespace":"\(namespace)","description":"desc",
         "full_description":"full","pull_count":10,"star_count":2,
         "last_updated":"2026-12-14T19:52:22.854967Z","is_automated":false}
        """.utf8)
    }

    private func tempCacheURL(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-catalog-\(tag)-\(UUID().uuidString)")
            .appendingPathComponent("cache.json")
    }

    func testEnvoyHugeTagsUsesNamedProbeAndPutsReleaseFirst() async throws {
        let cacheURL = tempCacheURL("envoy")
        defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
        let repoURL = "https://hub.docker.com/v2/repositories/envoyproxy/envoy/"
        let tagsURL = DockerHubCatalog.repositoryTagsURL(owner: "envoyproxy", name: "envoy")
        let latestProbeURL = DockerHubCatalog.repositoryTagsURL(
            owner: "envoyproxy", name: "envoy", nameFilter: "latest"
        )
        let stableProbeURL = DockerHubCatalog.repositoryTagsURL(
            owner: "envoyproxy", name: "envoy", nameFilter: "stable"
        )
        let baseTags = """
        {"count":85006,"results":[
          {"name":"debug-dev-2e7d9f","digest":"sha256:01","full_size":1},
          {"name":"tools-dev-2e7d9f","digest":"sha256:02","full_size":1},
          {"name":"contrib-debug-dev-2e7d9f","digest":"sha256:03","full_size":1},
          {"name":"distroless-dev-2e7d9f","digest":"sha256:04","full_size":1}
        ]}
        """
        let probeTags = """
        {"count":140,"results":[
          {"name":"tools-v1.40-latest","digest":"sha256:11","full_size":1},
          {"name":"distroless-v1.40-latest","digest":"sha256:12","full_size":1},
          {"name":"debug-v1.40-latest","digest":"sha256:13","full_size":1},
          {"name":"contrib-debug-v1.40-latest","digest":"sha256:14","full_size":1},
          {"name":"contrib-v1.40-latest","digest":"sha256:15","full_size":1},
          {"name":"v1.40.2","digest":"sha256:16","full_size":1},
          {"name":"v1.40-latest","digest":"sha256:17","full_size":1},
          {"name":"v1.39-latest","digest":"sha256:18","full_size":1}
        ]}
        """
        let http = RoutingHTTP()
        http.routes[repoURL] = repoJSON(name: "envoy", namespace: "envoyproxy")
        http.routes[tagsURL] = Data(baseTags.utf8)
        http.routes[latestProbeURL] = Data(probeTags.utf8)
        let client = DockerHubCatalogClient(
            cacheURL: cacheURL, http: http, tagTimeout: 1, retryDelay: 0
        )

        let result = await client.imageInfo(reference: "envoyproxy/envoy")
        let info = try XCTUnwrap(result.info)
        XCTAssertNil(result.error)
        XCTAssertEqual(http.callCount(for: latestProbeURL), 1)
        XCTAssertEqual(http.callCount(for: stableProbeURL), 1, "стабильная ветка тоже проверяется")
        XCTAssertEqual(info.tagCount, 85006)
        let names = info.tags.map(\.name)
        XCTAssertEqual(names.first, "v1.40-latest")
        XCTAssertTrue(names.contains("v1.40.2"))
        XCTAssertTrue(names.contains("v1.39-latest"))
        XCTAssertFalse(names.contains { $0.contains("debug-dev") })
        XCTAssertFalse(names.contains { $0.hasPrefix("tools-") || $0.hasPrefix("contrib-") || $0.hasPrefix("distroless-") })

        // Повторное открытие берёт карточку из кэша — сеть не нужна.
        let cached = await client.imageInfo(reference: "envoyproxy/envoy")
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(cached.info?.tags.first?.name, "v1.40-latest")
        XCTAssertEqual(http.callCount(for: latestProbeURL), 1)
    }

    func testCiliumTagsFilterArtifactsAndPutStableAndReleasesFirst() async throws {
        let cacheURL = tempCacheURL("cilium")
        defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
        let repoURL = "https://hub.docker.com/v2/repositories/cilium/cilium/"
        let tagsURL = DockerHubCatalog.repositoryTagsURL(owner: "cilium", name: "cilium")
        let tagsJSON = """
        {"count":876,"results":[
          {"name":"stable","digest":"sha256:01","full_size":1},
          {"name":"v1.20.6","digest":"sha256:02","full_size":1},
          {"name":"sha256-f0c260e30ef97ce3e45e833e702ab47efbbb1dadd0a394969c0a65553e98fefb.sbom","digest":"sha256:03","full_size":1},
          {"name":"v1.19.12","digest":"sha256:04","full_size":1},
          {"name":"v1.21.0-pre.5","digest":"sha256:05","full_size":1},
          {"name":"v1.18.18","digest":"sha256:06","full_size":1},
          {"name":"v1.20.5","digest":"sha256:07","full_size":1},
          {"name":"sha256-abc.sig","digest":"sha256:08","full_size":1},
          {"name":"sha256-def.att","digest":"sha256:09","full_size":1}
        ]}
        """
        let http = RoutingHTTP()
        http.routes[repoURL] = repoJSON(name: "cilium", namespace: "cilium")
        http.routes[tagsURL] = Data(tagsJSON.utf8)
        let client = DockerHubCatalogClient(
            cacheURL: cacheURL, http: http, tagTimeout: 1, retryDelay: 0
        )

        let result = await client.imageInfo(reference: "cilium/cilium")
        let info = try XCTUnwrap(result.info)
        XCTAssertNil(result.error)
        XCTAssertEqual(
            info.tags.map(\.name),
            ["stable", "v1.20.6", "v1.20.5", "v1.19.12", "v1.18.18", "v1.21.0-pre.5"]
        )
        XCTAssertFalse(info.tags.contains { $0.name.contains("sha256-") || $0.name.hasSuffix(".sbom") || $0.name.hasSuffix(".sig") || $0.name.hasSuffix(".att") })
        XCTAssertEqual(http.allCalls().count, 3, "обычный репозиторий не шлёт дополнительные name= запросы")

        let parsed = try DockerHubCatalog.parseImageTagsResponse(data: Data(tagsJSON.utf8))
        XCTAssertEqual(parsed.tags.map(\.name).first, "stable")
        XCTAssertFalse(parsed.tags.contains { DockerHubCatalog.isArtifactImageTag($0.name) })
    }

    func testImageInfoReturnsDescriptionWhenTagsHang() async throws {
        let cacheURL = tempCacheURL("slow-tags")
        defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
        let repoURL = "https://hub.docker.com/v2/repositories/library/nginx/"
        let http = SlowTagsHTTP(
            repoURL: repoURL,
            repoData: repoJSON(name: "nginx", namespace: "library")
        )
        let client = DockerHubCatalogClient(
            cacheURL: cacheURL, http: http, tagTimeout: 0.08, retryDelay: 0
        )
        let started = Date()
        let result = await client.imageInfo(reference: "nginx:latest")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 1.5, "зависшие теги не должны держать карточку 15 секунд")
        let info = try XCTUnwrap(result.info)
        XCTAssertEqual(info.description, "desc")
        XCTAssertTrue(info.tags.isEmpty)
        XCTAssertFalse(result.offline)
        XCTAssertNotNil(result.error)
    }

    func testImageInfoRetriesTagsOn429() async throws {
        let cacheURL = tempCacheURL("429")
        defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
        let repoURL = "https://hub.docker.com/v2/repositories/library/nginx/"
        let tagsURL = DockerHubCatalog.repositoryTagsURL(owner: "library", name: "nginx")
        let tagsJSON = """
        {"count":2,"results":[
          {"name":"latest","digest":"sha256:01","full_size":1},
          {"name":"1.27","digest":"sha256:02","full_size":1}
        ]}
        """
        let http = RoutingHTTP()
        http.routes[repoURL] = repoJSON(name: "nginx", namespace: "library")
        http.routes[tagsURL] = Data(tagsJSON.utf8)
        http.rateLimitedOnce.insert(tagsURL)
        let client = DockerHubCatalogClient(
            cacheURL: cacheURL, http: http, tagTimeout: 1, retryDelay: 0
        )

        let result = await client.imageInfo(reference: "nginx:latest")
        XCTAssertEqual(http.callCount(for: tagsURL), 2)
        let info = try XCTUnwrap(result.info)
        XCTAssertNil(result.error)
        XCTAssertEqual(info.tags.map(\.name), ["latest", "1.27"])
    }
}
