import SwiftUI

/// The app's root: one screen that always draws, with the machine under it.
///
/// It is deliberately plain — a background colour, text and a button, no list components, no
/// environment the rest of the app has to provide — because it is also the diagnostic when the rest
/// of the app shows nothing. If this screen is black, the app is not the thing that failed to draw.
struct LocalRootView: View {
    @State private var host = LocalMachineHost.shared
    @State private var isShowingLog = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: .systemBackground).ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        diagnostics
                        content
                    }
                    .padding(20)
                }
            }
            .navigationTitle("opencode local")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isShowingLog ? "Hide log" : "Log") {
                        isShowingLog.toggle()
                    }
                }
            }
        }
        .background {
            // The Picture in Picture window needs its layer in the view hierarchy to float, and only
            // matters while a machine runs.
            if host.state.isRunning {
                AgentTurnPipView(controller: LocalKeepAlive.shared.pictureInPicture)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onAppear {
            LocalLog.write("root view appeared; \(host.machines.count) machine(s) installed")
        }
        .task {
            // Once per launch: the auto-start refuses when this process has no JIT, or when the last
            // start ended the app.
            host.startLastMachineIfNeeded()
        }
    }

    /// What this process is and what it can do, first on the screen: the two facts that explain most
    /// of what can go wrong before the guest ever runs.
    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(jitLine, systemImage: host.jitAvailable == true ? "bolt.fill" : "bolt.slash")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(host.jitAvailable == true ? .green : .orange)
            Text("iOS reports \(ProcessInfo.processInfo.operatingSystemVersionString) · app build \(Self.build)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if isShowingLog {
                logTail
            }
        }
    }

    private var jitLine: String {
        switch host.jitAvailable {
        case .some(true): "JIT is enabled for this process"
        case .some(false): "No JIT: the guest cannot run until this app is started with it"
        case .none: "JIT could not be determined"
        }
    }

    private var logTail: some View {
        let lines = Array(LocalLog.recent.suffix(60))
        return Group {
            if lines.isEmpty {
                Text("Nothing logged yet.")
            } else {
                Text(lines.joined(separator: "\n"))
            }
        }
        .font(.system(size: 10, design: .monospaced))
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var content: some View {
        if let machine = host.currentMachine {
            LocalMachineScreen(machine: machine)
        } else {
            LocalInstallScreen()
        }
    }

    /// The version the bundle carries, so a screenshot of a broken build can be identified.
    private static var build: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let number = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(number))"
    }
}
