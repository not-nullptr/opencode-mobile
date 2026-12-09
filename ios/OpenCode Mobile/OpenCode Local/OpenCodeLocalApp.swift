import SwiftUI

/// The local machine app: an arm64 Linux in a virtual machine on the device, running the opencode
/// server, with the app's own screen as the machine's console and controls.
///
/// It is a separate app from OpenCode Mobile on purpose. It needs JIT, which iOS gives only to a
/// process a debugger has attached, and the memory entitlements a guest's RAM needs, so it cannot be
/// a shipped build of the store app. The store app connects to the guest's server over this device's
/// loopback, at the port the machine screen shows.
@main
struct OpenCodeLocalApp: App {
    var body: some Scene {
        WindowGroup {
            LocalMachineScreen()
                .background {
                    // The Picture in Picture window needs its layer in the view hierarchy to start;
                    // this keeps it there, out of sight.
                    AgentTurnPipView(controller: LocalKeepAlive.shared.pictureInPicture)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
    }
}
