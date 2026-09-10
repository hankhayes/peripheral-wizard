import SwiftUI

/// Workshop surface for the next-generation controller UI builder, built up step by step.
/// Two sub-modes live here: **view** (use the board — inspect and remap controls) and **edit**
/// (drag widgets onto the grid, then Save). You leave edit only via Save or Cancel.
///
/// So far: the grid, the view/edit mode shell, read-only rendering of the device's placed
/// widgets, view-mode click-to-select with a floating inspector (plus a hover popup naming the
/// action each control is mapped to), and an Edit mode with a palette + a **draft buffer** — you
/// drag a shape onto the grid (live cell highlight) or click to add, and it stages in the draft,
/// committing only on Save. Moving/resizing placed widgets is next.
struct BuilderView: View {
    let model: AppModel
    let deviceKey: String

    private enum Mode { case view, edit }

    @State private var mode: Mode = .view
    /// Selected widget ids. A tap/click selects just one; the Edit-mode marquee selects many at
    /// once, and dragging any already-selected widget moves the whole set together.
    @State private var selectedIDs: Set<UUID> = []
    /// The control whose mapping sheet is open, if any.
    @State private var editingControl: Control?
    /// Working copy of the device's widgets while editing. Committed on Save, dropped on Cancel;
    /// view mode reads the model directly.
    @State private var draft: [LayoutWidget] = []

    // Palette-drag state (edit mode). The cursor is tracked in `.global`, which — unlike a named
    // space — resolves reliably across the grid's ScrollView; subtracting the grid's global origin
    // (also captured in `.global`) maps the cursor to a cell.
    /// The grid content's rect in `.global`, captured live so it reflects the scroll offset.
    @State private var gridFrame: CGRect = .zero
    /// The template being dragged out of the palette (drives the snapped preview); nil when idle.
    @State private var draggingTemplate: Template?
    /// The cell(s) a drag is hovering (drives the highlight + preview); nil when idle.
    @State private var dropHighlight: DropTarget?
    /// While widgets are dragged, the set that moves together (the selection when the grabbed widget
    /// is part of it, else just the grabbed one) — they dim in place; the ghost shows where they land.
    /// Empty when idle or creating from the palette.
    @State private var movingIDs: Set<UUID> = []
    /// The snapped destination footprints of an in-progress group move + whether it's blocked
    /// (off-grid or overlapping a widget that isn't moving). Drawn by `moveGhostView`.
    @State private var moveGhost: MoveGhost?
    /// The marquee (rubber-band) rectangle in grid-local coords while dragging on the empty grid.
    @State private var marqueeRect: CGRect?
    /// The widget currently listening for a control to bind (touch-to-bind), if any. Local because
    /// the draft is view-owned; the model only signals *that* a capture happened.
    @State private var listeningWidgetID: UUID?
    /// Clipboard for widget copy/cut → paste (edit mode). In-process (no system pasteboard) to stay
    /// dependency-free; copied widgets keep their bindings so a cut-then-paste *moves* them intact.
    @State private var clipboard: [LayoutWidget] = []
    /// Widgets briefly ringed to confirm a copy/paste; cleared after a short delay.
    @State private var copyFlashIDs: Set<UUID> = []
    /// The widget the cursor is hovering in **View** mode, driving the "what's it mapped to?"
    /// popup. View-mode only — in Edit mode this stays nil so it never fights the drag gestures.
    @State private var hoveredWidgetID: UUID?
    /// Bumped when entering Edit mode to fire the one-shot CRT power-on flicker on the blueprint
    /// surface (see `blueprintSurface`). Skipped under Reduce Motion.
    @State private var crtTrigger = 0
    /// Drives the blueprint recolor of the **widgets** (accent ↔ white) and the **grid lines**
    /// (view gray ↔ edit white) separately from `mode`, so entering *and leaving* edit they *fade*
    /// (in step with the CRT power-on / the exit fade) instead of snapping. See `editSurfaceShown`
    /// for the blue field + palette, which fade alongside it on exit.
    @State private var blueprintOn = false
    /// Whether the blueprint edit surface (blue field + palette) is shown. Decoupled from `mode` so
    /// that on **exit** they can *fade* back to View colors: `mode` flips to `.view` immediately
    /// (header, gestures, widget source) while this stays true through the short exit fade, then
    /// clears. On enter it's set instantly, so the CRT power-on owns the fade-in and the entrance is
    /// unchanged.
    @State private var editSurfaceShown = false
    /// System "reduce motion" — when on, skip the flicker (the recolor still happens instantly).
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Grid-local content point (px) kept at the viewport center. On appear it's restored from the
    /// model (per device, session-scoped) or defaults to the grid center on first open; an invisible
    /// laid-out `scrollAnchor` sits here and is `scrollTo`'d to center. See `restoreScroll`.
    @State private var scrollCenter: CGPoint = .zero
    /// The ScrollView viewport rect in `.global`, used to derive which content point is centered.
    @State private var viewportFrame: CGRect = .zero
    /// False until the initial center/restore has been applied — gates position persistence (so we
    /// never save the pre-scroll top-left) and masks the grid so that first jump isn't visible.
    @State private var scrollReady = false

    private let cellSize: CGFloat = 44
    private let cols = 48
    private let rows = 36

    /// Blueprint edit-mode field color — a deep blue that fades up from the View-mode grid
    /// background as the CRT power-on plays (see `blueprintSurface`).
    private let blueprintBlue = Color(red: 0.06, green: 0.22, blue: 0.55)

    /// Logical grid size in points, and the grid's center content point (initial scroll focus).
    private var gridWidth: CGFloat { CGFloat(cols) * cellSize }
    private var gridHeight: CGFloat { CGFloat(rows) * cellSize }
    private var gridCenterPoint: CGPoint { CGPoint(x: gridWidth / 2, y: gridHeight / 2) }

    /// Stable id of the invisible scroll-centering anchor.
    private static let scrollCenterID = "builder.scroll.center"

    /// The single selected id, when exactly one is selected (drives the single-widget inspector).
    private var soleSelectedID: UUID? { selectedIDs.count == 1 ? selectedIDs.first : nil }

