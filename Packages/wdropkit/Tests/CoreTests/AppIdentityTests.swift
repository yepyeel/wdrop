import Testing

@testable import Core

/// D-69：正式版、测试版和开发版是同一个产品的不同构建。
struct AppIdentityTests {
    @Test func buildsOfTheSameProductMatch() {
        let production = AppIdentity.productionBundleID
        #expect(AppIdentity.isSameProduct(production, production))
        #expect(AppIdentity.isSameProduct(production, "\(production).dev"))
        #expect(AppIdentity.isSameProduct("\(production).beta", production))
        #expect(AppIdentity.isSameProduct("\(production).dev", "\(production).beta"))
    }

    @Test func otherAppsDoNotMatch() {
        let production = AppIdentity.productionBundleID
        #expect(!AppIdentity.isSameProduct(production, "com.example.other"))
        #expect(!AppIdentity.isSameProduct(production, "\(production).helper"))
        #expect(!AppIdentity.isSameProduct(production, "com.example.other.dev"))
    }
}
