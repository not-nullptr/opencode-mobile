import Foundation
import Testing

@testable import OpenCode_Local

/// The guest's serial console is the only channel the first-boot script has, and the bytes arrive
/// split wherever the kernel's writes were, so the decoder is what turns them into machine state.
@Suite("Guest console markers")
struct GuestConsoleDecoderTests {
    @Test("A ready line split across reads is still a ready line")
    func readyAcrossReads() {
        let decoder = GuestConsoleDecoder()
        #expect(decoder.feed("[    2.1] boot\nOPENCODE-LOCAL-RE").isEmpty)
        let markers = decoder.feed("ADY flavour=ocd port=4096\n")
        #expect(markers == [.serverReady(flavour: "ocd", port: 4096)])
    }

    @Test("A failure carries the reason the guest gave")
    func failureReason() {
        let decoder = GuestConsoleDecoder()
        let markers = decoder.feed("OPENCODE-LOCAL-FAILED npm install failed: no network\n")
        #expect(markers == [.failed("npm install failed: no network")])
    }

    @Test("A step marker keeps the whole step name")
    func stepName() {
        let decoder = GuestConsoleDecoder()
        let markers = decoder.feed("OPENCODE-LOCAL-STEP installing nodejs\n")
        #expect(markers == [.step("installing nodejs")])
    }

    @Test("The kernel line means the guest booted, whatever else is on the line")
    func kernelBooted() {
        let decoder = GuestConsoleDecoder()
        let markers = decoder.feed("[    0.9] Freeing unused kernel memory: 3008K\n")
        #expect(markers == [.booted])
    }

    @Test("A ready line with no port is not reported as a server")
    func readyWithoutPort() {
        let decoder = GuestConsoleDecoder()
        let markers = decoder.feed("OPENCODE-LOCAL-READY flavour=official\n")
        #expect(markers == [.step("server ready")])
    }

    @Test("A line that never ends is dropped rather than grown without bound")
    func oversizedLine() {
        let decoder = GuestConsoleDecoder()
        _ = decoder.feed(String(repeating: "x", count: GuestConsoleDecoder.maximumLineBytes + 1))
        #expect(decoder.feed("OPENCODE-LOCAL-STEP late\n") == [.step("late")])
    }

    @Test("Ordinary boot chatter produces nothing")
    func ordinaryOutput() {
        let decoder = GuestConsoleDecoder()
        #expect(decoder.feed("[    1.2] systemd[1]: Starting Load Kernel Modules...\n").isEmpty)
    }
}

/// The numbers the engine is given have to be ones it accepts: 2 MiB of memory, and a slice of the
/// executable region per CPU that is at least 1 MiB and at most 128 MiB.
@Suite("Machine budgets")
struct LocalVMOptionsTests {
    @Test("A memory limit never exceeds half of what the device can spare")
    func memoryCapped() {
        let available: UInt64 = 3 << 30
        let bytes = LocalVMOptions.memoryBytes(forGB: 8, available: available)
        #expect(bytes == (available - LocalVMOptions.hostReserveBytes) / 2)
    }

    @Test("A memory limit is a multiple of 2 MiB and at least the engine's minimum")
    func memoryAligned() {
        let bytes = LocalVMOptions.memoryBytes(forGB: 1, available: 200 << 20)
        #expect(bytes % LocalEngineLimits.memoryAlignmentBytes == 0)
        #expect(bytes >= LocalEngineLimits.minimumMemoryBytes)
    }

    @Test("The requested limit is what the guest gets when the device can back it")
    func memoryRequested() {
        #expect(LocalVMOptions.memoryBytes(forGB: 2, available: 16 << 30) == 2 << 30)
    }

    @Test("A larger executable region raises the CPU count to give every slice its 128 MB")
    func regionRaisesCPUs() {
        #expect(ExecutableRegionSize.mb128.minimumCPUs == 1)
        #expect(ExecutableRegionSize.mb1024.minimumCPUs == 8)
        #expect(LocalVMOptions.cpuCount(cores: 6, region: .mb1024) == 8)
    }

