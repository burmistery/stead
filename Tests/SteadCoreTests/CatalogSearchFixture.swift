import Foundation

/// Сборка `.data`-ответов Docker Hub (turbo-stream) для тестов парсеров.
enum CatalogSearchFixture {
    static func turboData(routeKey: String, data: [String: Any]) -> Data {
        var items: [Any] = [""]
        func add(_ value: Any) -> Int {
            items.append(value)
            return items.count - 1
        }
        func encode(_ value: Any) -> Int {
            if let dict = value as? [String: Any] {
                var raw: [String: Any] = [:]
                for key in dict.keys.sorted() {
                    let keyIndex = add(key)
                    raw["_\(keyIndex)"] = encode(dict[key]!)
                }
                return add(raw)
            }
            if let list = value as? [Any] {
                let indexes = list.map { encode($0) }
                return add(indexes)
            }
            return add(value)
        }
        let dataIndex = encode(data)
        let dataKey = add("data")
        let route = add(["_\(dataKey)": dataIndex])
        let routeKeyIndex = add(routeKey)
        items[0] = ["_\(routeKeyIndex)": route]
        return try! JSONSerialization.data(withJSONObject: items)
    }

    static func item(
        slug: String,
        description: String = "",
        pull: String = "",
        stars: Int = 0,
        badge: String = "",
        type: String = "image",
        architectures: [String]? = ["arm64"],
        operatingSystems: [String]? = ["linux"],
        publisher: String? = nil
    ) -> [String: Any] {
        var value: [String: Any] = [
            "slug": slug,
            "short_description": description,
            "pull_count": pull,
            "star_count": stars,
            "type": type,
        ]
        if !badge.isEmpty { value["badge"] = badge }
        if let architectures {
            value["architectures"] = architectures.map { ["name": $0, "label": $0] }
        }
        if let operatingSystems {
            value["operating_systems"] = operatingSystems.map { ["name": $0, "label": $0] }
        }
        let publisherName: String
        if let publisher {
            publisherName = publisher
        } else if slug.contains("/") {
            publisherName = String(slug.split(separator: "/")[0])
        } else if badge == "official" {
            publisherName = "library"
        } else {
            publisherName = ""
        }
        if !publisherName.isEmpty {
            value["publisher"] = ["name": publisherName]
        }
        return value
    }

    static func searchData(
        query: String = "nginx",
        page: Int? = nil,
        pageSize: Int = 30,
        total: Int,
        results: [[String: Any]]
    ) -> Data {
        var data: [String: Any] = [
            "query": query,
            "searchResults": [
                "total": total,
                "results": results,
            ],
        ]
        if let page {
            data["paging"] = ["page": page, "pageSize": pageSize, "total": total]
        }
        return turboData(routeKey: "routes/_layout.search", data: data)
    }
}
