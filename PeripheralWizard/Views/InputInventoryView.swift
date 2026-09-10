import SwiftUI

/// How the inventory is presented: card grid, Finder-style column list, or a physical-layout
/// canvas replica of the controller.
enum InventoryViewMode: String, CaseIterable {
    case grid, list, builder

    var symbol: String {
        switch self {
        case .grid:    return "square.grid.2x2"
        case .list:    return "list.bullet"
        case .builder: return "pencil"
        }
    }

    var label: String {
        switch self {
        case .grid:    return "Grid"
        case .list:    return "List"
        case .builder: return "Builder"
        }
    }
}

/// Column widths shared by the List view's header row and its content rows so the two line up.
private enum ListCol {
    static let icon: CGFloat = 20
    static let type: CGFloat = 108
    static let input: CGFloat = 82
    static let value: CGFloat = 104
    static let action: CGFloat = 52
    static let spacing: CGFloat = 10
}

/// Detail pane: the live inventory for the selected device. Controls appear here during the
/// discovery phase (actuate each one), each showing its inferred type, a live value bar, its
/// mapping in the active scene, and (in grid mode) a highlight flash on every actuation. A
/// scene switcher in the toolbar swaps which set of mappings the board fires.
struct InputInventoryView: View {
    let model: AppModel
    let deviceKey: String?

    @AppStorage("inventoryViewMode") private var viewMode: InventoryViewMode = .grid
    @State private var editingControl: Control?
    @State private var dropTarget: InputSignature?          // grid drag-reorder drop highlight
    @State private var pendingViewMode: InventoryViewMode?  // view-mode switch deferred by the save prompt
    @State private var showBuilderSavePrompt = false
    @State private var creatingScene = false
    @State private var renamingScene = false
    @State private var sceneNameField = ""
    @State private var showClearConfirm = false             // type-to-confirm gate for Clear
    @FocusState private var focusedLabel: InputSignature?    // list view: which control name is being edited

    private let columns = [GridItem(.adaptive(minimum: 240), spacing: 12)]

    var body: some View {
        Group {
            if let deviceKey {
                inventory(for: deviceKey)
            } else {
                ContentUnavailableView(
                    "No device selected",
                    systemImage: "pianokeys",
                    description: Text("Pick a device on the left."))
            }
        }
    }