    private var selectedWidget: LayoutWidget? {
        model.layout(for: deviceKey).widgets.first { $0.id == soleSelectedID }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            canvas
        }
        .sheet(item: $editingControl) { control in
            MappingEditorView(
                control: control,
                existing: model.mapping(for: control.signature),
                onSave: { model.setMapping($0) },
                onRemove: { model.removeMapping(for: control.signature) })
        }
        // Touch-to-bind: when the model captures an actuated control, apply it to the widget that
        // asked to listen, then stop listening.
        .onChange(of: model.capturedBindSignature) { _, captured in
            guard mode == .edit, let captured, let id = listeningWidgetID else { return }
            bindDraftWidget(id, to: captured)
            listeningWidgetID = nil
            model.endBindListening()
        }
        // Selection housekeeping: stop a stale listen, and — for speed — auto-arm touch-to-bind
        // when an *unbound* widget is selected in Edit mode (click it, then actuate the control).
        .onChange(of: selectedIDs) { _, ids in
            if let listening = listeningWidgetID, !ids.contains(listening) { stopListening() }
            if mode == .edit, ids.count == 1, let id = ids.first,
               draft.first(where: { $0.id == id })?.signature == nil {
                listeningWidgetID = id
                model.beginBindListening(device: deviceKey)
            }
        }
        // Mirror unsaved-changes state so the inventory pane / sidebar can prompt before navigating.
        .onChange(of: draft) { _, _ in
            model.builderHasUnsavedChanges = mode == .edit && draft != model.layout(for: deviceKey).widgets
        }
        // A navigation guard asked us to Save or Discard the draft.
        .onChange(of: model.builderCommitRequest) { _, _ in if mode == .edit { saveEdits() } }
        .onChange(of: model.builderDiscardRequest) { _, _ in if mode == .edit { cancelEdits() } }
        // Switching devices reuses this same view (no unmount), so reset the edit session cleanly.
        .onChange(of: deviceKey) { _, _ in
            stopListening()
            draft = []
            selectedIDs = []
            movingIDs = []
            moveGhost = nil
            marqueeRect = nil
            hoveredWidgetID = nil
            if mode == .edit { leaveEdit() }
        }
        .onDisappear {
            stopListening()
            if model.isBuilderEditing {
                model.isBuilderEditing = false
                model.builderHasUnsavedChanges = false
            }
        }
    }

    // MARK: - Header bar (mode switch + save / cancel)

    private var header: some View {
        HStack(spacing: 10) {
            Label(mode == .view ? "View" : "Editing",
                  systemImage: mode == .view ? "eye" : "pencil")
                .font(.callout.weight(.medium))
                .foregroundStyle(mode == .view ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))

            Spacer()

            switch mode {
            case .view:
                Button { enterEdit() } label: {
                    Label("Edit", systemImage: "pencil")
                }
            case .edit:
                Button("Cancel", role: .cancel) { cancelEdits() }
                Button("Save") { saveEdits() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Canvas (grid + placed widgets)

    /// The palette is an **overlay** on the leading edge, not a layout sibling. That keeps the grid
    /// viewport (and its scroll offset) unchanged when entering edit, so the controller doesn't shift
    /// right when the menu opens and the widgets never blank — only the intended CRT flicker plays on
    /// the blueprint background beneath. The palette floats over the (normally empty, centered-away)
    /// left strip of the canvas.
    private var canvas: some View {
        gridScroll
            .overlay(alignment: .leading) {
                if editSurfaceShown {
                    HStack(spacing: 0) {
                        palette
                        Divider()
                    }
                    .shadow(color: .black.opacity(0.28), radius: 7, x: 3, y: 0)
                    .transition(.opacity)
                }
            }
    }

    /// Captures a view's global frame into `assign` by writing `@State` directly from a
    /// `GeometryReader` (via `onAppear`/`onChange`). We do NOT use `PreferenceKey` +
    /// `onPreferenceChange` here — that path silently never delivered a value in this view.
    private func frameReader(_ assign: @escaping (CGRect) -> Void) -> some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { assign(geo.frame(in: .global)) }
                .onChange(of: geo.frame(in: .global)) { _, newValue in assign(newValue) }
        }
    }

    /// Widgets to render: the live draft while editing, the model's committed layout otherwise.
    private var widgets: [LayoutWidget] {
        mode == .edit ? draft : model.layout(for: deviceKey).widgets
    }

    private var gridScroll: some View {
        ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    blueprintSurface
                    dropHighlightView
                    ForEach(widgets) { widget in
                        widgetView(widget)
                    }
                    moveGhostView
                    copyFlashRing
                    marqueeView
                    scrollAnchor
                }
                .frame(width: gridWidth, height: gridHeight, alignment: .topLeading)
                .background(frameReader { gridFrame = $0 })
            }
            .background(Color(nsColor: .underPageBackgroundColor))
            .background(frameReader { viewportFrame = $0 })
            .opacity(scrollReady ? 1 : 0)
            .overlay(alignment: .bottomTrailing) { floatingPanel }
            .focusable(mode == .edit)
            .onDeleteCommand { removeSelected() }
            .onMoveCommand { direction in nudgeSelected(direction) }
            .background(editCommandShortcuts)
            .onAppear { restoreScroll(proxy) }
            .onChange(of: deviceKey) { _, _ in restoreScroll(proxy) }
            .onChange(of: gridFrame) { _, _ in recordScrollCenter() }
        }
    }

    /// Invisible, genuinely laid-out marker at `scrollCenter` (grid-local px). `ScrollViewProxy`
    /// centers on it to place that content point at the viewport center. Positioned with fixed-size
    /// spacers — not `.offset`, which wouldn't move the layout frame `scrollTo` actually reads.
    private var scrollAnchor: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: max(0, scrollCenter.y))
            HStack(spacing: 0) {
                Color.clear.frame(width: max(0, scrollCenter.x))
                Color.clear.frame(width: 1, height: 1).id(Self.scrollCenterID)
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
        .frame(width: gridWidth, height: gridHeight, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    /// Center the grid for the current device: restore the session's saved center, or the grid center
    /// on first open (per device, session-scoped — so it re-centers only at the next app launch).
    /// Masked (`scrollReady`) until applied so the jump from top-left isn't visible.
    private func restoreScroll(_ proxy: ScrollViewProxy) {
        scrollReady = false
        scrollCenter = model.builderScrollCenter(for: deviceKey) ?? gridCenterPoint
        Task { @MainActor in
            // Let the anchor lay out at `scrollCenter` before we center the viewport on it.
            try? await Task.sleep(for: .milliseconds(20))
            proxy.scrollTo(Self.scrollCenterID, anchor: .center)
            scrollReady = true
        }
    }

    /// Remember which content point sits at the viewport center as the user scrolls, so returning to
    /// this device (or re-opening the Builder) restores that spot instead of re-centering.
    private func recordScrollCenter() {
        guard scrollReady, gridFrame.width > 0, viewportFrame.width > 0 else { return }
        model.setBuilderScrollCenter(
            CGPoint(x: viewportFrame.midX - gridFrame.minX,
                    y: viewportFrame.midY - gridFrame.minY),
            for: deviceKey)
    }

    /// One placed widget, wired up with its hover state. In View mode, hovering shows a small popup
    /// above the widget with the action it's mapped to; the hovered widget is lifted (`zIndex`) so
    /// that popup draws above any neighbor.
    @ViewBuilder
    private func widgetView(_ widget: LayoutWidget) -> some View {
        let hovered = mode == .view && hoveredWidgetID == widget.id
        let popup = hovered ? hoverAction(for: widget) : nil
        BuilderWidgetView(
            model: model, deviceKey: deviceKey, widget: widget, cellSize: cellSize,
            isSelected: selectedIDs.contains(widget.id),
            editable: mode == .edit,
            blueprint: blueprintOn,
            isMoving: movingIDs.contains(widget.id),
            popupText: popup?.text,
            popupMapped: popup?.mapped ?? false,
            onSelect: { selectOnly(widget.id) },
            onHover: { updateHover(widget.id, $0) },
            onMoveChanged: { point in widgetDragChanged(widget, to: point) },
            onMoveEnded: { point in widgetDragEnded(widget, to: point) },
            onResize: { size in
                // A jogwheel resizes as a square; everything else stretches along one axis.
                if widget.shape.squareSideRange != nil {
                    commitSquareResize(widget, side: size)
                } else {
                    commitResize(widget, length: size)
                }
            })
            .zIndex(hovered ? 1 : 0)
    }

    /// The action-popup contents for a widget: the mapping summary when it's mapped, a muted
    /// "Not mapped" when it's bound to a control without an action, or a muted "No control bound"
    /// when the widget isn't bound to a control at all.
    private func hoverAction(for widget: LayoutWidget) -> (text: String, mapped: Bool) {
        guard let sig = widget.signature else { return ("No control bound", false) }
        if let mapping = model.mapping(for: sig) { return (mapping.summary, true) }
        return ("Not mapped", false)
    }

    /// Track the hovered widget (View mode only, so it never interferes with edit-mode dragging).
    private func updateHover(_ id: UUID, _ hovering: Bool) {
        guard mode == .view else { return }
        withAnimation(.easeOut(duration: 0.12)) {
            if hovering { hoveredWidgetID = id }
            else if hoveredWidgetID == id { hoveredWidgetID = nil }
        }
    }

    /// Transient accent rings over just-copied / pasted widgets (edit-mode feedback).
    @ViewBuilder
    private var copyFlashRing: some View {
        ForEach(widgets.filter { copyFlashIDs.contains($0.id) }) { w in
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor, lineWidth: 3)
                .frame(width: CGFloat(w.width) * cellSize, height: CGFloat(w.height) * cellSize)
                .offset(x: CGFloat(w.col) * cellSize, y: CGFloat(w.row) * cellSize)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    /// The snapped destination footprints while a (possibly multi-widget) group is being dragged.
    @ViewBuilder
    private var moveGhostView: some View {
        if let ghost = moveGhost {
            let tint: Color = ghost.blocked ? .red : .accentColor
            ForEach(ghost.widgets) { w in
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(tint.opacity(0.18))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(tint, lineWidth: 1.5))
                    templateGlyph(Template(shape: w.shape, width: w.width, height: w.height, label: ""),
                                  tint: tint).padding(4)
                }
                .frame(width: CGFloat(w.width) * cellSize, height: CGFloat(w.height) * cellSize)
                .offset(x: CGFloat(w.col) * cellSize, y: CGFloat(w.row) * cellSize)
                .allowsHitTesting(false)
            }
        }
    }

    /// The rubber-band selection rectangle drawn while marquee-dragging on the empty grid.
    @ViewBuilder
    private var marqueeView: some View {
        if let m = marqueeRect {
            Rectangle()
                .fill(Color.accentColor.opacity(0.12))
                .overlay(Rectangle().stroke(Color.accentColor.opacity(0.8), lineWidth: 1))
                .frame(width: m.width, height: m.height)
                .offset(x: m.minX, y: m.minY)
                .allowsHitTesting(false)
        }
    }

    /// Invisible buttons that register ⌘C / ⌘X / ⌘V for the selected widget while editing. Buttons
    /// (rather than `onKeyPress`, which doesn't reliably see Command combos) so the shortcuts are
    /// claimed deterministically; disabled outside Edit mode, and the edit panel has no text field to
    /// steal ⌘C from.
    private var editCommandShortcuts: some View {
        ZStack {
            Button("Copy", action: copySelected).keyboardShortcut("c", modifiers: .command)
            Button("Cut", action: cutSelected).keyboardShortcut("x", modifiers: .command)
            Button("Paste", action: pasteClipboard).keyboardShortcut("v", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .disabled(mode != .edit)
    }

    /// Highlights the target cell(s) and previews the dragged shape, snapped to the grid — drawn in
    /// grid-local coordinates (same system as placed widgets), so it lines up exactly with the drop.
    /// Turns red over an occupied footprint, where the drop is refused.
    @ViewBuilder
    private var dropHighlightView: some View {
        if let d = dropHighlight, d.valid, let template = draggingTemplate {
            let tint: Color = d.blocked ? .red : .accentColor
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(tint.opacity(0.18))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(tint, lineWidth: 1.5))
                templateGlyph(template, tint: tint).padding(4)
            }
            .frame(width: CGFloat(d.width) * cellSize, height: CGFloat(d.height) * cellSize)
            .offset(x: CGFloat(d.col) * cellSize, y: CGFloat(d.row) * cellSize)
            .allowsHitTesting(false)
        }
    }

    /// The grid surface: a deep-blue blueprint field with white lines in Edit mode, transparent
    /// with faint gray lines in View mode. On entering Edit the **blue field** plays a one-shot
    /// **CRT power-on flicker** — its opacity keyframes through an erratic ramp to full over the
    /// unchanged View-mode background, so it fades up *from the normal grid color to blueprint blue*
    /// (and the flicker dips reveal that same background). The **grid lines** sit outside that
    /// flicker so they never blink out — they just cross-fade their color (view gray → edit white)
    /// with `blueprintOn`. The field's *presence* is gated by `editSurfaceShown` (not `mode`): true
    /// through Edit and held during the **exit fade**, so on leaving Edit it fades blue→transparent
    /// (opacity → 0) in step with the widgets/grid recoloring back, instead of snapping. View mode is
    /// unaffected and Reduce Motion just recolors instantly. The marquee gesture rides on this
    /// full-canvas layer.
    private var blueprintSurface: some View {
        ZStack(alignment: .topLeading) {
            // Blue field powers on with the CRT flicker; `editSurfaceShown` gates its presence.
            Rectangle()
                .fill(blueprintBlue)
                .keyframeAnimator(initialValue: 1.0, trigger: crtTrigger) { field, flicker in
                    field.opacity(flicker)
                } keyframes: { _ in
                    MoveKeyframe(0.0)                    // snap dark first (no 1→0 flash)
                    // Gradual ease-in lead-in: an accelerating ramp (increasing steps over equal
                    // time), so it builds slowly then speeds up — no ease-out — before the flicker.
                    LinearKeyframe(0.02, duration: 0.11)
                    LinearKeyframe(0.08, duration: 0.10)
                    LinearKeyframe(0.18, duration: 0.09)
                    LinearKeyframe(0.34, duration: 0.08)
                    // Erratic CRT flicker near the top, settling to full.
                    LinearKeyframe(0.72, duration: 0.05)
                    LinearKeyframe(0.30, duration: 0.04)
                    LinearKeyframe(0.88, duration: 0.05)
                    LinearKeyframe(0.52, duration: 0.04)
                    LinearKeyframe(1.0,  duration: 0.05)
                    LinearKeyframe(0.78, duration: 0.04)
                    LinearKeyframe(1.0,  duration: 0.10)
                }
                // Gate the field's presence off `editSurfaceShown` (not `mode`) so it can *fade* out
                // on exit; on enter it's set instantly, so the keyframe above owns the fade-in.
                .opacity(editSurfaceShown ? 1 : 0)
            // Grid lines stay steady (no flicker) and simply cross-fade view↔edit color, so they
            // never drop back to the background mid-animation.
            gridLines(color: viewGridColor, lineWidth: viewGridWidth)
                .opacity(blueprintOn ? 0 : 1)
            gridLines(color: editGridColor, lineWidth: editGridWidth)
                .opacity(blueprintOn ? 1 : 0)
        }
        .frame(width: gridWidth, height: gridHeight, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(marqueeGesture)
    }

    private var viewGridColor: Color { Color.secondary.opacity(0.18) }
    private var editGridColor: Color { Color.white.opacity(0.55) }
    private let viewGridWidth: CGFloat = 0.5
    private let editGridWidth: CGFloat = 0.75

    /// Grid lines drawn once, sized to the whole logical canvas, in the given color/width. Two of
    /// these (view + edit color) are cross-faded so the lines recolor without ever blinking out.
    private func gridLines(color: Color, lineWidth: CGFloat) -> some View {
        Canvas { context, size in
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width { path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height)); x += cellSize }
            var y: CGFloat = 0
            while y <= size.height { path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y)); y += cellSize }
            context.stroke(path, with: .color(color), lineWidth: lineWidth)
        }
        .frame(width: gridWidth, height: gridHeight)
    }

    // MARK: - Palette (edit mode)

    /// A shape you can add from the palette.
    private struct Template: Identifiable {
        let id = UUID()
        let shape: LayoutWidget.Shape
        let width: Int
        let height: Int
        let label: String
    }
    /// Where a palette drag would land: the (clamped) top-left cell and footprint, whether the
    /// cursor is over the grid (`valid` drives whether the highlight shows), and whether that
    /// footprint overlaps an existing widget (`blocked` refuses the drop and turns it red).
    private struct DropTarget {
        let col: Int
        let row: Int
        let width: Int
        let height: Int
        let valid: Bool
        let blocked: Bool
    }
    /// An in-progress group move: the moving widgets *at their destination* cells, plus whether the
    /// destination is blocked (off-grid or overlapping a non-moving widget).
    private struct MoveGhost {
        let widgets: [LayoutWidget]
        let blocked: Bool
    }
    private let templates: [Template] = [
        Template(shape: .pad, width: 1, height: 1, label: "Pad"),
        Template(shape: .knob, width: 1, height: 1, label: "Knob"),
        Template(shape: .knob, width: 2, height: 2, label: "Knob 2×2"),
        Template(shape: .slider, width: 3, height: 1, label: "Slider"),
        Template(shape: .jogwheel, width: 2, height: 2, label: "Jog Wheel"),
    ]

    private var palette: some View {
        VStack(spacing: 14) {
            Text("Drag onto\nthe grid")
                .font(.caption2).multilineTextAlignment(.center).foregroundStyle(.secondary)
            ForEach(templates) { template in
                paletteItem(template)
            }
            Spacer()
        }
        .padding(.vertical, 16).padding(.horizontal, 10)
        .frame(width: 92)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// A palette entry. One `DragGesture` handles both gestures: a click (no movement) adds at the
    /// next free cell; a drag shows a live cell highlight + snapped preview and drops where released.
    /// `minimumDistance: 0` so the preview appears as soon as you move — a separate `.onTapGesture`
    /// would fight the drag and break pickup.
    private func paletteItem(_ template: Template) -> some View {
        VStack(spacing: 4) {
            templateGlyph(template).frame(width: 44, height: 44)
            Text(template.label)
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .contentShape(Rectangle())
        .help("Click to add, or drag onto the grid")
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    guard dragMoved(value) else { return }
                    draggingTemplate = template
                    dropHighlight = dropTarget(for: template, at: value.location)
                }
                .onEnded { value in
                    draggingTemplate = nil
                    dropHighlight = nil
                    if !dragMoved(value) {
                        addTemplate(template, at: nextFreeCell(width: template.width, height: template.height))
                    } else if let target = dropTarget(for: template, at: value.location),
                              target.valid, !target.blocked {
                        addTemplate(template, at: (target.col, target.row))
                    }
                    // released off-grid or over an occupied cell → cancelled (no-op)
                })
    }

    /// True once a press has moved far enough to count as a drag (vs a click).
    private func dragMoved(_ value: DragGesture.Value) -> Bool {
        abs(value.translation.width) + abs(value.translation.height) > 5
    }

    /// Map a drag point (in `.global`) to the cell a `template` would drop onto — the cell directly
    /// under the cursor becomes the footprint's top-left, clamped so it stays on the grid. Returns
    /// nil only before the grid frame is captured; `valid` reports whether the cursor is over the grid.
    private func dropTarget(for template: Template, at point: CGPoint,
                           ignoring id: UUID? = nil) -> DropTarget? {
        guard gridFrame.width > 0 else { return nil }
        let cell = snapToCell(
            x: Double(point.x - gridFrame.minX),
            y: Double(point.y - gridFrame.minY),
            cellSize: Double(cellSize))
        let col = max(0, min(cell.col, cols - template.width))
        let row = max(0, min(cell.row, rows - template.height))
        return DropTarget(
            col: col, row: row, width: template.width, height: template.height,
            valid: gridFrame.contains(point),
            blocked: isOccupied(col: col, row: row, width: template.width, height: template.height,
                                ignoring: id))
    }

    /// True if the given footprint overlaps any widget already in the draft. `ignoring` skips a
    /// widget by id (so a future move gesture can ignore the one being dragged).
    private func isOccupied(col: Int, row: Int, width: Int, height: Int,
                            ignoring id: UUID? = nil) -> Bool {
        draft.contains { w in
            w.id != id &&
            col < w.col + w.width && w.col < col + width &&
            row < w.row + w.height && w.row < row + height
        }
    }

    @ViewBuilder
    private func templateGlyph(_ template: Template, tint: Color = .accentColor) -> some View {
        let fill = tint.opacity(0.25)
        let stroke = tint.opacity(0.7)
        switch template.shape {
        case .pad:
            RoundedRectangle(cornerRadius: 8).fill(fill)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(stroke, lineWidth: 1.5))
        case .knob:
            Circle().fill(fill).overlay(Circle().stroke(stroke, lineWidth: 1.5))
                .overlay(Capsule().fill(stroke).frame(width: 3, height: 12).offset(y: -8))
        case .slider:
            RoundedRectangle(cornerRadius: 6).fill(fill)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(stroke, lineWidth: 1.5))
                .frame(height: 18)
        case .jogwheel:
            // A platter: rim, spindle, and one radial mark so the drop preview reads as a wheel.
            Circle().fill(fill)
                .overlay(Circle().stroke(stroke, lineWidth: 1.5))
                .overlay(GeometryReader { geo in
                    let r = min(geo.size.width, geo.size.height) / 2
                    ZStack {
                        Circle().stroke(stroke, lineWidth: 1).frame(width: r * 0.5, height: r * 0.5)
                        Capsule().fill(stroke)
                            .frame(width: max(2, r * 0.11), height: r * 0.5)
                            .offset(y: -r * 0.5)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                })
        }
    }

    // MARK: - Selection & marquee (edit mode)

    private func selectOnly(_ id: UUID) { selectedIDs = [id] }

    /// Drag on the empty grid to rubber-band select (Edit mode); a click with no drag deselects.
    private var marqueeGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                guard mode == .edit, gridFrame.width > 0, dragMoved(value) else { return }
                let a = CGPoint(x: value.startLocation.x - gridFrame.minX,
                                y: value.startLocation.y - gridFrame.minY)
                let b = CGPoint(x: value.location.x - gridFrame.minX,
                                y: value.location.y - gridFrame.minY)
                let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                  width: abs(b.x - a.x), height: abs(b.y - a.y))
                marqueeRect = rect
                selectedIDs = widgetIDs(intersecting: rect)
            }
            .onEnded { value in
                if !dragMoved(value) { selectedIDs = [] }   // a plain click on empty grid deselects
                marqueeRect = nil
            }
    }

    /// Ids of draft widgets whose footprint intersects a grid-local rect.
    private func widgetIDs(intersecting rect: CGRect) -> Set<UUID> {
        var ids: Set<UUID> = []
        for w in draft {
            let wr = CGRect(x: CGFloat(w.col) * cellSize, y: CGFloat(w.row) * cellSize,
                            width: CGFloat(w.width) * cellSize, height: CGFloat(w.height) * cellSize)
            if wr.intersects(rect) { ids.insert(w.id) }
        }
        return ids
    }

    // MARK: - Edit-mode actions

    private func enterEdit() {
        draft = model.layout(for: deviceKey).widgets
        // Carry a View-mode selection into edit so a control you had selected stays selected
        // (the draft copies the same widget ids); drop any that no longer exist.
        selectedIDs = selectedIDs.intersection(draft.map(\.id))
        hoveredWidgetID = nil
        mode = .edit
        editSurfaceShown = true                  // show field + palette instantly; CRT owns the fade-in
        if reduceMotion {
            blueprintOn = true                   // no flicker; recolor instantly
        } else {
            crtTrigger += 1                      // fire the CRT power-on flicker
            // Fade the controls + grid lines to blueprint in step with the power-on, not ahead of it.
            withAnimation(.easeIn(duration: 0.6)) { blueprintOn = true }
        }
        model.isBuilderEditing = true
        model.builderHasUnsavedChanges = false
    }

    private func saveEdits() {
        stopListening()
        model.setLayout(widgets: draft, device: deviceKey)
        leaveEdit()
    }

    /// Discard the draft and leave edit mode.
    private func cancelEdits() {
        stopListening()
        leaveEdit()
    }

    /// Return to view mode and clear the navigation-guard mirror. `mode` flips immediately (header,
    /// gestures, widget source), while the blueprint visuals **fade** back to View colors: the blue
    /// field + palette fade out (`editSurfaceShown`) as the widgets/grid lines recolor (`blueprintOn`),
    /// mirroring the enter animation in reverse. Reduce Motion snaps instead.
    private func leaveEdit() {
        mode = .view
        // View mode can't hold a multi-selection, so drop any edit-mode selection on the way out.
        selectedIDs = []
        if reduceMotion {
            editSurfaceShown = false
            blueprintOn = false    // instant recolor, no fade
        } else {
            // Quick fade from Edit (blueprint) colors → View colors: field + palette fade out and the
            // widgets/grid lines recolor together over one short easeIn.
            withAnimation(.easeIn(duration: 0.2)) {
                editSurfaceShown = false
                blueprintOn = false
            }
        }
        model.isBuilderEditing = false
        model.builderHasUnsavedChanges = false
    }

    private func addTemplate(_ template: Template, at cell: (col: Int, row: Int)) {
        draft.append(LayoutWidget(
            shape: template.shape, col: cell.col, row: cell.row,
            width: template.width, height: template.height))
    }

    /// First cell (row-major) where the whole `width`×`height` footprint is unoccupied.
    private func nextFreeCell(width: Int, height: Int) -> (col: Int, row: Int) {
        for r in 0...(rows - height) {
            for c in 0...(cols - width) where !isOccupied(col: c, row: r, width: width, height: height) {
                return (c, r)
            }
        }
        return (0, 0)
    }

    // MARK: - Move / copy / paste (keyboard, edit mode) — operate on the whole selection

    /// Nudge the whole selection one cell with the arrow keys; a no-op if it would leave the grid or
    /// collide with a non-selected widget (so relative positions are always preserved).
    private func nudgeSelected(_ direction: MoveCommandDirection) {
        guard mode == .edit, !selectedIDs.isEmpty else { return }
        switch direction {
        case .up:    moveSelected(byCol: 0, row: -1)
        case .down:  moveSelected(byCol: 0, row: 1)
        case .left:  moveSelected(byCol: -1, row: 0)
        case .right: moveSelected(byCol: 1, row: 0)
        @unknown default: break
        }
    }

    /// Translate every selected widget by (dCol, dRow) if the whole group stays on-grid and clear of
    /// non-selected widgets; otherwise do nothing.
    private func moveSelected(byCol dCol: Int, row dRow: Int) {
        let movers = draft.filter { selectedIDs.contains($0.id) }
        guard !movers.isEmpty, groupFits(movers, dCol: dCol, dRow: dRow, ignoring: selectedIDs) else { return }
        for i in draft.indices where selectedIDs.contains(draft[i].id) {
            draft[i].col += dCol
            draft[i].row += dRow
        }
    }

    private func copySelected() {
        let sel = draft.filter { selectedIDs.contains($0.id) }
        guard mode == .edit, !sel.isEmpty else { return }
        clipboard = sel
        flashWidgets(selectedIDs)
    }

    private func cutSelected() {
        let sel = draft.filter { selectedIDs.contains($0.id) }
        guard mode == .edit, !sel.isEmpty else { return }
        clipboard = sel
        removeSelected()
    }

    /// Paste the clipboard as a new, selected (highlighted) group, keeping the widgets' relative
    /// layout and offsetting to free space. Each binding is kept only when it's currently free — true
    /// after a **cut** (a move), false after a **copy** (originals still hold them).
    private func pasteClipboard() {
        guard mode == .edit, !clipboard.isEmpty else { return }
        let (dCol, dRow) = pasteOffset(for: clipboard)
        var pasted: [LayoutWidget] = []
        for src in clipboard {
            var copy = src
            copy.id = UUID()
            copy.col = src.col + dCol
            copy.row = src.row + dRow
            if let sig = src.signature, draft.contains(where: { $0.signature == sig }) {
                copy.signature = nil
            }
            pasted.append(copy)
        }
        draft.append(contentsOf: pasted)
        let ids = Set(pasted.map(\.id))
        selectedIDs = ids
        flashWidgets(ids)
    }

    /// A translation for a pasted group: nudge down-right by one if that fits, else scan for the first
    /// placement of the group's bounding box that's fully on-grid and clear.
    private func pasteOffset(for group: [LayoutWidget]) -> (col: Int, row: Int) {
        if groupFits(group, dCol: 1, dRow: 1, ignoring: []) { return (1, 1) }
        let baseCol = group.map(\.col).min() ?? 0
        let baseRow = group.map(\.row).min() ?? 0
        let w = (group.map { $0.col + $0.width }.max() ?? baseCol) - baseCol
        let h = (group.map { $0.row + $0.height }.max() ?? baseRow) - baseRow
        for r in 0...max(0, rows - h) {
            for c in 0...max(0, cols - w) {
                let d = (col: c - baseCol, row: r - baseRow)
                if groupFits(group, dCol: d.col, dRow: d.row, ignoring: []) { return d }
            }
        }
        return (1, 1)
    }

    /// True if translating `group` by (dCol, dRow) keeps every widget on-grid and clear of any draft
    /// widget not in `ignoring` (a move ignores the movers themselves; a paste ignores nothing).
    private func groupFits(_ group: [LayoutWidget], dCol: Int, dRow: Int, ignoring: Set<UUID>) -> Bool {
        for g in group {
            let nc = g.col + dCol, nr = g.row + dRow
            if nc < 0 || nr < 0 || nc + g.width > cols || nr + g.height > rows { return false }
            let hit = draft.contains { o in
                !ignoring.contains(o.id) &&
                nc < o.col + o.width && o.col < nc + g.width &&
                nr < o.row + o.height && o.row < nr + g.height
            }
            if hit { return false }
        }
        return true
    }

    /// Briefly ring widgets to confirm a copy/paste, then fade them out.
    private func flashWidgets(_ ids: Set<UUID>) {
        withAnimation(.easeIn(duration: 0.08)) { copyFlashIDs = ids }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(480))
            withAnimation(.easeOut(duration: 0.35)) { copyFlashIDs = [] }
        }
    }

    // MARK: - Floating panel (bottom-right)

    private var selectedDraftWidget: LayoutWidget? {
        draft.first { $0.id == soleSelectedID }
    }

    /// The bottom-right panel for the selected widget: in View mode it inspects the bound control
    /// and its mapping; in Edit mode it edits the widget itself (orientation, length, remove).
    @ViewBuilder
    private var floatingPanel: some View {
        switch mode {
        case .view:
            if let widget = selectedWidget {
                BuilderInspectorView(
                    model: model, deviceKey: deviceKey, widget: widget,
                    onEditMapping: { editingControl = $0 },
                    onClose: { selectedIDs = [] })
                    .frame(width: 300, height: 360)
                    .modifier(FloatingPanelChrome())
            }
        case .edit:
            if let widget = selectedDraftWidget {
                editPanel(widget)
                    .frame(width: 260)
                    .modifier(FloatingPanelChrome())
            } else if selectedIDs.count > 1 {
                multiSelectPanel
                    .frame(width: 260)
                    .modifier(FloatingPanelChrome())
            }
        }
    }

    /// Edit-mode controls for the selected widget: its control binding, slider orientation + length,
    /// and remove.
    private func editPanel(_ widget: LayoutWidget) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: widget.shape.controlType.symbol).foregroundStyle(.tint)
                Text(widget.shape.controlType.label).font(.headline)
                Spacer()
                Button { selectedIDs = [] } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Close")
            }

            bindingSection(widget)

            if widget.shape == .slider {
                Divider()
                Picker("Orientation", selection: Binding(
                    get: { widget.orientation },
                    set: { setOrientation(widget.id, $0) })) {
                    Text("Horizontal").tag(LayoutWidget.Orientation.horizontal)
                    Text("Vertical").tag(LayoutWidget.Orientation.vertical)
                }
                .pickerStyle(.segmented)
                Stepper("Length: \(sliderLength(widget)) cells", value: Binding(
                    get: { sliderLength(widget) },
                    set: { commitResize(widget, length: $0) }), in: 1...24)
            }

            if let range = widget.shape.squareSideRange {
                Divider()
                Stepper("Size: \(widget.width)×\(widget.height) cells", value: Binding(
                    get: { widget.width },
                    set: { commitSquareResize(widget, side: $0) }), in: range)
            }

            Divider()
            Button(role: .destructive) { removeDraftWidget(widget.id) } label: {
                Label("Remove Widget", systemImage: "trash")
            }
            Text("Drag or arrow keys to move · ⌘C / ⌘X / ⌘V to copy, cut, paste · corner handle resizes a slider or jog wheel.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(14)
    }

    /// Edit-mode panel when several widgets are marquee-selected: move-together hint + remove all.
    private var multiSelectPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "square.on.square").foregroundStyle(.tint)
                Text("\(selectedIDs.count) widgets selected").font(.headline)
                Spacer()
                Button { selectedIDs = [] } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Deselect")
            }
            Button(role: .destructive) { removeSelected() } label: {
                Label("Remove \(selectedIDs.count) Widgets", systemImage: "trash")
            }
            Text("Drag any selected widget to move them together · arrow keys nudge · ⌘C / ⌘X / ⌘V to copy, cut, paste.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(14)
    }

    /// Edit-mode binding: pick a discovered control from the menu, or press **Listen** and actuate
    /// the control on the hardware. Editing the binding is confined to Edit mode; like every other
    /// edit it stages in the draft and commits with `setLayout` on Save.
    @ViewBuilder
    private func bindingSection(_ widget: LayoutWidget) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("BINDING")
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)

            Picker("Control", selection: bindingBinding(widget)) {
                Text("None").tag(InputSignature?.none)
                ForEach(model.controls(for: deviceKey)) { control in
                    Text(controlPickerLabel(control)).tag(InputSignature?.some(control.signature))
                }
                // Keep a bound-but-unknown signature (e.g. legacy data) selectable.
                if let sig = widget.signature, model.controlsByDevice[deviceKey]?[sig] == nil {
                    Text("\(sig.shortLabel) (missing)").tag(InputSignature?.some(sig))
                }
            }

            Button { toggleListening(widget.id) } label: {
                Label(isListening(widget.id) ? "Listening — tap a control…" : "Listen for Control",
                      systemImage: isListening(widget.id) ? "dot.radiowaves.left.and.right" : "hand.tap")
                    .frame(maxWidth: .infinity)
            }
            .tint(isListening(widget.id) ? .red : .accentColor)

            if isListening(widget.id) {
                Text("Actuate the control on your board to bind it here.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    /// "<label> · <input>", collapsing to just the input when there's no distinct label.
    private func controlPickerLabel(_ control: Control) -> String {
        let input = control.signature.shortLabel
        return control.label.isEmpty || control.label == input ? input : "\(control.label) · \(input)"
    }

    private func isListening(_ id: UUID) -> Bool { listeningWidgetID == id }

    /// Start (or stop) touch-to-bind for a widget. Only one widget listens at a time.
    private func toggleListening(_ id: UUID) {
        if listeningWidgetID == id {
            stopListening()
        } else {
            listeningWidgetID = id
            model.beginBindListening(device: deviceKey)
        }
    }

    /// Stop listening and clear the model's capture state (cancel, leave edit, or after consuming).
    private func stopListening() {
        listeningWidgetID = nil
        model.endBindListening()
    }

    private func bindingBinding(_ widget: LayoutWidget) -> Binding<InputSignature?> {
        Binding(
            get: { draft.first { $0.id == widget.id }?.signature },
            set: { newValue in
                stopListening()   // a manual pick ends any pending listen
                bindDraftWidget(widget.id, to: newValue)
            })
    }

    /// Bind (or, with `nil`, unbind) a draft widget. One control ↔ one widget on the replica, so a
    /// signature is first cleared from any other widget that holds it.
    private func bindDraftWidget(_ id: UUID, to signature: InputSignature?) {
        if let signature {
            for i in draft.indices where draft[i].id != id && draft[i].signature == signature {
                draft[i].signature = nil
            }
        }
        if let i = draft.firstIndex(where: { $0.id == id }) {
            draft[i].signature = signature
        }
    }

    private func sliderLength(_ widget: LayoutWidget) -> Int {
        widget.orientation == .vertical ? widget.height : widget.width
    }

    // MARK: - Edit-mode draft mutations (move / resize / orientation / remove)

    /// Live drag of a placed widget. If the grabbed widget is part of a multi-selection the whole set
    /// moves together; otherwise just it. Tracked in `.global` (stable across the ScrollView); the
    /// grabbed widget's cursor cell drives a shared delta applied to every mover, and the ghost
    /// previews the destination (red when it's off-grid or would overlap a non-moving widget).
    private func widgetDragChanged(_ grabbed: LayoutWidget, to point: CGPoint) {
        if movingIDs.isEmpty {
            movingIDs = selectedIDs.contains(grabbed.id) ? selectedIDs : [grabbed.id]
        }
        moveGhost = groupGhost(grabbed: grabbed, at: point)
    }

    private func widgetDragEnded(_ grabbed: LayoutWidget, to point: CGPoint) {
        defer { movingIDs = []; moveGhost = nil }
        guard let ghost = groupGhost(grabbed: grabbed, at: point), !ghost.blocked else { return }
        for dest in ghost.widgets {
            if let i = draft.firstIndex(where: { $0.id == dest.id }) {
                draft[i].col = dest.col
                draft[i].row = dest.row
            }
        }
    }

    /// The snapped destination footprints for the current move: the grabbed widget's top-left snaps
    /// to the cursor cell, the resulting delta (clamped so the whole group stays on-grid) is applied
    /// to every mover, and `blocked` flags any overlap with a non-moving widget.
    private func groupGhost(grabbed: LayoutWidget, at point: CGPoint) -> MoveGhost? {
        guard gridFrame.width > 0 else { return nil }
        let movers = draft.filter { movingIDs.contains($0.id) }
        guard !movers.isEmpty else { return nil }
        let cell = snapToCell(x: Double(point.x - gridFrame.minX),
                              y: Double(point.y - gridFrame.minY),
                              cellSize: Double(cellSize))
        var dCol = cell.col - grabbed.col
        var dRow = cell.row - grabbed.row
        // Clamp the delta so the group's bounding box stays on-grid.
        let minCol = movers.map(\.col).min() ?? 0
        let minRow = movers.map(\.row).min() ?? 0
        let maxColEnd = movers.map { $0.col + $0.width }.max() ?? 0
        let maxRowEnd = movers.map { $0.row + $0.height }.max() ?? 0
        dCol = max(-minCol, min(dCol, cols - maxColEnd))
        dRow = max(-minRow, min(dRow, rows - maxRowEnd))
        let placed = movers.map { w -> LayoutWidget in
            var m = w; m.col += dCol; m.row += dRow; return m
        }
        let blocked = placed.contains { isOccupiedByOthers($0, moving: movingIDs) }
        return MoveGhost(widgets: placed, blocked: blocked)
    }

    /// True if a footprint overlaps any draft widget whose id isn't in `moving`.
    private func isOccupiedByOthers(_ w: LayoutWidget, moving: Set<UUID>) -> Bool {
        draft.contains { o in
            !moving.contains(o.id) &&
            w.col < o.col + o.width && o.col < w.col + w.width &&
            w.row < o.row + o.height && o.row < w.row + w.height
        }
    }

    /// Resize a slider along its long axis to at most `requested` cells — clamped to the grid and
    /// to the first obstacle, so it can grow only into free space.
    private func commitResize(_ widget: LayoutWidget, length requested: Int) {
        guard widget.shape == .slider,
              let i = draft.firstIndex(where: { $0.id == widget.id }) else { return }
        let axisMax = widget.orientation == .vertical ? rows - widget.row : cols - widget.col
        var length = 1
        while length < min(requested, axisMax) {
            let next = length + 1
            let occupied = widget.orientation == .vertical
                ? isOccupied(col: widget.col, row: widget.row, width: 1, height: next, ignoring: widget.id)
                : isOccupied(col: widget.col, row: widget.row, width: next, height: 1, ignoring: widget.id)
            if occupied { break }
            length = next
        }
        if widget.orientation == .vertical { draft[i].height = length; draft[i].width = 1 }
        else { draft[i].width = length; draft[i].height = 1 }
    }

    /// Resize a square widget (a jogwheel) to `requested` cells per side — clamped to the shape's
    /// own range, to the grid edge, and to the first obstacle, so it grows only into free space.
    /// Shrinking is always allowed: the smaller square is a subset of the footprint it already has.
    private func commitSquareResize(_ widget: LayoutWidget, side requested: Int) {
        guard let range = widget.shape.squareSideRange,
              let i = draft.firstIndex(where: { $0.id == widget.id }) else { return }
        let gridMax = min(cols - widget.col, rows - widget.row)
        let ceiling = min(widget.shape.clampedSide(requested), gridMax)
        var side = range.lowerBound
        while side < ceiling {
            let next = side + 1
            if isOccupied(col: widget.col, row: widget.row,
                          width: next, height: next, ignoring: widget.id) { break }
            side = next
        }
        draft[i].width = side
        draft[i].height = side
    }

    /// Swap a slider between horizontal and vertical, keeping its length and clamping on-grid.
    private func setOrientation(_ id: UUID, _ orientation: LayoutWidget.Orientation) {
        guard let i = draft.firstIndex(where: { $0.id == id }) else { return }
        var w = draft[i]
        guard w.orientation != orientation else { return }
        let length = w.orientation == .vertical ? w.height : w.width
        w.orientation = orientation
        if orientation == .horizontal { w.width = length; w.height = 1 }
        else { w.height = length; w.width = 1 }
        w.col = max(0, min(w.col, cols - w.width))
        w.row = max(0, min(w.row, rows - w.height))
        draft[i] = w
    }

    private func removeDraftWidget(_ id: UUID) {
        draft.removeAll { $0.id == id }
        selectedIDs.remove(id)
    }

    /// Remove every selected widget (Delete key, or the multi-select panel's Remove).
    private func removeSelected() {
        guard mode == .edit, !selectedIDs.isEmpty else { return }
        draft.removeAll { selectedIDs.contains($0.id) }
        selectedIDs = []
    }
}

/// Shared chrome for the bottom-right floating panels (view inspector + edit panel).
private struct FloatingPanelChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
            .shadow(color: .black.opacity(0.25), radius: 12, x: 0, y: 4)
            .padding(16)
    }
}

