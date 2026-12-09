import CryptoKit
import Foundation
import Observation
import OpenCodeKit
import os

/// What an install is asked for, before anything is downloaded.
nonisolated struct LocalInstallPlan: Sendable {
    var image: DistroImage
    var memoryGB: Int
    var diskGB: Int
    var executableRegion: ExecutableRegionSize
    var flavour: GuestServerSettings.Flavour
    /// The password the guest's server is started with, already generated.
    var serverPassword: String
}

/// Downloads a distro and puts its four files on the device, reporting where it is as it goes.
///
/// Nothing here talks to the engine: an install produces the files a machine boots from, and
/// `LocalMachineHost` writes the record once this returns. Every step is resumable by starting
/// again, not by continuing a partial file, so a cancelled or failed install leaves a directory that
/// the next attempt replaces.
@Observable
final class DistroInstaller {
    nonisolated enum Stage: Equatable, Sendable {
        case idle
        case catalog
        case downloading(name: String, fraction: Double)
        case unpacking(fraction: Double)
        case seeding
        case finished

        var isWorking: Bool {
            switch self {
            case .idle, .finished: false
            default: true
            }
        }
    }

    private(set) var stage: Stage = .idle
    private(set) var errorMessage: String?
    /// Set by the install button; cancelling stops the download and leaves nothing behind.
    private var task: Task<Int64, Error>?

    /// The catalog the install screen lists.
    func loadCatalog() async throws -> [DistroImage] {
        stage = .catalog
        var request = URLRequest(url: DistroCatalog.catalogURL)
        request.timeoutInterval = 30
        request.cachePolicy = .reloadRevalidatingCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw InstallError.catalogUnreachable
        }
        let images = try DistroCatalog.payload(from: data).images
        stage = .idle
        return images
    }

    /// Downloads, unpacks and seeds one machine. Returns once its files are all on the device.
    @discardableResult
    func install(_ plan: LocalInstallPlan) async throws -> LocalMachineRecord {
        let id = UUID().uuidString
        let files = LocalMachineFiles(id: id)
        try files.createDirectory()
        stage = .idle
        errorMessage = nil
        do {
            let record = try await perform(plan: plan, id: id, files: files)
            stage = .finished
            return record
        } catch {
            // A failed install must not keep a partial disk: the next attempt starts from nothing.
            try? files.remove()
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            stage = .idle
            throw error
        }
    }

    func cancel() {
        task?.cancel()
        stage = .idle
    }

    private func perform(plan: LocalInstallPlan, id: String, files: LocalMachineFiles) async throws -> LocalMachineRecord {
        try checkSpace(for: plan)

        try await download(plan.image.kernel, to: files.kernel)
        try await download(plan.image.initrd, to: files.initrd)

        // The disk is unpacked as its parts arrive, so the device only ever holds one part beside
        // the raw image rather than all of them.
        guard plan.image.disk.isCompressed else {
            throw InstallError.unsupportedCompression(plan.image.disk.compression)
        }
        let unpacker = try DiskUnpacker(to: files.rootDisk) { [weak self] unpacked in
            let fraction = min(1, Double(unpacked) / Double(max(1, plan.image.disk.size)))
            Task { @MainActor in self?.stage = .unpacking(fraction: fraction) }
        }
        for part in plan.image.disk.parts {
            try await download(part, to: files.partialDownload)
            stage = .unpacking(fraction: 0)
            try unpacker.unpack(part: files.partialDownload)
            try? FileManager.default.removeItem(at: files.partialDownload)
            try Task.checkCancellation()
        }
        let unpacked = try unpacker.finish()
        guard unpacked.bytes == plan.image.disk.size, unpacked.sha256 == plan.image.disk.sha256 else {
            throw InstallError.diskMismatch(expected: plan.image.disk.sha256, found: unpacked.sha256)
        }
        // Grown into a hole: the guest's file system is resized on its first boot.
        try unpacker.extend(to: Int64(plan.diskGB) << 30)

        stage = .seeding
        let settings = GuestServerSettings(
            flavour: plan.flavour,
            port: LocalMachineRecord.defaultGuestPort,
            password: plan.serverPassword,
            username: ConnectionProfile.defaultUsername,
            ocdSource: nil
        )
        let seed = try CloudInitSeed.image(
            userData: GuestProvisioning.userData(settings: settings),
            metaData: GuestProvisioning.metaData(instanceID: id, hostname: DistroImage.hostname(for: plan.image.id))
        )
        try seed.write(to: files.seedDisk, options: .atomic)

        LocalMachineSecret.store(plan.serverPassword, id: id)

        return LocalMachineRecord(
            id: id,
            imageID: plan.image.id,
            distroName: plan.image.name,
            version: plan.image.version,
            cmdline: DistroCatalog.cmdline(for: plan.image),
            memoryGB: plan.memoryGB,
            diskGB: plan.diskGB,
            executableRegion: plan.executableRegion,
            flavour: plan.flavour,
            guestPort: LocalMachineRecord.defaultGuestPort,
            hostPort: LocalPortAllocator.freePort(),
            username: ConnectionProfile.defaultUsername,
            installedAt: Date(),
            lastBootedAt: nil
        )
    }

    /// Downloads one asset, checks it against the catalog's hash, and moves it into place.
    private func download(_ asset: DistroAsset, to destination: URL) async throws {
        let temporary = destination.appendingPathExtension("download")
        try? FileManager.default.removeItem(at: temporary)

        let name = destination.lastPathComponent
        stage = .downloading(name: name, fraction: 0)
        let reporter = StageReporter(installer: self, name: name, total: asset.size)

        let (downloaded, response) = try await URLSession.shared.download(from: URL(string: asset.url)!, delegate: reporter)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw InstallError.assetUnreachable(asset.file)
        }
        try FileManager.default.moveItem(at: downloaded, to: temporary)

        let digest = try FileHasher.sha256(of: temporary)
        guard digest == asset.sha256 else {
            try? FileManager.default.removeItem(at: temporary)
            throw InstallError.assetMismatch(file: asset.file, expected: asset.sha256, found: digest)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Refuses an install the device cannot hold, before the long download rather than after it.
    private func checkSpace(for plan: LocalInstallPlan) throws {
        // The raw image's data, not its declared length: the unpacker writes holes for zeroes.
        let needed = plan.image.downloadBytes + plan.image.disk.size / 2
        let free = LocalMachineFiles.freeBytes()
        guard free > needed else {
            throw InstallError.notEnoughSpace(needed: needed, free: free)
        }
    }

    fileprivate func report(name: String, written: Int64, total: Int64) {
        let fraction = total > 0 ? min(1, Double(written) / Double(total)) : 0
        stage = .downloading(name: name, fraction: fraction)
    }
}

