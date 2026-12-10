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

    @Test("A login banner ends the boot: the guest is waiting for someone, not installing")
    func loginBanner() {
        let banner = GuestConsoleDecoder()
        #expect(banner.feed("Ubuntu 26.04.1 LTS opencode-ubuntu-gnome ttyAMA0\n") == [.loginPrompt])
        let prompt = GuestConsoleDecoder()
        #expect(prompt.feed("opencode-ubuntu-gnome login: \n") == [.loginPrompt])
    }

    @Test("cloud-init's final stage line says its runcmd has finished for this boot")
    func bootStageFinished() {
        let decoder = GuestConsoleDecoder()
        #expect(
            decoder.feed("[   12.3] Completed socket interaction for boot stage final\n")
                == [.bootFinished]
        )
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

    @Test("The region is the CPUs times the per-CPU size, and nothing is left over")
    func regionTotal() {
        #expect(PerCoreRegionSize.totalBytes(perCore: .mb64, cpus: 4) == 256 << 20)
        #expect(PerCoreRegionSize.totalBytes(perCore: .mb128, cpus: 1) == 128 << 20)
        #expect(PerCoreRegionSize.totalBytes(perCore: .mb32, cpus: 8) == 256 << 20)
        // A machine always has at least one CPU, even if a caller passes zero.
        #expect(PerCoreRegionSize.totalBytes(perCore: .mb32, cpus: 0) == 32 << 20)
    }

    @Test("Every per-CPU size the picker offers is one the engine accepts")
    func regionChoicesWithinEngineLimits() {
        for size in PerCoreRegionSize.allCases {
            #expect(size.bytes >= LocalEngineLimits.minimumCPURegionBytes)
            #expect(size.bytes <= LocalEngineLimits.maximumCPURegionBytes)
        }
    }

    @Test("The CPU slider runs from one to this device's cores")
    func cpuRange() {
        #expect(LocalVMOptions.cpuRange(cores: 6) == 1...6)
        #expect(LocalVMOptions.cpuRange(cores: 1) == 1...1)
        // A device that reports nothing usable still gets a machine it can start.
        #expect(LocalVMOptions.cpuRange(cores: 0) == 1...1)
    }

    @Test("A machine record's region is its own two numbers")
    func recordRegion() {
        var record = Self.record()
        record.cpuCount = 3
        record.perCoreRegionMB = PerCoreRegionSize.mb96.rawValue
        #expect(record.perCoreRegion == .mb96)
        #expect(record.regionMB == 288)
        #expect(record.regionBytes == 288 << 20)
    }

    @Test("A record missing every optional field still decodes, so a machine is never lost")
    func recordFromAnyVersionDecodes() throws {
        let minimal = try JSONDecoder().decode(
            LocalMachineRecord.self,
            from: Data("{\"id\":\"t\"}".utf8)
        )
        #expect(minimal.id == "t")
        #expect(minimal.memoryGB == LocalVMOptions.defaultMemoryGB)
        #expect(minimal.flavour == .official)
        #expect(minimal.guestPort == LocalMachineRecord.defaultGuestPort)
        #expect(minimal.hostPort == LocalMachineRecord.defaultHostPort)
        #expect(LocalMachineRecord.defaultHostPort == LocalMachineRecord.defaultGuestPort)
    }

    @Test("A record with no id is refused: the id names its files")
    func recordWithoutIDFails() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(LocalMachineRecord.self, from: Data("{}".utf8))
        }
    }

    @Test("A record from before the region became per-CPU still decodes, with the default")
    func legacyRecordDecodes() throws {
        let json = """
        {"id":"t","imageID":"arch","distroName":"Arch","version":"2026.12.01",
         "cmdline":"console=ttyAMA0","memoryGB":2,"diskGB":16,"cpuCount":4,
         "executableRegion":512,"flavour":"official","guestPort":4096,"hostPort":49152,
         "username":"opencode","installedAt":760000000}
        """
        let record = try JSONDecoder().decode(LocalMachineRecord.self, from: Data(json.utf8))
        #expect(record.perCoreRegion == PerCoreRegionSize.default)
        #expect(record.cpus == 4)
        #expect(record.regionMB == 256)
    }

    private static func record() -> LocalMachineRecord {
        LocalMachineRecord(
            id: "test",
            imageID: "arch",
            distroName: "Arch",
            version: "2026.12.01",
            cmdline: "console=ttyAMA0",
            memoryGB: 2,
            diskGB: 16,
            cpuCount: 2,
            perCoreRegionMB: PerCoreRegionSize.mb64.rawValue,
            flavour: .official,
            guestPort: 4096,
            hostPort: 49152,
            username: "opencode",
            installedAt: Date(timeIntervalSince1970: 760_000_000),
            lastBootedAt: nil
        )
    }

    @Test("A new machine takes the device's cores less one, between one and four")
    func defaultCPUs() {
        #expect(LocalVMOptions.defaultCPUCount(cores: 6) == 4)
        #expect(LocalVMOptions.defaultCPUCount(cores: 8) == 4)
        #expect(LocalVMOptions.defaultCPUCount(cores: 1) == 1)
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

/// The port is the machine's for good and the config editor's file rides in the seed, so both are
/// decided in text the tests can read.
@Suite("Address and config")
struct AddressAndConfigTests {
    @Test("A port below 1024 or above the field's range is refused")
    func portRange() {
        #expect(!LocalPortAllocator.isValid(port: 80))
        #expect(!LocalPortAllocator.isValid(port: 1023))
        #expect(LocalPortAllocator.isValid(port: 1024))
        #expect(LocalPortAllocator.isValid(port: 4096))
        #expect(LocalPortAllocator.isValid(port: 65535))
        #expect(!LocalPortAllocator.isValid(port: 65536))
        #expect(!LocalPortAllocator.isValid(port: 0))
    }

    @Test("The address is the port, and nothing about it moves")
    func baseURLFollowsThePort() {
        var record = LocalMachineRecord(
            id: "test",
            imageID: "arch",
            distroName: "Arch",
            version: "2026.12.01",
            cmdline: "console=ttyAMA0",
            memoryGB: 2,
            diskGB: 16,
            cpuCount: 2,
            perCoreRegionMB: PerCoreRegionSize.mb64.rawValue,
            flavour: .ocd,
            guestPort: 4096,
            hostPort: 14122,
            username: "opencode",
            installedAt: Date(timeIntervalSince1970: 760_000_000),
            lastBootedAt: nil
        )
        record.hostPort = 14122
        #expect(record.baseURL == "http://127.0.0.1:14122/")
    }

    @Test("The config path is the server account's own file")
    func configPath() {
        #expect(
            GuestProvisioning.configPath(account: "agent")
                == "/home/agent/.config/opencode/opencode.jsonc"
        )
    }

    @Test("A config document is carried in the seed as base64 and written for the account")
    func configTravelsInTheSeed() {
        let document = "// theme: dark"
        let text = GuestProvisioning.bootstrapScript(
            settings: GuestServerSettings(
                flavour: .ocd,
                password: "test-password",
                configFile: document
            )
        )
        let encoded = Data(document.utf8).base64EncodedString()
        #expect(text.contains(encoded))
        #expect(text.contains("/home/agent/.config/opencode/opencode.jsonc"))
        #expect(text.contains("writing the opencode config"))
        #expect(text.contains("fail 'config-failed'"))
        // The account owns the file, so the server can write it back when it saves settings.
        #expect(text.contains("chmod 0600 \"$CONFIG_FILE\""))
    }

    @Test("The guest echoes its file, so the editor opens on what is really there")
    func configIsEchoed() {
        let document = "// theme: dark"
        let encoded = Data(document.utf8).base64EncodedString()
        let marker = GuestConsoleDecoder.marker(in: "OPENCODE-LOCAL-CONFIG " + encoded)
        #expect(marker == .config(document))
        let text = GuestProvisioning.bootstrapScript(
            settings: GuestServerSettings(
                flavour: .ocd,
                password: "test-password",
                configFile: document
            )
        )
        #expect(text.contains("readonly CONFIG_MARKER='OPENCODE-LOCAL-CONFIG'"))
        #expect(text.contains("emit_config || true"))
        #expect(text.contains("base64 -w0"))
        // A document the console cannot carry in one line is skipped, not cut in half.
        #expect(text.contains("-gt 32768"))
    }

    @Test("No document means no file: the image's own config is left alone")
    func noDocumentWritesNothing() {
        let text = GuestProvisioning.bootstrapScript(
            settings: GuestServerSettings(flavour: .ocd, password: "test-password")
        )
        #expect(text.contains("readonly CONFIG_FILE_B64=''"))
        // The script always has the step; what gates it is the empty document.
        #expect(text.contains('if [ -n "$CONFIG_FILE_B64" ]; then'))
    }
}

