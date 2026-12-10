import OpenCodeKit
import SwiftUI
import UIKit

/// One installed machine: its state, how a client app pairs with it, its console and its settings.
///
/// It draws as a list inside `LocalRootView`'s navigation stack, with the running/stopped action in
/// a bar at the bottom so it is always reachable, however far the console is scrolled.
struct LocalMachineScreen: View {
    let machine: LocalMachineRecord

    @State private var host = LocalMachineHost.shared
    @State private var preferences = LocalPreferences.shared
    @State private var isShowingSettings = false
    @State private var isShowingConfig = false
    @State private var isChangingPort = false
    @State private var portText = ""
    @State private var portError: String?
    @State private var isShowingConsole = false
    @State private var isConfirmingDelete = false
    @State private var didCopyAddress = false
    @State private var repairError: String?
    @State private var didRewriteSeed = false

    private var isRunning: Bool { host.state.isRunning || host.state == .booting }

    var body: some View {
        List {
            statusSection
            // Straight under the reason, because a failed first boot is when it is needed and the
            // bottom of a long list is not where anyone looks for it.
            if host.state.isRunning == false {
                repairSection
            }
            if host.state.isRunning, let password = host.password(for: machine) {
                pairingSection(password: password)
            }
            if !host.bootSteps.isEmpty {
                stepsSection
            }
            specificationSection
            serverSection
            settingsSection
            consoleSection
            deleteSection
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .sheet(isPresented: $isShowingSettings) {
            LocalSettingsScreen()
        }
        .sheet(isPresented: $isShowingConfig) {
            LocalConfigScreen(machine: machine)
        }
        .alert("Port", isPresented: $isChangingPort) {
            TextField("4096", text: $portText)
                .keyboardType(.numberPad)
            Button("Cancel", role: .cancel) {}
            Button("Save") { savePort() }
        } message: {
            if let portError {
                Text(portError)
            } else {
                Text("The port on this device the server is reached on, between 1024 and 65535.")
            }
        }
        .alert("Delete this machine?", isPresented: $isConfirmingDelete) {
            Button("Keep it", role: .cancel) {}
            Button("Delete", role: .destructive) {
                host.stop()
                host.remove(machineID: machine.id)
            }
        } message: {
            Text("Its disk image, the guest's files and the server's password are removed from this device. It cannot be undone.")
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(statusText)
                }
            }
            if host.state.isRunning {
                LabeledContent("Address") {
                    Text(host.baseURL(for: machine)).monospaced().font(.footnote)
                }
            }
        } header: {
            Text(machine.displayName)
        } footer: {
            statusFooter
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        if host.jitAvailable == false {
            // Each state says what to do about it, rather than one sentence for all of them: a
            // debugger that left is not the same problem as a build that can never be debugged.
            Text(host.jitState.explanation + " Starting the guest now would end the app.")
                .foregroundStyle(.orange)
        } else if case let .failed(message) = host.state {
            Text(message).foregroundStyle(.red)
        }
    }

