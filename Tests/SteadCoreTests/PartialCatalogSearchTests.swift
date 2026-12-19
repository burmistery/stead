import XCTest
@testable import SteadCore

final class PartialCatalogSearchTests: XCTestCase {
    final class FakeHTTP: CatalogHTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.withLock { _calls } }
        var fail = false
        var payload: Data
        var responder: ((String) -> Data?)?

        init(payload: Data) { self.payload = payload }

        func get(_ url: String) async throws -> Data {
            let snapshot = lock.withLock { () -> (failed: Bool, handler: ((String) -> Data?)?, fallback: Data) in
                _calls.append(url)
                return (fail, responder, payload)
            }
            if snapshot.failed { throw CatalogError.network("нет сети") }
            if let data = snapshot.handler?(url) { return data }
            return snapshot.fallback
        }
    }

    private func makeTemp() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-partial-search-\(UUID().uuidString)", isDirectory: true)
    }

    func testPartialSearchFindsItToolsInCacheAndRejectsTypos() async throws {
        let temp = makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }
        let empty = Data(#"{"count":0,"results":[]}"#.utf8)
        let http = FakeHTTP(payload: empty)
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let itTools = CatalogRepository(
            name: "it-tools",
            namespace: "corentinth",
            shortDescription: "Collection of handy online tools",
            pullCount: 1_000,
            starCount: 5
        )
        let nginx = CatalogRepository(
            name: "nginx",
            namespace: "library",
            shortDescription: "Official build of Nginx",
            pullCount: 100,
            starCount: 10,
            isOfficial: true
        )
        let notes = CatalogRepository(name: "it-notes", namespace: "acme", shortDescription: "Notes")
        let cache = CatalogCache(
            repositories: ["dev-tools": [itTools, nginx]],
            searches: ["old": [notes]],
            imageInfo: [
                "corentinth/it-tools:latest": CatalogImageInfo(
                    reference: "corentinth/it-tools:latest",
                    fullDescription: "It-tools full description",
                    description: "Collection of handy online tools",
                    pullCount: 1_200,
                    starCount: 6
                )
            ]
        )
        await client.writeCache(cache)

        let itResult = await client.search(query: "IT-")
        XCTAssertEqual(
            itResult.repositories.map(\.reference),
            ["corentinth/it-tools", "acme/it-notes"]
        )
        XCTAssertEqual(itResult.repositories.count, 2, "imageInfo не должен дублировать категорию")
        XCTAssertEqual(http.calls, [DockerHubCatalog.searchURL(query: "IT-")])
        XCTAssertFalse(itResult.offline)

        let ngi = await client.search(query: "ngi")
        XCTAssertEqual(ngi.repositories.map(\.reference), ["nginx"])

        let typo = await client.search(query: "ngynx")
        XCTAssertTrue(typo.repositories.isEmpty, "опечатки не исправляем: ngynx не находит nginx")

        let description = await client.search(query: "HANDY ONLINE")
        XCTAssertTrue(
            description.repositories.isEmpty,
            "поиск идёт только по имени образа (reference), описание и теглайн не совпадают"
        )

        let cached = await client.search(query: "IT-")
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(
            cached.repositories.map(\.reference),
            ["corentinth/it-tools", "acme/it-notes"]
        )
    }

    func testPartialSearchKeepsHubOrderAndPageTwoIsHubOnly() async throws {
        let temp = makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }
        let firstPayload = Data("""
        {"count":2,"results":[
          {"repo_name":"corentinth/it-tools","short_description":"Tools","pull_count":900,"star_count":10,"is_official":false},
          {"repo_name":"acme/it-notes","short_description":"Notes","pull_count":5,"star_count":1,"is_official":false}
        ]}
        """.utf8)
        let secondPayload = Data("""
        {"count":120,"page_size":50,"results":[
          {"repo_name":"acme/it-page2","short_description":"Second page","pull_count":1,"star_count":0,"is_official":false}
        ]}
        """.utf8)
        let http = FakeHTTP(payload: firstPayload)
        http.responder = { url in
            url.contains("page=2") ? secondPayload : firstPayload
        }
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let cache = CatalogCache(repositories: ["dev-tools": [
            CatalogRepository(name: "it-tools", namespace: "corentinth", shortDescription: "Tools", pullCount: 800),
            CatalogRepository(name: "it-widget", namespace: "alpha", shortDescription: "Widget", pullCount: 5),
            CatalogRepository(name: "it-tools", namespace: "zeta", shortDescription: "Tools", pullCount: 10),
        ]])
        await client.writeCache(cache)

        let first = await client.search(query: "it-")
        XCTAssertEqual(
            first.repositories.map(\.reference),
            ["corentinth/it-tools", "acme/it-notes", "zeta/it-tools", "alpha/it-widget"],
            "порядок Hub сохраняется, локальные совпадения дописываются без дублей"
        )
        let saved = await client.readCache()
        XCTAssertEqual(saved?.searches["it-"]?.map(\.reference), first.repositories.map(\.reference))

        let second = await client.search(query: "it-", page: 2)
        XCTAssertEqual(second.repositories.map(\.reference), ["acme/it-page2"])
        XCTAssertTrue(http.calls.last?.contains("page=2") ?? false)
    }

    func testPartialSearchFallbackStripsTrailingPunctuationOnce() async throws {
        let temp = makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }
        let empty = Data(#"{"count":0,"results":[]}"#.utf8)
        let fallbackPayload = Data("""
        {"count":2,"results":[
          {"repo_name":"bitnami/redis","short_description":"Redis","pull_count":1000,"star_count":5,"is_official":false},
          {"repo_name":"corentinth/it-tools","short_description":"Tools","pull_count":900,"star_count":10,"is_official":false}
        ]}
        """.utf8)
        let http = FakeHTTP(payload: empty)
        http.responder = { url in
            url.contains("query=it-") ? empty : fallbackPayload
        }
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)

        let result = await client.search(query: "it-")
        XCTAssertEqual(
            http.calls,
            [DockerHubCatalog.searchURL(query: "it-"), DockerHubCatalog.searchURL(query: "it")]
        )
        XCTAssertEqual(result.repositories.map(\.reference), ["corentinth/it-tools"])
        XCTAssertFalse(result.hasMore)
        XCTAssertFalse(result.offline)
    }

    func testPartialSearchOfflineUsesLocalMatches() async throws {
        let temp = makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }
        let http = FakeHTTP(payload: Data())
        http.fail = true
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        await client.writeCache(CatalogCache(repositories: [
            "dev-tools": [CatalogRepository(name: "it-tools", namespace: "corentinth")]
        ]))

        let result = await client.search(query: "it-")
        XCTAssertTrue(result.offline)
        XCTAssertTrue(result.fromCache)
        XCTAssertEqual(result.repositories.map(\.reference), ["corentinth/it-tools"])
        XCTAssertNotNil(result.error)
    }

    func testSearchMatchesOnlyReferenceAndFiltersHubDescriptionMatches() async throws {
        let temp = makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }
        let payload = Data("""
        {"count":3,"results":[
          {"repo_name":"acme/notes","short_description":"it-tools helper and dashboard","pull_count":500,"star_count":5,"is_official":false},
          {"repo_name":"corentinth/it-tools","short_description":"Collection of handy online tools","pull_count":900,"star_count":10,"is_official":false},
          {"repo_name":"acme/it-notes","short_description":"Notes","pull_count":5,"star_count":1,"is_official":false}
        ]}
        """.utf8)
        let http = FakeHTTP(payload: payload)
        let client = DockerHubCatalogClient(cacheURL: DockerHubCatalog.cacheFileURL(root: temp), http: http)
        let cache = CatalogCache(
            repositories: [
                "dev-tools": [
                    CatalogRepository(
                        name: "toolbox",
                        namespace: "acme",
                        shortDescription: "it-tools helper",
                        pullCount: 100
                    ),
                    CatalogRepository(name: "it-tools", namespace: "corentinth", pullCount: 50),
                ]
            ],
            searches: [
                "old": [
                    CatalogRepository(
                        name: "notes",
                        namespace: "acme",
                        shortDescription: "it-tools descriptions must not match",
                        pullCount: 10
                    )
                ]
            ],
            imageInfo: [
                "corentinth/it-tools:latest": CatalogImageInfo(
                    reference: "corentinth/it-tools:latest",
                    fullDescription: "it-tools in full description",
                    description: "it-tools helper"
                )
            ]
        )
        await client.writeCache(cache)

        let result = await client.search(query: "it-")
        XCTAssertEqual(
            result.repositories.map(\.reference),
            ["corentinth/it-tools", "acme/it-notes"],
            "в выдаче только совпадения по reference; описание/теглайн и кэш описаний не дают карточек"
        )

        let byDescription = await client.search(query: "helper")
        XCTAssertTrue(
            byDescription.repositories.isEmpty,
            "Docker Hub вернул acme/notes по описанию, но reference его не содержит — карточка отброшена"
        )
        let cachedDescription = await client.search(query: "descriptions")
        XCTAssertTrue(cachedDescription.repositories.isEmpty)
    }
}