/// One placed widget: a pad brightens, a knob rotates, a slider fills, driven by the bound
/// control's live value. Positioned by its top-left cell. Tap to select. When `editable`, drag it
/// to move (snapping on release, red border when the target is occupied) and — for a selected
/// slider — drag the corner handle to resize.
private struct BuilderWidgetView: View {
    let model: AppModel
    let deviceKey: String
    let widget: LayoutWidget
    let cellSize: CGFloat
    let isSelected: Bool
    var editable: Bool = false
    /// Whether to render in blueprint (white line-art) colors. Driven separately from `editable` so
    /// the recolor can *fade* in with the CRT power-on (see `BuilderView.widgetsBlueprint`).
    var blueprint: Bool = false
    var isMoving: Bool = false
    /// Action summary to float above the widget on hover (View mode). Nil = no popup.
    var popupText: String? = nil
    /// Whether that action is actually mapped — styles the popup (false → muted "Not mapped").
    var popupMapped: Bool = false
    let onSelect: () -> Void
    var onHover: (Bool) -> Void = { _ in }
    var onMoveChanged: (CGPoint) -> Void = { _ in }
    var onMoveEnded: (CGPoint) -> Void = { _ in }
    var onResize: (Int) -> Void = { _ in }

    @State private var resizeCells: Int = 0

