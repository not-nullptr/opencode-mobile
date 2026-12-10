import Foundation

/// One downloadable file of an image: a kernel, an initrd, or one part of a split disk.
nonisolated struct DistroAsset: Equatable, Sendable, Decodable {
    var file: String
    var size: Int64
    var sha256: String
    var url: String
}

/// A distro's disk, shipped compressed and split so each part fits a release asset.
nonisolated struct DistroDisk: Equatable, Sendable, Decodable {
    var size: Int64
    var sha256: String
    var compression: String
    var parts: [DistroAsset]

    var isCompressed: Bool { compression.lowercased() == "xz" }

    /// The bytes the parts add up to, which is what has to fit on the device before unpacking.
    var downloadBytes: Int64 { parts.reduce(0) { $0 + $1.size } }
}

/// One installable distro, as the catalog describes it.
nonisolated struct DistroImage: Equatable, Sendable, Decodable, Identifiable {
    var id: String
    var name: String
    var version: String
    var desktop: String?
    var cmdline: String
    var kernel: DistroAsset
    var initrd: DistroAsset
    var disk: DistroDisk
    var release: String
    var built: String?

    /// The disk this image needs on its own, before the room a distro takes to work in.
    var imageDiskGB: Double {
        Double(disk.size) / 1_000_000_000
    }

    /// Everything the install downloads.
    var downloadBytes: Int64 {
        kernel.size + initrd.size + disk.downloadBytes
    }

    /// The hostname the guest boots with; ours, since the cloud-init document is ours.
    static func hostname(for id: String) -> String {
        "opencode-" + id.replacingOccurrences(of: "_", with: "-")
    }
}

/// The catalog of distro images the installer offers.
///
/// The images are the crate project's arm64 Linux builds: a kernel, an initrd and a raw disk, all
/// built for this engine's `virt` board, which is why they are the ones we use rather than a
/// distribution's own cloud image. They are desktop images; the machine boots them at
/// `multi-user.target`, so no desktop session starts and the RAM a desktop would take stays free.
nonisolated enum DistroCatalog {
    /// `releases/latest` redirects to the current release, so the app follows the catalog's own
    /// pins for every payload instead of carrying versions of its own.
    static let catalogURL = URL(string: "https://github.com/oneamendez/arm64-desktop-images/releases/latest/download/catalog.json")!

    struct Payload: Equatable, Sendable, Decodable {
        var format: Int
        var release: String
        var images: [DistroImage]
    }

    /// The packages a headless boot wants on top of whatever the image's own command line says:
    /// `multi-user.target` keeps the desktop's display manager, session and shell out of memory.
    static let headlessArguments = "systemd.unit=multi-user.target"

    /// The command line the machine boots this image with.
    static func cmdline(for image: DistroImage) -> String {
        let base = image.cmdline.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.contains("systemd.unit=") { return base }
        return base.isEmpty ? headlessArguments : base + " " + headlessArguments
    }

    /// Decodes a catalog, rejecting one this app cannot read rather than showing a half-empty list.
    static func payload(from data: Data) throws -> Payload {
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.format == 1 else {
            throw DistroCatalogError.unsupportedFormat(payload.format)
        }
        guard !payload.images.isEmpty else {
            throw DistroCatalogError.empty
        }
        return payload
    }
}

nonisolated enum DistroCatalogError: Error, Equatable, LocalizedError {
    case unsupportedFormat(Int)
    case empty

    var errorDescription: String? {
        switch self {
        case let .unsupportedFormat(format):
            "The distro list is a format this build cannot read (version \(format))."
        case .empty:
            "The distro list is empty."
        }
    }
}
