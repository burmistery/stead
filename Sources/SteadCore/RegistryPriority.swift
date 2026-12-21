// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import OCIKit

/// Приоритет реестров при поиске образа.
///
/// Список реестров один: Docker Hub и сохранённые пользователем реестры
/// (`ghcr.io`, приватный реестр и т.п.). Верхний в списке имеет приоритет:
/// образ без явного имени реестра (`home-assistant/home-assistant:stable`)
/// ищется во всех реестрах по порядку, и берётся первый, где он есть.
/// Пользователь может двигать реестры местами (включая Docker Hub), порядок
/// хранится в UserDefaults.
public enum RegistryPriority {
    public static let dockerHubHost = "registry-1.docker.io"
    /// Ключ UserDefaults со списком хостов в порядке приоритета (JSON `[String]`).
    public static let defaultsKey = "stead.registryOrder.v1"
    /// Адрес Docker Hub в образе: `docker.io`.
    public static let dockerHubRegistry = "docker.io"

    /// Канонический хост реестра (`docker.io` → `registry-1.docker.io`).
    public static func canonicalHost(_ raw: String) -> String {
        RegistryCredentials.host(for: raw)
    }

    /// Упорядочить доступные реестры: сначала сохранённый порядок (только
    /// существующие реестры), затем новые — Docker Hub первым, остальные по
    /// алфавиту. Docker Hub всегда присутствует в результате.
    public static func orderedHosts(available: [String], saved: [String]) -> [String] {
        var known: [String] = []
        for host in available.map(canonicalHost) where !host.isEmpty && !known.contains(host) {
            known.append(host)
        }
        if !known.contains(dockerHubHost) {
            known.insert(dockerHubHost, at: 0)
        }
        var remaining = Set(known)
        var ordered: [String] = []
        for host in saved.map(canonicalHost) {
            if remaining.remove(host) != nil {
                ordered.append(host)
            }
        }
        let tail = remaining.sorted { lhs, rhs in
            if (lhs == dockerHubHost) != (rhs == dockerHubHost) {
                return lhs == dockerHubHost
            }
            return lhs < rhs
        }
        return ordered + tail
    }

    /// Переставить элементы как SwiftUI `.onMove`: удалить `fromOffsets` и
    /// вставить перед итоговым `toOffset`.
    public static func moved(_ items: [String], fromOffsets: IndexSet, toOffset: Int) -> [String] {
        let sorted = fromOffsets.sorted()
        let moving = sorted.compactMap { $0 >= 0 && $0 < items.count ? items[$0] : nil }
        guard !moving.isEmpty else { return items }
        var out = items
        for index in sorted.reversed() where index >= 0 && index < out.count {
            out.remove(at: index)
        }
        let removedBefore = sorted.filter { $0 < toOffset }.count
        let destination = max(0, min(out.count, toOffset - removedBefore))
        out.insert(contentsOf: moving, at: destination)
        return out
    }

    /// Список реестров для образа в порядке поиска.
    ///
    /// Явный реестр в имени образа (`ghcr.io/owner/repo:tag`, `10.0.0.5:5000/x`)
    /// ограничивает поиск этим реестром. Короткое имя (`owner/repo:tag`,
    /// `nginx:latest`) ищется во всех реестрах по приоритету.
    public static func candidates(for reference: String, orderedHosts: [String]) -> [RegistryCandidate] {
        let raw = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = ImageName.parse(raw) else { return [] }
        if let explicit = explicitRegistry(in: raw) {
            let host = canonicalHost(explicit)
            let ref: String
            if host == dockerHubHost {
                ref = hubReference(name)
            } else {
                ref = ImageName(
                    registry: host,
                    repository: name.repository,
                    tag: name.tag,
                    digest: name.digest
                ).canonical
            }
            return [RegistryCandidate(host: host, reference: ref, isDockerHub: host == dockerHubHost)]
        }
        let hosts = orderedHosts.isEmpty ? [dockerHubHost] : orderedHosts.map(canonicalHost)
        var out: [RegistryCandidate] = []
        for host in hosts where !out.contains(where: { $0.host == host }) {
            if host == dockerHubHost {
                out.append(
                    RegistryCandidate(
                        host: host,
                        reference: hubReference(name),
                        isDockerHub: true
                    )
                )
                continue
            }
            var repository = name.repository
            // `nginx` на Docker Hub — `library/nginx`; в других реестрах
            // префикс `library/` не подставляется.
            if name.registry == dockerHubRegistry, repository.hasPrefix("library/") {
                repository = String(repository.dropFirst("library/".count))
            }
            let candidate = ImageName(
                registry: host,
                repository: repository,
                tag: name.tag,
                digest: name.digest
            )
            out.append(
                RegistryCandidate(
                    host: host,
                    reference: candidate.canonical,
                    isDockerHub: false
                )
            )
        }
        return out
    }

    private static func hubReference(_ name: ImageName) -> String {
        ImageName(
            registry: dockerHubRegistry,
            repository: name.repository,
            tag: name.tag,
            digest: name.digest
        ).canonical
    }

    /// Хост, явно указанный в образе перед первым `/` (`ghcr.io/...`,
    /// `localhost:5000/...`), или `nil` для короткого имени.
    public static func explicitRegistry(in raw: String) -> String? {
        let withoutDigest = raw.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        guard let slash = withoutDigest.firstIndex(of: "/") else { return nil }
        let first = String(withoutDigest[..<slash])
        guard !first.isEmpty else { return nil }
        if first == "localhost" || first.contains(".") || first.contains(":") {
            return first
        }
        return nil
    }
}

/// Кандидат образа в конкретном реестре.
public struct RegistryCandidate: Equatable, Sendable {
    public var host: String
    public var reference: String
    public var isDockerHub: Bool

    public init(host: String, reference: String, isDockerHub: Bool) {
        self.host = host
        self.reference = reference
        self.isDockerHub = isDockerHub
    }
}
