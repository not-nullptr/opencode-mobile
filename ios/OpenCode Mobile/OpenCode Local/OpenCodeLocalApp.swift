import SwiftUI

/// The local machine app: an arm64 Linux in a virtual machine on the device, running the opencode
/// server, with this app as the machine's console and controls.
///
/// It is a separate app from OpenCode Mobile on purpose. It needs JIT, which iOS gives only to a
/// process a debugger has attached, and the memory entitlements a guest's RAM needs, so it cannot be
/// a shipped build of the store app. The store app connects to the guest's server over this device's
/// loopback, at the port the machine screen shows.
@main
struct OpenCodeLocalApp: App {
    init() {
        LocalLog.write("app launched")
    }

    var body: some Scene {
        WindowGroup {
            LocalRootView()
        }
    }
}
