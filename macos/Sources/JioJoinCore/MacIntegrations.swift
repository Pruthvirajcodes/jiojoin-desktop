import Contacts
import Foundation
import Network
import Security

/// Generates and stores the stable 12-hex device identity in macOS Keychain.
public enum KeychainVault {
    private static let service = "com.jiojoin.mac"
    private static let account = "device-id"

    public static func loadOrCreateDeviceId() -> String {
        if let existing = readDeviceId(), !existing.isEmpty {
            return existing
        }
        let generated = randomLocallyAdministeredMac()
        saveDeviceId(generated)
        return generated
    }

    public static func readDeviceId() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public static func saveDeviceId(_ id: String) -> Bool {
        guard let data = id.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated == errSecSuccess }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    /// Generates a locally-administered unicast 48-bit MAC in the same form as Desktop.
    public static func randomLocallyAdministeredMac() -> String {
        var bytes = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] = (bytes[0] & 0xFE) | 0x02
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

/// Resolves caller phone numbers against local macOS Contacts (`Contacts.framework`).
public final class ContactsResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var bySuffix: [String: String] = [:]

    public init(entries: [(number: String, name: String)] = []) {
        for entry in entries {
            let key = PhoneNumber.matchKey(entry.number)
            if !key.isEmpty && !entry.name.isEmpty {
                bySuffix[key] = entry.name
            }
        }
    }

    public func lookup(_ number: String) -> String? {
        let key = PhoneNumber.matchKey(number)
        guard !key.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return bySuffix[key]
    }

    /// Loads macOS Contacts if authorized; silently no-ops if denied or restricted.
    public func refreshFromSystemContacts() async {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        let store = CNContactStore()
        if status == .notDetermined {
            let granted = (try? await store.requestAccess(for: .contacts)) ?? false
            guard granted else { return }
        } else if status != .authorized {
            return
        }

        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
        ]
        let req = CNContactFetchRequest(keysToFetch: keys)
        var map: [String: String] = [:]
        try? store.enumerateContacts(with: req) { contact, _ in
            let full = [contact.givenName, contact.familyName]
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let label = full.isEmpty ? contact.organizationName : full
            guard !label.isEmpty else { return }
            for phone in contact.phoneNumbers {
                let key = PhoneNumber.matchKey(phone.value.stringValue)
                if !key.isEmpty {
                    map[key] = label
                }
            }
        }
        lock.withLock {
            bySuffix = map
        }
    }
}

/// Watches Wi-Fi / Ethernet path changes via `NWPathMonitor` for instant wake/roam recovery.
public final class NetworkMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "jiojoin.netmonitor")

    public init() {}

    public func start(onChange: @escaping @Sendable (_ satisfied: Bool, _ summary: String) -> Void) {
        monitor.pathUpdateHandler = { path in
            let satisfied = path.status == .satisfied
            let iface: String
            if path.usesInterfaceType(.wifi) { iface = "Wi-Fi" }
            else if path.usesInterfaceType(.wiredEthernet) { iface = "Ethernet" }
            else { iface = "other" }
            onChange(satisfied, iface)
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        monitor.cancel()
    }
}

/// Persists call history to ~/Library/Application Support/JioJoinMac/history.json.
public final class HistoryStore {
    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory())
            self.fileURL = appSupport
                .appendingPathComponent("JioJoinMac", isDirectory: true)
                .appendingPathComponent("history.json")
        }
    }

    public func load() -> [CallHistoryItem] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([CallHistoryItem].self, from: data)) ?? []
    }

    public func save(_ items: [CallHistoryItem]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Array(items.prefix(200))) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