/// The guest script is the only part of the install that runs where the app cannot see it, so what it
/// promises the console has to be in the text: a step for the slow install, and a heartbeat while it
/// runs, because npm prints nothing for minutes at a time.
@Suite("Guest bootstrap")
struct GuestBootstrapTests {
    private func script(_ flavour: GuestServerSettings.Flavour, source: String? = nil) -> String {
        GuestProvisioning.bootstrapScript(
            settings: GuestServerSettings(flavour: flavour, password: "test-password", ocdSource: source)
        )
    }

    @Test("The npm install is announced and runs with a heartbeat")
    func officialSaysWhereItIs() {
        let text = script(.official)
        #expect(text.contains("say \"$STEP_MARKER installing nodejs and npm\""))
        #expect(text.contains("run_long 'the nodejs install' 'apt-get install -y nodejs npm'"))
        #expect(text.contains("say \"$STEP_MARKER installing opencode with npm, the slow step\""))
        #expect(text.contains("run_long 'the npm install' 'npm install -g opencode-ai@latest'"))
    }

    @Test("The heartbeat repeats the step name and an elapsed time every twenty seconds")
    func heartbeatShape() {
        let text = script(.official)
        #expect(text.contains("while sleep 20; do"))
        #expect(text.contains("$what is still running ($((elapsed / 60))m$((elapsed % 60))s)"))
    }

