import CryptoKit
import Foundation
import Security

nonisolated struct OpenKodoAuthSession: Sendable, Equatable {
    enum Source: String, Sendable, Equatable {
        case cli = "openkodo-cli"
        case environment = "env"
        case manualKeychain = "keychain"

        var displayName: String {
            switch self {
            case .cli: return "OpenKodo CLI"
            case .environment: return "环境变量"
            case .manualKeychain: return "手动 API Key"
            }
        }
    }

    var apiKey: String
    var email: String?
    var source: Source

    /// OpenKodo 的 key 即账号身份；用完整 SHA-256 摘要做缓存绑定、切号判断和提醒身份，
    /// 不展示、不写日志、不含 key 片段。
    var accountKey: String {
        SHA256.hash(data: Data(apiKey.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// OpenKodo 凭据读取：
/// 1. 环境变量 `OPENKODO_API_KEY`（官方 CLI 文档说明它覆盖本地保存的 key）
/// 2. 官方 CLI 的 `~/Library/Application Support/openkodo/config.json`（只读 `api_key` / `email`）
/// 3. cc-bar 自己钥匙串里的手动 key（自动模式最后兜底；手动模式只读这里）
///
/// 不写回 CLI 配置，不修改任何 OpenKodo 文件。
nonisolated enum OpenKodoAuth {
    private static let keychainService = "com.nanvon.ccbar.openkodo"
    private static let keychainAccount = "primary"

    /// 测试注入点：nil 时读真实钥匙串。测试宿主与已安装 App 的签名不同，
    /// 直接读用户已保存的条目会触发钥匙串授权弹窗并阻塞测试。
    nonisolated(unsafe) static var keychainLoadOverride: (@Sendable () -> String?)?

    static func load(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        preference: OpenKodoCredentialPreference = .automatic
    ) -> OpenKodoAuthSession? {
        if preference == .manual {
            if let manualKey = loadFromKeychain(), let key = sanitizeKey(manualKey) {
                return OpenKodoAuthSession(apiKey: key, email: nil, source: .manualKeychain)
            }
            return nil
        }

        // 1. OPENKODO_API_KEY 覆盖本地保存的凭据（与官方 CLI 一致）。
        if let key = sanitizeKey(environment["OPENKODO_API_KEY"]) {
            return OpenKodoAuthSession(apiKey: key, email: nil, source: .environment)
        }

        // 2. 官方 CLI 配置文件。
        if let session = loadFromCLIConfig(homeDirectory: homeDirectory) {
            return session
        }

        // 3. 自动降级读取 Keychain 手动配置。
        if let manualKey = loadFromKeychain(), let key = sanitizeKey(manualKey) {
            return OpenKodoAuthSession(apiKey: key, email: nil, source: .manualKeychain)
        }

        return nil
    }

    static func configURL(homeDirectory: URL) -> URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("openkodo", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    private static func loadFromCLIConfig(homeDirectory: URL) -> OpenKodoAuthSession? {
        let url = configURL(homeDirectory: homeDirectory)
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let rawKey = json["api_key"] as? String
            ?? json["apiKey"] as? String
            ?? json["key"] as? String
        guard let key = sanitizeKey(rawKey) else { return nil }

        let rawEmail = (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = rawEmail?.isEmpty == false ? rawEmail : nil
        return OpenKodoAuthSession(apiKey: key, email: email, source: .cli)
    }

    // MARK: - Keychain 存取

    static func loadFromKeychain() -> String? {
        if let keychainLoadOverride { return keychainLoadOverride() }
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

    /// 与 OpenCode Go / Command Code 同一规则：去首尾空白，至少 10 个字符，只含可打印 ASCII。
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