    private var boundControl: Control? {
        guard let sig = widget.signature else { return nil }
        return model.controlsByDevice[deviceKey]?[sig]
    }
    private var isMapped: Bool {
        guard let sig = widget.signature else { return false }
        return model.mapping(for: sig) != nil
    }
    /// 0…1 fraction of the bound control's live value (0 when unbound). A jog is the exception:
    /// its raw value is a ±1 delta, not a position, so filling by it would just strobe the platter
    /// between dim and bright as direction flips. Jogs get a steady fill and show state by angle.
    private var fraction: Double {
        guard let control = boundControl else { return 0 }
        if control.type == .jog { return 0.35 }
        return max(0, min(1, Double(control.lastValue) / 127))
    }

    /// Whether this shape resizes as a square (a jogwheel) rather than along one axis.
    private var isSquareResizable: Bool { widget.shape.squareSideRange != nil }

    // While resizing, reflect the pending size live — along the slider's long axis, or on both
    // axes at once for a square widget.
    private var displayWidth: Int {
        if isSquareResizable { return max(1, widget.width + resizeCells) }
        return widget.shape == .slider && widget.orientation == .horizontal
            ? max(1, widget.width + resizeCells) : widget.width
    }
    private var displayHeight: Int {
        if isSquareResizable { return max(1, widget.height + resizeCells) }
        return widget.shape == .slider && widget.orientation == .vertical
            ? max(1, widget.height + resizeCells) : widget.height
    }
    private var pxWidth: CGFloat { CGFloat(displayWidth) * cellSize }
    private var pxHeight: CGFloat { CGFloat(displayHeight) * cellSize }

