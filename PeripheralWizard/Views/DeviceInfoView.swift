import SwiftUI

/// A Finder-style "Get Info" panel for a controller, shown in its own window (opened from the
/// sidebar's right-click menu). Shows the model name captured on first connection, the user-assigned
/// name, when it was first connected, plus an editable owner and free-form notes. One window per
/// controller key — reopening the same device brings its existing window forward.
struct DeviceInfoView: View {
    let model: AppModel
    /// The controller key this window describes. Optional because a value-backed `WindowGroup` hands
    /// the content a `Binding<String?>`; nil means the window was restored without a device.
    let deviceKey: String?

    /// Buffered name edit — committed on Return / when the window closes. (A per-keystroke binding to
    /// `renameController` fights the user, since it trims + ignores blank intermediate input.)
    @State private var nameDraft: String = ""

    var body: some View {
        Group {
            if let key = deviceKey {
                info(for: key)
                    .navigationTitle("\(model.displayName(for: key)) Info")
            } else {
                ContentUnavailableView("No Device", systemImage: "pianokeys",
                                       description: Text("This controller is no longer available."))
            }
        }
        .frame(minWidth: 300, minHeight: 430)
    }

    private func info(for key: String) -> some View {
        VStack(spacing: 0) {
            header(key)
            Divider()
            Form {
                Section {
                    TextField("Name", text: $nameDraft)
                        .onSubmit { model.renameController(key, to: nameDraft) }
                    LabeledContent("Model", value: model.modelName(for: key))
                    LabeledContent("First connected", value: firstConnectedText(key))
                }
                Section("Owner") {
                    TextField("Whose controller is this?", text: ownerBinding(key))
                }
                Section("Notes") {
                    TextEditor(text: notesBinding(key))
                        .font(.body)
                        .frame(minHeight: 96)
                        .scrollContentBackground(.hidden)
                }
            }
            .formStyle(.grouped)
        }
        .onAppear { nameDraft = model.displayName(for: key) }
        .onChange(of: deviceKey) { _, _ in nameDraft = model.displayName(for: key) }
        // Commit any un-submitted name edit when the window closes.
        .onDisappear { model.renameController(key, to: nameDraft) }
    }

    private func header(_ key: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "pianokeys")
                .font(.system(size: 32))
                .foregroundStyle(.tint)
                .frame(width: 52, height: 52)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName(for: key))
                    .font(.title2).fontWeight(.semibold).lineLimit(1)
                Text(model.modelName(for: key))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func firstConnectedText(_ key: String) -> String {
        guard let date = model.firstConnected(for: key) else { return "Not recorded" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func ownerBinding(_ key: String) -> Binding<String> {
        Binding(get: { model.owner(for: key) }, set: { model.setOwner($0, for: key) })
    }

    private func notesBinding(_ key: String) -> Binding<String> {
        Binding(get: { model.notes(for: key) }, set: { model.setNotes($0, for: key) })
    }
}
