@testable import CommsCore
import PrismAuth
import Security
import XCTest

final class TokenStorageTests: XCTestCase {
    let origin = try! ServerOrigin("https://prism.example.com")

    func testKeychainFlavourPerPlatform() throws {
        let store = CommsTokenStorage.keychain()
        #if os(macOS)
        // The Mac stays on the login keychain for now, through the scoped store.
        XCTAssertFalse(CommsTokenStorage.usesDataProtectionKeychain)
        let k = try XCTUnwrap(store as? MacKeychainTokenStore)
        XCTAssertFalse(k.dataProtection)
        XCTAssertEqual(k.service, "com.example.comms")
        #else
        let k = try XCTUnwrap(store as? KeychainTokenStore)
        XCTAssertTrue(k.useDataProtectionKeychain)
        XCTAssertEqual(k.service, "com.example.comms")
        XCTAssertNil(k.accessGroup)
        #endif
    }

    #if os(macOS)
    /// Root cause of the 0.3.0 / 0.3.1 lost sign-ins: a query without
    /// `kSecUseDataProtectionKeychain` searches (and deletes from) both keychains. Both scoped
    /// stores must always say which keychain they mean.
    func testMacStoresAlwaysNameTheirKeychain() {
        let login = MacKeychainTokenStore(service: "s", dataProtection: false).baseQuery(origin)
        let modern = MacKeychainTokenStore(service: "s", dataProtection: true).baseQuery(origin)
        XCTAssertEqual(login[kSecUseDataProtectionKeychain as String] as? Bool, false, "absent would also match data-protection items")
        XCTAssertEqual(modern[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(login[kSecAttrSynchronizable as String] as? Bool, false)
    }
    #endif

    /// Two keychain stores whose `legacy` removal also reaches the primary item — what an
    /// unscoped login-keychain query does on macOS. 0.3.0 returned nil here (silent sign-out).
    final class OverlappingStores: @unchecked Sendable {
        let lock = NSLock()
        var primaryItems: [ServerOrigin: String] = [:]
        var legacyItems: [ServerOrigin: String] = [:]
        struct Primary: TokenStore {
            let s: OverlappingStores
            func token(for o: ServerOrigin) throws -> String? { s.lock.withLock { s.primaryItems[o] } }
            func setToken(_ t: String, for o: ServerOrigin) throws { s.lock.withLock { s.primaryItems[o] = t } }
            func removeToken(for o: ServerOrigin) throws { s.lock.withLock { s.primaryItems[o] = nil } }
        }
        struct Legacy: TokenStore {
            let s: OverlappingStores
            func token(for o: ServerOrigin) throws -> String? { s.lock.withLock { s.legacyItems[o] ?? s.primaryItems[o] } }
            func setToken(_ t: String, for o: ServerOrigin) throws { s.lock.withLock { s.legacyItems[o] = t } }
            func removeToken(for o: ServerOrigin) throws { s.lock.withLock { s.legacyItems[o] = nil; s.primaryItems[o] = nil } }
        }
        var store: MigratingTokenStore { MigratingTokenStore(primary: Primary(s: self), legacy: Legacy(s: self)) }
    }

    func testASignInSurvivesALegacyRemovalThatReachesTheNewItem() throws {
        let k = OverlappingStores()
        try k.store.setToken("pd_new", for: origin)
        XCTAssertEqual(try k.store.token(for: origin), "pd_new", "the sign-in is kept, not silently dropped")
        XCTAssertEqual(try k.store.token(for: origin), "pd_new", "and still there on the next read")
    }

    func testAMigrationSurvivesALegacyRemovalThatReachesTheNewItem() throws {
        let k = OverlappingStores()
        k.legacyItems[origin] = "pd_old"
        XCTAssertEqual(try k.store.token(for: origin), "pd_old")
        XCTAssertEqual(try k.store.token(for: origin), "pd_old", "not lost on the read after the migration")
    }

    func testAWriteNeitherKeychainKeepsIsAnErrorNotASilentSignOut() {
        struct Forgetful: TokenStore {
            func token(for origin: ServerOrigin) throws -> String? { nil }
            func setToken(_ token: String, for origin: ServerOrigin) throws {}
            func removeToken(for origin: ServerOrigin) throws {}
        }
        let store = MigratingTokenStore(primary: Forgetful(), legacy: Forgetful())
        XCTAssertThrowsError(try store.setToken("pd_new", for: origin)) {
            XCTAssertEqual($0 as? CommsTokenStoreError, .notReadableAfterWrite)
        }
    }

    func testAnUnreadablePrimaryWriteFallsBackToTheLegacyKeychain() throws {
        struct WriteOnly: TokenStore {
            func token(for origin: ServerOrigin) throws -> String? { nil }
            func setToken(_ token: String, for origin: ServerOrigin) throws {}
            func removeToken(for origin: ServerOrigin) throws {}
        }
        let legacy = InMemoryTokenStore()
        let store = MigratingTokenStore(primary: WriteOnly(), legacy: legacy)
        try store.setToken("pd_new", for: origin)
        XCTAssertEqual(try legacy.token(for: origin), "pd_new")
        XCTAssertEqual(try store.token(for: origin), "pd_new")
    }

    func testMigrationMovesALegacyTokenOnceAndClearsTheOldItem() throws {
        let primary = InMemoryTokenStore()
        let legacy = InMemoryTokenStore()
        try legacy.setToken("pd_old", for: origin)
        let store = MigratingTokenStore(primary: primary, legacy: legacy)
        XCTAssertEqual(try store.token(for: origin), "pd_old")
        XCTAssertEqual(try primary.token(for: origin), "pd_old", "written to the new keychain")
        XCTAssertNil(try legacy.token(for: origin), "the old item is gone after a successful write")
        XCTAssertEqual(try store.token(for: origin), "pd_old")
    }

    func testPrimaryWinsAndNothingToMigrateIsNil() throws {
        let primary = InMemoryTokenStore()
        let legacy = InMemoryTokenStore()
        let store = MigratingTokenStore(primary: primary, legacy: legacy)
        XCTAssertNil(try store.token(for: origin))
        try primary.setToken("pd_new", for: origin)
        try legacy.setToken("pd_stale", for: origin)
        XCTAssertEqual(try store.token(for: origin), "pd_new")
    }

    func testFailedWriteKeepsTheOldItem() throws {
        struct Refusing: TokenStore {
            func token(for origin: ServerOrigin) throws -> String? { nil }
            func setToken(_ token: String, for origin: ServerOrigin) throws { throw TokenStoreError.keychain(status: -34018) }
            func removeToken(for origin: ServerOrigin) throws {}
        }
        let legacy = InMemoryTokenStore()
        try legacy.setToken("pd_old", for: origin)
        let store = MigratingTokenStore(primary: Refusing(), legacy: legacy)
        XCTAssertEqual(try store.token(for: origin), "pd_old", "still signed in")
        XCTAssertEqual(try legacy.token(for: origin), "pd_old", "nothing lost")
    }

    func testSetAndRemoveClearTheLegacyCopy() throws {
        let primary = InMemoryTokenStore()
        let legacy = InMemoryTokenStore()
        let store = MigratingTokenStore(primary: primary, legacy: legacy)
        try legacy.setToken("pd_old", for: origin)
        try store.setToken("pd_new", for: origin)
        XCTAssertNil(try legacy.token(for: origin))
        try legacy.setToken("pd_old", for: origin)
        try store.removeToken(for: origin)
        XCTAssertNil(try legacy.token(for: origin))
        XCTAssertNil(try primary.token(for: origin))
        XCTAssertNil(try store.token(for: origin), "sign-out leaves nothing to migrate back")
    }

    func testAFailingNewKeychainReadFallsBackToTheLegacyItem() throws {
        struct Throwing: TokenStore {
            func token(for origin: ServerOrigin) throws -> String? { throw TokenStoreError.keychain(status: -25308) }
            func setToken(_ token: String, for origin: ServerOrigin) throws {}
            func removeToken(for origin: ServerOrigin) throws {}
        }
        let legacy = InMemoryTokenStore()
        try legacy.setToken("pd_old", for: origin)
        XCTAssertEqual(try MigratingTokenStore(primary: Throwing(), legacy: legacy).token(for: origin), "pd_old", "not signed out")
        XCTAssertThrowsError(try MigratingTokenStore(primary: Throwing(), legacy: InMemoryTokenStore()).token(for: origin))
    }
}
