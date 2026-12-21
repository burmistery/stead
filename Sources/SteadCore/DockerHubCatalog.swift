// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Категория каталога Docker Hub: `id` — `slug` с `/v2/categories/`,
/// `title` — человекочитаемое имя, `query` — запасной поисковый запрос.
public struct CatalogCategory: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var query: String

    public init(id: String, title: String, query: String) {
        self.id = id
        self.title = title
        self.query = query
    }
}

/// Карточка образа из каталога Docker Hub.
public struct CatalogRepository: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var namespace: String
    public var shortDescription: String
    public var pullCount: Int64
    public var starCount: Int
    public var isOfficial: Bool
    public var isAutomated: Bool

    public var id: String { fullName }
    public var fullName: String {
        if isOfficial && !name.contains("/") { return name }
        return namespace.isEmpty ? name : "\(namespace)/\(name)"
    }
    /// Ссылка для скачивания (официальный образ — `nginx`, иначе `owner/name`).
    public var reference: String { fullName }

    public init(
        name: String,
        namespace: String = "",
        shortDescription: String = "",
        pullCount: Int64 = 0,
        starCount: Int = 0,
        isOfficial: Bool = false,
        isAutomated: Bool = false
    ) {
        self.name = name
        self.namespace = namespace
        self.shortDescription = shortDescription
        self.pullCount = pullCount
        self.starCount = starCount
        self.isOfficial = isOfficial
        self.isAutomated = isAutomated
    }
}

/// Тег образа с Docker Hub: имя, digest манифеста и размер для архитектуры
/// iPhone (arm64/linux), иначе общий размер тега.
public struct CatalogImageTag: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var digest: String?
    public var sizeBytes: Int64?
    public var lastUpdated: Date?

    public var id: String { name }

    public init(
        name: String,
        digest: String? = nil,
        sizeBytes: Int64? = nil,
        lastUpdated: Date? = nil
    ) {
        self.name = name
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.lastUpdated = lastUpdated
    }
}

/// Полное описание образа с Docker Hub (английский текст, без перевода).
public struct CatalogImageInfo: Codable, Equatable, Sendable {
    public var reference: String
    public var fullDescription: String
    public var description: String
    public var pullCount: Int64
    public var starCount: Int
    public var lastUpdated: Date?
    public var isOfficial: Bool
    public var isAutomated: Bool
    /// Теги образа (последние/популярные из Docker Hub; выбранный тег — первым).
    public var tags: [CatalogImageTag]
    /// Всего тегов у образа на Docker Hub (`nil` — не получилось узнать).
    public var tagCount: Int?
    /// Digest выбранного тега (без тега — `latest`).
    public var digest: String?
    /// Размер образа выбранного тега (arm64/linux, иначе общий), байты.
    public var sizeBytes: Int64?

    public init(
        reference: String,
        fullDescription: String = "",
        description: String = "",
        pullCount: Int64 = 0,
        starCount: Int = 0,
        lastUpdated: Date? = nil,
        isOfficial: Bool = false,
        isAutomated: Bool = false,
        tags: [CatalogImageTag] = [],
        tagCount: Int? = nil,
        digest: String? = nil,
        sizeBytes: Int64? = nil
    ) {
        self.reference = reference
        self.fullDescription = fullDescription
        self.description = description
        self.pullCount = pullCount
        self.starCount = starCount
        self.lastUpdated = lastUpdated
        self.isOfficial = isOfficial
        self.isAutomated = isAutomated
        self.tags = tags
        self.tagCount = tagCount
        self.digest = digest
        self.sizeBytes = sizeBytes
    }
}

/// Кэш каталога на диске: категории, ответы по категориям, поиск и описания.
public struct CatalogCache: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var repositories: [String: [CatalogRepository]]
    public var categories: [CatalogCategory]
    public var categoriesUpdatedAt: Date?
    public var searches: [String: [CatalogRepository]]
    public var searchUpdatedAt: [String: Date]
    public var imageInfo: [String: CatalogImageInfo]
    public var imageInfoUpdatedAt: [String: Date]

    public init(
        updatedAt: Date = Date(),
        repositories: [String: [CatalogRepository]] = [:],
        categories: [CatalogCategory] = [],
        categoriesUpdatedAt: Date? = nil,
        searches: [String: [CatalogRepository]] = [:],
        searchUpdatedAt: [String: Date] = [:],
        imageInfo: [String: CatalogImageInfo] = [:],
        imageInfoUpdatedAt: [String: Date] = [:]
    ) {
        self.updatedAt = updatedAt
        self.repositories = repositories
        self.categories = categories
        self.categoriesUpdatedAt = categoriesUpdatedAt
        self.searches = searches
        self.searchUpdatedAt = searchUpdatedAt
        self.imageInfo = imageInfo
        self.imageInfoUpdatedAt = imageInfoUpdatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case updatedAt, repositories, categories, categoriesUpdatedAt
        case searches, searchUpdatedAt, imageInfo, imageInfoUpdatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date.distantPast
        repositories = try c.decodeIfPresent([String: [CatalogRepository]].self, forKey: .repositories) ?? [:]
        categories = try c.decodeIfPresent([CatalogCategory].self, forKey: .categories) ?? []
        categoriesUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .categoriesUpdatedAt)
        searches = try c.decodeIfPresent([String: [CatalogRepository]].self, forKey: .searches) ?? [:]
        searchUpdatedAt = try c.decodeIfPresent([String: Date].self, forKey: .searchUpdatedAt) ?? [:]
        imageInfo = try c.decodeIfPresent([String: CatalogImageInfo].self, forKey: .imageInfo) ?? [:]
        imageInfoUpdatedAt = try c.decodeIfPresent([String: Date].self, forKey: .imageInfoUpdatedAt) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(repositories, forKey: .repositories)
        try c.encode(categories, forKey: .categories)
        try c.encodeIfPresent(categoriesUpdatedAt, forKey: .categoriesUpdatedAt)
        try c.encode(searches, forKey: .searches)
        try c.encode(searchUpdatedAt, forKey: .searchUpdatedAt)
        try c.encode(imageInfo, forKey: .imageInfo)
        try c.encode(imageInfoUpdatedAt, forKey: .imageInfoUpdatedAt)
    }
}

/// Результат загрузки категории: репозитории есть всегда (кэш/сеть/пусто),
/// ошибка сети не бросается наружу, а помечается `offline`.
public struct CatalogLoadResult: Equatable, Sendable {
    public var categoryID: String
    public var repositories: [CatalogRepository]
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?
    public var page: Int
    public var hasMore: Bool
    public var total: Int

    public init(
        categoryID: String,
        repositories: [CatalogRepository],
        fromCache: Bool,
        offline: Bool,
        error: String? = nil,
        page: Int = 1,
        hasMore: Bool = false,
        total: Int = 0
    ) {
        self.categoryID = categoryID
        self.repositories = repositories
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
        self.page = page
        self.hasMore = hasMore
        self.total = total
    }
}

/// Страница `.data` категории Docker Hub с метаданными пагинации.
public struct CatalogCategoryPage: Equatable, Sendable {
    public var repositories: [CatalogRepository]
    public var page: Int
    public var pageSize: Int
    public var total: Int
    public var hasMore: Bool
    public var rawCount: Int

    public init(
        repositories: [CatalogRepository],
        page: Int,
        pageSize: Int,
        total: Int,
        hasMore: Bool,
        rawCount: Int
    ) {
        self.repositories = repositories
        self.page = page
        self.pageSize = pageSize
        self.total = total
        self.hasMore = hasMore
        self.rawCount = rawCount
    }
}

/// Страница поиска Docker Hub с `count`/`next` и признаком «есть ещё».
public struct CatalogSearchPage: Equatable, Sendable {
    public var repositories: [CatalogRepository]
    public var page: Int
    public var pageSize: Int
    public var total: Int
    public var hasMore: Bool
    public var next: String?

    public init(
        repositories: [CatalogRepository],
        page: Int,
        pageSize: Int,
        total: Int,
        hasMore: Bool,
        next: String?
    ) {
        self.repositories = repositories
        self.page = page
        self.pageSize = pageSize
        self.total = total
        self.hasMore = hasMore
        self.next = next
    }
}

/// Склейка страниц каталога: уже показанные карточки остаются на месте,
/// новые дописываются в конец без дублей по `reference`.
public enum CatalogPaging {
    public static func merge(
        existing: [CatalogRepository],
        incoming: [CatalogRepository]
    ) -> [CatalogRepository] {
        var seen = Set(existing.map(\.reference))
        var result = existing
        for repository in incoming where seen.insert(repository.reference).inserted {
            result.append(repository)
        }
        return result
    }
}

public struct CatalogCategoriesResult: Equatable, Sendable {
    public var categories: [CatalogCategory]
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?

    public init(categories: [CatalogCategory], fromCache: Bool, offline: Bool, error: String? = nil) {
        self.categories = categories
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
    }
}

public struct CatalogSearchResult: Equatable, Sendable {
    public var query: String
    public var repositories: [CatalogRepository]
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?
    public var page: Int
    public var hasMore: Bool
    public var total: Int

    public init(
        query: String,
        repositories: [CatalogRepository],
        fromCache: Bool = false,
        offline: Bool = false,
        error: String? = nil,
        page: Int = 1,
        hasMore: Bool = false,
        total: Int = 0
    ) {
        self.query = query
        self.repositories = repositories
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
        self.page = page
        self.hasMore = hasMore
        self.total = total
    }
}

