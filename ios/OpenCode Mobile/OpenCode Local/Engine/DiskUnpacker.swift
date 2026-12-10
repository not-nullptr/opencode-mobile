import Compression
import CryptoKit
import Foundation

/// Unpacks one xz-compressed disk part into the raw image the guest boots from.
///
/// The install writes into a raw file the guest sees as a whole disk, so this streams: a 4 MiB
/// compressed chunk in, 1 MiB blocks out. Blocks that are entirely zero become holes instead of
/// bytes on the device, which is most of a freshly built ext4 image and the difference between an
/// install that fits and one that does not. The engine requires a raw image, so unpacking is not
/// optional.
///
/// It is explicitly not main-actor isolated: unpacking an 8 GB image takes minutes, and the install
/// screen has to keep drawing (and stay cancellable) while it runs. The installer calls it from a
/// detached task, one call at a time.
final class DiskUnpacker: @unchecked Sendable {
    private static let inputChunk = 4 << 20
    private static let outputBlock = 1 << 20

    private let descriptor: Int32
    private let zeros: UnsafeMutableRawPointer
    private let buffer: UnsafeMutableRawPointer
    private var filter: OutputFilter?
    private var filled = 0
    private var offset: Int64 = 0
    private var hasher = SHA256()
    private let onProgress: @Sendable (Int64) -> Void

    /// Bytes unpacked so far, which is the size of the raw image as it stands.
    nonisolated var bytesUnpacked: Int64 { offset + Int64(filled) }

    /// Opens `url` for writing, truncating anything already there.
    nonisolated init(to url: URL, onProgress: @escaping @Sendable (Int64) -> Void) throws {
        descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        buffer = .allocate(byteCount: Self.outputBlock, alignment: 16)
        zeros = .allocate(byteCount: Self.outputBlock, alignment: 16)
        zeros.initializeMemory(as: UInt8.self, repeating: 0, count: Self.outputBlock)
        self.onProgress = onProgress
    }

    deinit {
        buffer.deallocate()
        zeros.deallocate()
        close(descriptor)
    }

    /// Unpacks one compressed file, appending to the image.
    nonisolated func unpack(part url: URL) throws {
        let filter = try streamFilter()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: Self.inputChunk), !chunk.isEmpty {
            try filter.write(chunk)
        }
    }

    /// Ends the stream: how long the image is and what it hashes to, for the catalog's own check.
    nonisolated func finish() throws -> (bytes: Int64, sha256: String) {
        try filter?.finalize()
        filter = nil
        try flush()
        guard ftruncate(descriptor, offset) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (offset, digest)
    }

    /// Makes the image `size` bytes long, the added space a hole: the guest's file system grows
    /// into it on its first boot.
    nonisolated func extend(to size: Int64) throws {
        guard ftruncate(descriptor, max(size, offset)) == 0, fsync(descriptor) == 0 else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
    }

    /// Makes the image at least `size` bytes before unpacking starts, so a device that cannot hold
    /// it fails the install at once instead of after a long download.
    static func reserve(_ size: Int64, at url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT, 0o644)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        guard ftruncate(descriptor, size) == 0 else { throw CocoaError(.fileWriteOutOfSpace) }
    }

    /// Apple's own xz decoder: `Compression`'s LZMA stream, which is what the catalog's parts are.
    private func streamFilter() throws -> OutputFilter {
        if let filter { return filter }
        let created = try OutputFilter(.decompress, using: .lzma) { [weak self] data in
            guard let self, let data, !data.isEmpty else { return }
            try self.take(data)
        }
        filter = created
        return created
    }

    private func take(_ data: Data) throws {
        hasher.update(data: data)
        var failure: Error?
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var cursor = base.assumingMemoryBound(to: UInt8.self)
            while remaining > 0 {
                let room = Self.outputBlock - filled
                let chunk = min(room, remaining)
                (buffer + filled).copyMemory(from: cursor, byteCount: chunk)
                filled += chunk
                cursor += chunk
                remaining -= chunk
                if filled == Self.outputBlock {
                    do { try flushBlock() } catch { failure = error }
                }
                if failure != nil { return }
            }
        }
        if let failure { throw failure }
    }

    private func flush() throws {
        guard filled > 0 else { return }
        try flushBlock()
    }

    /// Writes the filled block unless it is all zeroes, and moves the write offset on either way.
    private func flushBlock() throws {
        guard filled > 0 else { return }
        let isZero = filled == Self.outputBlock && memcmp(buffer, zeros, Self.outputBlock) == 0
        if !isZero, pwrite(descriptor, buffer, filled, off_t(offset)) != filled {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        offset += Int64(filled)
        filled = 0
        onProgress(offset)
    }
}