/// Turns URLSession's download progress into a stage update on the main actor.
private nonisolated final class StageReporter: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private weak var installer: DistroInstaller?
    private let name: String
    private let total: Int64

    init(installer: DistroInstaller, name: String, total: Int64) {
        self.installer = installer
        self.name = name
        self.total = total
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : total
        Task { @MainActor [installer, name] in
            installer?.report(name: name, written: totalBytesWritten, total: expected)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is moved by the caller; URLSession deletes `location` when this returns.
    }
}

nonisolated enum FileHasher {
    /// The SHA-256 of a file on disk, read in chunks so a multi-gigabyte image does not load at once.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated enum InstallError: Error, Equatable, LocalizedError {
    case catalogUnreachable
    case assetUnreachable(String)
    case assetMismatch(file: String, expected: String, found: String)
    case diskMismatch(expected: String, found: String)
    case unsupportedCompression(String)
    case notEnoughSpace(needed: Int64, free: Int64)

    var errorDescription: String? {
        switch self {
        case .catalogUnreachable:
            "The distro list could not be downloaded. Check the connection and try again."
        case let .assetUnreachable(file):
            "Downloading \(file) failed."
        case let .assetMismatch(file, _, _):
            "\(file) did not match the checksum in the catalog, so it was thrown away."
        case .diskMismatch:
            "The disk did not unpack to what the catalog describes, so the install was abandoned."
        case let .unsupportedCompression(format):
            "This app cannot unpack a \(format) disk."
        case let .notEnoughSpace(needed, free):
            "The install needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) "
                + "and the device has \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free."
        }
    }
}
