import OpenCodeKit
import SwiftUI
import UIKit

/// The app's only screen: the machine, its state, the way a client app pairs with it, and the way
/// to install one when there is none.
struct LocalMachineScreen: View {
    @State private var host = LocalMachineHost.shared
    @State private var preferences = LocalPreferences.shared
    @State private var installer = DistroInstaller()
    @State private var isShowingSettings = false
    @State private var isShowingConsole = false

    var body: some View {
        NavigationStack {
            Group {
                if let machine = host.currentMachine {
                    machineView(machine)
                } else {
                    LocalInstallScreen(installer: installer)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("opencode local")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isShowingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $isShowingSettings) {
                LocalSettingsScreen()
            }
        }
        .task {
            host.startLastMachineIfNeeded()
        }
    }

    private func machineView(_ machine: LocalMachineRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header(machine)
                if host.state.isRunning {
                    pairingCard(machine)
                }
                if !host.bootSteps.isEmpty {
                    stepsCard
                }
                consoleCard
                settingsCard(machine)
                deleteButton(machine)
            }
            .padding(20)
        }
    }

    private func header(_ machine: LocalMachineRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 9, height: 9)
                Text(statusText).font(.headline)
            }
            Text(machine.displayName).font(.title3.weight(.semibold))
            Text(
                "\(machine.memoryGB) GB of memory · \(machine.diskGB) GB disk · "
                    + "\(machine.executableRegion.label) of JIT code"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                if host.state.isRunning || host.state == .booting {
                    Button(role: .destructive) {
                        host.stop()
                    } label: {
                        Text("Stop").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        host.start(machineID: machine.id)
                    } label: {
                        Text("Start").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(host.isBusy)
                }
            }

            if case let .failed(message) = host.state {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private func pairingCard(_ machine: LocalMachineRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair with opencode mobile").font(.headline)
            Text(
                "The guest's server is reachable on this device at \(host.baseURL(for: machine)). "
                    + "Scan this in opencode mobile's pairing scanner, or copy the address and password."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)

            if let password = host.password(for: machine) {
                if let payload = host.pairingPayload(for: machine),
                   let image = LocalQRCode.image(for: payload) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 200)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Pairing code for opencode mobile")
                }
                HStack {
                    Button("Copy address") {
                        UIPasteboard.general.string = host.baseURL(for: machine)
                    }
                    Button("Copy password") {
                        UIPasteboard.general.string = password
                    }
                }
                .buttonStyle(.bordered)
                .font(.footnote)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The guest is getting ready").font(.headline)
            ForEach(Array(host.bootSteps.enumerated()), id: \.offset) { _, step in
                Label(step, systemImage: "checkmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    private var consoleCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                isShowingConsole.toggle()
            } label: {
                HStack {
                    Text("Serial console").font(.headline)
                    Spacer()
                    Image(systemName: isShowingConsole ? "chevron.up" : "chevron.down")
                }
            }
            .buttonStyle(.plain)

            if isShowingConsole {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(host.consoleLines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .id(index)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 220)
                    .onChange(of: host.consoleLines.count) { _, count in
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            } else if let last = host.consoleLines.last {
                Text(last)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    private func settingsCard(_ machine: LocalMachineRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Machine").font(.headline)

            Picker("Memory limit", selection: Binding(
                get: { machine.memoryGB },
                set: { host.setMemoryGB($0, for: machine.id) }
            )) {
                ForEach(LocalVMOptions.memoryChoicesGB, id: \.self) { gigabytes in
                    Text("\(gigabytes) GB").tag(gigabytes)
                }
            }
            Text("The guest reads its memory as it boots, so a change applies at the next start.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("JIT code region", selection: Binding(
                get: { machine.executableRegion },
                set: { host.setExecutableRegion($0, for: machine.id) }
            )) {
                ForEach(ExecutableRegionSize.allCases) { size in
                    Text(size.label).tag(size)
                }
            }
            Text(regionExplanation(machine.executableRegion))
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Keep running with silent audio", isOn: $preferences.keepAliveWithAudio)
                .onChange(of: preferences.keepAliveWithAudio) { _, _ in
                    LocalKeepAlive.shared.preferencesChanged()
                }
            Text("Plays silence in the background so the guest keeps running when you leave the app.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = LocalKeepAlive.shared.audioError {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            Toggle("Show the agent in Picture in Picture", isOn: $preferences.showAgentInPictureInPicture)
                .onChange(of: preferences.showAgentInPictureInPicture) { _, _ in
                    LocalKeepAlive.shared.preferencesChanged()
                }
            Text("Floats the current turn over other apps while the machine runs.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    private func deleteButton(_ machine: LocalMachineRecord) -> some View {
        Button(role: .destructive) {
            host.remove(machineID: machine.id)
        } label: {
            Text("Delete this machine and its disk").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    /// The region size decides how many CPUs the machine needs, and that is worth saying where the
    /// choice is made rather than in a log.
    private func regionExplanation(_ region: ExecutableRegionSize) -> String {
        region.minimumCPUs > 1
            ? "A CPU's slice of the region can be at most 128 MB, so \(region.label) runs the guest on "
                + "\(region.minimumCPUs) CPUs at least."
            : "Applies when the machine starts."
    }

    private var statusColor: Color {
        switch host.state {
        case .running: .green
        case .booting: .orange
        case .stopped: .secondary
        case .failed: .red
        }
    }

    private var statusText: String {
        switch host.state {
        case .running:
            if let detected = host.detectedProtocol {
                return "Running · opencode \(detected == .v2 ? "v2" : "v1")"
            }
            return "Running"
        case .booting: return "Booting the guest"
        case .stopped: return "Stopped"
        case .failed: return "Could not start"
        }
    }
}

/// The app's settings: what a new install is built with.
struct LocalSettingsScreen: View {
    @State private var preferences = LocalPreferences.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("New machines") {
                    Picker("Memory limit", selection: $preferences.memoryGB) {
                        ForEach(LocalVMOptions.memoryChoicesGB, id: \.self) { gigabytes in
                            Text("\(gigabytes) GB").tag(gigabytes)
                        }
                    }
                    Picker("JIT code region", selection: $preferences.executableRegion) {
                        ForEach(ExecutableRegionSize.allCases) { size in
                            Text(size.label).tag(size)
                        }
                    }
                    Picker("Server in the guest", selection: $preferences.flavour) {
                        ForEach(GuestServerSettings.Flavour.allCases, id: \.self) { flavour in
                            Text(flavour == .official ? "opencode server" : "ocd").tag(flavour)
                        }
                    }
                }

                Section("While a machine runs") {
                    Toggle("Keep running with silent audio", isOn: $preferences.keepAliveWithAudio)
                    Toggle("Show the agent in Picture in Picture", isOn: $preferences.showAgentInPictureInPicture)
                }

                Section {
                    Text(
                        "This app runs a real arm64 Linux in a virtual machine on this device, entirely "
                            + "on it. It needs JIT, which iOS gives only to a process a debugger has "
                            + "attached, so start it from LiveContainer with JIT enabled."
                    )
                    .font(.footnote)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
