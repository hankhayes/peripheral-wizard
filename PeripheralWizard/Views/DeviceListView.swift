import SwiftUI

/// Sidebar: connected sources plus any saved-but-offline device profiles. Each controller shows its
/// user-facing name (distinct from the raw model name so two identical units are told apart) and can
/// be renamed **inline** — double-click the row (or context menu → Rename), Finder-style: the label
/// becomes a focused text field, committing on Enter / click-away and discarding on Escape.
struct DeviceListView: View {
    let model: AppModel
    @Binding var selection: String?

    /// The controller key whose name is being edited inline, and the working text.
    @State private var editingKey: String?
    @State private var editText: String = ""
    @FocusState private var fieldFocused: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        List(selection: $selection) {
            Section("Connected") {
                if model.devices.isEmpty {
                    Text("No MIDI devices")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                ForEach(model.devices) { device in
                    deviceRow(key: device.key, online: true)
                        .tag(device.key)
                }
            }

            if !offlineKeys.isEmpty {
                Section("Saved (offline)") {
                    ForEach(offlineKeys, id: \.self) { key in
                        deviceRow(key: key, online: false)
                            .tag(key)
                    }
                }
            }
        }
        .navigationTitle("Devices")
    }

    private var offlineKeys: [String] {
        let connected = Set(model.devices.map(\.key))
        return model.controlsByDevice.keys
            .filter { !connected.contains($0) }
            .sorted { model.displayName(for: $0) < model.displayName(for: $1) }
    }

    /// A row: reads the display name live so a rename updates it instantly, and swaps in an editable
    /// field while this row is the one being renamed. The double-click gesture is `simultaneous` so it
    /// begins a rename without stealing the List's single-click selection.
    private func deviceRow(key: String, online: Bool) -> some View {
        Label {
            if editingKey == key {
                TextField("Name", text: $editText)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .onSubmit { commitRename(key) }              // Enter commits
                    .onExitCommand { editingKey = nil }          // Escape discards
                    .onChange(of: fieldFocused) { _, focused in  // click-away commits
                        if !focused, editingKey == key { commitRename(key) }
                    }
                    // Focus the freshly-inserted field on the next runloop tick (setting it inline
                    // fires before the field is in the hierarchy and doesn't take).
                    .onAppear { DispatchQueue.main.async { fieldFocused = true } }
            } else {
                Text(model.displayName(for: key))
            }
        } icon: {
            Image(systemName: online ? "pianokeys" : "pianokeys.inverse")
                .foregroundStyle(online ? Color.green : Color.secondary)
        }
        .contextMenu {
            Button("Get Info") { openWindow(id: "device-info", value: key) }
            Button("Rename") { beginRename(key) }
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded { beginRename(key) })
    }

    /// Start inline editing of `key`. Commits any other in-progress edit first (Finder switches
    /// targets by committing), then seeds the field with the current name.
    private func beginRename(_ key: String) {
        if let current = editingKey, current != key {
            model.renameController(current, to: editText)
        }
        editText = model.displayName(for: key)
        editingKey = key
    }

    /// Apply the edited name (a no-op for blank/unchanged input — `renameController` trims + guards).
    private func commitRename(_ key: String) {
        model.renameController(key, to: editText)
        editingKey = nil
    }
}
