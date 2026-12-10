import SwiftUI
import UIKit

/// The app's root: one screen that always draws, with the machine under it.
///
/// It stays plain — a title, a one-line status strip and the screen that fits — because it is also
/// the diagnostic when the rest of the app shows nothing. If this screen is black, the app is not the
/// thing that failed to draw.
struct LocalRootView: View {
    @State private var host = LocalMachineHost.shared
    @State private var isShowingLog = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("opencode local")
                .navigationBarTitleDisplayMode(.inline)
                .safeAreaInset(edge: .top, spacing: 0) { statusStrip }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Log") { isShowingLog = true }
                    }
                }
                .sheet(isPresented: $isShowingLog) {
                    LocalLogSheet()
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
            // Once per launch, and only to say what happened last time. A machine starts when its
            // Start button is tapped, never behind the person's back.
            host.refreshJIT()
            host.reportLastStartIfItCrashed()
        }
        .onChange(of: scenePhase) { _, phase in
            // A JIT provider attaches when the app is brought forward, so this is when the answer
            // can change. Never read from a body: that is a syscall per redraw.
            if phase == .active { host.refreshJIT() }
        }
    }

    /// The two facts that explain most of what goes wrong before the guest runs, held above the
    /// content so they stay visible while the list scrolls.
    private var statusStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: host.jitAvailable == true ? "bolt.fill" : "bolt.slash")
                .font(.caption.weight(.semibold))
            Text(jitLine)
                .font(.caption)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(Self.build)
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(host.jitAvailable == true ? Color.green : Color.orange)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var jitLine: String {
        // Once guest code has run here, the flags are history: say what happened, not what a
        // syscall thinks might happen.
        if host.jitVerified { return "JIT is working" }
        switch host.jitState {
        case .ready: return "JIT enabled — the guest can run"
        case .noDebugger: return "No debugger — start from LiveContainer with JIT on"
        case .debuggerLeft: return "The debugger left — start again with JIT on"
        case .notEligible: return "This build cannot run guest code"
        case .unknown: return "JIT state unknown"
        }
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

/// The app's own log, in full, with a way to take it away.
///
/// It holds identifiers and state changes only — no server content, no passwords — so it is safe to
/// paste into an issue.
private struct LocalLogSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(lines.isEmpty ? "Nothing logged yet." : lines.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .navigationTitle("Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Copy") {
                        UIPasteboard.general.string = lines.joined(separator: "\n")
                    }
                    .disabled(lines.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var lines: [String] { Array(LocalLog.recent) }
}