public struct CatalogImageInfoResult: Equatable, Sendable {
    public var info: CatalogImageInfo?
    public var fromCache: Bool
    public var offline: Bool
    public var error: String?

    public init(info: CatalogImageInfo?, fromCache: Bool, offline: Bool, error: String? = nil) {
        self.info = info
        self.fromCache = fromCache
        self.offline = offline
        self.error = error
    }
}

public enum DockerHubCatalog {
    public static let categoriesURL = "https://hub.docker.com/v2/categories/"

    public static func searchURL(query: String, page: Int = 1) -> String {
        let encoded = queryValue(query)
        let cleanPage = max(1, page)
        return "https://hub.docker.com/search.data?q=\(encoded)&architecture=arm64&type=image&page=\(cleanPage)"
    }

    /// Список образов категории. Публичные `/v2/categories/<slug>/` (405) и
    /// `/v2/search/repositories/?category=<slug>` (пусто) не работают; страница
    /// категории Docker Hub отдаёт данные через `.data`-маршрут (React Router
    /// turbo-stream) — его и разбираем.
    public static func categoryDataURL(slug: String, page: Int = 1) -> String {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        let base = "https://hub.docker.com/categories/\(encoded).data"
        let cleanPage = max(1, page)
        return cleanPage > 1 ? "\(base)?page=\(cleanPage)" : base
    }

    /// Базовый адрес `.data`-страницы Docker Hardened Images: у DHI нет
    /// обычного `/v2/repositories/<owner>/<name>/`, их каталог живёт на
    /// отдельном маршруте `/hardened-images/catalog/dhi/<name>`.
    public static let hardenedCatalogBaseURL = "https://hub.docker.com/hardened-images/catalog/dhi"

    /// Имя DHI-образа из ссылки: `dhi/nginx`, `dhi.io/nginx:1.30`, тег и
    /// digest отбрасываются. `nil` — это не DHI (`nginx`, `linuxserver/…`).
    public static func hardenedRepositoryName(for reference: String) -> String? {
        var clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if let at = clean.firstIndex(of: "@") {
            clean = String(clean[..<at])
        }
        let lowered = clean.lowercased()
        var rest: String
        if lowered.hasPrefix("dhi.io/") {
            rest = String(clean.dropFirst("dhi.io/".count))
        } else if lowered.hasPrefix("docker.io/dhi/") {
            rest = String(clean.dropFirst("docker.io/dhi/".count))
        } else if lowered.hasPrefix("index.docker.io/dhi/") {
            rest = String(clean.dropFirst("index.docker.io/dhi/".count))
        } else if lowered.hasPrefix("registry-1.docker.io/dhi/") {
            rest = String(clean.dropFirst("registry-1.docker.io/dhi/".count))
        } else if lowered.hasPrefix("dhi/") {
            rest = String(clean.dropFirst("dhi/".count))
        } else {
            return nil
        }
        if rest.contains("/") { return nil }
        if let colon = rest.firstIndex(of: ":") {
            rest = String(rest[..<colon])
        }
        rest = rest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rest.isEmpty, !rest.contains(":") else { return nil }
        return rest
    }

    /// URL `.data` страницы DHI в каталоге Docker Hub (формат turbo-stream).
    /// `tagDefinitionID` выбирает конкретную группу тегов, чтобы получить её
    /// manifest с digest и размером для arm64.
    public static func hardenedCatalogURL(name: String, tagDefinitionID: String? = nil) -> String {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        var url = "\(hardenedCatalogBaseURL)/\(encoded).data"
        if let tagDefinitionID, !tagDefinitionID.isEmpty {
            url += "?tagDefinitionId=\(queryValue(tagDefinitionID))"
        }
        return url
    }

    public static func repositoryURL(owner: String, name: String) -> String {
        let o = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? owner
        let n = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return "https://hub.docker.com/v2/repositories/\(o)/\(n)/"
    }

    public static func repositoryTagsURL(
        owner: String,
        name: String,
        pageSize: Int = 100,
        page: Int = 1,
        nameFilter: String? = nil,
        ordering: String = "last_updated"
    ) -> String {
        let o = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? owner
        let n = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        var query = "page_size=\(max(1, pageSize))&page=\(max(1, page))"
        if let nameFilter, !nameFilter.isEmpty {
            query += "&name=\(queryValue(nameFilter))"
        }
        if !ordering.isEmpty {
            query += "&ordering=\(queryValue(ordering))"
        }
        return "https://hub.docker.com/v2/repositories/\(o)/\(n)/tags/?\(query)"
    }

    public static func repositoryTagURL(owner: String, name: String, tag: String) -> String {
        let o = owner.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? owner
        let n = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        let t = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
        return "https://hub.docker.com/v2/repositories/\(o)/\(n)/tags/\(t)/"
    }

    /// Тег из ссылки образа: `"nginx"` → `latest`, `"nginx:1.27"` → `1.27`,
    /// ссылка с digest — `latest`.
    public static func referenceTag(from reference: String) -> String {
        var clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = clean.firstIndex(of: "@") {
            clean = String(clean[..<at])
        }
        let part = clean.split(separator: "/").last.map(String.init) ?? clean
        if let colon = part.lastIndex(of: ":") {
            let tag = String(part[part.index(after: colon)...])
            return tag.isEmpty ? "latest" : tag
        }
        return "latest"
    }

    public static func cacheFileURL(root: URL) -> URL {
        root.appendingPathComponent("catalog-cache-v4.json")
    }

    // MARK: Фильтр не-образов Docker Hub

    /// Категории-не-образы (Docker Sandboxes, Compose и т.п.) не должны
    /// попадать в Библиотеку.
    private static let excludedCategoryWords: Set<String> = [
        "sbx", "compose", "sandbox", "sandboxes",
    ]

    /// Пространства имён и имена, которые Docker Hub отдаёт в поиске/категориях,
    /// но которые не являются обычными Docker-образами.
    private static let excludedNamespaces: Set<String> = [
        "sbx", "sandbox", "sandboxes",
    ]
    private static let excludedNonImageNames: Set<String> = [
        "sbx", "compose", "docker-compose", "sandbox", "sandboxes",
    ]

