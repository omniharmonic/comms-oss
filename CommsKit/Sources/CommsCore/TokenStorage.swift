import Foundation
import PrismAuth
#if os(macOS)
import Security
#endif

/// Where Comms keeps its device tokens: one Keychain item per server origin under the app's
/// identifier. The keychain flavour is chosen per platform:
///
/// - **iOS / iPadOS**: the data-protection keychain (this-device-only items). Automatic
///   development signing gives the app its application identifier, which that keychain needs.
/// - **macOS**: the legacy login keychain for now (ruling R20). The data-protection keychain
///   works with the Release signing (Developer ID + "Comms Developer ID" profile), and the
///   one-time migration below is ready for it, but it stays off until a signed Comms build has
///   round-tripped a token (sign in → quit → relaunch → still signed in).
///
/// Why 0.3.0 / 0.3.1 lost every Mac sign-in (diagnosed 2026-11-23): on macOS a keychain query
/// that does not set `kSecUseDataProtectionKeychain` at all searches BOTH keychains for an app
/// that has a keychain access group. PrismKit's `KeychainTokenStore` only sets the key when it is
/// true, so the "legacy" store's `removeToken` (run right after every successful
/// data-protection write, and after the migration) also deleted the token just written. The
/// next read found nothing, the session saw "not signed in" and dropped back to the sign-in
/// screen without an error. `MacKeychainTokenStore` always sets the key, so each store sees
/// only its own keychain, and `MigratingTokenStore` reads a write back before trusting it.
public enum CommsTokenStorage {
    public static let service = "com.example.comms"

    #if os(macOS)
    /// Off on macOS until a signed round-trip of this build is confirmed (see above). Flip to
    /// `hasApplicationIdentifier()` to turn the data-protection keychain on for builds that can
    /// use it (Release); Debug / UI-test runs have no application identifier and would get -34018.
    public static let usesDataProtectionKeychain: Bool = false

    static func hasApplicationIdentifier() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil)
        return (value as? String)?.isEmpty == false
    }
    #else
    public static let usesDataProtectionKeychain = true
    #endif

    public static func keychain() -> any TokenStore {
        #if os(macOS)
        let login = MacKeychainTokenStore(service: service, dataProtection: false)
        guard usesDataProtectionKeychain else { return login }
        return MigratingTokenStore(primary: MacKeychainTokenStore(service: service, dataProtection: true), legacy: login)
        #else
        return KeychainTokenStore(service: service, useDataProtectionKeychain: true)
        #endif
    }
}

/// A token was stored without an error but could not be read back (never the secret itself).
public enum CommsTokenStoreError: Error, Equatable, Sendable {
    case notReadableAfterWrite
}

#if os(macOS)
/// The macOS Keychain store, scoped to exactly one keychain: every query sets
/// `kSecUseDataProtectionKeychain` explicitly (true or false). Leaving it out searches — and
/// deletes from — both the login and the data-protection keychain, which is what silently
/// removed fresh sign-ins in 0.3.0 / 0.3.1. Same item shape as PrismKit's `KeychainTokenStore`
/// (service = app identifier, account = origin, non-synchronizable, this-device-only), so items
/// written by either are read by the other. Never logs or prints the token.
public struct MacKeychainTokenStore: TokenStore {
    public let service: String
    public let dataProtection: Bool

    public init(service: String, dataProtection: Bool) {
        self.service = service
        self.dataProtection = dataProtection
    }

