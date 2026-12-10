import SwiftUI

/// The guest's `opencode.jsonc`, edited on the device.
///
/// The file lives inside the VM, which this app cannot reach: the only thing it can do is hand the
/// guest a seed at boot. So the editor holds the app's copy, and every start writes it into the
/// guest as the server's own account — which is also why the footer says when a change takes
/// effect rather than pretending a save reaches a running server.
struct LocalConfigScreen: View {
    let machine: LocalMachineRecord

    @Environment(\.dismiss) private var dismiss
    @State private var host = LocalMachineHost.shared
    @State private var text = ""
    @State private var error: String?
    @State private var didLoad = false

    private var isRunning: Bool { host.state.isRunning || host.state == .booting }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .background(.background)
            .navigationTitle("opencode.jsonc")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(text == (host.configText(for: machine.id) ?? ""))
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(host.configPath(for: machine))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    } else {
                        Text(
                            isRunning
                                ? "Saved into the machine's seed and written into the guest at its "
                                    + "next start. Emptying the editor leaves the image's own file."
                                : "Written into the guest at its next start. Emptying the editor "
                                    + "leaves the image's own file in place."
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
        }
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            text = host.configText(for: machine.id) ?? ""
        }
    }

    private func save() {
        do {
            try host.saveConfig(text, machineID: machine.id)
            dismiss()
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
