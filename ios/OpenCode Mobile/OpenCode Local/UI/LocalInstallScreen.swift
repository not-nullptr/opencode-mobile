import SwiftUI
import UIKit

/// Picking a distro and installing it: the first thing the app shows on a device with no machine.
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

    private var selectedImage: DistroImage? {
        images.first { $0.id == selectedID } ?? images.first
    }

    private var diskChoices: [Int] {
        guard let image = selectedImage else { return LocalVMOptions.diskChoicesGB }
        return LocalVMOptions.diskChoices(
            forImageGB: image.imageDiskGB,
            deviceFreeGB: Double(LocalMachineFiles.freeBytes()) / 1_000_000_000
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                introduction
                if isLoadingCatalog {
                    ProgressView("Reading the distro list…").frame(maxWidth: .infinity)
                } else if let catalogError {
                    errorCard(catalogError)
                } else {
                    imageChoices
                    choices
                }
                if let installError {
                    errorCard(installError)
                }
                installButton
            }
            .padding(20)
        }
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
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("A Linux machine on this device").font(.title3.weight(.semibold))
            Text(
                "The opencode server runs inside a real arm64 Linux that lives entirely on this iPhone. "
                    + "The guest is headless: no desktop, no display, all of its memory for the agent."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    private var imageChoices: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Distribution").font(.headline)
            ForEach(images) { image in
                Button {
                    selectedID = image.id
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(image.name) \(image.version)").font(.body)
                            Text(sizeLine(image)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if image.id == selectedImage?.id {
                            Image(systemName: "checkmark.circle.fill")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(12)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Machine").font(.headline)

            Picker("Memory limit", selection: $preferences.memoryGB) {
                ForEach(LocalVMOptions.memoryChoicesGB, id: \.self) { gigabytes in
                    Text("\(gigabytes) GB").tag(gigabytes)
                }
            }

            Picker("CPUs", selection: $preferences.cpuCount) {
                ForEach(LocalVMOptions.cpuChoices, id: \.self) { cpus in
                    Text("\(cpus)").tag(cpus)
                }
            }

            Picker("Disk size", selection: $preferences.diskGB) {
                ForEach(diskChoices, id: \.self) { gigabytes in
                    Text("\(gigabytes) GB").tag(gigabytes)
                }
            }
            Text("The disk is set at install and cannot be grown afterwards; the guest's file system expands into it on first boot.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("JIT code region", selection: $preferences.executableRegion) {
                ForEach(ExecutableRegionSize.allCases) { size in
                    Text(size.label).tag(size)
                }
            }
            Text(LocalRegionNote.text(region: preferences.executableRegion, cpus: preferences.cpuCount))
                .font(.caption)
                .foregroundStyle(
                    LocalRegionNote.isUsable(region: preferences.executableRegion, cpus: preferences.cpuCount)
                        ? .secondary : .red
                )

            Picker("Server in the guest", selection: $preferences.flavour) {
                ForEach(GuestServerSettings.Flavour.allCases, id: \.self) { flavour in
                    Text(flavour == .official ? "opencode server (Node.js)" : "ocd (Rust, smaller)").tag(flavour)
                }
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    private var installButton: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isInstalling || installer.stage.isWorking {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progressFraction)
                    Text(stageText).font(.footnote).foregroundStyle(.secondary)
                }
                Button(role: .cancel) {
                    Task {
                        installer.cancel()
                        isInstalling = false
                    }
                } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    Task { await install() }
                } label: {
                    Text("Install").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedImage == nil)
            }
        }
    }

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

    private var stageText: String {
        switch installer.stage {
        case let .downloading(name, fraction):
            "Downloading \(name) — \(Int(fraction * 100))%"
        case let .unpacking(fraction):
            "Unpacking the disk — \(Int(fraction * 100))%"
        case .seeding:
            "Writing the guest's first-boot seed"
        case .finished:
            "Done"
        default:
            "Starting"
        }
    }

    private func errorCard(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
    }

    private func sizeLine(_ image: DistroImage) -> String {
        let download = ByteCountFormatter.string(fromByteCount: image.downloadBytes, countStyle: .file)
        let disk = ByteCountFormatter.string(fromByteCount: image.disk.size, countStyle: .file)
        return "\(download) to download · \(disk) on disk"
    }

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
            executableRegion: preferences.executableRegion,
            flavour: preferences.flavour,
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