    @ViewBuilder
    private func inventory(for key: String) -> some View {
        // Read scene state up front so the whole pane re-renders on scene add/switch/edit.
        let scenes = model.scenes(for: key)
        let activeID = model.activeSceneID(for: key)
        let discovering = model.discoveringDeviceKey == key
        let controls = model.controls(for: key)

        VStack(spacing: 0) {
            if discovering {
                discoveryBanner(count: controls.count)
            }

            if viewMode == .builder {
                // The Builder is a physical replica of the board — you can place widgets before any
                // control is discovered, so it shows even when the inventory is empty.
                BuilderView(model: model, deviceKey: key)
            } else if controls.isEmpty {
                ContentUnavailableView(
                    "Touch a control to discover it",
                    systemImage: "hand.point.up.left",
                    description: Text("Press buttons, move sliders and pads on your controller — they'll appear here as you use them."))
            } else {
                switch viewMode {
                case .grid:    gridView(controls, key: key)
                case .list:    listView(controls, key: key)
                case .builder: EmptyView()   // handled above
                }
            }
        }
        .navigationTitle(model.displayName(for: key))
        .navigationSubtitle(activeSceneName(scenes, activeID).map { "Scene: \($0)" } ?? "")
        .toolbar { toolbar(key: key, scenes: scenes, activeID: activeID, discovering: discovering) }
        .onChange(of: deviceKey, initial: true) { _, newKey in
            // First time we open a device with no controls, drop into the discovery phase.
            if let k = newKey, (model.controlsByDevice[k]?.isEmpty ?? true) {
                model.startDiscovery(device: k)
            }
        }
        .sheet(item: $editingControl) { control in
            MappingEditorView(
                control: control,
                existing: model.mapping(for: control.signature),
                onSave: { model.setMapping($0) },
                onRemove: { model.removeMapping(for: control.signature) })
        }
        .sheet(isPresented: $showClearConfirm) {
            ClearConfirmationView(
                deviceName: model.displayName(for: key),
                onConfirm: { model.clearInventory(device: key) })
        }
        .alert("New Scene", isPresented: $creatingScene) {
            TextField("Name", text: $sceneNameField)
            Button("Create") {
                let name = sceneNameField.trimmingCharacters(in: .whitespaces)
                model.addScene(device: key, name: name.isEmpty ? nil : name)
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Scene", isPresented: $renamingScene) {
            TextField("Name", text: $sceneNameField)
            Button("Rename") {
                if let id = activeID { model.renameScene(id, to: sceneNameField, device: key) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Save changes to the controller builder?",
                            isPresented: $showBuilderSavePrompt, titleVisibility: .visible) {
            Button("Save") { model.requestBuilderCommit() }
            Button("Discard Changes", role: .destructive) { model.requestBuilderDiscard() }
            Button("Cancel", role: .cancel) { pendingViewMode = nil }
        } message: {
            Text("The Builder layout has unsaved changes.")
        }
        // The Builder finished (saved or discarded) — apply the switch we deferred.
        .onChange(of: model.isBuilderEditing) { _, editing in
            if !editing, let target = pendingViewMode {
                viewMode = target
                pendingViewMode = nil
            }
        }
    }

    // MARK: - Grid

    @ViewBuilder
    private func gridView(_ controls: [Control], key: String) -> some View {
        ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(controls) { control in
                    ControlCell(
                        control: control,
                        mapping: model.mapping(for: control.signature),
                        onLabelChange: { model.setLabel($0, for: control.signature, device: key) },
                        onTypeChange: { model.setType($0, for: control.signature, device: key) },
                        onEdit: { editingControl = control })
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                                .opacity(dropTarget == control.signature ? 1 : 0))
                        .draggable(reorderToken(control.signature))
                        .dropDestination(for: String.self) { items, _ in
                            dropTarget = nil
                            guard let token = items.first,
                                  let dragged = signature(fromToken: token, device: key)
                            else { return false }
                            moveControl(dragged, onto: control.signature, in: controls, key: key)
                            return true
                        } isTargeted: { hovering in
                            if hovering { dropTarget = control.signature }
                            else if dropTarget == control.signature { dropTarget = nil }
                        }
                }
            }
            .padding()
        }
    }

    // MARK: - List (reorderable)

