// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import OCIKit

/// Найденный в реестре образ: какой реестр выбран и полное имя образа в нём.
public struct RegistryResolution: Equatable, Sendable {
    public var host: String
    public var reference: String
    public var digest: String
    /// Логин, под которым реестр согласился отдать образ (`nil` — анонимно).
    public var login: String?

    public init(host: String, reference: String, digest: String, login: String?) {
        self.host = host
        self.reference = reference
        self.digest = digest
        self.login = login
    }
}

/// Ошибка поиска образа с указанием реестра, где она случилась: по нему
/// выбирается кнопка «Войти …» и подставляется адрес в форме входа.
public struct RegistryLookupError: Error, LocalizedError, CustomStringConvertible, Sendable {
    public var host: String
    public var error: RegistryError

    public init(host: String, error: RegistryError) {
        self.host = host
        self.error = error
    }

    public var description: String { error.description }
    public var errorDescription: String? { error.description }
    public var needsRegistrySignIn: Bool { error.needsRegistrySignIn }
    public var signInTitle: String? { error.signInTitle }
    public var isNotFound: Bool {
        if case .notFound = error { return true }
        return false
    }
}

/// Поиск образа во всех реестрах по приоритету.
public enum RegistrySearch {
    /// Пройти по реестрам в порядке приоритета и вернуть первый, где образ
    /// доступен для текущей платформы (`plan` проверяет и доступ, и arm64).
    ///
    /// Недоступные/отсутствующие реестры пропускаются: если образа нет в
    /// верхнем реестре, поиск идёт ниже. Если не нашёлся нигде, возвращается
    /// наиболее содержательная ошибка: отказ в доступе (нужен вход) или
    /// неподдерживаемая платформа, иначе «образ не найден».
    public static func resolve(
        reference raw: String,
        orderedHosts: [String],
        client: RegistryClient,
        log: (@Sendable (String) -> Void)? = nil
    ) async throws -> RegistryResolution {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = RegistryPriority.candidates(for: clean, orderedHosts: orderedHosts)
        guard !candidates.isEmpty else {
            throw RegistryError.badReference(clean)
        }
        var failures: [RegistryLookupError] = []
        for candidate in candidates {
            try Task.checkCancellation()
            do {
                let plan = try await client.plan(reference: candidate.reference)
                log?(
                    "образ \(clean) найден в реестре \(candidate.host)"
                        + (candidate.isDockerHub ? " (Docker Hub)" : "")
                )
                return RegistryResolution(
                    host: candidate.host,
                    reference: candidate.reference,
                    digest: plan.digest,
                    login: plan.login
                )
            } catch let error as RegistryError {
                if case .badReference = error { throw error }
                failures.append(RegistryLookupError(host: candidate.host, error: error))
                if case .notFound = error {
                    log?("образа \(clean) нет в реестре \(candidate.host)")
                } else {
                    log?(
                        "реестр \(candidate.host) не отдал образ \(clean): "
                            + error.description
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let wrapped = RegistryError.transferInterrupted(String(describing: error))
                failures.append(RegistryLookupError(host: candidate.host, error: wrapped))
            }
        }
        // «Образ найден, но нет linux/arm64» информативнее чужого 401 из
        // соседнего реестра: иначе закрытый/несуществующий в ghcr путь
        // маскирует найденный на Docker Hub amd64-only образ и UI просит
        // войти в реестр вместо «нет версии для устройства».
        if let platform = failures.first(where: {
            if case .unsupportedPlatform = $0.error { return true }
            return false
        }) {
            throw platform
        }
        if let signIn = failures.first(where: { $0.error.needsRegistrySignIn }) {
            throw signIn
        }
        if let last = failures.last,
           let lastGeneric = failures.first(where: { !$0.isNotFound && $0.host != last.host }) {
            throw lastGeneric
        }
        throw RegistryError.notFound(clean)
    }
}

/// Параметры поиска и загрузки образов из реестров (без привязки к UI):
/// порядок реестров, учётные данные и «Без TLS». Передаётся в фоновые задачи
/// как `Sendable`-снимок.
public struct RegistrySearchContext: Sendable {
    public var orderedHosts: [String]
    public var credentials: (any RegistryCredentialSource)?
    public var insecureHosts: Set<String>

    public init(
        orderedHosts: [String],
        credentials: (any RegistryCredentialSource)?,
        insecureHosts: Set<String>
    ) {
        self.orderedHosts = orderedHosts
        self.credentials = credentials
        self.insecureHosts = insecureHosts
    }

    /// Клиент реестра на переданном транспорте (в приложении —
    /// `URLSessionRegistryTransport`; на Linux-тестах транспорт не нужен).
    public func makeClient(transport: any RegistryTransport) -> RegistryClient {
        RegistryClient(
            transport: transport,
            credentials: credentials,
            insecureHosts: insecureHosts
        )
    }

    /// Заголовок `X-Registry-Auth` для Docker API `POST /images/create`:
    /// base64 от JSON с логином и токеном выбранного реестра.
    public func dockerAuthHeader(for host: String) -> String? {
        let canonical = RegistryPriority.canonicalHost(host)
        guard let credential = credentials?.credentials(for: canonical) else { return nil }
        var server = canonical
        if canonical == RegistryPriority.dockerHubHost {
            server = "https://index.docker.io/v1/"
        }
        let payload: [String: String] = [
            "username": credential.login,
            "password": credential.token,
            "serveraddress": server,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return nil
        }
        return data.base64EncodedString()
    }
}
