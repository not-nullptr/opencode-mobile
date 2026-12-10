import SwiftUI
import UIKit

/// Picking a distro and installing it: the first thing the app shows on a device with no machine.
///
/// Laid out as a short list rather than a form: one row per choice, the trade-off spelled out
/// underneath the group, and the action that matters kept in a bar at the bottom so it stays on
/// screen whatever the list is scrolled to.
struct LocalInstallScreen: View {
    @State private var installer = DistroInstaller()
    @State private var preferences = LocalPreferences.shared
    @State private var host = LocalMachineHost.shared
    @State private var images: [DistroImage] = []
    @State private var selectedID: String?
    @State private var catalogError: String?
    @State private var installError: String?
    @State private var isLoadingCatalog = false
    @State private var isInstalling = false
    @State private var isConfirmingCancel = false

    private var selectedImage: DistroImage? {
        images.first { $0.id == selectedID } ?? images.first
    }

    private var cpuRange: ClosedRange<Int> { LocalVMOptions.cpuRange() }

    /// Keeps the port a number in range: a rejected keystroke leaves the last good value.
    private var portBinding: Binding<Int> {
        Binding(
            get: { preferences.hostPort },
            set: { if LocalPortAllocator.isValid(port: $0) { preferences.hostPort = $0 } }
        )
    }

    private var diskChoices: [Int] {
        guard let image = selectedImage else { return LocalVMOptions.diskChoicesGB }
        return LocalVMOptions.diskChoices(
            forImageGB: image.imageDiskGB,
            deviceFreeGB: Double(LocalMachineFiles.freeBytes()) / 1_000_000_000
        )
    }

    private var isWorking: Bool { isInstalling || installer.stage.isWorking }

