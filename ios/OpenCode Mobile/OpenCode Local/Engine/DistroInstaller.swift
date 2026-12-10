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
    var cpuCount: Int
    var perCoreRegion: PerCoreRegionSize
    var flavour: GuestServerSettings.Flavour
    /// The loopback port the guest's server is forwarded to. Fixed for the life of the machine.
    var hostPort: Int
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
    /// The download in flight, so cancelling stops it, and the sampler that reports its bytes.
    private var currentTask: URLSessionDownloadTask?
    private var progressTask: Task<Void, Never>?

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
        LocalLog.write("install starting: \(plan.image.id) \(plan.image.version), \(plan.diskGB) GB disk")
        let files = LocalMachineFiles(id: id)
        try files.createDirectory()
        stage = .idle
        errorMessage = nil
        do {
            let record = try await perform(plan: plan, id: id, files: files)
            stage = .finished
            LocalLog.write("install finished: \(record.id)")
            return record
        } catch {
            // A failed install must not keep a partial disk: the next attempt starts from nothing.
            LocalLog.write("install failed: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            try? files.remove()
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            stage = .idle
            throw error
        }
    }

    /// Stops the install: the download in flight is cancelled and its file thrown away by the
    /// caller's cleanup.
    func cancel() {
        currentTask?.cancel()
        progressTask?.cancel()
        progressTask = nil
        stage = .idle
    }

    private func perform(plan: LocalInstallPlan, id: String, files: LocalMachineFiles) async throws -> LocalMachineRecord {
        try checkSpace(for: plan)

        let totalBytes = Double(max(1, plan.image.downloadBytes))
        var done = 0.0
        try await download(
            plan.image.kernel, to: files.kernel, label: plan.image.kernel.file,
            base: done, span: Double(plan.image.kernel.size) / totalBytes
        )
        done += Double(plan.image.kernel.size) / totalBytes
        try await download(
            plan.image.initrd, to: files.initrd, label: plan.image.initrd.file,
            base: done, span: Double(plan.image.initrd.size) / totalBytes
        )
        done += Double(plan.image.initrd.size) / totalBytes

        // The disk is unpacked as its parts arrive, so the device only ever holds one part beside
        // the raw image rather than all of them.
        guard plan.image.disk.isCompressed else {
            throw InstallError.unsupportedCompression(plan.image.disk.compression)
        }
        let gate = PercentGate()
        let unpacker = try DiskUnpacker(to: files.rootDisk) { [weak self] unpacked in
            let fraction = min(1, Double(unpacked) / Double(max(1, plan.image.disk.size)))
            // One hop per percent, not one per megabyte: eight thousand main-actor updates would
            // cost more than the unpacking.
            guard gate.admit(Int(fraction * 100)) else { return }
            Task { @MainActor in self?.stage = .unpacking(fraction: fraction) }
        }
        for (index, part) in plan.image.disk.parts.enumerated() {
            let label = plan.image.disk.parts.count > 1
                ? "\(part.file) (\(index + 1) of \(plan.image.disk.parts.count))"
                : part.file
            let span = Double(part.size) / totalBytes
            try await download(part, to: files.partialDownload, label: label, base: done, span: span)
            done += span
            stage = .unpacking(fraction: 0)
            let partToUnpack = files.partialDownload
            // Off the main actor: this is the minutes-long step.
            try await Task.detached(priority: .utility) {
                try unpacker.unpack(part: partToUnpack)
            }.value
            try? FileManager.default.removeItem(at: files.partialDownload)
            try Task.checkCancellation()
        }
        LocalLog.write("unpacked the disk to \(plan.image.disk.size) bytes, checking its hash")
        let unpacked = try await Task.detached(priority: .utility) { try unpacker.finish() }.value
        guard unpacked.bytes == plan.image.disk.size, unpacked.sha256 == plan.image.disk.sha256 else {
            throw InstallError.diskMismatch(expected: plan.image.disk.sha256, found: unpacked.sha256)
        }
        // Grown into a hole: the guest's file system is resized on its first boot.
        try await Task.detached(priority: .utility) {
            try unpacker.extend(to: Int64(plan.diskGB) << 30)
        }.value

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
            cpuCount: plan.cpuCount,
            perCoreRegionMB: plan.perCoreRegion.rawValue,
            flavour: plan.flavour,
            guestPort: LocalMachineRecord.defaultGuestPort,
            hostPort: plan.hostPort,
            username: ConnectionProfile.defaultUsername,
            installedAt: Date(),
            lastBootedAt: nil
        )
    }

    /// Downloads one asset, checks it against the catalog's hash, and moves it into place.
    ///
    /// `label` is what the person sees, so it names the asset rather than the scratch file it lands
    /// in. Progress is sampled from the download task's own byte counters: the delegate the async
    /// download API takes never reported `didWriteData` back, which left the label at the figure it
    /// started with while the bytes kept arriving.
    private func download(
        _ asset: DistroAsset,
        to destination: URL,
        label: String,
        base: Double,
        span: Double
    ) async throws {
        let temporary = destination.appendingPathExtension("download")
        try? FileManager.default.removeItem(at: temporary)
        guard let url = URL(string: asset.url) else {
            throw InstallError.assetUnreachable(asset.file)
        }

        stage = .downloading(name: label, fraction: base)
        let downloaded = try await run(
            request: URLRequest(url: url),
            asset: asset,
            label: label,
            base: base,
            span: span
        )
        try FileManager.default.moveItem(at: downloaded, to: temporary)

        let digest = try await Task.detached(priority: .utility) {
            try FileHasher.sha256(of: temporary)
        }.value
        guard digest == asset.sha256 else {
            try? FileManager.default.removeItem(at: temporary)
            throw InstallError.assetMismatch(file: asset.file, expected: asset.sha256, found: digest)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Runs one download to completion, reporting its bytes while it goes, and returns the file
    /// URLSession wrote. Cancelling `cancel()` takes the task down with it.
    private func run(
        request: URLRequest,
        asset: DistroAsset,
        label: String,
        base: Double,
        span: Double
    ) async throws -> URL {
        defer {
            progressTask?.cancel()
            progressTask = nil
            currentTask = nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = ResumeOnce(continuation)
            let task = URLSession.shared.downloadTask(with: request) { location, response, error in
                if let error {
                    resumed.fail(error)
                    return
                }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    resumed.fail(InstallError.assetUnreachable(asset.file))
                    return
                }
                guard let location else {
                    resumed.fail(InstallError.assetUnreachable(asset.file))
                    return
                }
                resumed.succeed(location)
            }
            currentTask = task
            progressTask?.cancel()
            progressTask = Task { [weak self, weak task] in
                while !Task.isCancelled {
                    guard let self, let task else { return }
                    let received = task.countOfBytesReceived
                    let expected = task.countOfBytesExpectedToReceive > 0
                        ? task.countOfBytesExpectedToReceive
                        : asset.size
                    if received > 0, expected > 0 {
                        let here = min(1, Double(received) / Double(expected))
                        self.stage = .downloading(name: label, fraction: base + span * here)
                    }
                    if task.state == .completed || task.state == .canceling { return }
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
            task.resume()
        }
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

    /// Sets the stage from inside a checked continuation, which can only be resumed once.
    private nonisolated final class ResumeOnce: @unchecked Sendable {
        private let continuation: CheckedContinuation<URL, Error>
        private let lock = NSLock()
        private var hasResumed = false

        init(_ continuation: CheckedContinuation<URL, Error>) {
            self.continuation = continuation
        }

        func succeed(_ url: URL) { finish { $0.resume(returning: url) } }

        func fail(_ error: Error) { finish { $0.resume(throwing: error) } }

        private func finish(_ body: (CheckedContinuation<URL, Error>) -> Void) {
            lock.lock()
            defer { lock.unlock() }
            guard !hasResumed else { return }
            hasResumed = true
            body(continuation)
        }
    }
}

/// Lets one integer through per value, so a producer on another thread cannot flood the main actor.
private final class PercentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1

    func admit(_ value: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard value != last else { return false }
        last = value
        return true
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
