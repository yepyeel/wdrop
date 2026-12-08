import Core
import Foundation
import Testing

@testable import Classification

/// PRD-03 §6、D-84：类目的启用、停用、改名和自定义。
struct CategoryCatalogTests {
    @Test func defaultCatalogMatchesBuiltInCategories() {
        let catalog = CategoryCatalog()
        #expect(catalog.automatic == Categories.automatic)
        #expect(catalog.selectableKeys.count == Categories.defaults.count)
        #expect(catalog.selectableKeys.last == Categories.other)
    }

    /// D-81：图片类目不发送给服务，手动分类时仍然可选。
    @Test func imageOnlyCategoriesStaySelectable() {
        let catalog = CategoryCatalog()
        #expect(Categories.imageOnly.allSatisfy { catalog.selectableKeys.contains($0) })
        #expect(!catalog.automatic.contains { Categories.imageOnly.contains($0.key) })
    }

    @Test func disabledCategoriesAreNotOffered() {
        var catalog = CategoryCatalog()
        catalog.setEnabled(false, for: "resume")
        #expect(!catalog.isEnabled("resume"))
        #expect(!catalog.automatic.contains { $0.key == "resume" })
        #expect(!catalog.selectableKeys.contains("resume"))
        catalog.setEnabled(true, for: "resume")
        #expect(catalog.automatic == Categories.automatic)
    }

    /// PRD-03 §6：`other` 不可停用，并且总在最后。
    @Test func otherCannotBeDisabledAndStaysLast() throws {
        var catalog = CategoryCatalog()
        catalog.setEnabled(false, for: Categories.other)
        catalog.add(name: "食谱", description: "Cooking recipes")
        #expect(catalog.isEnabled(Categories.other))
        #expect(catalog.automatic.last?.key == Categories.other)
        #expect(catalog.automatic.dropLast().last?.description == "Cooking recipes")
    }

    @Test func customCategoryKeysAreEnglishAndUnique() throws {
        var catalog = CategoryCatalog()
        let firstKey = catalog.add(name: "食谱", description: "Cooking recipes and meal plans")
        let first = try #require(firstKey)
        let secondKey = catalog.add(name: "菜谱", description: "Cooking recipes and meal plans")
        let second = try #require(secondKey)
        #expect(first == "custom_cooking_recipes_and_meal")
        #expect(second == "custom_cooking_recipes_and_meal_2")
        let fromNameKey = catalog.add(name: "旅行", description: "Trips", keySource: "Travel Plans")
        let fromName = try #require(fromNameKey)
        #expect(fromName == "custom_travel_plans")
        // 描述不是英文时也要有合法的键
        let fallbackKey = catalog.add(name: "杂项", description: "中文描述")
        let fallback = try #require(fallbackKey)
        #expect(fallback == "custom_category")
    }

    @Test func blankCategoriesAreRejected() {
        var catalog = CategoryCatalog()
        #expect(catalog.add(name: "  ", description: "Something") == nil)
        #expect(catalog.add(name: "名称", description: "\n") == nil)
        #expect(catalog.custom.isEmpty)
    }

    /// PRD-03 §6：总数上限 255 个。
    @Test func catalogStopsAtTheServiceLimit() {
        var catalog = CategoryCatalog()
        for index in 0..<CategoryCatalog.maximumCount {
            catalog.add(name: "c\(index)", description: "Category \(index)")
        }
        #expect(!catalog.canAdd)
        #expect(Categories.defaults.count + catalog.custom.count == CategoryCatalog.maximumCount)
    }

    @Test func renamingOnlyChangesTheDisplayName() {
        var catalog = CategoryCatalog()
        #expect(catalog.displayName(for: "resume") == nil)
        catalog.rename("resume", to: " 简历档案 ")
        #expect(catalog.displayName(for: "resume") == "简历档案")
        #expect(catalog.automatic == Categories.automatic)
        catalog.rename("resume", to: "")
        #expect(catalog.displayName(for: "resume") == nil)
    }

    @Test func customCategoriesCanBeEditedAndRemoved() throws {
        var catalog = CategoryCatalog()
        let keyKey = catalog.add(name: "食谱", description: "Recipes")
        let key = try #require(keyKey)
        catalog.update(key, name: "菜谱", description: "Cooking recipes")
        #expect(catalog.displayName(for: key) == "菜谱")
        #expect(catalog.automatic.contains(CategoryDefinition(key: key, description: "Cooking recipes")))
        catalog.setEnabled(false, for: key)
        #expect(!catalog.automatic.contains { $0.key == key })
        #expect(catalog.displayName(for: key) == "菜谱")
        catalog.remove(key)
        #expect(catalog.displayName(for: key) == nil)
    }

    @Test func catalogPersistsInDefaults() throws {
        let name = "category-catalog-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(CategoryCatalog.stored(in: defaults) == CategoryCatalog())
        var catalog = CategoryCatalog()
        catalog.add(name: "食谱", description: "Recipes")
        catalog.setEnabled(false, for: "travel")
        catalog.rename("media", to: "影音资料")
        catalog.save(to: defaults)
        #expect(CategoryCatalog.stored(in: defaults) == catalog)
    }
}