    var body: some View {
        List {
            distributionSection
            machineSection
            memorySection
            diskSection
            serverSection
            if let installError {
                Section {
                    Label(installError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .task {
            if images.isEmpty { await loadCatalog() }
        }
        .onChange(of: diskChoices) { _, choices in
            // A larger image can push the chosen disk size out of range: follow it rather than
            // offering a size the guest cannot use.
            if let first = choices.first, !choices.contains(preferences.diskGB) {
                preferences.diskGB = first
            }
        }
        .alert("Cancel the install?", isPresented: $isConfirmingCancel) {
            Button("Keep installing", role: .cancel) {}
            Button("Cancel install", role: .destructive) {
                installer.cancel()
                isInstalling = false
            }
        } message: {
            Text(
                "What has been downloaded so far is thrown away, and the install starts again from "
                    + "the beginning."
            )
        }
    }

    // MARK: - Sections

    private var distributionSection: some View {
        Section {
            if isLoadingCatalog {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Reading the distro list…").foregroundStyle(.secondary)
                }
            } else if let catalogError {
                Label(catalogError, systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else {
                ForEach(images) { image in
                    DistroRow(image: image, isSelected: image.id == selectedImage?.id) {
                        selectedID = image.id
                    }
                }
            }
        } header: {
            Text("Distribution")
        } footer: {
            Text(
                "A headless arm64 Linux built for this device's virtual machine. It boots to a "
                    + "multi-user target, so no desktop session starts and the agent gets the memory."
            )
        }
    }

    private var machineSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("CPUs") {
                    Text("\(preferences.cpuCount)").monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { Double(preferences.cpuCount) },
                        set: { preferences.cpuCount = Int($0.rounded()) }
                    ),
                    in: Double(cpuRange.lowerBound)...Double(cpuRange.upperBound),
                    step: 1
                )
                HStack {
                    Text("\(cpuRange.lowerBound)")
                    Spacer()
                    Text("\(cpuRange.upperBound) (this device)").monospacedDigit()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Picker("Code region per CPU", selection: $preferences.perCoreRegion) {
                ForEach(PerCoreRegionSize.allCases) { size in
                    Text(size.label).tag(size)
                }
            }
            .pickerStyle(.segmented)

            LabeledContent("Code region in total") {
                Text(LocalRegionNote.total(perCore: preferences.perCoreRegion, cpus: preferences.cpuCount))
                    .monospacedDigit()
            }
        } header: {
            Text("Machine")
        } footer: {
            Text(LocalRegionNote.text(perCore: preferences.perCoreRegion, cpus: preferences.cpuCount))
        }
    }

    private var memorySection: some View {
        Section {
            Picker("Memory limit", selection: $preferences.memoryGB) {
                ForEach(LocalVMOptions.memoryChoicesGB, id: \.self) { gigabytes in
                    Text("\(gigabytes) GB").tag(gigabytes)
                }
            }
        } header: {
            Text("Memory")
        } footer: {
            Text(
                "What the guest may use. It is capped to what this device can back once the app's "
                    + "own share is set aside, so a limit larger than that boots with less rather "
                    + "than being killed."
            )
        }
    }

    private var diskSection: some View {
        Section {
            Picker("Disk size", selection: $preferences.diskGB) {
                ForEach(diskChoices, id: \.self) { gigabytes in
                    Text("\(gigabytes) GB").tag(gigabytes)
                }
            }
        } header: {
            Text("Disk")
        } footer: {
            Text(
                "Set at install and not grown afterwards: the image's own contents are expanded "
                    + "into it on first boot, and the rest is the agent's room to work."
            )
        }
    }

    private var serverSection: some View {
        Section {
            Picker("Server in the guest", selection: $preferences.flavour) {
                ForEach(GuestServerSettings.Flavour.allCases, id: \.self) { flavour in
                    Text(flavour.title).tag(flavour)
                }
            }
            LabeledContent("Port") {
                TextField("4096", value: portBinding, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
            }
            LabeledContent("Address") {
                Text("http://127.0.0.1:\(preferences.hostPort)/")
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Server")
        } footer: {
            Text(
                preferences.flavour.explanation
                    + " The port is where a client app reaches it on this device, 1024 to 65535; "
                    + "it stays the machine's, so a paired profile keeps working."
            )
        }
    }

    // MARK: - Action bar

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isWorking {
                progressBlock
            } else {
                Button {
                    Task { await install() }
                } label: {
                    Label(installTitle, systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(selectedImage == nil || isLoadingCatalog)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var progressBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(stageHeadline).font(.headline)
                Spacer()
                Button("Cancel", role: .cancel) {
                    isConfirmingCancel = true
                }
                .font(.subheadline)
                .disabled(!installer.stage.isWorking)
            }
            ProgressView(value: progressFraction)
            Text(stageDetail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var imageTitle: String {
        guard let image = selectedImage else { return "The image" }
        return "\(image.name) \(image.version)"
    }

    private var installTitle: String {
        guard let name = selectedImage?.name else { return "Install" }
        return "Install \(name)"
    }

    // MARK: - Progress

    private var progressFraction: Double {
        switch installer.stage {
        // Downloading is two thirds of the wall clock and unpacking one, so the bar reflects that
        // rather than sitting at 80% through the minutes the unpack takes.
        case let .downloading(_, fraction): fraction * 0.65
        case let .unpacking(fraction): 0.65 + fraction * 0.35
        case .seeding: 0.99
        case .finished: 1
        default: 0
        }
    }

    private var stageHeadline: String {
        switch installer.stage {
        case .downloading: "Downloading the image"
        case .unpacking: "Unpacking the disk"
        case .seeding: "Writing the first-boot seed"
        case .finished: "Installed"
        case .catalog: "Reading the distro list"
        case .idle: "Installing"
        }
    }

    private var stageDetail: String {
        switch installer.stage {
        case let .downloading(_, fraction):
            // The distro, not the release asset: the file name says nothing to a person, and the
            // bytes below are the whole download, which is what the bar shows.
            "\(imageTitle) · \(downloadedText(fraction)) · \(Int(fraction * 100))% · keep the app open"
        case let .unpacking(fraction):
            "Expanding the disk image · \(Int(fraction * 100))% · keep the app open"
        case .seeding:
            "The guest's user, sudo rule and server unit go on a seed disk."
        case .finished:
            "The machine appears when the seed disk is written."
        default:
            "Getting ready…"
        }
    }

    /// The bytes downloaded so far, when the image's own size is known.
    private func downloadedText(_ fraction: Double) -> String {
        guard let image = selectedImage else { return "\(Int(fraction * 100))%" }
        let total = UInt64(max(0, image.downloadBytes))
        return "\(LocalFormat.bytes(UInt64(Double(total) * fraction))) of \(LocalFormat.bytes(total))"
    }

    // MARK: - Work

    private func loadCatalog() async {
        isLoadingCatalog = true
        catalogError = nil
        do {
            images = try await installer.loadCatalog()
            selectedID = images.first?.id
        } catch {
            catalogError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        isLoadingCatalog = false
    }

    private func install() async {
        guard let image = selectedImage else { return }
        isInstalling = true
        installError = nil
        // Minutes of unpacking with the screen on: letting it lock would background the app
        // mid-install.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        let plan = LocalInstallPlan(
            image: image,
            memoryGB: preferences.memoryGB,
            diskGB: preferences.diskGB,
            cpuCount: preferences.cpuCount,
            perCoreRegion: preferences.perCoreRegion,
            flavour: preferences.flavour,
            hostPort: LocalPortAllocator.isValid(port: preferences.hostPort)
                ? preferences.hostPort : LocalMachineRecord.defaultHostPort,
            serverPassword: LocalMachineSecret.generate()
        )
        do {
            try await host.install(plan, with: installer)
        } catch {
            installError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        isInstalling = false
    }
}

/// One installable distro, as a row that says what it is and what it costs.
private struct DistroRow: View {
    let image: DistroImage
    let isSelected: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(image.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(image.version)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var detail: String {
        let download = LocalFormat.bytes(UInt64(max(0, image.downloadBytes)))
        let disk = LocalFormat.bytes(UInt64(max(0, image.disk.size)))
        return "arm64 · \(image.release) · \(download) to download · \(disk) unpacked"
    }
}
