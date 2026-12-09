import OpenCodeKit
import SwiftUI
import UIKit

/// One installed machine: its state, how a client app pairs with it, its console and its settings.
///
/// It draws inside `LocalRootView`'s stack, so it has no navigation container of its own.
struct LocalMachineScreen: View {
    let machine: LocalMachineRecord

    @State private var host = LocalMachineHost.shared
    @State private var preferences = LocalPreferences.shared
    @State private var isShowingSettings = false
    @State private var isShowingConsole = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            if host.state.isRunning {
                pairingCard
            }
            if !host.bootSteps.isEmpty {
                stepsCard
            }
            consoleCard
            settingsCard
            deleteButton
        }
        .sheet(isPresented: $isShowingSettings) {
            LocalSettingsScreen()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(statusColor).frame(width: 9, height: 9)
                Text(statusText).font(.headline)
            }
            Text(machine.displayName).font(.title3.weight(.semibold))
            Text(
                "\(machine.memoryGB) GB of memory · \(machine.cpus) CPUs · \(machine.diskGB) GB disk · "
                    + "\(machine.executableRegion.label) of JIT code"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)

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
                    Text(host.jitAvailable == false ? "Start anyway" : "Start").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.isBusy)
            }

            if host.jitAvailable == false {
                Text(
                    "This process has no JIT. Starting the guest would end the app rather than fail, "
                        + "so start again from LiveContainer with JIT enabled."
                )
                .font(.footnote)
                .foregroundStyle(.orange)
            }

            if case let .failed(message) = host.state {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair with opencode mobile").font(.headline)
            Text(
                "The guest's server is on this device at \(host.baseURL(for: machine)). Scan this in "
                    + "opencode mobile's pairing scanner, or copy the address and password."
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
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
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
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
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
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var settingsCard: some View {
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

            Picker("CPUs", selection: Binding(
                get: { machine.cpus },
                set: { host.setCPUCount($0, for: machine.id) }
            )) {
                ForEach(LocalVMOptions.cpuChoices, id: \.self) { cpus in
                    Text("\(cpus)").tag(cpus)
                }
            }
            Text("Applies at the next start.")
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
            Text(LocalRegionNote.text(region: machine.executableRegion, cpus: machine.cpus))
                .font(.caption)
                .foregroundStyle(
                    LocalRegionNote.isUsable(region: machine.executableRegion, cpus: machine.cpus)
                        ? .secondary : .red
                )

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
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            host.remove(machineID: machine.id)
        } label: {
            Text("Delete this machine and its disk").frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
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

/// What a new install is built with.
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
                    Picker("CPUs", selection: $preferences.cpuCount) {
                        ForEach(LocalVMOptions.cpuChoices, id: \.self) { cpus in
                            Text("\(cpus)").tag(cpus)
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
                            + "attached: start it from LiveContainer with JIT enabled."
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
