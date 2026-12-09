import Darwin
import Foundation
import os
import Security

/// One installed local machine: the distro it came from, the budgets it boots with, and where its
/// server is reachable on the device.
///
/// The record is settings only. The kernel, the initrd, the disk and the seed live as files beside
/// it (`LocalMachineFiles`), so they survive the record and can be deleted without it.
nonisolated struct LocalMachineRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    /// The catalog's id for the image it was installed from.
    var imageID: String
    var distroName: String
    var version: String
    /// The command line the machine boots with, kept so a later engine or app change does not
    /// silently boot the guest differently from the way it was installed.
    var cmdline: String
    var memoryGB: Int
    var diskGB: Int
    /// How many CPUs the guest runs on. Optional so a record written before this was a choice still
    /// decodes; `cpus` then answers what the default would have been.
    var cpuCount: Int?
    /// Each CPU's slice of the translator's cache, in MB. Optional so a record written before the
    /// region became a per-CPU size still decodes — its old key is simply not read.
    var perCoreRegionMB: Int?
    var flavour: GuestServerSettings.Flavour
    /// The port the server listens on inside the guest.
    var guestPort: Int
    /// The port the engine forwards it to on the device, where the app connects.
    var hostPort: Int
    var username: String
    var installedAt: Date
    var lastBootedAt: Date?

    /// The CPUs to start with.
    var cpus: Int { cpuCount ?? min(4, max(1, ProcessInfo.processInfo.activeProcessorCount - 1)) }

    /// Each CPU's slice of the translator's cache.
    var perCoreRegion: PerCoreRegionSize {
        perCoreRegionMB.flatMap(PerCoreRegionSize.init(rawValue:)) ?? .default
    }

    /// The executable region the engine is given: what the CPUs can use between them.
    var regionBytes: UInt64 {
        PerCoreRegionSize.totalBytes(perCore: perCoreRegion, cpus: cpus)
    }

    /// The region in whole megabytes, for the screens.
    var regionMB: Int { perCoreRegion.megabytes * cpus }

    var displayName: String {
        "\(distroName) \(version)"
    }

    /// What the app's Connection Profile calls it.
    var profileName: String {
        "\(displayName) on this iPhone"
    }

    var baseURL: String {
        "http://127.0.0.1:\(hostPort)/"
    }

    static let defaultGuestPort = 4096
}

/// Where one machine's files live.
nonisolated struct LocalMachineFiles: Sendable {
    let directory: URL

    static var root: URL {
        URL.documentsDirectory.appending(path: "LocalMachines", directoryHint: .isDirectory)
    }

    init(id: String) {
        directory = Self.root.appending(path: id, directoryHint: .isDirectory)
    }

    var kernel: URL { directory.appending(path: "vmlinuz") }
    var initrd: URL { directory.appending(path: "initrd.img") }
    var rootDisk: URL { directory.appending(path: "root.img") }
    var seedDisk: URL { directory.appending(path: "seed.img") }
    /// Where a download lands before it is verified and put where it belongs.
    var partialDownload: URL { directory.appending(path: "part.download") }

    var exists: Bool {
        FileManager.default.fileExists(atPath: rootDisk.path)
    }

    func createDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func remove() throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }

    /// The bytes every file of a machine occupies, for the space check before an install.
    static func freeBytes() -> Int64 {
        let values = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return Int64(values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

/// The machines that have been installed, in UserDefaults, beside the app's other settings.
final class LocalMachineStore {
    static let shared = LocalMachineStore()

    private static let defaultsKey = "local_machines"

    private let defaults: UserDefaults
    private(set) var records: [LocalMachineRecord] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        removeRecordsWithoutFiles()
        if let data = defaults.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([LocalMachineRecord].self, from: data) {
            // A record whose files are gone is one the system reclaimed; keeping it would offer a
            // machine that cannot boot.
            records = saved.filter { LocalMachineFiles(id: $0.id).exists }
        }
    }

    func record(id: String) -> LocalMachineRecord? {
        records.first { $0.id == id }
    }

    func upsert(_ record: LocalMachineRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        save()
    }

    /// Removes the record, its files and its secret.
    func remove(id: String) throws {
        records.removeAll { $0.id == id }
        save()
        try LocalMachineFiles(id: id).remove()
        LocalMachineSecret.remove(id: id)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    private func removeRecordsWithoutFiles() {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode([LocalMachineRecord].self, from: data),
              saved.contains(where: { !LocalMachineFiles(id: $0.id).exists })
        else { return }
        let kept = saved.filter { LocalMachineFiles(id: $0.id).exists }
        if let data = try? JSONEncoder().encode(kept) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// The guest's server password, kept in the Keychain rather than beside the record.
///
/// The password is the only secret a machine has, and the app also stores it in the Connection
/// Profile it makes, so this copy is what re-creates that profile (or a fresh one) after a reinstall
/// or after the profile was deleted.
nonisolated enum LocalMachineSecret {
    private static let service = "dev.opencode.mobile.local.machine"

    /// A password for `OPENCODE_SERVER_PASSWORD`: 24 random bytes, URL-safe so it survives a shell
    /// and a systemd `Environment=` line without quoting.
    static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            // Falling back to a weaker password beats failing an install: the server is reachable
            // only through the machine's own forwarded loopback port.
            return UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func store(_ password: String, id: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = Data(password.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            Logger.local.error("could not store the machine's password: OSStatus \(status)")
        }
    }

    static func password(id: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func remove(id: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// A host port nothing is listening on, for a machine's forwarded server.
nonisolated enum LocalPortAllocator {
    /// Whether `port` can be bound on the loopback interface right now. A machine keeps its port
    /// across launches, and another app may have taken it in between; the engine skips a forward it
    /// cannot bind rather than failing, so this is the check that turns that into a new port.
    static func isFree(port: Int) -> Bool {
        guard port > 0, port <= Int(UInt16.max) else { return false }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0
    }

    /// Asks the system for a free port by binding one and letting it go again. The engine takes the
    /// port when the machine starts, a moment later; a port taken in between shows up as the server
    /// being unreachable, which the machine view reports and a retry fixes.
    static func freePort() -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return 4096 }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return 4096 }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(descriptor, sockaddrPointer, &length)
            }
        }
        guard named == 0 else { return 4096 }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