    @ViewBuilder
    private func listView(_ controls: [Control], key: String) -> some View {
        List {
            Section {
                ForEach(controls) { control in
                    listRow(control, controls: controls, key: key)
                }
                .onMove { indices, newOffset in
                    var sigs = controls.map(\.signature)
                    sigs.move(fromOffsets: indices, toOffset: newOffset)
                    model.reorderControls(sigs, device: key)
                }
            } header: {
                listHeaderRow
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }

    private var listHeaderRow: some View {
        HStack(spacing: ListCol.spacing) {
            Color.clear.frame(width: ListCol.icon, height: 1)
            Text("Control").frame(maxWidth: .infinity, alignment: .leading)
            Text("Type").frame(width: ListCol.type, alignment: .leading)
            Text("Input").frame(width: ListCol.input, alignment: .leading)
            Text("Value").frame(width: ListCol.value, alignment: .leading)
            Text("Mapping").frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: ListCol.action, height: 1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .textCase(nil)
    }

    @ViewBuilder
    private func listRow(_ control: Control, controls: [Control], key: String) -> some View {
        HStack(spacing: ListCol.spacing) {
            Image(systemName: control.type.symbol)
                .foregroundStyle(.tint)
                .frame(width: ListCol.icon)

            TextField("Label", text: Binding(
                get: { control.label },
                set: { model.setLabel($0, for: control.signature, device: key) }))
                .textFieldStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focused($focusedLabel, equals: control.signature)
                // Tab (Shift+Tab) hops straight to the next/previous control's name field instead of
                // the row's Type picker, so you can rename the whole board without reaching for the mouse.
                .onKeyPress(keys: [.tab], phases: .down) { press in
                    moveLabelFocus(from: control.signature, in: controls,
                                   backward: press.modifiers.contains(.shift))
                }

            Picker("", selection: Binding(
                get: { control.type },
                set: { model.setType($0, for: control.signature, device: key) })) {
                ForEach(ControlType.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .frame(width: ListCol.type)

            Text(control.signature.shortLabel)
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                .frame(width: ListCol.input, alignment: .leading)

            HStack(spacing: 6) {
                ControlValueBar(control: control)
                Text(control.valueReadout)
                    .monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 26, alignment: .trailing)
            }
            .frame(width: ListCol.value)

            Group {
                if let mapping = model.mapping(for: control.signature) {
                    Text(mapping.summary).lineLimit(1)
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(model.mapping(for: control.signature) == nil ? "Map" : "Edit") {
                editingControl = control
            }
            .buttonStyle(.borderless)
            .frame(width: ListCol.action, alignment: .trailing)
        }
        .actuationFlash(control.lastActuated)
    }

    /// Move keyboard focus to the next (or previous, for Shift+Tab) control's name field. Returns
    /// `.handled` so the field editor's default Tab (advance to the Type picker) is suppressed;
    /// `.ignored` at the ends lets Tab fall through to normal focus traversal.
    private func moveLabelFocus(from signature: InputSignature, in controls: [Control],
                                backward: Bool) -> KeyPress.Result {
        let sigs = controls.map(\.signature)
        guard let i = sigs.firstIndex(of: signature) else { return .ignored }
        let target = backward ? i - 1 : i + 1
        guard sigs.indices.contains(target) else { return .ignored }
        focusedLabel = sigs[target]
        return .handled
    }

    // MARK: - Reordering

    /// Drag payload identifying a control within the current device. `String` is natively
    /// `Transferable`, so drag-and-drop needs no `UTType`/Info.plist entry (stays dependency-free).
    private func reorderToken(_ s: InputSignature) -> String {
        "\(s.channel)|\(s.kind.rawValue)|\(s.number)"
    }

    private func signature(fromToken token: String, device key: String) -> InputSignature? {
        let parts = token.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              let channel = Int(parts[0]),
              let kind = MIDIKind(rawValue: String(parts[1])),
              let number = Int(parts[2]) else { return nil }
        return InputSignature(deviceKey: key, channel: channel, kind: kind, number: number)
    }

    /// Grid drop: move `dragged` onto `target`'s slot. Direction-aware so the end is reachable —
    /// dragging forward drops *after* the target, dragging back drops *before* it — then persist.
    private func moveControl(_ dragged: InputSignature, onto target: InputSignature,
                             in controls: [Control], key: String) {
        guard dragged != target else { return }
        var sigs = controls.map(\.signature)
        guard let from = sigs.firstIndex(of: dragged),
              let tgt = sigs.firstIndex(of: target) else { return }
        let forward = from < tgt
        sigs.remove(at: from)
        guard let base = sigs.firstIndex(of: target) else { return }
        sigs.insert(dragged, at: forward ? base + 1 : base)
        withAnimation(.snappy) { model.reorderControls(sigs, device: key) }
    }

    // MARK: - Discovery banner

    @ViewBuilder
    private func discoveryBanner(count: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "dot.viewfinder")
                .foregroundStyle(.tint)
                .symbolEffect(.pulse)
            VStack(alignment: .leading, spacing: 1) {
                Text("Discovery on — actuate each control")
                    .font(.callout).fontWeight(.medium)
                Text("\(count) discovered so far")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Finish") { model.finishDiscovery() }
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.tint.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private func toolbar(key: String, scenes: [MappingScene], activeID: UUID?, discovering: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("View", selection: guardedViewMode) {
                ForEach(InventoryViewMode.allCases, id: \.self) { mode in
                    Image(systemName: mode.symbol).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .help("Switch between grid and list views")
        }

        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("Scene", selection: sceneBinding(key: key, scenes: scenes, activeID: activeID)) {
                    ForEach(scenes) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.inline)

                Divider()
                Button("New Scene…") {
                    sceneNameField = "Scene \(scenes.count + 1)"; creatingScene = true
                }
                Button("Rename…") {
                    sceneNameField = activeSceneName(scenes, activeID) ?? ""; renamingScene = true
                }
                .disabled(activeID == nil)
                Button("Duplicate") {
                    if let id = activeID { model.duplicateScene(id, device: key) }
                }
                .disabled(activeID == nil)
                Button("Delete Scene", role: .destructive) {
                    if let id = activeID { model.deleteScene(id, device: key) }
                }
                .disabled(scenes.count <= 1)
            } label: {
                Label(activeSceneName(scenes, activeID) ?? "No Scene", systemImage: "rectangle.stack")
            }
        }

        ToolbarItem(placement: .primaryAction) {
            Button {
                if discovering { model.finishDiscovery() } else { model.startDiscovery(device: key) }
            } label: {
                Label(discovering ? "Finish Discovery" : "Discover Controls",
                      systemImage: discovering ? "checkmark.circle.fill" : "dot.viewfinder")
            }
        }

        ToolbarItem(placement: .primaryAction) {
            let on = model.ledEnabled(key)
            Button {
                model.setLEDFeedback(!on, device: key)
            } label: {
                Label(on ? "LEDs On" : "LEDs Off",
                      systemImage: on ? "lightbulb.fill" : "lightbulb.slash")
            }
            .help("Light the controls mapped in the active scene, back on the board.")
        }

        ToolbarItem(placement: .primaryAction) {
            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .disabled(model.controls(for: key).isEmpty)
            .help("Wipe this device's controls, scenes, mappings, and Builder layout, and start discovery over.")
        }
    }

    /// The view-mode picker binding, guarded so switching away from an unsaved Builder edit prompts
    /// first (see the confirmation dialog). A clean or non-Builder switch applies immediately.
    private var guardedViewMode: Binding<InventoryViewMode> {
        Binding(
            get: { viewMode },
            set: { newValue in
                if newValue != viewMode, model.isBuilderEditing, model.builderHasUnsavedChanges {
                    pendingViewMode = newValue
                    showBuilderSavePrompt = true
                } else {
                    viewMode = newValue
                }
            })
    }

    private func sceneBinding(key: String, scenes: [MappingScene], activeID: UUID?) -> Binding<UUID> {
        Binding(
            get: { activeID ?? scenes.first?.id ?? UUID() },
            set: { model.setActiveScene($0, device: key) })
    }

    private func activeSceneName(_ scenes: [MappingScene], _ activeID: UUID?) -> String? {
        guard let activeID else { return scenes.first?.name }
        return scenes.first(where: { $0.id == activeID })?.name
    }
}

/// A brief accent-colored highlight behind a view whenever the control is actuated. Used to
/// carry the grid's flash feel into the list rows. The fade is derived purely from elapsed
/// time via `TimelineView` (not `@State` + `onChange`), so it stays reliable even when SwiftUI
/// reconstructs `Table` cells on live-value updates. A bounded schedule emits frames only for
/// the ~0.6s window after an actuation and then stops, so idle rows don't keep redrawing.
private struct ActuationFlash: ViewModifier {
    let actuatedAt: Date
    private static let duration = 0.6

    func body(content: Content) -> some View {
        TimelineView(FlashSchedule(start: actuatedAt, duration: Self.duration)) { timeline in
            let t = timeline.date.timeIntervalSince(actuatedAt)
            let opacity = (t >= 0 && t < Self.duration) ? (1 - t / Self.duration) : 0
            content.background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.accentColor.opacity(opacity * 0.30))
                    .padding(-3))
        }
    }
}

/// Emits ~60 fps frames from `start` until `start + duration`, then nothing — so the flash
/// animates once and the `TimelineView` goes idle (no perpetual redraw for touched rows).
private struct FlashSchedule: TimelineSchedule {
    let start: Date
    let duration: TimeInterval

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> [Date] {
        let end = start.addingTimeInterval(duration)
        guard end > startDate else { return [startDate] }   // window already elapsed → one static frame
        var dates: [Date] = []
        var t = max(start, startDate)
        let step = 1.0 / 60.0
        while t < end {
            dates.append(t)
            t = t.addingTimeInterval(step)
        }
        dates.append(end)
        return dates
    }
}

private extension View {
    func actuationFlash(_ actuatedAt: Date) -> some View {
        modifier(ActuationFlash(actuatedAt: actuatedAt))
    }
}

/// One control tile (grid mode) — live value bar, type picker, editable label, mapping,
/// highlight flash on actuation.
private struct ControlCell: View {
    let control: Control
    let mapping: Mapping?
    let onLabelChange: (String) -> Void
    let onTypeChange: (ControlType) -> Void
    let onEdit: () -> Void

    @State private var flash = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: control.type.symbol)
                    .foregroundStyle(.tint)
                TextField("Label", text: Binding(
                    get: { control.label },
                    set: { onLabelChange($0) }))
                    .textFieldStyle(.plain)
                    .font(.headline)
            }

            Text(control.signature.shortLabel)
                .font(.caption)
                .foregroundStyle(.secondary)

            ControlValueBar(control: control)
                .frame(height: 16)

            HStack {
                Picker("", selection: Binding(
                    get: { control.type },
                    set: { onTypeChange($0) })) {
                    ForEach(ControlType.allCases) { type in
                        Text(type.label).tag(type)
                    }
                }
                .labelsHidden()
                .fixedSize()

                Spacer()

                Text(control.valueReadout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Divider()

            mappingRow
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.accentColor.opacity(flash), lineWidth: 2)
        )
        .onChange(of: control.lastActuated) {
            flash = 1.0
            withAnimation(.easeOut(duration: 0.6)) { flash = 0.0 }
        }
    }

    @ViewBuilder
    private var mappingRow: some View {
        if let mapping {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.down.right")
                    .foregroundStyle(.secondary)
                Text(mapping.summary)
                    .font(.callout)
                    .lineLimit(1)
                Spacer()
                Button("Edit") { onEdit() }
                    .buttonStyle(.borderless)
            }
        } else {
            Button {
                onEdit()
            } label: {
                Label("Map", systemImage: "plus.circle")
            }
            .buttonStyle(.borderless)
        }
    }
}

