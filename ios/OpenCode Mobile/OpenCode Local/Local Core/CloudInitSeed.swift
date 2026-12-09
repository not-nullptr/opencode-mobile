import Foundation

/// The NoCloud seed disk for the OpenCode Local guest: a FAT12 volume labelled `CIDATA` holding
/// the `user-data` and `meta-data` documents cloud-init reads from a read-only second disk.
///
/// The image is built in memory and handed to the VM as raw disk bytes. Linux mounts the volume
/// with its vfat driver and never executes it, so the boot sector carries a BPB and the `0x55AA`
/// signature and no boot code.
///
/// The two names cloud-init looks for are nine characters long, which no 8.3 field can hold, so
/// each file gets a VFAT long-name entry carrying the real name next to a plain 8.3 entry. Without
/// the long name the guest's vfat driver reports `USER-DAT.A`, cloud-init finds no seed, and the
/// machine boots with no server at all.
nonisolated enum CloudInitSeed {
    /// The volume label cloud-init matches, case-insensitively, to identify a NoCloud seed.
    static let volumeLabel = "CIDATA"

    /// A seed this builder refuses to write.
    nonisolated enum Failure: Error, Equatable {
        /// The documents need more clusters than the largest image this builder lays out.
        ///
        /// FAT12 addresses at most 4084 clusters, so at one 512-byte cluster per sector the last
        /// usable image is 2 MiB. A bigger seed needs FAT16, which cloud-init seeds do not use.
        case contentsTooLarge(neededBytes: Int, capacity: Int)
    }

    /// A seed holding exactly these two documents, at the smallest power-of-two size from 512 KiB
    /// that fits both.
    ///
    /// - Throws: `Failure.contentsTooLarge` when the documents do not fit an image this builder
    ///   can lay out.
    static func image(userData: String, metaData: String) throws -> Data {
        let files = [
            SeedFile(name: "user-data", contents: Array(userData.utf8)),
            SeedFile(name: "meta-data", contents: Array(metaData.utf8)),
        ]
        let placements = makePlacements(files)
        let neededClusters = placements.reduce(0) { $0 + $1.clusters.count }
        guard let layout = candidateLayouts.first(where: { $0.clusterCount >= neededClusters }) else {
            let neededBytes = files.reduce(0) { $0 + $1.contents.count }
            throw Failure.contentsTooLarge(
                neededBytes: neededBytes,
                capacity: candidateLayouts.last?.capacity ?? 0
            )
        }

        var image = [UInt8](repeating: 0, count: layout.byteCount)
        writeBootSector(into: &image, layout: layout, volumeID: volumeID(for: files))
        writeFileAllocationTable(into: &image, layout: layout, placements: placements)
        writeRootDirectory(into: &image, layout: layout, placements: placements)
        for placement in placements {
            for (index, cluster) in placement.clusters.enumerated() {
                let start = index * bytesPerSector
                let end = min(start + bytesPerSector, placement.file.contents.count)
                let destination = layout.offset(ofCluster: cluster)
                let length = end - start
                image.replaceSubrange(
                    destination ..< destination + length,
                    with: placement.file.contents[start ..< end]
                )
            }
        }
        return Data(image)
    }

    // MARK: - Geometry

    private static let bytesPerSector = 512
    private static let sectorsPerCluster = 1
    private static let reservedSectorCount = 1
    private static let numberOfFATs = 2
    private static let rootEntryCount = 16
    private static let mediaByte: UInt8 = 0xF8
    private static let sectorsPerTrack = 32
    private static let numberOfHeads = 64
    /// 16 root entries at 32 bytes each: one sector.
    private static let rootDirectorySectors = rootEntryCount * 32 / bytesPerSector
    /// 512 KiB, the smallest seed this builder writes.
    private static let smallestTotalSectors = 1024
    /// 2 MiB: at one sector per cluster the largest power-of-two size whose data region still
    /// fits FAT12's 4084 clusters.
    private static let largestTotalSectors = 4096
    /// Values above this in a 12-bit entry are reserved by the format, so cluster numbers stop
    /// here.
    private static let maximumClusterCount = 4084
    private static let fileAttribute: UInt8 = 0x20
    private static let volumeLabelAttribute: UInt8 = 0x08
    private static let longNameAttribute: UInt8 = 0x0F
    private static let directoryEntrySize = 32

    /// Where each part of one candidate image begins, in bytes.
    private struct Layout {
        let totalSectors: Int
        let fatSectors: Int

        var byteCount: Int { totalSectors * bytesPerSector }
        var fatOffset: Int { reservedSectorCount * bytesPerSector }
        var rootDirectoryOffset: Int {
            (reservedSectorCount + numberOfFATs * fatSectors) * bytesPerSector
        }
        var firstDataSector: Int {
            reservedSectorCount + numberOfFATs * fatSectors + rootDirectorySectors
        }
        var clusterCount: Int { totalSectors - firstDataSector }
        var capacity: Int { clusterCount * bytesPerSector }

        /// Byte offset of the first byte of `cluster`, which starts at 2.
        func offset(ofCluster cluster: Int) -> Int {
            (firstDataSector + cluster - 2) * bytesPerSector
        }
    }

    /// One document to place in the root directory.
    private struct SeedFile {
        /// The name cloud-init opens the file by.
        let name: String
        let contents: [UInt8]
    }

    /// A file together with the clusters it occupies.
    private struct Placement {
        let file: SeedFile
        let firstCluster: Int
        let clusters: [Int]
    }

    /// Every size this builder considers, smallest first.
    private static var candidateLayouts: [Layout] {
        var layouts: [Layout] = []
        var totalSectors = smallestTotalSectors
        while totalSectors <= largestTotalSectors {
            if let layout = layout(totalSectors: totalSectors) {
                layouts.append(layout)
            }
            totalSectors *= 2
        }
        return layouts
    }

    /// The geometry for `totalSectors`, or nil when a 12-bit FAT cannot address it.
    ///
    /// The FAT has to describe the data region it leaves behind, so the size is a fixed point:
    /// grow the FAT by a sector and the data region shrinks until both agree.
    private static func layout(totalSectors: Int) -> Layout? {
        guard totalSectors >= smallestTotalSectors, totalSectors <= largestTotalSectors else {
            return nil
        }
        for fatSectors in 1 ... largestTotalSectors {
            let firstDataSector = reservedSectorCount + numberOfFATs * fatSectors + rootDirectorySectors
            guard firstDataSector < totalSectors else { return nil }
            let clusterCount = totalSectors - firstDataSector
            // A FAT this small leaves more clusters than 12 bits can address; a bigger one may
            // bring the count back inside the limit, so keep growing instead of giving up.
            guard clusterCount <= maximumClusterCount else { continue }
            if fatSectorCount(clusterCount: clusterCount) == fatSectors {
                return Layout(totalSectors: totalSectors, fatSectors: fatSectors)
            }
        }
        return nil
    }

    /// Sectors one FAT copy needs for `clusterCount` data clusters plus the two reserved entries,
    /// at 12 bits per entry.
    private static func fatSectorCount(clusterCount: Int) -> Int {
        let fatBytes = ((clusterCount + 2) * 3 + 1) / 2
        return (fatBytes + bytesPerSector - 1) / bytesPerSector
    }

    /// Places the files one after another from cluster 2, which is where the data region starts.
    private static func makePlacements(_ files: [SeedFile]) -> [Placement] {
        var nextCluster = 2
        return files.map { file in
            let count = (file.contents.count + bytesPerSector - 1) / bytesPerSector
            let clusters = count == 0 ? [] : Array(nextCluster ..< nextCluster + count)
            nextCluster += count
            return Placement(file: file, firstCluster: clusters.first ?? 0, clusters: clusters)
        }
    }

    // MARK: - Boot sector

    private static func writeBootSector(into image: inout [UInt8], layout: Layout, volumeID: UInt32) {
        image[0] = 0xEB
        image[1] = 0x3C
        image[2] = 0x90
        write(Array("MSDOS5.0".utf8), into: &image, at: 3)
        put16(UInt16(bytesPerSector), into: &image, at: 11)
        image[13] = UInt8(sectorsPerCluster)
        put16(UInt16(reservedSectorCount), into: &image, at: 14)
        image[16] = UInt8(numberOfFATs)
        put16(UInt16(rootEntryCount), into: &image, at: 17)
        // Every image stays under 64 Ki sectors, so the 16-bit count carries the size and the
        // 32-bit one stays unset.
        put16(UInt16(layout.totalSectors), into: &image, at: 19)
        image[21] = mediaByte
        put16(UInt16(layout.fatSectors), into: &image, at: 22)
        put16(UInt16(sectorsPerTrack), into: &image, at: 24)
        put16(UInt16(numberOfHeads), into: &image, at: 26)
        put32(0, into: &image, at: 28)
        put32(0, into: &image, at: 32)
        image[36] = 0x80 // fixed disk, the value an MS-DOS formatter writes
        image[38] = 0x29 // extended boot signature: the serial and label below are valid
        put32(volumeID, into: &image, at: 39)
        write(padded(volumeLabel, to: 11), into: &image, at: 43)
        write(Array("FAT12   ".utf8), into: &image, at: 54)
        image[bytesPerSector - 2] = 0x55
        image[bytesPerSector - 1] = 0xAA
    }

    /// A stable serial for the volume: the same documents always produce the same bytes, so tests
    /// and any later cache key can compare images directly.
    private static func volumeID(for files: [SeedFile]) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for file in files {
            for byte in file.contents {
                hash = (hash ^ UInt32(byte)) &* 16_777_619
            }
        }
        return hash
    }

    // MARK: - File allocation table

    private static func writeFileAllocationTable(
        into image: inout [UInt8],
        layout: Layout,
        placements: [Placement]
    ) {
        var fat = [UInt8](repeating: 0, count: layout.fatSectors * bytesPerSector)
        // Entry 0 repeats the media byte in its low half; entry 1 is reserved and always full.
        putEntry(UInt16(0xF00) | UInt16(mediaByte), cluster: 0, into: &fat)
        putEntry(0xFFF, cluster: 1, into: &fat)
        for placement in placements {
            for (index, cluster) in placement.clusters.enumerated() {
                let isLast = index == placement.clusters.count - 1
                let next = isLast ? 0xFFF : UInt16(placement.clusters[index + 1])
                putEntry(next, cluster: cluster, into: &fat)
            }
        }
        // Both copies are written identical: a reader may use either, and a mismatch is the
        // classic sign of a broken seed.
        for copy in 0 ..< numberOfFATs {
            let offset = layout.fatOffset + copy * layout.fatSectors * bytesPerSector
            image.replaceSubrange(offset ..< offset + fat.count, with: fat)
        }
    }

    /// Writes one 12-bit entry. Two entries share three bytes, so an even cluster keeps the low
    /// nibble of the second byte and an odd cluster keeps the high nibble of the first.
    private static func putEntry(_ value: UInt16, cluster: Int, into fat: inout [UInt8]) {
        let offset = cluster * 3 / 2
        if cluster.isMultiple(of: 2) {
            fat[offset] = UInt8(value & 0xFF)
            fat[offset + 1] = (fat[offset + 1] & 0xF0) | UInt8((value >> 8) & 0x0F)
        } else {
            fat[offset] = (fat[offset] & 0x0F) | UInt8((value << 4) & 0xF0)
            fat[offset + 1] = UInt8((value >> 4) & 0xFF)
        }
    }

    // MARK: - Root directory

    private static func writeRootDirectory(
        into image: inout [UInt8],
        layout: Layout,
        placements: [Placement]
    ) {
        var entries = [volumeLabelEntry]
        for placement in placements {
            let short = shortName(placement.file.name)
            entries.append(contentsOf: longNameEntries(name: placement.file.name, shortName: short))
            entries.append(
                shortEntry(
                    shortName: short,
                    attributes: fileAttribute,
                    firstCluster: placement.firstCluster,
                    byteCount: placement.file.contents.count
                )
            )
        }
        for (index, entry) in entries.enumerated() {
            let offset = layout.rootDirectoryOffset + index * directoryEntrySize
            image.replaceSubrange(offset ..< offset + directoryEntrySize, with: entry)
        }
    }

    /// The label entry: attribute 0x08, the label in the 11-byte name field, no clusters.
    private static var volumeLabelEntry: [UInt8] {
        var entry = [UInt8](repeating: 0, count: directoryEntrySize)
        entry.replaceSubrange(0 ..< 11, with: padded(volumeLabel, to: 11))
        entry[11] = volumeLabelAttribute
        return entry
    }

    /// An 8.3 entry with every timestamp left at zero: a seed has no meaningful creation time, and
    /// zero keeps the image byte-identical between builds.
    private static func shortEntry(
        shortName: [UInt8],
        attributes: UInt8,
        firstCluster: Int,
        byteCount: Int
    ) -> [UInt8] {
        var entry = [UInt8](repeating: 0, count: directoryEntrySize)
        entry.replaceSubrange(0 ..< 11, with: shortName)
        entry[11] = attributes
        put16(UInt16(firstCluster), into: &entry, at: 26)
        put32(UInt32(byteCount), into: &entry, at: 28)
        return entry
    }

    /// The 8.3 field for `name`: the base uppercased and cut to eight characters, the extension to
    /// three, both space padded.
    ///
    /// `user-data` and `meta-data` lose their last character here (`USER-DAT`, `META-DAT`). This
    /// entry is only the fallback for a reader without VFAT support; the long-name entry next to
    /// it carries the name cloud-init actually opens.
    private static func shortName(_ name: String) -> [UInt8] {
        let upper = name.uppercased()
        let base: String
        let suffix: String
        if let dot = upper.lastIndex(of: ".") {
            base = String(upper[upper.startIndex ..< dot])
            suffix = String(upper[upper.index(after: dot)...])
        } else {
            base = upper
            suffix = ""
        }
        return padded(String(base.prefix(8)), to: 8) + padded(String(suffix.prefix(3)), to: 3)
    }

    /// VFAT long-name entries for `name`, highest sequence number first, each carrying the checksum
    /// of the 8.3 entry it belongs to. A reader without VFAT ignores them; Linux uses them as the
    /// file's name.
    private static func longNameEntries(name: String, shortName: [UInt8]) -> [[UInt8]] {
        let characters = Array(name.utf16)
        let chunks = stride(from: 0, to: characters.count, by: 13).map { start in
            Array(characters[start ..< min(start + 13, characters.count)])
        }
        let checksum = checksum(ofShortName: shortName)
        return chunks.enumerated().reversed().map { index, chunk in
            var entry = [UInt8](repeating: 0, count: directoryEntrySize)
            // 0x40 marks the entry holding the first characters; it comes last on disk.
            entry[0] = UInt8(index + 1) | (index == chunks.count - 1 ? 0x40 : 0)
            entry[11] = longNameAttribute
            entry[13] = checksum
            for slot in 0 ..< 13 {
                let value: UInt16
                if slot < chunk.count {
                    value = chunk[slot]
                } else if slot == chunk.count {
                    value = 0x0000
                } else {
                    value = 0xFFFF
                }
                let offset = characterOffset(ofSlot: slot)
                entry[offset] = UInt8(value & 0xFF)
                entry[offset + 1] = UInt8((value >> 8) & 0xFF)
            }
            return entry
        }
    }

    /// Where the 13 UTF-16 characters of a long-name entry sit: five, then six, then two, skipping
    /// the attribute, checksum and cluster fields in between.
    private static func characterOffset(ofSlot slot: Int) -> Int {
        switch slot {
        case ..<5: 1 + slot * 2
        case ..<11: 14 + (slot - 5) * 2
        default: 28 + (slot - 11) * 2
        }
    }

    private static func checksum(ofShortName shortName: [UInt8]) -> UInt8 {
        var sum = 0
        for byte in shortName {
            sum = (((sum & 1) << 7) + (sum >> 1) + Int(byte)) & 0xFF
        }
        return UInt8(sum)
    }

    // MARK: - Bytes

    /// `text` as space-padded bytes, cut to `length`. 8.3 fields pad with spaces, never zeros.
    private static func padded(_ text: String, to length: Int) -> [UInt8] {
        var bytes = Array(text.utf8.prefix(length))
        if bytes.count < length {
            bytes.append(contentsOf: [UInt8](repeating: 0x20, count: length - bytes.count))
        }
        return bytes
    }

    private static func write(_ bytes: [UInt8], into image: inout [UInt8], at offset: Int) {
        image.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
    }

    private static func put16(_ value: UInt16, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func put32(_ value: UInt32, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(value & 0xFF)
        bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}