    var body: some View {
        if editable {
            content.gesture(moveGesture)
        } else {
            content
        }
    }

    private var content: some View {
        shape
            .padding(3)
            .frame(width: pxWidth, height: pxHeight)
            .overlay(alignment: .bottomTrailing) { resizeHandle }
            .overlay(alignment: .top) { actionPopup }
            .contentShape(Rectangle())
            .opacity(isMoving ? 0.25 : 1)   // dim in place; the drag preview shows the destination
            .offset(x: CGFloat(widget.col) * cellSize, y: CGFloat(widget.row) * cellSize)
            .onTapGesture { onSelect() }
            .onHover { onHover($0) }
    }

    /// Small floating popup above the widget naming its mapped action (View-mode hover). Centered on
    /// the widget by the `.top` overlay alignment; the `alignmentGuide` lifts it fully above the top
    /// edge with a small gap. Non-interactive so it never captures the hover keeping it visible.
    @ViewBuilder
    private var actionPopup: some View {
        if let popupText {
            Text(popupText)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(popupMapped ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.separator))
                .shadow(color: .black.opacity(0.22), radius: 5, x: 0, y: 2)
                .fixedSize()
                .alignmentGuide(.top) { $0[.bottom] + 6 }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
        }
    }

    // MARK: - Move / resize gestures (edit mode)

    /// Moving reuses the palette's `.global` drag path: the parent maps the cursor to a cell and
    /// drives the shared preview/highlight. A stable (`.global`) space is essential — a `.local`
    /// space would move with the view being dragged and feed back into its own translation.
    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                if !isSelected { onSelect() }
                onMoveChanged(value.location)
            }
            .onEnded { value in onMoveEnded(value.location) }
    }

    /// A corner handle to stretch a selected widget: a slider along its long axis, a jogwheel as a
    /// square. Commits a length/side on release (the parent clamps it to free space).
    @ViewBuilder
    private var resizeHandle: some View {
        if editable, isSelected, widget.shape == .slider || isSquareResizable {
            Circle()
                .fill(isBlueprint ? Color.white : Color.accentColor)
                .frame(width: 12, height: 12)
                .offset(x: 4, y: 4)
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .global)
                        .onChanged { value in resizeCells = pendingResize(value.translation) }
                        .onEnded { value in
                            let cells = pendingResize(value.translation)
                            resizeCells = 0
                            onResize(max(1, resizeBase + cells))
                        })
        }
    }

    /// The size this widget currently starts from when resizing — its side for a square, else the
    /// length along its long axis.
    private var resizeBase: Int {
        if isSquareResizable { return widget.width }
        return widget.orientation == .vertical ? widget.height : widget.width
    }

    /// Translate a drag into a cell delta. A square follows whichever axis you pulled furthest, so
    /// a rough diagonal drag still resizes; the result is pre-clamped to the shape's own range so
    /// the live preview never shows a size the commit would refuse.
    private func pendingResize(_ translation: CGSize) -> Int {
        let along: CGFloat = isSquareResizable
            ? max(translation.width, translation.height)
            : (widget.orientation == .vertical ? translation.height : translation.width)
        let delta = Int((along / cellSize).rounded())
        guard isSquareResizable else { return delta }
        return widget.shape.clampedSide(resizeBase + delta) - resizeBase
    }

    @ViewBuilder
    private var shape: some View {
        switch widget.shape {
        case .pad:      pad
        case .knob:     knob
        case .slider:   slider
        case .jogwheel: jogwheel
        }
    }

    private var pad: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(fillColor)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(borderColor, lineWidth: borderWidth))
    }

    private var knob: some View {
        ZStack {
            Circle().fill(fillColor)
            Circle().stroke(borderColor, lineWidth: borderWidth)
            // Indicator line from center toward the rim, swept -135°…+135° by value.
            GeometryReader { geo in
                let r = min(geo.size.width, geo.size.height) / 2
                Capsule()
                    .fill(indicatorColor)
                    .frame(width: max(2, r * 0.14), height: r * 0.8)
                    .offset(y: -r * 0.42)
                    .rotationEffect(.degrees(-135 + 270 * fraction))
                    .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    /// A jog wheel reports rotation, not position, so the platter is spun by the bound control's
    /// accumulated tick count rather than filled by its value: 720 ticks per revolution (0.5° each)
    /// on the Inpulse 500, which makes one turn of the wheel one turn on screen. The mark and the
    /// spindle are what make that rotation legible — a bare circle would look static.
    private var jogwheel: some View {
        GeometryReader { geo in
            let r = min(geo.size.width, geo.size.height) / 2
            ZStack {
                Circle().fill(fillColor)
                Circle().stroke(borderColor, lineWidth: borderWidth)
                Circle().stroke(indicatorColor.opacity(0.45), lineWidth: max(1, borderWidth * 0.75))
                    .frame(width: r * 0.5, height: r * 0.5)
                Capsule()
                    .fill(indicatorColor)
                    .frame(width: max(2, r * 0.11), height: r * 0.62)
                    .offset(y: -r * 0.6)
                    .rotationEffect(.degrees(jogAngle))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// The platter's on-screen angle from the bound control's accumulated rotation.
    private var jogAngle: Double {
        guard let ticks = boundControl?.jogTicks else { return 0 }
        return Double(ticks) / Control.jogTicksPerRevolution * 360
    }

    private var slider: some View {
        GeometryReader { geo in
            let vertical = widget.orientation == .vertical
            ZStack(alignment: vertical ? .bottom : .leading) {
                RoundedRectangle(cornerRadius: 6).fill(trackColor)
                RoundedRectangle(cornerRadius: 6)
                    .fill(fillColor)
                    .frame(
                        width: vertical ? nil : max(6, geo.size.width * fraction),
                        height: vertical ? max(6, geo.size.height * fraction) : nil)
            }
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(borderColor, lineWidth: borderWidth))
        }
    }

    /// In Edit mode the canvas is a blueprint (deep blue), so controls render as white line-art —
    /// white strokes/indicators over faint, translucent white fills — instead of the accent-blue
    /// used on the normal View-mode background. Driven by `blueprint` (which fades in with the CRT
    /// power-on), not `editable`, so the colors don't snap ahead of the animation.
    private var isBlueprint: Bool { blueprint }

    private var fillColor: Color {
        if isBlueprint {
            guard boundControl != nil else { return Color.white.opacity(0.06) }   // faint ghost
            return Color.white.opacity(0.10 + 0.35 * fraction)
        }
        guard boundControl != nil else { return Color.secondary.opacity(0.12) }   // ghost / unbound
        return Color.accentColor.opacity(0.20 + 0.80 * fraction)
    }
    private var trackColor: Color {
        isBlueprint ? Color.white.opacity(0.10) : Color.secondary.opacity(0.15)
    }
    private var indicatorColor: Color {
        if isBlueprint { return Color.white.opacity(boundControl != nil ? 0.85 : 0.4) }
        return boundControl != nil ? Color.accentColor : Color.secondary.opacity(0.5)
    }
    private var borderColor: Color {
        if isBlueprint {
            if isSelected { return Color.white }
            return isMapped ? Color.white.opacity(0.7) : Color.white.opacity(0.4)
        }
        if isSelected { return .accentColor }
        return isMapped ? .accentColor.opacity(0.55) : .secondary.opacity(0.35)
    }
    private var borderWidth: CGFloat { isSelected ? 2.5 : 1 }
}

/// View-mode inspector for the selected widget: the bound control's input, live value, editable
/// type, and its mapping in the active scene. Placement/binding edits live in Edit mode, so this
/// panel is read-only about the widget and focused on "what does this control do."
private struct BuilderInspectorView: View {
    let model: AppModel
    let deviceKey: String
    let widget: LayoutWidget
    let onEditMapping: (Control) -> Void
    let onClose: () -> Void

    private var boundControl: Control? {
        guard let sig = widget.signature else { return nil }
        return model.controlsByDevice[deviceKey]?[sig]
    }
    private var mapping: Mapping? {
        guard let sig = widget.signature else { return nil }
        return model.mapping(for: sig)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
    }

    /// Title for the panel: the bound control's custom label (falling back to its input signature
    /// when unnamed), or the widget's shape when nothing is bound. The raw input is still shown in
    /// the "Input" row below.
    private var displayName: String {
        guard let control = boundControl else { return widget.shape.controlType.label }
        return control.label.isEmpty ? control.signature.shortLabel : control.label
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: (boundControl?.type ?? widget.shape.controlType).symbol)
                .foregroundStyle(.tint)
            Text(displayName)
                .font(.headline).lineLimit(1)
            Spacer()
            Button(action: onClose) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Close")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    @ViewBuilder
    private var content: some View {
        Form {
            if let control = boundControl {
                Section("Control") {
                    TextField("Name", text: nameBinding)
                    LabeledContent("Input", value: control.signature.shortLabel)
                    Picker("Type", selection: typeBinding) {
                        ForEach(ControlType.allCases) { Text($0.label).tag($0) }
                    }
                    HStack {
                        Text(control.type == .jog ? "Rotation" : "Value")
                        Spacer()
                        ControlValueBar(control: control)
                            .frame(width: 90)
                        Text(control.valueReadout)
                            .monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 30, alignment: .trailing)
                    }
                }
                Section("Mapping") {
                    if let mapping {
                        LabeledContent("Action", value: mapping.summary)
                    } else {
                        Text("Not mapped").foregroundStyle(.secondary)
                    }
                    Button { onEditMapping(control) } label: {
                        Label(mapping == nil ? "Map…" : "Edit Mapping…",
                              systemImage: "slider.horizontal.3")
                    }
                }
            } else {
                Section("Control") {
                    Text("Not bound").foregroundStyle(.secondary)
                    Text("Switch to Edit mode to bind this widget to a control.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var nameBinding: Binding<String> {
        Binding(
            get: { boundControl?.label ?? "" },
            set: { if let sig = widget.signature { model.setLabel($0, for: sig, device: deviceKey) } })
    }

    private var typeBinding: Binding<ControlType> {
        Binding(
            get: { boundControl?.type ?? .unknown },
            set: { if let sig = widget.signature { model.setType($0, for: sig, device: deviceKey) } })
    }
}