/// A GitHub-style "type the phrase to confirm" gate for the destructive Clear action. The Delete
/// button stays disabled until the field matches `phrase` exactly, so wiping a device's controls,
/// scenes, mappings, and Builder layout can't happen on a stray click. Quotes are normalized before
/// comparison so macOS smart-quote substitution (which turns the apostrophe in "I'm" curly) doesn't
/// make the phrase impossible to match.
private struct ClearConfirmationView: View {
    let deviceName: String
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""

    static let phrase = "I'm sure I want to delete all controller bindings and mappings!"

    private func normalized(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2019}", with: "'")   // ’ → '
            .replacingOccurrences(of: "\u{2018}", with: "'")   // ‘ → '
    }
    private var matches: Bool { normalized(typed) == Self.phrase }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
                Text("Delete all data for “\(deviceName)”?")
                    .font(.headline)
            }

            Text("This permanently removes every discovered control, all scenes and their mappings, and the Builder layout for this device, then restarts discovery. This can't be undone.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("To confirm, type this exactly:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(Self.phrase)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                TextField("Type the phrase above", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if matches { confirm() } }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Delete Everything", role: .destructive) { confirm() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!matches)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func confirm() {
        onConfirm()
        dismiss()
    }
}

/// Live-value graphic for one control. Absolute controls fill a 0–127 bar; a jog has no position
/// to show — every message is a ±1 tick — so it mirrors the Builder's platter instead, spinning by
/// the rotation accumulated since launch.
struct ControlValueBar: View {
    let control: Control

