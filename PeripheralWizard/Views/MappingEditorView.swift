import SwiftUI

/// Sheet for binding a discovered control to a target action. Because the inventory
/// already captured the control by touching it, we edit its signature directly — the
/// discovery step *is* the MIDI-learn.
struct MappingEditorView: View {
    let control: Control
    let onSave: (Mapping) -> Void
    let onRemove: () -> Void
    let hasExisting: Bool

    @Environment(\.dismiss) private var dismiss

    @State private var draft: Mapping
    @State private var outMin: Double
    @State private var outMax: Double
    @State private var invert: Bool
    @State private var shortcutOptions: [String] = []
    @State private var loadingShortcuts = true

    init(control: Control, existing: Mapping?,
         onSave: @escaping (Mapping) -> Void, onRemove: @escaping () -> Void) {
        self.control = control
        self.onSave = onSave
        self.onRemove = onRemove
        self.hasExisting = existing != nil

        let firstTarget = TargetCatalog.all[0]
        let firstAction = firstTarget.actions[0]
        var initial = existing ?? Mapping(
            signature: control.signature,
            targetID: firstTarget.id,
            actionID: firstAction.id,
            behavior: firstAction.kind == .continuous ? .continuous : .trigger)

        if let action = TargetCatalog.action(target: initial.targetID, action: initial.actionID) {
            for param in action.params
            where initial.params[param.key] == nil && !param.defaultValue.isEmpty {
                initial.params[param.key] = param.defaultValue
            }
        }

        _draft = State(initialValue: initial)
        let range = TargetCatalog.action(target: initial.targetID, action: initial.actionID)?.range
        _outMin = State(initialValue: initial.transform?.outMin ?? range?.lowerBound ?? 0)
        _outMax = State(initialValue: initial.transform?.outMax ?? range?.upperBound ?? 127)
        _invert = State(initialValue: initial.transform?.invert ?? false)
    }

    private var selectedTarget: TargetSpec? { TargetCatalog.target(draft.targetID) }
    private var selectedAction: ActionSpec? {
        TargetCatalog.action(target: draft.targetID, action: draft.actionID)
    }
    private var isContinuous: Bool { selectedAction?.kind == .continuous }
    private var rangeCap: Double { selectedAction?.range?.upperBound ?? 127 }
    private var availableBehaviors: [Behavior] {
        isContinuous ? [.continuous] : [.trigger, .momentary, .toggle]
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Control") {
                    LabeledContent("Input", value: control.signature.shortLabel)
                    LabeledContent("Type", value: control.type.label)
                }

                Section("Action") {
                    Picker("Target", selection: $draft.targetID) {
                        ForEach(TargetCatalog.all) { Text($0.displayName).tag($0.id) }
                    }
                    Picker("Action", selection: $draft.actionID) {
                        ForEach(selectedTarget?.actions ?? []) { Text($0.title).tag($0.id) }
                    }
                    Picker("Behavior", selection: $draft.behavior) {
                        ForEach(availableBehaviors) { Text($0.label).tag($0) }
                    }
                    .disabled(isContinuous)
                }

                if let action = selectedAction, !action.params.isEmpty {
                    Section("Settings") {
                        ForEach(action.params) { paramField($0) }
                    }
                }

                if isContinuous {
                    Section("Range") {
                        Stepper("Min: \(Int(outMin))", value: $outMin, in: 0...outMax)
                        Stepper("Max: \(Int(outMax))", value: $outMax, in: outMin...rangeCap)
                        Toggle("Invert", isOn: $invert)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if hasExisting {
                    Button(role: .destructive) {
                        onRemove(); dismiss()
                    } label: { Text("Remove") }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding()
        }
        .frame(width: 400, height: 460)
        .onChange(of: draft.targetID) { _, _ in
            if let target = selectedTarget,
               !target.actions.contains(where: { $0.id == draft.actionID }) {
                draft.actionID = target.actions.first?.id ?? ""
            }
            applyActionDefaults()
        }
        .onChange(of: draft.actionID) { _, _ in applyActionDefaults() }
        .task {
            shortcutOptions = await HomeTarget.availableShortcuts()
            loadingShortcuts = false
        }
    }

    private func applyActionDefaults() {
        guard let action = selectedAction else { return }
        if action.kind == .continuous {
            draft.behavior = .continuous
            if let range = action.range {
                outMin = range.lowerBound
                outMax = range.upperBound
            }
        } else if draft.behavior == .continuous {
            draft.behavior = .trigger
        }
        for param in action.params
        where draft.params[param.key] == nil && !param.defaultValue.isEmpty {
            draft.params[param.key] = param.defaultValue
        }
    }

    @ViewBuilder
    private func paramField(_ param: ParamSpec) -> some View {
        switch param.kind {
        case .text:
            TextField(param.title, text: paramBinding(param), prompt: Text(param.placeholder))
        case .multiline:
            VStack(alignment: .leading, spacing: 4) {
                Text(param.title).font(.caption).foregroundStyle(.secondary)
                TextField(param.placeholder, text: paramBinding(param), axis: .vertical)
                    .lineLimit(2...5)
            }
        case .options(let options):
            Picker(param.title, selection: paramBinding(param)) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
        case .dynamicOptions:
            Picker(param.title, selection: paramBinding(param)) {
                Text(loadingShortcuts ? "Loading…" : "Choose…").tag("")
                // Keep a previously-saved name selectable even if it's gone from the list.
                let current = draft.params[param.key] ?? ""
                if !current.isEmpty, !shortcutOptions.contains(current) {
                    Text("\(current) (not found)").tag(current)
                }
                ForEach(shortcutOptions, id: \.self) { Text($0).tag($0) }
            }
        }
    }

    private func paramBinding(_ param: ParamSpec) -> Binding<String> {
        Binding(
            get: { draft.params[param.key] ?? param.defaultValue },
            set: { draft.params[param.key] = $0 })
    }

    private func save() {
        var mapping = draft
        mapping.transform = isContinuous
            ? Transform(outMin: outMin, outMax: outMax, invert: invert)
            : nil
        onSave(mapping)
        dismiss()
    }
}
