import Core
import Foundation
import os

/// 用户的类目列表（PRD-03 §6、D-84）：内置类目，加上停用、改名和自定义类目。保存在设置中；
/// 变化后分类队列按新的选项重新开始。条目中保存的是类目的键，改名不影响已有的分类。
public struct CategoryCatalog: Codable, Equatable, Sendable {
    public struct Custom: Codable, Equatable, Identifiable, Sendable {
        public let key: String
        public var name: String
        /// 发送给分类服务的描述，使用英文（AGENTS.md）。
        public var description: String
        public var isEnabled: Bool

        public var id: String { key }

        public init(key: String, name: String, description: String, isEnabled: Bool = true) {
            self.key = key
            self.name = name
            self.description = description
            self.isEnabled = isEnabled
        }
    }

    /// 全部类目的上限，等于 Jev 的选项上限（PRD-03 §6）。
    public static let maximumCount = 255
    /// AI 候选只把启用的类目加到这个数量（JV-13）：选项太多时描述容易重叠，分类反而更不准。
    public static let suggestionLimit = 30

    public private(set) var custom: [Custom] = []
    public private(set) var disabled: Set<String> = []
    public private(set) var renamed: [String: String] = [:]

    public init() {}

    // MARK: - 读取

    /// 发送给分类服务的选项，`other` 放在最后。只适用于图片的类目不发送（D-81）。
    public var automatic: [CategoryDefinition] {
        let builtIn = Categories.automatic.filter { $0.key != Categories.other && !disabled.contains($0.key) }
        let added = custom.filter(\.isEnabled).map { CategoryDefinition(key: $0.key, description: $0.description) }
        return builtIn + added + Categories.automatic.filter { $0.key == Categories.other }
    }

    /// 手动分类时可选的类目。只适用于图片的类目也在其中（D-81）。
    public var selectableKeys: [String] {
        let builtIn = Categories.defaults.map(\.key).filter { $0 != Categories.other && !disabled.contains($0) }
        return builtIn + custom.filter(\.isEnabled).map(\.key) + [Categories.other]
    }

    public func isEnabled(_ key: String) -> Bool {
        if let category = custom.first(where: { $0.key == key }) { return category.isEnabled }
        return !disabled.contains(key)
    }

    /// 用户起的名字：自定义类目的名称，或内置类目改过的名称。内置类目没改过时为 nil，由 App 按界面语言显示。
    public func displayName(for key: String) -> String? {
        custom.first { $0.key == key }?.name ?? renamed[key]
    }

    public var canAdd: Bool { Categories.defaults.count + custom.count < Self.maximumCount }

    // MARK: - 修改

    /// `other` 不可停用（PRD-03 §6）。
    public mutating func setEnabled(_ isEnabled: Bool, for key: String) {
        guard key != Categories.other else { return }
        if let index = custom.firstIndex(where: { $0.key == key }) {
            custom[index].isEnabled = isEnabled
        } else if isEnabled {
            disabled.remove(key)
        } else {
            disabled.insert(key)
        }
    }

    /// 改内置类目的显示名。名字为空时恢复默认。
    public mutating func rename(_ key: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        renamed[key] = trimmed.isEmpty ? nil : trimmed
    }

    /// 添加自定义类目，返回它的键。超过上限或名称、描述为空时返回 nil。
    /// `keySource` 是生成键用的英文，默认用描述：发送给服务的键也是判断的依据。
    @discardableResult
    public mutating func add(name: String, description: String, keySource: String? = nil) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAdd, !name.isEmpty, !description.isEmpty else { return nil }
        let key = uniqueKey(from: keySource ?? description)
        custom.append(Custom(key: key, name: name, description: description))
        return key
    }

    public mutating func update(_ key: String, name: String, description: String) {
        guard let index = custom.firstIndex(where: { $0.key == key }) else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !description.isEmpty else { return }
        custom[index].name = name
        custom[index].description = description
    }

    /// 只删除自定义类目。已经分到这个类目的条目由 `AppDatabase.removeCategory` 清除。
    public mutating func remove(_ key: String) {
        custom.removeAll { $0.key == key }
    }

    private func uniqueKey(from source: String) -> String {
        let words = source.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.prefix(4)
        let base = words.isEmpty ? "custom_category" : "custom_" + words.joined(separator: "_")
        let taken = Set(Categories.defaults.map(\.key) + custom.map(\.key))
        guard taken.contains(base) else { return base }
        let suffix = (2...).first { !taken.contains("\(base)_\($0)") } ?? 2
        return "\(base)_\(suffix)"
    }

    // MARK: - 保存

    private static let decodeCache = OSAllocatedUnfairLock<(data: Data, catalog: CategoryCatalog)?>(initialState: nil)

    public static func stored(in defaults: UserDefaults = .standard) -> CategoryCatalog {
        guard let data = defaults.data(forKey: Preferences.Key.classificationCategories) else {
            return CategoryCatalog()
        }
        if let cached = decodeCache.withLock({ $0 }), cached.data == data {
            return cached.catalog
        }
        guard let catalog = try? JSONDecoder().decode(CategoryCatalog.self, from: data) else {
            return CategoryCatalog()
        }
        decodeCache.withLock { $0 = (data, catalog) }
        return catalog
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Preferences.Key.classificationCategories)
        Self.decodeCache.withLock { $0 = (data, self) }
    }
}