    var body: some View {
        if control.type == .jog {
            HStack(spacing: 6) {
                JogPlatterMark(ticks: control.jogTicks)
                    .frame(width: 16, height: 16)
                Text(turnsLabel)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        } else {
            ProgressView(value: Double(control.lastValue), total: 127)
                .tint(control.lastValue > 0 ? .accentColor : .secondary)
        }
    }

    /// Accumulated rotation in turns — more legible than a raw tick count at 720 per revolution.
    private var turnsLabel: String {
        String(format: "%.2f turns", Double(control.jogTicks) / Control.jogTicksPerRevolution)
    }
}

/// A miniature platter whose mark angle is the accumulated tick count — the same visual language
/// as the Builder's jog widget, so a jog reads the same in the inventory as on the board replica.
struct JogPlatterMark: View {
    let ticks: Int

    var body: some View {
        GeometryReader { geo in
            let r = min(geo.size.width, geo.size.height) / 2
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.5), lineWidth: 1)
                Capsule().fill(Color.accentColor)
                    .frame(width: max(1.5, r * 0.22), height: r * 0.7)
                    .offset(y: -r * 0.5)
                    .rotationEffect(.degrees(Double(ticks) / Control.jogTicksPerRevolution * 360))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

extension Control {
    /// The number shown beside the live-value bar. For an absolute control that's its 0–127
    /// position; for a jog it's the last tick's direction, since position is carried by the platter.
    var valueReadout: String {
        guard type == .jog else { return "\(lastValue)" }
        if lastJogDelta > 0 { return "+\(lastJogDelta)" }
        if lastJogDelta < 0 { return "\(lastJogDelta)" }
        return "0"
    }
}