    @Test("A heartbeat carries the install's own last line, so it says what it is doing")
    func heartbeatCarriesTheLogTail() {
        let text = script(.official)
        #expect(text.contains("$(log_tail)"))
        // One line, no escape sequences: a backslash in this file reached bash as a newline once and
        // split the helper in two.
        #expect(text.contains("| sed 's/[[:cntrl:]]//g' | cut -c1-120"))
    }

    @Test("Every long install is wrapped, so none of them goes quiet")
    func allLongStepsWrapped() {
        #expect(script(.official).contains("run_long 'the package index update'"))
        #expect(script(.ocd).contains("run_long 'the ocd install'"))
        #expect(script(.ocd, source: "https://example.com/ocd").contains("run_long 'the ocd download'"))
        #expect(script(.ocd, source: "cargo build --release").contains("run_long 'the ocd build'"))
    }

    @Test("The bootstrap sets the environment cloud-init does not, which ocd's installer needs")
    func bootstrapSetsEnvironment() {
        let text = script(.ocd)
        #expect(text.contains("export HOME=/root"))
        #expect(text.contains("export PATH=/usr/local/sbin:/usr/local/bin:"))
        // ocd's installer dies on a missing HOME before downloading anything.
        #expect(text.contains("run_long 'the ocd install'"))
    }

    @Test("The retry unit is written with a heredoc, which has no shell escapes to get wrong")
    func retryUnitIsAHeredoc() {
        let text = script(.official)
        #expect(text.contains("cat > \"$BOOTSTRAP_UNIT_PATH\" <<'UNIT'"))
        #expect(text.contains("ConditionPathExists=!/etc/opencode-local/state"))
        #expect(text.contains("ExecStart=/usr/local/sbin/opencode-local-bootstrap"))
    }

    @Test("A failure prints what the log ends with, so the reason is not a bare step name")
    func failureShowsTheLog() {
        let text = script(.official)
        #expect(text.contains("tail -n 30 "))
        #expect(text.contains("  $line"))
    }

    @Test("The seed keeps cloud-init's key randomart off the console the app reads")
    func keyArtStaysOffTheConsole() {
        let document = GuestProvisioning.userData(
            settings: GuestServerSettings(flavour: .official, password: "test-password")
        )
        #expect(document.contains("ssh_quiet_keygen: true"))
        #expect(document.contains("emit_keys_to_console: false"))
    }

    @Test("A failed install returns its status instead of reporting success")
    func failuresPropagate() {
        let text = script(.official)
        #expect(text.contains("wait \"$pid\" || status=$?"))
        #expect(text.contains("run_long 'the npm install' 'npm install -g opencode-ai@latest' || return 1"))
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