    func baseQuery(_ origin: ServerOrigin) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: origin.value,
            kSecAttrSynchronizable as String: false,
            // Always explicit (see the type comment): false = the login keychain only.
            kSecUseDataProtectionKeychain as String: dataProtection,
        ]
    }

    public func token(for origin: ServerOrigin) throws -> String? {
        var q = baseQuery(origin)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw TokenStoreError.keychain(status: status) }
        guard let data = out as? Data, let s = String(data: data, encoding: .utf8) else { throw TokenStoreError.notUTF8 }
        return s
    }

    public func setToken(_ token: String, for origin: ServerOrigin) throws {
        // Replace rather than update: never a stale duplicate, always the current attributes.
        try removeToken(for: origin)
        var q = baseQuery(origin)
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        q[kSecAttrLabel as String] = "Prism device token"
        q[kSecAttrDescription as String] = "Sign-in for \(origin.value) (revocable in Prism → Account → Devices)"
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw TokenStoreError.keychain(status: status) }
    }

    public func removeToken(for origin: ServerOrigin) throws {
        let status = SecItemDelete(baseQuery(origin) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TokenStoreError.keychain(status: status) }
    }
}
#endif

/// Reads through to a legacy store once: a token found only in `legacy` is written to
/// `primary`, and removed from `legacy` only after that write succeeded (a failed write keeps
/// the old item, so the owner stays signed in). Writes and removals go to `primary`, and
/// removals also clear `legacy` — signing out never leaves an old copy behind.
///
/// Every write is read back before it is trusted, including after the legacy copy is cleared:
/// a keychain that accepts a write and then cannot return it (or a legacy removal that also
/// reaches the new item) falls back to `legacy`, and a token neither keychain keeps is an
/// error, never a silent sign-out.
public struct MigratingTokenStore: TokenStore {
    let primary: any TokenStore
    let legacy: any TokenStore

    public init(primary: any TokenStore, legacy: any TokenStore) {
        self.primary = primary
        self.legacy = legacy
    }

    public func token(for origin: ServerOrigin) throws -> String? {
        // A failing data-protection read falls back to the legacy item instead of signing the
        // owner out (review M6); with neither readable the primary's error is reported.
        let fresh: String?
        do {
            fresh = try primary.token(for: origin)
        } catch {
            if let old = try? legacy.token(for: origin) { return old }
            throw error
        }
        if let fresh { return fresh }
        guard let old = try? legacy.token(for: origin) else { return nil }
        do {
            try primary.setToken(old, for: origin)
        } catch {
            return old // the new keychain refused: keep using (and keeping) the old item
        }
        guard Self.holds(primary, old, origin) else { return old } // write not readable: keep the old item
        try? legacy.removeToken(for: origin)
        if !Self.holds(primary, old, origin) {
            // Removing the old item also took the new one: put the old item back.
            Self.lastPrimaryWriteError = "migrated token not readable after clearing the old item"
            try? legacy.setToken(old, for: origin)
        }
        return old
    }

    public func setToken(_ token: String, for origin: ServerOrigin) throws {
        do {
            try primary.setToken(token, for: origin)
            guard Self.holds(primary, token, origin) else { throw CommsTokenStoreError.notReadableAfterWrite }
        } catch {
            // The data-protection keychain refused (or lost) the write: keep the owner signed in
            // with the login keychain instead of failing the sign-in. Reads fall back to `legacy`.
            Self.lastPrimaryWriteError = String(describing: error)
            try writeLegacy(token, for: origin)
            return
        }
        try? legacy.removeToken(for: origin)
        if !Self.holds(primary, token, origin) {
            Self.lastPrimaryWriteError = "token not readable after clearing the old item"
            try writeLegacy(token, for: origin)
        }
    }

    private func writeLegacy(_ token: String, for origin: ServerOrigin) throws {
        try legacy.setToken(token, for: origin)
        guard Self.holds(legacy, token, origin) else { throw CommsTokenStoreError.notReadableAfterWrite }
    }

    private static func holds(_ store: any TokenStore, _ token: String, _ origin: ServerOrigin) -> Bool {
        ((try? store.token(for: origin)) ?? nil) == token
    }

    /// The last data-protection write failure (diagnostics; never the token).
    nonisolated(unsafe) public static var lastPrimaryWriteError: String?

    public func removeToken(for origin: ServerOrigin) throws {
        try? legacy.removeToken(for: origin)
        try primary.removeToken(for: origin)
    }
}
