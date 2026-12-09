import Foundation
import Security

/// OpenRouter 榜单页用的 API key 存取。
///
/// 与 `OpenCodeGoAuth` 同一套 Keychain 三函数模式，但是**全新的钥匙串项**：
/// service / account 与 OpenCode Go 的 `com.nanvon.ccbar.opencode-go / primary` 互不复用。
/// key 不打印、不落明文、不写进文件；`sanitizeKey` 规则与 `OpenCodeGoAuth` 一致
/// （同 `CommandCodeAuth.sanitizeToken`）。
nonisolated enum OpenRouterAuth {
    private static let keychainService = "ccbar.rankings.openrouter"
    private static let keychainAccount = "openrouter-api-key"

    /// 测试注入点：nil 时读真实钥匙串。测试里临时替换，避免独立测试宿主
    /// 读取用户已保存的钥匙串项（跨进程读取会触发钥匙串授权而阻塞）。
    nonisolated(unsafe) static var loadOverride: (@Sendable () -> String?)?

    // MARK: - Keychain 存取

    static func loadFromKeychain() -> String? {
        if let loadOverride { return loadOverride() }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func saveToKeychain(apiKey: String) -> Bool {
        guard let key = sanitizeKey(apiKey),
              let data = key.data(using: .utf8) else { return false }
        deleteFromKeychain()
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func deleteFromKeychain() -> Bool {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - Key 清洗

    /// 去首尾空白，至少 10 个字符，只含可打印 ASCII。
    static func sanitizeKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10 else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            return nil
        }
        return trimmed
    }
}