    private func pairingSection(password: String) -> some View {
        Section {
            if let payload = host.pairingPayload(for: machine),
               let image = LocalQRCode.image(for: payload) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 200)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .accessibilityLabel("Pairing code for opencode mobile")
            }
            Button {
                UIPasteboard.general.string = host.baseURL(for: machine)
            } label: {
                LabeledContent("Copy address") {
                    Image(systemName: "doc.on.doc")
                }
            }
            Button {
                UIPasteboard.general.string = password
            } label: {
                LabeledContent("Copy password") {
                    Image(systemName: "doc.on.doc")
                }
            }
        } header: {
            Text("Pair with opencode mobile")
        } footer: {
            Text(
                "The guest's server is on this device at \(host.baseURL(for: machine)). Scan this in "
                    + "opencode mobile's pairing scanner, or add the address and password by hand. "
                    + "You can leave this app: the machine keeps running while the silent-audio "
                    + "keep-alive is on."
            )
        }
    }

    private var stepsSection: some View {
        Section {
            ForEach(Array(host.bootSteps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if index == host.bootSteps.count - 1 {
                        // The newest step is the one running: a spinner while the guest works, and
                        // its own elapsed time in the text, refreshed every twenty seconds.
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                    }
                    Text(step)
                        .font(.footnote)
                        .foregroundStyle(index == host.bootSteps.count - 1 ? .primary : .secondary)
                }
            }
        } header: {
            Text("Starting the guest")
        } footer: {
            Text(
                "The first boot installs the server inside the guest. npm on an emulated CPU takes "
                    + "minutes and prints nothing, so the guest says how long it has been working "
                    + "every twenty seconds."
            )
        }
    }

    private var specificationSection: some View {
        Section("This machine") {
            LabeledContent("Memory") { Text("\(machine.memoryGB) GB") }
            LabeledContent("CPUs") { Text("\(machine.cpus)").monospacedDigit() }
            LabeledContent("Code region") {
                Text("\(machine.regionMB) MB (\(machine.perCoreRegion.label) each)").monospacedDigit()
            }
            LabeledContent("Disk") { Text("\(machine.diskGB) GB") }
            LabeledContent("Server") { Text(machine.flavour.title) }
        }
    }

    // MARK: - Settings

    /// The port the server is reached on, and the file the server reads its own settings from.
    private var serverSection: some View {
        Section {
            LabeledContent("Port") {
                Text("\(machine.hostPort)").monospacedDigit()
            }
            Button("Change port") {
                portText = "\(machine.hostPort)"
                portError = nil
                isChangingPort = true
            }
            .disabled(isRunning)

            Button {
                isShowingConfig = true
            } label: {
                LabeledContent("opencode.jsonc") {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
        } header: {
            Text("Server")
        } footer: {
            Text(
                "The address is fixed for this machine, so a paired profile keeps working: "
                    + host.baseURL(for: machine) + ". The config file is written into the guest at "
                    + "each start, which is when the server reads it."
            )
        }
    }

    private var settingsSection: some View {
        Section {
            Picker("Memory limit", selection: Binding(
                get: { machine.memoryGB },
                set: { host.setMemoryGB($0, for: machine.id) }
            )) {
                ForEach(LocalVMOptions.memoryChoicesGB, id: \.self) { gigabytes in
                    Text("\(gigabytes) GB").tag(gigabytes)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("CPUs") {
                    Text("\(machine.cpus)").monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { Double(machine.cpus) },
                        set: { host.setCPUCount(Int($0.rounded()), for: machine.id) }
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

            Picker("Code region per CPU", selection: Binding(
                get: { machine.perCoreRegion },
                set: { host.setPerCoreRegion($0, for: machine.id) }
            )) {
                ForEach(PerCoreRegionSize.allCases) { size in
                    Text(size.label).tag(size)
                }
            }
            .pickerStyle(.segmented)

            LabeledContent("Code region in total") {
                Text(LocalRegionNote.total(perCore: machine.perCoreRegion, cpus: machine.cpus))
                    .monospacedDigit()
            }
        } header: {
            Text("Machine settings")
        } footer: {
            Text(
                LocalRegionNote.text(perCore: machine.perCoreRegion, cpus: machine.cpus)
                    + " Memory and CPU changes apply at the next start."
            )
        }
    }

    private var consoleSection: some View {
        Section {
            DisclosureGroup(isExpanded: $isShowingConsole) {
                consoleText
            } label: {
                LabeledContent("Serial console") {
                    Text("\(host.consoleLines.count) lines").monospacedDigit()
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !isShowingConsole, let last = host.consoleLines.last {
                    Text(last).font(.system(size: 11, design: .monospaced))
                }
                if let last = host.lastConsoleAt, !host.state.isRunning {
                    // A guest that stopped talking is worth knowing about; a guest mid-install is
                    // quiet for minutes at a time, which is why this is a time and not a verdict.
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        Text("The guest last wrote \(LocalFormat.duration(context.date.timeIntervalSince(last))) ago.")
                            .font(.caption2)
                    }
                }
            }
        }
    }

    private var consoleText: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(host.consoleLines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .id(index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 220)
            .onChange(of: host.consoleLines.count) { _, count in
                guard count > 0 else { return }
                proxy.scrollTo(count - 1, anchor: .bottom)
            }
        }
    }

    /// The way back from a first boot that failed: another go at the guest's own script.
    private var repairSection: some View {
        Section {
            Button {
                do {
                    try host.reprovision(machineID: machine.id)
                    repairError = nil
                    didRewriteSeed = true
                } catch {
                    didRewriteSeed = false
                    repairError = (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                }
            } label: {
                Label("Retry the server install", systemImage: "arrow.clockwise")
            }
            .disabled(isRunning || host.isBusy)

            if let repairError {
                Text(repairError).font(.footnote).foregroundStyle(.red)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    didRewriteSeed
                        ? "The seed is rewritten. Start the machine: cloud-init should run the install "
                            + "script again, with the same disk and the same password."
                        : "Rewrites the seed the guest boots from, so cloud-init runs the install script "
                            + "again instead of skipping it. The disk, the kernel and the server "
                            + "password are kept."
                )
                if didRewriteSeed,
                   let instance = host.lastSeedInstanceID,
                   instance.hasPrefix(machine.id) {
                    // The instance id is what cloud-init keys on, so it is the one fact worth
                    // showing: if the guest boots and ignores this, the seed never reached it.
                    Text("Written as instance \(instance)")
                        .font(.caption2)
                        .monospaced()
                }
            }
        }
    }

    private var deleteSection: some View {
        Section {
            Button(role: .destructive) {
                isConfirmingDelete = true
            } label: {
                Text("Delete this machine and its disk")
            }
        }
    }

    // MARK: - Action bar

    private func savePort() {
        guard let port = Int(portText) else {
            portError = LocalPortError.outOfRange.errorDescription
            isChangingPort = true
            return
        }
        do {
            try host.setHostPort(port, machineID: machine.id)
        } catch {
            portError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            isChangingPort = true
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if host.state.isRunning {
                // The next step after this screen is another app, and this app cannot open it for
                // you: LiveContainer starts apps by its own list, not by URL. So hand over the one
                // thing that screen needs, the address, and say plainly that leaving is safe.
                Button {
                    UIPasteboard.general.string = host.baseURL(for: machine)
                    didCopyAddress = true
                } label: {
                    Label(
                        didCopyAddress ? "Address copied" : "Copy address",
                        systemImage: didCopyAddress ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(didCopyAddress)
            } else if isRunning {
                Button(role: .destructive) {
                    host.stop()
                } label: {
                    Label("Stop booting", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
            } else {
                Button {
                    host.start(machineID: machine.id)
                } label: {
                    Label("Start", systemImage: "play.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(host.isBusy || host.jitState == .notEligible)
            }

            if host.state.isRunning {
                Button(role: .destructive) {
                    host.stop()
                    didCopyAddress = false
                } label: {
                    Image(systemName: "stop.circle").font(.body)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .accessibilityLabel("Stop")
            }

            Button {
                isShowingSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.body)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .accessibilityLabel("All settings")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - Values

    private var cpuRange: ClosedRange<Int> { LocalVMOptions.cpuRange() }

    /// Keeps the port a number in range: a rejected keystroke leaves the last good value.
    private var portBinding: Binding<Int> {
        Binding(
            get: { preferences.hostPort },
            set: { if LocalPortAllocator.isValid(port: $0) { preferences.hostPort = $0 } }
        )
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

/// What a new install is built with, and the two keep-alives.
struct LocalSettingsScreen: View {
    @State private var preferences = LocalPreferences.shared
    @Environment(\.dismiss) private var dismiss

    private var cpuRange: ClosedRange<Int> { LocalVMOptions.cpuRange() }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Memory limit", selection: $preferences.memoryGB) {
                        ForEach(LocalVMOptions.memoryChoicesGB, id: \.self) { gigabytes in
                            Text("\(gigabytes) GB").tag(gigabytes)
                        }
                    }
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
                } header: {
                    Text("New machines")
                } footer: {
                    Text(LocalRegionNote.text(perCore: preferences.perCoreRegion, cpus: preferences.cpuCount))
                }

                Section {
                    Toggle("Keep running with silent audio", isOn: $preferences.keepAliveWithAudio)
                        .onChange(of: preferences.keepAliveWithAudio) { _, _ in
                            LocalKeepAlive.shared.preferencesChanged()
                        }
                    if let error = LocalKeepAlive.shared.audioError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    Toggle(
                        "Show the agent in Picture in Picture",
                        isOn: $preferences.showAgentInPictureInPicture
                    )
                    .onChange(of: preferences.showAgentInPictureInPicture) { _, _ in
                        LocalKeepAlive.shared.preferencesChanged()
                    }
                } header: {
                    Text("While a machine runs")
                } footer: {
                    Text(
                        "Silence in a background audio session keeps the guest running once you leave "
                            + "the app; the window floats the agent's current turn over other apps. "
                            + "Both are outside what the App Store allows, which this app does not "
                            + "aim for."
                    )
                }

                Section {
                    Text(
                        "This app runs a real arm64 Linux in a virtual machine on this device, "
                            + "entirely on it. It needs JIT, which iOS gives only to a process a "
                            + "debugger has attached: start it from LiveContainer with JIT enabled."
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