    @Test("Without a large region the machine keeps the cores it was given, less one")
    func defaultCPUs() {
        #expect(LocalVMOptions.cpuCount(cores: 6, region: .mb128) == 4)
        #expect(LocalVMOptions.cpuCount(cores: 2, region: .mb128) == 2)
    }

    @Test("Disk choices leave room for the image and refuse to offer more than the device has")
    func diskChoices() {
        let choices = LocalVMOptions.diskChoices(forImageGB: 3.5, deviceFreeGB: 30)
        #expect(choices.first == 12)
        #expect(choices.last == 24)
    }

    @Test("An image too large for every choice still gets one that fits it")
    func diskChoicesFallback() {
        let choices = LocalVMOptions.diskChoices(forImageGB: 60, deviceFreeGB: 512)
        #expect(choices == [68])
    }
}

/// The catalog is the only thing that says where an image comes from; a format it does not
/// understand has to fail loudly instead of showing a half-empty list.
@Suite("Distro catalog")
struct DistroCatalogTests {
    private static let payload = """
    {
      "format": 1,
      "release": "2026.12.01-8",
      "images": [
        {
          "id": "debian-xfce",
          "name": "Debian",
          "version": "13",
          "desktop": "Xfce",
          "cmdline": "console=ttyAMA0 root=/dev/vda rw",
          "kernel": { "file": "k", "size": 10, "sha256": "aa", "url": "https://example.com/k" },
          "initrd": { "file": "i", "size": 20, "sha256": "bb", "url": "https://example.com/i" },
          "disk": {
            "size": 3000000000,
            "sha256": "cc",
            "compression": "xz",
            "parts": [{ "file": "p", "size": 100, "sha256": "dd", "url": "https://example.com/p" }]
          },
          "release": "2026.11.14-4",
          "built": "2026-11-14"
        }
      ]
    }
    """

    @Test("A catalog decodes with the sizes the install budgets need")
    func decodes() throws {
        let catalog = try DistroCatalog.payload(from: Data(Self.payload.utf8))
        let image = try #require(catalog.images.first)
        #expect(image.id == "debian-xfce")
        #expect(image.downloadBytes == 130)
        #expect(image.disk.isCompressed)
    }

    @Test("An image boots headless: the desktop target is dropped from the command line")
    func headlessCmdline() throws {
        let catalog = try DistroCatalog.payload(from: Data(Self.payload.utf8))
        let image = try #require(catalog.images.first)
        let cmdline = DistroCatalog.cmdline(for: image)
        #expect(cmdline.contains("multi-user.target"))
        #expect(cmdline.hasPrefix("console=ttyAMA0 root=/dev/vda rw"))
    }

    @Test("A command line that already says which target to boot is left alone")
    func cmdlineNotDoubled() throws {
        let catalog = try DistroCatalog.payload(from: Data(Self.payload.utf8))
        var image = try #require(catalog.images.first)
        image.cmdline = "console=ttyAMA0 root=/dev/vda rw systemd.unit=graphical.target"
        #expect(DistroCatalog.cmdline(for: image) == image.cmdline)
    }

    @Test("A format this build cannot read is refused")
    func rejectsUnknownFormat() {
        let json = Self.payload.replacingOccurrences(of: "\"format\": 1", with: "\"format\": 2")
        #expect(throws: DistroCatalogError.unsupportedFormat(2)) {
            try DistroCatalog.payload(from: Data(json.utf8))
        }
    }
}

/// The pairing code is what the other app scans: it must be the payload that app parses, or pairing
/// is a manual copy of a 32-character password.
@Suite("Pairing payload")
struct LocalPairingTests {
    @Test("The payload is the scanner's own JSON, with the machine's address and password")
    func payloadShape() throws {
        let payload = LocalQRCode.payload(
            baseURL: "http://127.0.0.1:4096/",
            username: "opencode",
            password: "test-password"
        )
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        )
        #expect(object["urls"] as? [String] == ["http://127.0.0.1:4096/"])
        #expect(object["username"] as? String == "opencode")
        #expect(object["password"] as? String == "test-password")
    }
}