    private static func words(in text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// `true`, если категория относится к не-образам (sbx/compose/sandbox).
    public static func isExcludedCategory(slug: String, title: String) -> Bool {
        for text in [slug, title] {
            let tokens = words(in: text)
            if tokens.contains(where: { excludedCategoryWords.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// `true`, если репозиторий — не обычный Docker-образ: namespace `sbx`
    /// (Docker Sandboxes), compose/sandbox-типы и т.п.
    public static func isExcludedRepository(namespace: String, name: String) -> Bool {
        let ns = namespace.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let repo = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if excludedNamespaces.contains(ns) { return true }
        if excludedNonImageNames.contains(repo) { return true }
        return false
    }

    static func filteredCategories(_ categories: [CatalogCategory]) -> [CatalogCategory] {
        categories.filter { !isExcludedCategory(slug: $0.id, title: $0.title) }
    }

    static func filteredRepositories(_ repositories: [CatalogRepository]) -> [CatalogRepository] {
        repositories.filter { !isExcludedRepository(namespace: $0.namespace, name: $0.name) }
    }

    /// Имена платформ из поля Docker Hub (`architectures`/`operating_systems`):
    /// массив объектов `{name, label}`. Пустой список — данных нет, не прячем.
    static func platformNames(_ raw: Any?) -> [String] {
        if let list = raw as? [[String: Any]] {
            return list.compactMap {
                ($0["name"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            }.filter { !$0.isEmpty }
        }
        if let list = raw as? [String] {
            return list.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }.filter { !$0.isEmpty }
        }
        return []
    }

    /// Образ подходит устройству (linux/arm64). Если `architectures` у карточки
    /// не пуст и в нём нет `arm64` — образ только под другую архитектуру
    /// (например, `mattipaksula/http-doom` только amd64), его не показываем.
    /// Если `operating_systems` не пуст и в нём нет `linux` — тоже мимо.
    /// Пустые/отсутствующие поля считаются старыми данными и не фильтруются.
    static func supportsDevicePlatform(architectures: Any?, operatingSystems: Any? = nil) -> Bool {
        let arch = platformNames(architectures)
        if !arch.isEmpty && !arch.contains("arm64") { return false }
        let systems = platformNames(operatingSystems)
        if !systems.isEmpty && !systems.contains("linux") { return false }
        return true
    }

    // MARK: Фильтр и порядок тегов

    /// Служебные теги-артефакты Docker Hub (`sha256-….sig`, `….sbom`, `….att`):
    /// это не образы, в списке тегов им не место.
    public static func isArtifactImageTag(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasSuffix(".sig")
            || lower.hasSuffix(".sbom")
            || lower.hasSuffix(".att")
            || lower.hasPrefix("sha256-")
    }

    /// Сборочный шум Dev/CI-образов (Envoy отдаёт десятки тысяч `debug-dev-*`
    /// и `tools-dev-*`): показываем его только если у образа нет других тегов.
    static func isNoisyVariantImageTag(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = [
            "debug-", "tools-", "contrib-", "distroless-", "google-vrp-",
            "dev-", "nightly-", "experimental-", "test-",
        ]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private struct ImageTagVersion {
        var numbers: [Int]
        var suffix: String
        var isPrerelease: Bool
    }

    /// Ведёт `v1.40.2`, `1.27`, `v1.40-latest`, `1.21.0-pre.5`; `develop`,
    /// `stable`, `latest` и `debug-dev-*` сюда не попадают.
    private static func imageTagVersion(_ raw: String) -> ImageTagVersion? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("v") { name.removeFirst() }
        var digits = ""
        var rest = ""
        var seenDot = false
        var inNumber = true
        for character in name {
            if inNumber {
                if character.isNumber {
                    digits.append(character)
                } else if character == "." {
                    digits.append(character)
                    seenDot = true
                } else {
                    inNumber = false
                    rest.append(character)
                }
            } else {
                rest.append(character)
            }
        }
        guard seenDot, !digits.isEmpty, !digits.hasPrefix("."), !digits.hasSuffix(".") else { return nil }
        let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard let value = Int(part) else { return nil }
            numbers.append(value)
        }
        let suffix = rest
        let prereleaseWords = ["rc", "pre", "alpha", "beta", "dev", "nightly", "edge", "debug"]
        let loweredSuffix = suffix.lowercased()
        let isPrerelease = prereleaseWords.contains { loweredSuffix.contains($0) }
        return ImageTagVersion(numbers: numbers, suffix: suffix, isPrerelease: isPrerelease)
    }

    private static func imageTagTier(_ name: String, version: ImageTagVersion?) -> Int {
        let lower = name.lowercased()
        if lower == "latest" { return 0 }
        if lower == "stable" { return 1 }
        guard let version else { return 5 }
        if version.suffix == "-latest" || version.suffix == "-stable" { return 2 }
        return version.isPrerelease ? 4 : 3
    }

    /// Есть ли среди тегов осмысленный релиз/алиас, а не только шум.
    static func hasUsefulImageTags(_ tags: [CatalogImageTag]) -> Bool {
        for tag in tags where !isArtifactImageTag(tag.name) {
            if isNoisyVariantImageTag(tag.name) { continue }
            let lower = tag.name.lowercased()
            if lower == "latest" || lower == "stable" { return true }
            if imageTagVersion(tag.name) != nil { return true }
        }
        return false
    }

    /// Нужно ли спросить Docker Hub с `name=latest`/`name=stable`: у больших
    /// репозиториев первая страница `ordering=last_updated` состоит из
    /// `debug-dev-*` (Envoy), а полезные версии лежат в именованном фильтре.
    static func needsNamedTagProbe(tags: [CatalogImageTag], total: Int?) -> Bool {
        let useful = tags.filter { tag in
            guard !isArtifactImageTag(tag.name), !isNoisyVariantImageTag(tag.name) else { return false }
            let lower = tag.name.lowercased()
            return lower == "latest" || lower == "stable" || imageTagVersion(tag.name) != nil
        }
        return useful.isEmpty
    }

    /// Отфильтровать артефакты и шум, поставить выбранный тег и осмысленные
    /// релизы первыми (`latest` → `stable` → `v1.40-latest` → версии по
    /// убыванию → пре-релизы → прочие), ограничить длину списка.
    public static func normalizeImageTags(
        _ tags: [CatalogImageTag],
        selected: String? = nil,
        limit: Int = 80
    ) -> [CatalogImageTag] {
        var seen = Set<String>()
        var unique: [CatalogImageTag] = []
        for tag in tags where seen.insert(tag.name).inserted {
            guard !isArtifactImageTag(tag.name) else { continue }
            unique.append(tag)
        }
        let clean = unique.filter { !isNoisyVariantImageTag($0.name) }
        let pool: [CatalogImageTag]
        if hasUsefulImageTags(clean) {
            pool = clean
        } else {
            pool = unique
        }
        var selectedTag: CatalogImageTag?
        if let selected, let found = pool.first(where: { $0.name == selected }) {
            selectedTag = found
        }
        let indexed = pool.enumerated().map { (offset: $0.offset, tag: $0.element) }
        let sorted = indexed.sorted { lhs, rhs in
            let leftVersion = imageTagVersion(lhs.tag.name)
            let rightVersion = imageTagVersion(rhs.tag.name)
            let leftTier = imageTagTier(lhs.tag.name, version: leftVersion)
            let rightTier = imageTagTier(rhs.tag.name, version: rightVersion)
            if leftTier != rightTier { return leftTier < rightTier }
            if leftTier == 2 || leftTier == 3 || leftTier == 4 {
                let leftNumbers = leftVersion?.numbers ?? []
                let rightNumbers = rightVersion?.numbers ?? []
                if leftNumbers != rightNumbers {
                    return leftNumbers.lexicographicallyPrecedes(rightNumbers) == false
                }
                let leftSuffix = leftVersion?.suffix ?? ""
                let rightSuffix = rightVersion?.suffix ?? ""
                if leftSuffix != rightSuffix { return leftSuffix < rightSuffix }
            }
            return lhs.offset < rhs.offset
        }.map(\.tag)
        var result = sorted
        if let selectedTag {
            result.removeAll { $0.name == selectedTag.name }
            result.insert(selectedTag, at: 0)
        }
        let cap = max(1, limit)
        if result.count > cap {
            result = Array(result.prefix(cap))
        }
        return result
    }

    // MARK: Разбор ответов

    /// Разбор `GET /v2/categories/` (HTTP 200, JSON-массив `{name, slug}`;
    /// на всякий случай понимаем и обёртку `{"results": [...]}`).
    public static func parseCategoriesResponse(_ data: Data) throws -> [CatalogCategory] {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw CatalogError.decoding
        }
        let raw: [[String: Any]]
        if let array = object as? [[String: Any]] {
            raw = array
        } else if let dict = object as? [String: Any], let results = dict["results"] as? [[String: Any]] {
            raw = results
        } else {
            throw CatalogError.decoding
        }
        var seen = Set<String>()
        var result: [CatalogCategory] = []
        for item in raw {
            let slug = ((item["slug"] as? String) ?? (item["id"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !slug.isEmpty else { continue }
            let title = ((item["name"] as? String) ?? slug)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !Self.isExcludedCategory(slug: slug, title: title) else { continue }
            let category = CatalogCategory(
                id: slug,
                title: title.isEmpty ? slug : title,
                query: title.isEmpty ? slug : title
            )
            if seen.contains(slug) { continue }
            seen.insert(slug)
            result.append(category)
        }
        guard !result.isEmpty else { throw CatalogError.decoding }
        // Порядок — как в ответе Docker Hub (как на hub.docker.com/categories),
        // без пересортировки по алфавиту.
        return result
    }

    /// Разбор `.data` страницы категории Docker Hub (turbo-stream: массив,
    /// ссылки — индексы элементов, ключи объектов `_N` — ссылки на имена).
    /// Старая точка входа без метаданных пагинации.
    public static func parseCategoryRepositoriesResponse(
        slug: String,
        data: Data
    ) throws -> [CatalogRepository] {
        try parseCategoryRepositoriesPage(slug: slug, data: data).repositories
    }

    /// Разбор страницы категории с `paging`: `page`, `pageSize`, `total`.
    public static func parseCategoryRepositoriesPage(
        slug: String,
        data: Data,
        page requestedPage: Int = 1
    ) throws -> CatalogCategoryPage {
        let reader = try TurboStreamReader(data: data)
        let root = try reader.rootObject()
        var rawResults: [[String: Any]]?
        var paging: [String: Any]?
        var searchPayload: [String: Any]?
        for value in root.values {
            guard let object = value as? [String: Any] else { continue }
            let payload = (object["data"] as? [String: Any]) ?? object
            if let search = payload["searchResults"] as? [String: Any],
               let results = search["results"] as? [[String: Any]] {
                rawResults = results
                searchPayload = search
                paging = (payload["paging"] as? [String: Any])
                    ?? (search["paging"] as? [String: Any])
                break
            }
        }
        guard let rawResults else { throw CatalogError.decoding }
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for item in rawResults {
            let rawID = (item["id"] as? String) ?? ""
            let rawSlug = (item["slug"] as? String) ?? ""
            let publisher = ((item["publisher"] as? [String: Any])?["name"] as? String) ?? ""
            // `name` в категории Docker Hub — отображаемое имя карточки
            // («Envoy Gateway», «ExternalDNS»), а не repo-идентификатор.
            // Идентификатор образа — `slug` (`dhi/external-dns`), иначе `id`.
            var locator = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines)
            if locator.isEmpty {
                locator = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            var owner = ""
            var name = locator
            if let slash = locator.firstIndex(of: "/") {
                owner = String(locator[..<slash])
                name = String(locator[locator.index(after: slash)...])
            }
            var idOwner = ""
            var idName = ""
            if let slash = rawID.firstIndex(of: "/") {
                idOwner = String(rawID[..<slash])
                idName = String(rawID[rawID.index(after: slash)...])
            }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            owner = owner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            idOwner = idOwner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            idName = idName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if name.isEmpty { name = idName }
            guard !name.isEmpty else { continue }
            var namespace = owner
            if namespace.isEmpty {
                namespace = publisher.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            if namespace.isEmpty { namespace = idOwner }
            guard Self.supportsDevicePlatform(
                architectures: item["architectures"],
                operatingSystems: item["operating_systems"]
            ) else { continue }
            guard !Self.isExcludedRepository(namespace: namespace, name: name),
                  !Self.isExcludedRepository(namespace: idOwner, name: name) else {
                continue
            }
            let badge = (item["badge"] as? String) ?? ""
            let official = badge.lowercased() == "official"
                || namespace == "library"
                || idOwner == "library"
                || rawID.lowercased().hasPrefix("library/")
                || rawSlug.lowercased().hasPrefix("library/")
            let repository = CatalogRepository(
                name: name,
                namespace: official ? "library" : namespace,
                shortDescription: (item["short_description"] as? String) ?? "",
                pullCount: parsePullCount(item["pull_count"]),
                starCount: (item["star_count"] as? NSNumber)?.intValue ?? 0,
                isOfficial: official,
                isAutomated: false
            )
            if seen.contains(repository.reference) { continue }
            seen.insert(repository.reference)
            result.append(repository)
        }
        _ = slug
        let resolvedPage = max(1, (paging?["page"] as? NSNumber)?.intValue ?? requestedPage)
        let resolvedPageSize = (paging?["pageSize"] as? NSNumber)?.intValue
            ?? (paging?["page_size"] as? NSNumber)?.intValue
            ?? 0
        let total = (paging?["total"] as? NSNumber)?.intValue
            ?? (searchPayload?["total"] as? NSNumber)?.intValue
            ?? 0
        let hasMore = !rawResults.isEmpty
            && resolvedPageSize > 0
            && resolvedPage * resolvedPageSize < total
        return CatalogCategoryPage(
            repositories: result,
            page: resolvedPage,
            pageSize: resolvedPageSize,
            total: total,
            hasMore: hasMore,
            rawCount: rawResults.count
        )
    }

    /// Разбор `GET /v2/search/repositories/?query=…` (без метаданных).
    public static func parseSearchResponse(_ data: Data) throws -> [CatalogRepository] {
        try parseSearchPage(data).repositories
    }

    /// Разбор страницы поиска Docker Hub: `.data`-ответ turbo-stream
    /// (`https://hub.docker.com/search.data?q=…&architecture=arm64&type=image&page=N`).
    /// Принимаем только карточки-образы (`type` image/dhi) под linux/arm64;
    /// при отсутствии `architectures` (старые данные) не скрываем.
    public static func parseSearchPage(
        _ data: Data,
        page requestedPage: Int = 1
    ) throws -> CatalogSearchPage {
        let reader = try TurboStreamReader(data: data)
        let root = try reader.rootObject()
        var payload: [String: Any]?
        var search: [String: Any]?
        for value in root.values {
            guard let object = value as? [String: Any] else { continue }
            let candidate = (object["data"] as? [String: Any]) ?? object
            if let searchResults = candidate["searchResults"] as? [String: Any] {
                payload = candidate
                search = searchResults
                break
            }
        }
        guard let search,
              let raw = search["results"] as? [[String: Any]] else {
            throw CatalogError.decoding
        }
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for item in raw {
            guard let repo = parseSearchItem(item) else { continue }
            if seen.contains(repo.reference) { continue }
            seen.insert(repo.reference)
            result.append(repo)
        }
        // Официальные и популярные — первыми.
        result.sort { left, right in
            if left.isOfficial != right.isOfficial { return left.isOfficial }
            if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
            return left.reference < right.reference
        }
        let paging = payload?["paging"] as? [String: Any]
        let resolvedPage = max(1, (paging?["page"] as? NSNumber)?.intValue ?? requestedPage)
        let resolvedPageSize = max(0, (paging?["pageSize"] as? NSNumber)?.intValue ?? raw.count)
        let total = (search["total"] as? NSNumber)?.intValue
            ?? (search["count"] as? NSNumber)?.intValue
            ?? raw.count
        let hasMore = !raw.isEmpty && resolvedPage * raw.count < total
        return CatalogSearchPage(
            repositories: result,
            page: resolvedPage,
            pageSize: resolvedPageSize,
            total: total,
            hasMore: hasMore,
            next: nil
        )
    }

    private static func parseSearchItem(_ item: [String: Any]) -> CatalogRepository? {
        let type = ((item["type"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        // В выдаче поиска встречаются и обычные образы (`image`), и Docker
        // Hardened Images (`dhi`); остальные типы — не образы.
        if !type.isEmpty && type != "image" && type != "dhi" { return nil }
        guard supportsDevicePlatform(
            architectures: item["architectures"],
            operatingSystems: item["operating_systems"]
        ) else { return nil }
        let rawSlug = ((item["slug"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawSlug.isEmpty else { return nil }
        var name = rawSlug
        var owner = ""
        if let slash = rawSlug.firstIndex(of: "/") {
            owner = String(rawSlug[..<slash])
            name = String(rawSlug[rawSlug.index(after: slash)...])
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        owner = owner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return nil }
        let publisher = ((item["publisher"] as? [String: Any])?["name"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let badge = ((item["badge"] as? String) ?? "").lowercased()
        let official = badge == "official"
            || publisher.lowercased() == "library"
            || owner == "library"
            || rawSlug.lowercased().hasPrefix("library/")
        var namespace = owner
        if namespace.isEmpty {
            namespace = official ? "library" : publisher.lowercased()
        }
        guard !isExcludedRepository(namespace: namespace, name: name),
              !isExcludedRepository(namespace: owner, name: name) else { return nil }
        return CatalogRepository(
            name: name,
            namespace: official ? "library" : namespace,
            shortDescription: (item["short_description"] as? String) ?? "",
            pullCount: parsePullCount(item["pull_count"]),
            starCount: (item["star_count"] as? NSNumber)?.intValue ?? 0,
            isOfficial: official,
            isAutomated: false
        )
    }

    /// Разбор `GET /v2/repositories/<owner>/<name>/`.
    /// Разбор `.data` страницы Docker Hardened Images: описание, все теги из
    /// `tagDefinitions`/`tagDefinitionSections`, digest и размер выбранного
    /// манифеста (arm64/linux предпочтительно). Формат — тот же turbo-stream,
    /// но структура страницы другая, чем у обычного репозитория Docker Hub.
    public static func parseHardenedImageInfoResponse(
        reference: String,
        data: Data
    ) throws -> CatalogImageInfo {
        try parseHardenedCatalog(reference: reference, data: data).info
    }

    /// Найти `tagDefinitionId`, которому принадлежит тег: по нему клиент
    /// запрашивает страницу с manifest выбранной группы тегов.
    static func hardenedTagDefinitionID(for tag: String, data: Data) throws -> String? {
        let parsed = try parseHardenedCatalog(reference: "", data: data)
        return parsed.tagDefinitions.first { $0.tags.contains(tag) }?.id
    }

    private struct HardenedCatalogParseResult {
        var info: CatalogImageInfo
        var tagDefinitions: [(id: String, tags: [String])]
    }

    private static func parseHardenedCatalog(
        reference: String,
        data: Data
    ) throws -> HardenedCatalogParseResult {
        let reader = try TurboStreamReader(data: data)
        let root = try reader.rootObject()
        var repository: [String: Any]?
        var indexPayload: [String: Any]?
        for value in root.values {
            guard let object = value as? [String: Any] else { continue }
            let payload = (object["data"] as? [String: Any]) ?? object
            if let repo = payload["dhiRepository"] as? [String: Any] {
                repository = repo
            }
            if payload["tagDefinitionSections"] != nil || payload["selectedTagDefinition"] != nil {
                indexPayload = payload
            }
        }
        guard let repository else { throw CatalogError.decoding }

        let shortDescription = (repository["shortDescription"] as? String) ?? ""
        let indexRepository = indexPayload?["repository"] as? [String: Any]
        let overview = (indexRepository?["overview"] as? String)
            ?? (repository["overview"] as? String)
            ?? shortDescription

        // Собираем определения тегов из обоих маршрутов страницы: в
        // `dhiRepository` есть полный список тегов, в `_index` — секции
        // (mostRecent/fips) и манифесты с digest/размером.
        var order: [String] = []
        var tagsByDefinition: [String: [String]] = [:]
        var manifestsByDefinition: [String: [[String: Any]]] = [:]
        var updatedByDefinition: [String: Date] = [:]
        var mostRecentIDs: [String] = []
        var selectedDefinitionID: String?
        var selectedManifest: [String: Any]?

        func manifestQuality(_ manifests: [[String: Any]]) -> Int {
            manifests.reduce(0) { count, manifest in
                let digest = (manifest["digest"] as? String)?.isEmpty == false
                let size = (manifest["compressedSize"] as? NSNumber)?.doubleValue ?? 0 > 0
                return count + (digest ? 2 : 0) + (size ? 1 : 0)
            }
        }

        func mergeDefinition(_ raw: [String: Any]) {
            guard let id = (raw["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return }
            if tagsByDefinition[id] == nil {
                order.append(id)
            }
            if let rawTags = raw["tags"] as? [[String: Any]] {
                let names = rawTags.compactMap { item -> String? in
                    guard let name = (item["name"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
                    return name
                }
                if !names.isEmpty || tagsByDefinition[id] == nil {
                    // Сохраняем именно имена тегов; порядок — как на странице.
                    tagsByDefinition[id] = names
                }
            }
            var manifests: [[String: Any]] = []
            if let latest = raw["latestIndex"] as? [String: Any],
               let list = latest["manifests"] as? [[String: Any]] {
                manifests = list
            }
            if let direct = raw["manifests"] as? [[String: Any]], !direct.isEmpty {
                manifests = direct
            }
            if !manifests.isEmpty {
                let old = manifestsByDefinition[id] ?? []
                if manifestQuality(manifests) > manifestQuality(old) {
                    manifestsByDefinition[id] = manifests
                }
            }
            if let updated = parseISODate(raw["updatedAt"] as? String) {
                if let old = updatedByDefinition[id] {
                    if updated > old { updatedByDefinition[id] = updated }
                } else {
                    updatedByDefinition[id] = updated
                }
            }
        }

        if let definitions = repository["tagDefinitions"] as? [[String: Any]] {
            for definition in definitions { mergeDefinition(definition) }
        }
        let sections = (indexPayload?["tagDefinitionSections"] as? [String: Any]) ?? [:]
        let preferredSectionKeys = ["mostRecent", "fips", "userSelected"]
        var sectionKeys = preferredSectionKeys.filter { sections[$0] != nil }
        sectionKeys += sections.keys.filter { !preferredSectionKeys.contains($0) }.sorted()
        for key in sectionKeys {
            guard let items = sections[key] as? [[String: Any]] else { continue }
            for item in items {
                mergeDefinition(item)
                if key == "mostRecent", let id = item["id"] as? String, !mostRecentIDs.contains(id) {
                    mostRecentIDs.append(id)
                }
            }
        }
        if let selected = indexPayload?["selectedTagDefinition"] as? [String: Any] {
            selectedDefinitionID = selected["id"] as? String
            mergeDefinition(selected)
        }
        if let manifest = indexPayload?["selectedTagDefinitionManifest"] as? [String: Any] {
            selectedManifest = manifest
        }

        func platform(of manifest: [String: Any]) -> String {
            (manifest["platform"] as? String)?.lowercased() ?? ""
        }
        func pickManifest(_ manifests: [[String: Any]]) -> [String: Any]? {
            guard !manifests.isEmpty else { return nil }
            let withDigest = manifests.filter { (($0["digest"] as? String) ?? "").isEmpty == false }
            let pool = withDigest.isEmpty ? manifests : withDigest
            if let arm = pool.first(where: { platform(of: $0).contains("arm64") }) { return arm }
            if let amd = pool.first(where: { platform(of: $0).contains("amd64") }) { return amd }
            if let linux = pool.first(where: { platform(of: $0).hasPrefix("linux") }) { return linux }
            return pool.first
        }
        func manifestDate(_ manifest: [String: Any]) -> Date? {
            parseISODate(manifest["lastPushed"] as? String)
        }
        func manifestSize(_ manifest: [String: Any]) -> Int64? {
            guard let value = (manifest["compressedSize"] as? NSNumber)?.doubleValue, value > 0 else {
                return nil
            }
            // compressedSize на странице DHI — в мегабайтах.
            return Int64((value * 1_000_000).rounded())
        }

        var tags: [CatalogImageTag] = []
        var seenTags = Set<String>()
        for id in order {
            let names = tagsByDefinition[id] ?? []
            guard !names.isEmpty else { continue }
            let manifests = manifestsByDefinition[id] ?? []
            var manifest = pickManifest(manifests)
            if id == selectedDefinitionID, manifest == nil, let selectedManifest {
                manifest = selectedManifest
            }
            let digest = ((manifest?["digest"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 }
            let size = manifest.flatMap(manifestSize)
            let updated = manifest.flatMap(manifestDate) ?? updatedByDefinition[id]
            for name in names where seenTags.insert(name).inserted {
                tags.append(CatalogImageTag(name: name, digest: digest, sizeBytes: size, lastUpdated: updated))
            }
        }

        // Если по выбранному определению нет manifest с digest, но страница
        // отдала selectedTagDefinitionManifest — берём его.
        var digest: String?
        var sizeBytes: Int64?
        var lastUpdated: Date? = updatedByDefinition.values.max()
        if let selectedManifest {
            if let raw = (selectedManifest["digest"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                digest = raw
            }
            sizeBytes = manifestSize(selectedManifest)
            if let pushed = manifestDate(selectedManifest) { lastUpdated = pushed }
        }
        let info = CatalogImageInfo(
            reference: reference,
            fullDescription: overview,
            description: shortDescription,
            pullCount: 0,
            starCount: 0,
            lastUpdated: lastUpdated,
            isOfficial: false,
            isAutomated: false,
            tags: tags,
            tagCount: tags.count,
            digest: digest,
            sizeBytes: sizeBytes
        )
        let defs = order.map { id in (id: id, tags: tagsByDefinition[id] ?? []) }
        return HardenedCatalogParseResult(info: info, tagDefinitions: defs)
    }

    public static func parseImageInfoResponse(
        reference: String,
        data: Data
    ) throws -> CatalogImageInfo {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["name"] is String else {
            throw CatalogError.decoding
        }
        let full = (object["full_description"] as? String) ?? ""
        let description = (object["description"] as? String) ?? ""
        let pulls = (object["pull_count"] as? NSNumber)?.int64Value ?? 0
        let stars = (object["star_count"] as? NSNumber)?.intValue ?? 0
        let namespace = (object["namespace"] as? String) ?? ""
        let official = (object["is_official"] as? Bool) ?? (namespace.lowercased() == "library")
        let automated = (object["is_automated"] as? Bool) ?? false
        let updated = parseISODate(object["last_updated"] as? String)
        return CatalogImageInfo(
            reference: reference,
            fullDescription: full,
            description: description,
            pullCount: pulls,
            starCount: stars,
            lastUpdated: updated,
            isOfficial: official,
            isAutomated: automated
        )
    }

    /// Разбор одного тега из `/tags/` или `/tags/<tag>/`.
    static func parseImageTagObject(_ object: [String: Any]) -> CatalogImageTag? {
        guard let name = (object["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        let rawDigest = (object["digest"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = (rawDigest?.isEmpty ?? true) ? nil : rawDigest
        var fallbackSize: Int64?
        if let size = (object["full_size"] as? NSNumber)?.int64Value, size > 0 {
            fallbackSize = size
        }
        var preferredSize: Int64?
        if let images = object["images"] as? [[String: Any]] {
            let linux = images.filter { image in
                let os = (image["os"] as? String)?.lowercased() ?? ""
                return os.isEmpty || os == "linux"
            }
            let arm = linux.first { ($0["architecture"] as? String)?.lowercased() == "arm64" }
            let amd = linux.first { ($0["architecture"] as? String)?.lowercased() == "amd64" }
            if let picked = arm ?? amd ?? linux.first,
               let size = (picked["size"] as? NSNumber)?.int64Value, size > 0 {
                preferredSize = size
            }
        }
        return CatalogImageTag(
            name: name,
            digest: digest,
            sizeBytes: preferredSize ?? fallbackSize,
            lastUpdated: parseISODate(object["last_updated"] as? String)
        )
    }

    /// Разбор `GET /v2/repositories/<owner>/<name>/tags/?page_size=N`.
    public static func parseImageTagsResponse(
        data: Data
    ) throws -> (tags: [CatalogImageTag], total: Int?) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else {
            throw CatalogError.decoding
        }
        let tags = results.compactMap { parseImageTagObject($0) }
            .filter { !isArtifactImageTag($0.name) }
        let total = (object["count"] as? NSNumber)?.intValue
        return (tags, total)
    }

    /// Разбор `GET /v2/repositories/<owner>/<name>/tags/<tag>/`.
    public static func parseImageTagResponse(data: Data) throws -> CatalogImageTag {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["digest"] is String || object["images"] is [[String: Any]],
              let tag = parseImageTagObject(object) else {
            throw CatalogError.decoding
        }
        return tag
    }

    /// Официальный образ (`nginx`) живёт под `library/nginx`; `docker.io/`
    /// и тег/дайджест отбрасываются. Не Docker Hub — `nil`.
    public static func repositoryPath(for reference: String) -> (owner: String, name: String)? {
        var clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if let at = clean.firstIndex(of: "@") {
            clean = String(clean[..<at])
        }
        if let slash = clean.lastIndex(of: "/") {
            let after = clean[clean.index(after: slash)...]
            if let colon = after.firstIndex(of: ":") {
                clean = String(clean[..<colon])
            }
        } else if let colon = clean.firstIndex(of: ":") {
            clean = String(clean[..<colon])
        }
        let lowered = clean.lowercased()
        for prefix in ["docker.io/", "index.docker.io/", "registry-1.docker.io/"] {
            if lowered.hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count))
                break
            }
        }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.isEmpty { return nil }
        if parts.count == 1 {
            return ("library", parts[0])
        }
        if parts.count == 2 {
            let owner = parts[0]
            if owner.contains(".") || owner.contains(":") || owner == "localhost" {
                return nil
            }
            return (owner, parts[1])
        }
        return nil
    }

    // MARK: Вспомогательное

    static func queryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=?#/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Подстрочные (без учёта регистра, без исправления опечаток) совпадения
    /// запроса с известными репозиториями из кэша каталога: все категории,
    /// прошлые поиски и карточки `imageInfo`. Docker Hub по `query=it-` отдаёт
    /// 0, поэтому такие совпадения дополняют сетевую выдачу.
    public static func partialSearchMatches(
        in cache: CatalogCache,
        query rawQuery: String,
        limit: Int = 50
    ) -> [CatalogRepository] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        struct Candidate {
            var repository: CatalogRepository
            var text: String
        }
        var seen = Set<String>()
        var candidates: [Candidate] = []
        func add(_ repository: CatalogRepository) {
            guard !isExcludedRepository(namespace: repository.namespace, name: repository.name) else { return }
            guard seen.insert(repository.reference.lowercased()).inserted else { return }
            // Поиск идёт только по имени образа (reference), без описания и
            // теглайна: описание служит для карточки, а не для совпадений.
            candidates.append(Candidate(repository: repository, text: repository.reference.lowercased()))
        }
        for categoryID in cache.repositories.keys.sorted() {
            for repository in cache.repositories[categoryID] ?? [] {
                add(repository)
            }
        }
        for key in cache.searches.keys.sorted() {
            for repository in cache.searches[key] ?? [] {
                add(repository)
            }
        }
        for key in cache.imageInfo.keys.sorted() {
            guard let info = cache.imageInfo[key],
                  let path = repositoryPath(for: key) else { continue }
            let official = info.isOfficial || path.owner.lowercased() == "library"
            let description = info.description.isEmpty
                ? String(info.fullDescription.prefix(200))
                : info.description
            let repository = CatalogRepository(
                name: path.name,
                namespace: official && path.owner.lowercased() == "library" ? "library" : path.owner,
                shortDescription: description,
                pullCount: info.pullCount,
                starCount: info.starCount,
                isOfficial: official,
                isAutomated: info.isAutomated
            )
            add(repository)
        }
        let matches = candidates
            .filter { $0.text.contains(query) }
            .map(\.repository)
        let sorted = matches.sorted { left, right in
            if left.isOfficial != right.isOfficial { return left.isOfficial }
            if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
            if left.starCount != right.starCount { return left.starCount > right.starCount }
            return left.reference.localizedCaseInsensitiveCompare(right.reference) == .orderedAscending
        }
        return Array(sorted.prefix(max(0, limit)))
    }

    /// Склеить выдачу Hub с локальными совпадениями: порядок Hub сохраняется,
    /// локальные дописываются в конец без дублей по `reference` (без учёта
    /// регистра).
    public static func mergeSearchRepositories(
        hub: [CatalogRepository],
        local: [CatalogRepository]
    ) -> [CatalogRepository] {
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for repository in hub + local where seen.insert(repository.reference.lowercased()).inserted {
            result.append(repository)
        }
        return result
    }

    /// Запрос для fallback-поиска в Hub, когда исходный запрос с хвостовой
    /// пунктуацией (`it-`) вернул 0: одна попытка без этой пунктуации.
    static func fallbackSearchQuery(for rawQuery: String) -> String? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let punctuation = CharacterSet(charactersIn: "-_.:/,")
        let cleaned = trimmed.trimmingCharacters(in: punctuation)
        guard cleaned.count >= 2, cleaned != trimmed,
              !cleaned.contains(where: { $0.isWhitespace }) else { return nil }
        return cleaned
    }

    static func partialSearchText(of repository: CatalogRepository) -> String {
        repository.reference.lowercased()
    }

    /// Подстрочное совпадение только по имени образа (`reference`), без
    /// описания/теглайна: Docker Hub умеет возвращать лишние карточки по
    /// описанию, и UI их всё равно отфильтровывает по reference.
    static func partialMatches(query: String, repository: CatalogRepository) -> Bool {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return false }
        return partialSearchText(of: repository).contains(clean)
    }

    static func parsePullCount(_ value: Any?) -> Int64 {
        if let number = value as? NSNumber { return number.int64Value }
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return 0 }
        let text = raw.replacingOccurrences(of: "+", with: "").uppercased()
        let suffix = text.last.map(String.init) ?? ""
        let multiplier: Double
        let digits: String
        switch suffix {
        case "K": multiplier = 1_000; digits = String(text.dropLast())
        case "M": multiplier = 1_000_000; digits = String(text.dropLast())
        case "B": multiplier = 1_000_000_000; digits = String(text.dropLast())
        default: multiplier = 1; digits = text
        }
        guard let number = Double(digits) else { return 0 }
        return Int64(number * multiplier)
    }

    static func parseISODate(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let fraction = ISO8601DateFormatter()
        fraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fraction.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}

/// Декодер turbo-stream (`.data` — React Router): массив значений, ссылки на
/// элементы выражены числами, ключи объектов `_N` ссылаются на имя по индексу.
private struct TurboStreamReader {
    let items: [Any]

    init(data: Data) throws {
        guard let array = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [Any],
              !array.isEmpty else {
            throw CatalogError.decoding
        }
        items = array
    }

    func rootObject() throws -> [String: Any] {
        guard let object = resolveValue(items[0]) as? [String: Any] else {
            throw CatalogError.decoding
        }
        return object
    }

    private func resolveValue(_ raw: Any) -> Any? {
        if let dict = raw as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, value) in dict {
                let name: String
                if key.hasPrefix("_"), let idx = Int(key.dropFirst()),
                   idx >= 0, idx < items.count, let string = items[idx] as? String {
                    name = string
                } else {
                    name = key
                }
                if let resolved = resolveChild(value) {
                    out[name] = resolved
                }
            }
            return out
        }
        if let array = raw as? [Any] {
            return array.compactMap { resolveChild($0) }
        }
        return raw
    }

    private func resolveChild(_ raw: Any) -> Any? {
        if raw is String || raw is [String: Any] || raw is [Any] {
            return resolveValue(raw)
        }
        guard let number = raw as? NSNumber else { return raw }
        let type = String(cString: number.objCType)
        if type == "c" || type == "B" { return number.boolValue }
        let index = number.intValue
        guard index >= 0, index < items.count else { return nil }
        return resolveValue(items[index])
    }
}

public enum CatalogError: Error, Equatable, CustomStringConvertible, Sendable {
    case decoding
    case network(String)

    /// Запрос отменён (устаревший поиск, уход с экрана, выключение ВМ) —
    /// это не ошибка для пользователя, показывать и писать её в журнал не надо.
    public var isCancellation: Bool {
        guard case .network(let message) = self else { return false }
        return Self.isCancellationText(message)
    }

    public static func isCancellationText(_ raw: String) -> Bool {
        let text = raw.lowercased()
        return text.contains("отмен") || text.contains("cancelled") || text.contains("canceled")
            || text.contains("nsurlerrorcancelled")
    }

    public var description: String {
        switch self {
        case .decoding: return "ответ Docker Hub не разбирается"
        case .network(let message):
            if Self.isCancellationText(message) { return "запрос отменён" }
            return "сеть каталога: \(message)"
        }
    }
}

/// Сетевой клиент каталога (отдельный протокол, чтобы тесты не ходили в сеть).
public protocol CatalogHTTPClient: Sendable {
    func get(_ url: String) async throws -> Data
    /// Запрос с ограничением времени: теги не должны держать карточку
    /// образа 15 секунд. Старые/тестовые клиенты могут реализовать только
    /// `get(_:)` — тогда таймаут обеспечивает обёртка в `DockerHubCatalogClient`.
    func get(_ url: String, timeout: TimeInterval) async throws -> Data
}

public extension CatalogHTTPClient {
    func get(_ url: String, timeout: TimeInterval) async throws -> Data {
        try await get(url)
    }
}

public struct URLSessionCatalogClient: CatalogHTTPClient {
    public init() {}

    public func get(_ url: String) async throws -> Data {
        try await get(url, timeout: 15)
    }

    public func get(_ url: String, timeout: TimeInterval) async throws -> Data {
        #if os(iOS) || os(macOS)
        guard let parsed = URL(string: url) else {
            throw CatalogError.network("неверный адрес каталога")
        }
        var request = URLRequest(url: parsed)
        request.timeoutInterval = max(0.5, timeout)
        request.setValue("Stead/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw CatalogError.network("HTTP \(http.statusCode)")
            }
            return data
        } catch let error as CatalogError {
            throw error
        } catch is CancellationError {
            throw CatalogError.network("запрос отменён")
        } catch let error as URLError where error.code == .cancelled {
            throw CatalogError.network("запрос отменён")
        } catch {
            throw CatalogError.network(error.localizedDescription)
        }
        #else
        throw CatalogError.network("URLSession каталога доступен только в приложении")
        #endif
    }
}

/// Кэширующий загрузчик каталога Docker Hub: TTL 24 ч, офлайн-фолбэк на
/// последний кэш, ошибка сети возвращается в результате, а не бросается.
public actor DockerHubCatalogClient {
    public let cacheURL: URL
    public let ttl: TimeInterval
    /// Сколько ждать теги, не задерживая описание и кнопку создания.
    public let tagTimeout: TimeInterval
    /// Пауза перед повтором при HTTP 429 (в тестах — 0).
    public let retryDelay: TimeInterval
    private let http: any CatalogHTTPClient

    public init(
        cacheURL: URL,
        http: any CatalogHTTPClient = URLSessionCatalogClient(),
        ttl: TimeInterval = 24 * 60 * 60,
        tagTimeout: TimeInterval = 3,
        retryDelay: TimeInterval = 0.4
    ) {
        self.cacheURL = cacheURL
        self.http = http
        self.ttl = ttl
        self.tagTimeout = max(0.05, tagTimeout)
        self.retryDelay = max(0, retryDelay)
    }

    private static func isRateLimited(_ error: Error) -> Bool {
        guard let catalogError = error as? CatalogError,
              case .network(let message) = catalogError else { return false }
        let lower = message.lowercased()
        return lower.contains("429")
            || lower.contains("too many requests")
            || lower.contains("rate limit")
    }

    /// Запрос с повтором при 429 и общим жёстким таймаутом: зависший ответ
    /// тегов не должен держать карточку образа.
    private static func timedGet(
        http: any CatalogHTTPClient,
        url: String,
        timeout: TimeInterval,
        attempts: Int = 2,
        retryDelay: TimeInterval
    ) async throws -> Data {
        let deadline = max(0.05, timeout)
        let delay = max(0, retryDelay)
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                var lastError: Error = CatalogError.network("нет ответа")
                for attempt in 0..<max(1, attempts) {
                    try Task.checkCancellation()
                    do {
                        return try await http.get(url, timeout: deadline)
                    } catch {
                        lastError = error
                        if attempt + 1 < attempts, isRateLimited(error) {
                            if delay > 0 {
                                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                            }
                            continue
                        }
                        throw error
                    }
                }
                throw lastError
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                throw CatalogError.network("таймаут запроса каталога")
            }
            do {
                guard let first = try await group.next() else {
                    throw CatalogError.network("нет ответа")
                }
                group.cancelAll()
                return first
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private static func optionalGet(
        http: any CatalogHTTPClient,
        url: String,
        timeout: TimeInterval,
        retryDelay: TimeInterval
    ) async -> Data? {
        try? await timedGet(http: http, url: url, timeout: timeout, attempts: 2, retryDelay: retryDelay)
    }

    private static func fetchTagPage(
        http: any CatalogHTTPClient,
        url: String,
        timeout: TimeInterval,
        retryDelay: TimeInterval
    ) async -> (tags: [CatalogImageTag], total: Int?)? {
        guard let data = await optionalGet(http: http, url: url, timeout: timeout, retryDelay: retryDelay),
              let parsed = try? DockerHubCatalog.parseImageTagsResponse(data: data) else {
            return nil
        }
        return parsed
    }

    public func readCache() -> CatalogCache? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CatalogCache.self, from: data)
    }

    public func writeCache(_ cache: CatalogCache) {
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(cache).write(to: cacheURL, options: .atomic)
        } catch {
            // Кэш — вспомогательный: ошибка записи не должна ломать каталог.
        }
    }

    /// Динамические категории с `GET /v2/categories/`.
    public func loadCategories(refresh: Bool = false) async -> CatalogCategoriesResult {
        let cache = readCache() ?? CatalogCache()
        if !refresh, !cache.categories.isEmpty,
           let at = cache.categoriesUpdatedAt, Date().timeIntervalSince(at) < ttl {
            return CatalogCategoriesResult(
                categories: DockerHubCatalog.filteredCategories(cache.categories),
                fromCache: true,
                offline: false,
                error: nil
            )
        }
        do {
            let data = try await http.get(DockerHubCatalog.categoriesURL)
            let categories = try DockerHubCatalog.parseCategoriesResponse(data)
            var updated = readCache() ?? CatalogCache()
            updated.categories = categories
            updated.categoriesUpdatedAt = Date()
            writeCache(updated)
            return CatalogCategoriesResult(
                categories: categories,
                fromCache: false,
                offline: false,
                error: nil
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            return CatalogCategoriesResult(
                categories: DockerHubCatalog.filteredCategories(cache.categories),
                fromCache: !cache.categories.isEmpty,
                offline: true,
                error: message
            )
        }
    }

    /// Загрузить категорию (страницу `page`, по умолчанию 1). Кэш хранит
    /// только первую страницу: свежий кэш отдаёт `hasMore = true`, чтобы
    /// догрузка следующей страницы пошла из сети. При ошибке сети для
    /// страницы 1 отдаётся последний кэш (даже устаревший) с `offline = true`.
    public func load(
        category: CatalogCategory,
        page: Int = 1,
        refresh: Bool = false
    ) async -> CatalogLoadResult {
        let requestedPage = max(1, page)
        let cache = readCache() ?? CatalogCache()
        let cached = cache.repositories[category.id]
        let fresh = Date().timeIntervalSince(cache.updatedAt) < ttl
        if requestedPage == 1, !refresh, fresh, let cached, !cached.isEmpty {
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: DockerHubCatalog.filteredRepositories(cached),
                fromCache: true,
                offline: false,
                error: nil,
                page: 1,
                hasMore: true,
                total: 0
            )
        }
        let urlString = DockerHubCatalog.categoryDataURL(slug: category.id, page: requestedPage)
        guard URL(string: urlString) != nil else {
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: requestedPage == 1 ? (cached ?? []) : [],
                fromCache: requestedPage == 1 && cached != nil,
                offline: true,
                error: "не удалось собрать адрес категории",
                page: requestedPage,
                hasMore: false,
                total: 0
            )
        }
        do {
            let data = try await http.get(urlString)
            let parsed = try DockerHubCatalog.parseCategoryRepositoriesPage(
                slug: category.id,
                data: data,
                page: requestedPage
            )
            if requestedPage == 1 {
                var updated = readCache() ?? CatalogCache()
                updated.repositories[category.id] = parsed.repositories
                updated.updatedAt = Date()
                writeCache(updated)
            }
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: parsed.repositories,
                fromCache: false,
                offline: false,
                error: nil,
                page: parsed.page,
                hasMore: parsed.hasMore,
                total: parsed.total
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            let fallback = requestedPage == 1
                ? DockerHubCatalog.filteredRepositories(cached ?? [])
                : []
            return CatalogLoadResult(
                categoryID: category.id,
                repositories: fallback,
                fromCache: requestedPage == 1 && cached != nil,
                offline: true,
                error: message,
                page: requestedPage,
                hasMore: false,
                total: 0
            )
        }
    }

    /// Поиск по всем образам Docker Hub: `?query=…&page_size=50&page=N`.
    /// Кэш хранит первую страницу; свежий кэш отдаёт `hasMore = true`.
    public func search(
        query: String,
        page: Int = 1,
        refresh: Bool = false
    ) async -> CatalogSearchResult {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return CatalogSearchResult(query: clean, repositories: [], page: 1, hasMore: false, total: 0)
        }
        let requestedPage = max(1, page)
        let key = clean.lowercased()
        let cache = readCache() ?? CatalogCache()
        let cached = cache.searches[key]
        let fresh = (cache.searchUpdatedAt[key].map { Date().timeIntervalSince($0) < ttl } ?? false)
        if requestedPage == 1, !refresh, fresh, let cached {
            let hub = DockerHubCatalog.filteredRepositories(cached)
            let merged = DockerHubCatalog.mergeSearchRepositories(
                hub: hub,
                local: DockerHubCatalog.partialSearchMatches(in: cache, query: clean)
            )
            return CatalogSearchResult(
                query: clean,
                repositories: merged,
                fromCache: true,
                offline: false,
                error: nil,
                page: 1,
                hasMore: true,
                total: merged.count
            )
        }
        let urlString = DockerHubCatalog.searchURL(query: clean, page: requestedPage)
        do {
            let data = try await http.get(urlString)
            let parsed = try DockerHubCatalog.parseSearchPage(data, page: requestedPage)
            guard requestedPage == 1 else {
                let pageRepositories = parsed.repositories
                return CatalogSearchResult(
                    query: clean,
                    repositories: pageRepositories,
                    fromCache: false,
                    offline: false,
                    error: nil,
                    page: parsed.page,
                    hasMore: parsed.hasMore,
                    total: parsed.total
                )
            }
            let local = DockerHubCatalog.partialSearchMatches(in: cache, query: clean)
            // Новый поиск Hub отдаёт релевантную выдачу (kasmweb/doom, httpd,
            // dhi/http-echo на q=http-doom), а не только подстроку в reference;
            // не отбрасываем её. Локальные совпадения по-прежнему ищутся
            // подстрочно через partialSearchMatches.
            var hub = parsed.repositories
            var merged = DockerHubCatalog.mergeSearchRepositories(hub: hub, local: local)
            // Hub по запросу с хвостовой пунктуацией (`it-`) возвращает 0:
            // одна попытка без неё, результаты фильтруются под исходный запрос.
            if hub.isEmpty, local.isEmpty,
               let fallbackQuery = DockerHubCatalog.fallbackSearchQuery(for: clean),
               let fallbackData = try? await http.get(DockerHubCatalog.searchURL(query: fallbackQuery, page: 1)),
               let fallbackPage = try? DockerHubCatalog.parseSearchPage(fallbackData, page: 1) {
                hub = fallbackPage.repositories.filter {
                    DockerHubCatalog.partialMatches(query: clean, repository: $0)
                }
                merged = DockerHubCatalog.mergeSearchRepositories(hub: hub, local: local)
            }
            var updated = readCache() ?? CatalogCache()
            updated.searches[key] = merged
            updated.searchUpdatedAt[key] = Date()
            writeCache(updated)
            return CatalogSearchResult(
                query: clean,
                repositories: merged,
                fromCache: false,
                offline: false,
                error: nil,
                page: parsed.page,
                hasMore: parsed.hasMore,
                total: max(parsed.total, merged.count)
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            let hub = requestedPage == 1
                ? DockerHubCatalog.filteredRepositories(cached ?? [])
                : []
            let local = requestedPage == 1
                ? DockerHubCatalog.partialSearchMatches(in: cache, query: clean)
                : []
            let fallback = DockerHubCatalog.mergeSearchRepositories(hub: hub, local: local)
            return CatalogSearchResult(
                query: clean,
                repositories: fallback,
                fromCache: requestedPage == 1 && (cached != nil || !local.isEmpty),
                offline: true,
                error: message,
                page: requestedPage,
                hasMore: false,
                total: fallback.count
            )
        }
    }

    /// Полное описание образа: `GET /v2/repositories/<owner>/<name>/`.
    /// Теги запрашиваются параллельно с коротким таймаутом (`tagTimeout`);
    /// для больших репозиториев вроде Envoy, где последние теги — `debug-dev-*`,
    /// дополнительно спрашиваются `name=latest`/`name=stable`. Если теги не
    /// успели, карточка всё равно возвращается с описанием и прежними тегами.
    public func imageInfo(reference rawReference: String, refresh: Bool = false) async -> CatalogImageInfoResult {
        let reference = rawReference.trimmingCharacters(in: .whitespacesAndNewlines)
        let hardenedName = DockerHubCatalog.hardenedRepositoryName(for: reference)
        let path = hardenedName == nil ? DockerHubCatalog.repositoryPath(for: reference) : nil
        guard hardenedName != nil || path != nil else {
            return CatalogImageInfoResult(
                info: nil,
                fromCache: false,
                offline: false,
                error: "Описание доступно только для образов Docker Hub"
            )
        }
        let key = reference.lowercased()
        let cache = readCache() ?? CatalogCache()
        let cached = cache.imageInfo[key]
        let cachedTags = DockerHubCatalog.normalizeImageTags(
            cached?.tags ?? [],
            selected: DockerHubCatalog.referenceTag(from: reference)
        )
        let fresh = (cache.imageInfoUpdatedAt[key].map { Date().timeIntervalSince($0) < ttl } ?? false)
        if !refresh, fresh, var cached, !cachedTags.isEmpty,
           !DockerHubCatalog.needsNamedTagProbe(tags: cachedTags, total: cached.tagCount) {
            cached.tags = cachedTags
            return CatalogImageInfoResult(info: cached, fromCache: true, offline: false, error: nil)
        }
        if let hardenedName {
            return await fetchHardenedImageInfo(
                reference: reference,
                name: hardenedName,
                key: key,
                cached: cached,
                cachedTags: cachedTags
            )
        }
        guard let path else {
            return CatalogImageInfoResult(
                info: nil,
                fromCache: false,
                offline: false,
                error: "Описание доступно только для образов Docker Hub"
            )
        }
        let urlString = DockerHubCatalog.repositoryURL(owner: path.owner, name: path.name)
        let tagName = DockerHubCatalog.referenceTag(from: reference)
        let tagsURL = DockerHubCatalog.repositoryTagsURL(owner: path.owner, name: path.name)
        let tagURL = DockerHubCatalog.repositoryTagURL(owner: path.owner, name: path.name, tag: tagName)
        let http = self.http
        let tagTimeout = self.tagTimeout
        let retryDelay = self.retryDelay
        async let repositoryRequest = Self.timedGet(
            http: http,
            url: urlString,
            timeout: 15,
            attempts: 2,
            retryDelay: retryDelay
        )
        async let baseTagsPage = Self.fetchTagPage(
            http: http,
            url: tagsURL,
            timeout: tagTimeout,
            retryDelay: retryDelay
        )
        async let tagPayload = Self.optionalGet(
            http: http,
            url: tagURL,
            timeout: tagTimeout,
            retryDelay: retryDelay
        )
        do {
            let data = try await repositoryRequest
            let parsedBase = await baseTagsPage
            let tagData = await tagPayload
            var info = try DockerHubCatalog.parseImageInfoResponse(reference: reference, data: data)
            var rawTags = parsedBase?.tags ?? []
            var tagCount = parsedBase?.total
            var tagsFresh = parsedBase != nil
            if let parsedBase,
               (parsedBase.total ?? parsedBase.tags.count) > 0,
               DockerHubCatalog.needsNamedTagProbe(tags: parsedBase.tags, total: parsedBase.total) {
                // У Envoy 85 006 тегов, и last_updated-страница — сплошные
                // debug-dev/tools-dev. name=latest отдаёт v1.40-latest и т.п.;
                // name=stable — стабильную ветку. Оба запроса короткие и идут
                // параллельно.
                async let latestPage = Self.fetchTagPage(
                    http: http,
                    url: DockerHubCatalog.repositoryTagsURL(
                        owner: path.owner, name: path.name, nameFilter: "latest"
                    ),
                    timeout: tagTimeout,
                    retryDelay: retryDelay
                )
                async let stablePage = Self.fetchTagPage(
                    http: http,
                    url: DockerHubCatalog.repositoryTagsURL(
                        owner: path.owner, name: path.name, nameFilter: "stable"
                    ),
                    timeout: tagTimeout,
                    retryDelay: retryDelay
                )
                let probes = [await latestPage, await stablePage].compactMap { $0 }
                for probe in probes {
                    rawTags.append(contentsOf: probe.tags)
                    if tagCount == nil { tagCount = probe.total }
                    if !probe.tags.isEmpty { tagsFresh = true }
                }
            }
            var tags = DockerHubCatalog.normalizeImageTags(rawTags, selected: tagName)
            if tags.isEmpty, !cachedTags.isEmpty {
                // Сеть по тегам не ответила, но прежние теги уже известны —
                // не теряем список и не кэшируем пустой ответ.
                tags = cachedTags
                tagCount = cached?.tagCount ?? tagCount
            }
            info.tags = tags
            info.tagCount = tagCount
            if let tagData,
               let detail = try? DockerHubCatalog.parseImageTagResponse(data: tagData) {
                if !DockerHubCatalog.isArtifactImageTag(detail.name) {
                    if let index = info.tags.firstIndex(where: { $0.name == detail.name }) {
                        info.tags.remove(at: index)
                    }
                    info.tags.insert(detail, at: 0)
                }
                info.digest = detail.digest
                info.sizeBytes = detail.sizeBytes
                if let updated = detail.lastUpdated {
                    info.lastUpdated = updated
                }
            } else if let index = info.tags.firstIndex(where: { $0.name == tagName }) {
                let selected = info.tags.remove(at: index)
                info.tags.insert(selected, at: 0)
                info.digest = selected.digest
                info.sizeBytes = selected.sizeBytes
                if let updated = selected.lastUpdated {
                    info.lastUpdated = updated
                }
            }
            // Отсутствие тега (404 на /tags/<tag>/) — не ошибка карточки:
            // возвращаем репозиторий со списком тегов, чтобы UI выбрал
            // реальный тег. Неудачу по списку тегов не кэшируем как пустой
            // ответ: при следующем открытии попробуем получить теги снова.
            let tagsMissing = info.tags.isEmpty && !tagsFresh
            let error: String? = tagsMissing
                ? "Не удалось получить список тегов образа \(path.owner)/\(path.name)"
                : nil
            if tagsFresh || !info.tags.isEmpty {
                var updated = readCache() ?? CatalogCache()
                updated.imageInfo[key] = info
                updated.imageInfoUpdatedAt[key] = Date()
                writeCache(updated)
            }
            return CatalogImageInfoResult(
                info: info,
                fromCache: false,
                offline: false,
                error: error
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            return CatalogImageInfoResult(
                info: cached,
                fromCache: cached != nil,
                offline: true,
                error: message
            )
        }
    }

    /// Описание и теги Docker Hardened Images: страница каталога DHI в
    /// Docker Hub — отдельный `.data`-маршрут (turbo-stream), а не
    /// `/v2/repositories/dhi/<name>/` (там 404). Для выбранного тега
    /// догружаем его `tagDefinitionId`, чтобы получить manifest с digest и
    /// размером для arm64.
    private func fetchHardenedImageInfo(
        reference: String,
        name: String,
        key: String,
        cached: CatalogImageInfo?,
        cachedTags: [CatalogImageTag]
    ) async -> CatalogImageInfoResult {
        let http = self.http
        let tagTimeout = self.tagTimeout
        let retryDelay = self.retryDelay
        let tagName = DockerHubCatalog.referenceTag(from: reference)
        do {
            let data = try await Self.timedGet(
                http: http,
                url: DockerHubCatalog.hardenedCatalogURL(name: name),
                timeout: 15,
                attempts: 2,
                retryDelay: retryDelay
            )
            var info = try DockerHubCatalog.parseHardenedImageInfoResponse(reference: reference, data: data)
            var tagsFresh = !info.tags.isEmpty
            if let definitionID = try? DockerHubCatalog.hardenedTagDefinitionID(for: tagName, data: data),
               let detailData = await Self.optionalGet(
                   http: http,
                   url: DockerHubCatalog.hardenedCatalogURL(name: name, tagDefinitionID: definitionID),
                   timeout: tagTimeout,
                   retryDelay: retryDelay
               ),
               let detailed = try? DockerHubCatalog.parseHardenedImageInfoResponse(
                   reference: reference,
                   data: detailData
               ) {
                info = detailed
                tagsFresh = !info.tags.isEmpty || tagsFresh
            }
            let rawCount = info.tags.count
            var tags = DockerHubCatalog.normalizeImageTags(info.tags, selected: tagName)
            var tagCount = rawCount > 0 ? rawCount : info.tagCount
            if tags.isEmpty, !cachedTags.isEmpty {
                tags = cachedTags
                tagCount = cached?.tagCount ?? tagCount
            }
            info.tags = tags
            info.tagCount = tagCount
            info.digest = nil
            info.sizeBytes = nil
            if let selected = tags.first(where: { $0.name == tagName }) {
                info.digest = selected.digest
                info.sizeBytes = selected.sizeBytes
                if let updated = selected.lastUpdated { info.lastUpdated = updated }
            }
            let tagsMissing = info.tags.isEmpty && !tagsFresh
            let error: String? = tagsMissing
                ? "Не удалось получить список тегов образа dhi/\(name)"
                : nil
            if tagsFresh || !info.tags.isEmpty {
                var cache = readCache() ?? CatalogCache()
                cache.imageInfo[key] = info
                cache.imageInfoUpdatedAt[key] = Date()
                writeCache(cache)
            }
            return CatalogImageInfoResult(
                info: info,
                fromCache: false,
                offline: false,
                error: error
            )
        } catch {
            let message = (error as? CatalogError)?.description ?? String(describing: error)
            return CatalogImageInfoResult(
                info: cached,
                fromCache: cached != nil,
                offline: true,
                error: message
            )
        }
    }

    /// Последние сохранённые данные категории (без сети).
    public func cached(categoryID: String) -> [CatalogRepository] {
        DockerHubCatalog.filteredRepositories(readCache()?.repositories[categoryID] ?? [])
    }
}
