import SwiftUI

@main
struct PeripheralWizardApp: App {
    @State private var model = AppModel()
    @State private var engine: MIDIEngine?

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onAppear {
                    guard engine == nil else { return }
                    let engine = MIDIEngine(model: model)
                    engine.start()
                    self.engine = engine
                }
        }
        .defaultSize(width: 900, height: 600)

        // "Get Info" — a separate window per controller key, opened from the sidebar context menu
        // via `openWindow(id: "device-info", value: key)`. Reopening the same key surfaces its window.
        WindowGroup("Device Info", id: "device-info", for: String.self) { $key in
            DeviceInfoView(model: model, deviceKey: key)
        }
        .defaultSize(width: 340, height: 480)
        .windowResizability(.contentSize)
    }
}

struct ContentView: View {
    let model: AppModel
    @State private var selection: String?
    @State private var pendingSelection: String?   // device switch deferred by the save prompt
    @State private var showBuilderSavePrompt = false

    var body: some View {
        NavigationSplitView {
            DeviceListView(model: model, selection: guardedSelection)
                .frame(minWidth: 200)
        } detail: {
            InputInventoryView(model: model, deviceKey: selection)
                .frame(minWidth: 460, minHeight: 400)
        }
        .onAppear { selectFirstDeviceIfNeeded() }
        .onChange(of: model.devices) { selectFirstDeviceIfNeeded() }
        .confirmationDialog("Save changes to the controller builder?",
                            isPresented: $showBuilderSavePrompt, titleVisibility: .visible) {
            Button("Save") { model.requestBuilderCommit() }
            Button("Discard Changes", role: .destructive) { model.requestBuilderDiscard() }
            Button("Cancel", role: .cancel) { pendingSelection = nil }
        } message: {
            Text("The Builder layout has unsaved changes.")
        }
        // The Builder finished (saved or discarded) — switch to the device we deferred.
        .onChange(of: model.isBuilderEditing) { _, editing in
            if !editing, let target = pendingSelection {
                selection = target
                pendingSelection = nil
            }
        }
    }

    /// The sidebar-selection binding, guarded so switching devices away from an unsaved Builder
    /// edit prompts first; a clean switch applies immediately.
    private var guardedSelection: Binding<String?> {
        Binding(
            get: { selection },
            set: { newValue in
                if newValue != selection, model.isBuilderEditing, model.builderHasUnsavedChanges {
                    pendingSelection = newValue
                    showBuilderSavePrompt = true
                } else {
                    selection = newValue
                }
            })
    }

    private func selectFirstDeviceIfNeeded() {
        if selection == nil {
            selection = model.devices.first?.key ?? model.controlsByDevice.keys.sorted().first
        }
    }
}
