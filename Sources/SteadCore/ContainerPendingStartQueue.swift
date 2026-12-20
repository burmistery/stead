// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation

/// Отложенный запуск контейнера: ключ локальной записи (или Docker Id, если
/// локальной записи нет) и id строки UI, за которой закреплена попытка.
public struct PendingContainerStart: Equatable, Sendable {
    public var key: String
    public var rowID: String

    public init(key: String, rowID: String) {
        self.key = key
        self.rowID = rowID
    }
}

/// Очередь запусков, нажатых при выключенной ВМ или до готовности Docker.
/// Каждый ▶ добавляет свой элемент и не затирает предыдущий: после старта
/// движка запускаются все выбранные контейнеры в порядке нажатия.
public struct ContainerPendingStartQueue: Equatable, Sendable {
    public private(set) var items: [PendingContainerStart]

    public init(_ items: [PendingContainerStart] = []) {
        self.items = items
    }

    public var isEmpty: Bool { items.isEmpty }
    public var first: PendingContainerStart? { items.first }

    /// Добавить запуск, если та же строка/ключ ещё не в очереди.
    public mutating func enqueue(key: String, rowID: String) {
        guard !contains(key: key, rowID: rowID) else { return }
        items.append(PendingContainerStart(key: key, rowID: rowID))
    }

    public func contains(key: String?, rowID: String?) -> Bool {
        if let rowID, items.contains(where: { $0.rowID == rowID }) { return true }
        if let key, items.contains(where: { $0.key == key }) { return true }
        return false
    }

    /// Есть ли в очереди запуск этой строки: совпадение по id строки или по
    /// любому из её ключей (локальный id, Docker Id, id строки).
    public func contains(rowID: String, keys: [String?]) -> Bool {
        let candidates = Set(keys.compactMap { $0 })
        return items.contains { $0.rowID == rowID || candidates.contains($0.key) }
    }

    public mutating func remove(key: String?, rowID: String?) {
        items.removeAll { item in
            if let rowID, item.rowID == rowID { return true }
            if let key, item.key == key { return true }
            return false
        }
    }

    public mutating func remove(rowID: String, keys: [String?]) {
        let candidates = Set(keys.compactMap { $0 })
        items.removeAll { item in
            item.rowID == rowID || candidates.contains(item.key)
        }
    }

    @discardableResult
    public mutating func removeFirst() -> PendingContainerStart? {
        guard !items.isEmpty else { return nil }
        return items.removeFirst()
    }

    public mutating func removeAll() {
        items.removeAll()
    }
}
