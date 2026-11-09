import SwiftUI

struct RigEditorView: View {
    @State private var editor: RigEditor
    @State private var paletteSource: SourceKind
    @State private var showingInspector = false
    /// A viewing preference, not part of the rig: on by default, remembered
    /// across launches, and the same for every rig.
    @AppStorage("wrapsChains") private var wrapsChains = true
    /// Optional, so a preview needs nothing but the editor. The toolbar asks it whether the rig
    /// being heard is playing a Lite model (`TrimmedIndicator`).
    @Environment(EngineSession.self) private var session: EngineSession?

    /// Settings is the window's mode, not this view's, so the button that opens them is
    /// handed in — and the device control, which used to open a popover of its own, now
    /// goes to the same page.
    private let openSettings: () -> Void

    /// Editing what a pedal plays (D17, O7) rather than a rig of this app's own: no layout menu (a
    /// layout isn't in the pedal's document), and a block added without the file it needs is taken
    /// out again if the inspector closes before one is picked, so the pedal never holds half a block.
    private let editsPedal: Bool

    /// The block just added that still needs a file, while its inspector is open.
    @State private var unfinished: UUID?

    init(rig: Rig, library: RigLibrary, engine: EngineSession, openSettings: @escaping () -> Void = {}) {
        self.openSettings = openSettings
        self.editsPedal = false
        _editor = State(initialValue: RigEditor(rig: rig, library: library, engine: engine))
        _paletteSource = State(initialValue: rig.chains.first?.source ?? .guitar)
    }

    /// Around an editor someone else holds: the pedal's view keeps it, so the pedal's changes can be
    /// adopted into it.
    init(editor: RigEditor, editsPedal: Bool, openSettings: @escaping () -> Void = {}) {
        self.openSettings = openSettings
        self.editsPedal = editsPedal
        _editor = State(initialValue: editor)
        _paletteSource = State(initialValue: editor.rig.chains.first?.source ?? .guitar)
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var trayHeight: CGFloat {
        sizeClass == .compact ? Metrics.trayHeightCompact : Metrics.trayHeightRegular
    }
    #else
    private var trayHeight: CGFloat { Metrics.trayHeightRegular }
    #endif

    var body: some View {
        VStack(spacing: 0) {
            // The rig saying it is not the rig being heard, where its blocks are: a rig the
            // device will not publish is still editable, and this is the only place that says
            // so while the player is looking at it (P5).
            RigCostNotice(rig: editor.rig)
            canvas
            if !editor.isReadOnly {
                Divider()
                PaletteTray(source: $paletteSource)
                    .frame(height: trayHeight)
            }
        }
        .overlay(alignment: .bottom) {
            if !editor.isReadOnly {
                TrashZone()
                    .padding(.bottom, trayHeight + 20)
            }
        }
        .environment(\.editsPedal, editsPedal)
        .overlay { DragGhostLayer() }
        .environment(editor)
        .onAppear {
            editor.didAppear()
            #if os(macOS)
            DemoMode.current?.attach(editor)
            #endif
        }
        #if os(macOS)
        .onAppear { DemoMode.current?.start(editor: editor, engine: session) }
        #endif
        .navigationTitle(editor.rig.name)
        #if os(macOS)
        // Which build this is, always in view: there are several copies of the app on a
        // development Mac, and this is how to tell which one is open (`BuildInfo`).
        .navigationSubtitle(BuildInfo.label)
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { toolbarContent }
        .sheet(isPresented: $showingInspector) {
            InspectorSheet()
                .environment(editor)
        }
        .onChange(of: editor.selection) { _, new in
            showingInspector = new != nil && !editor.isReadOnly
        }
        .onChange(of: showingInspector) { _, shown in
            if !shown {
                editor.selection = nil
                removeIfUnfinished()
            }
        }
        // A block added without the file it needs opens its inspector, where the file is picked.
        .onChange(of: editor.rig) { old, new in
            guard editsPedal, !editor.isReadOnly else { return }
            let before = Set(old.allBlocks.map(\.id))
            if let added = new.allBlocks.first(where: { !before.contains($0.id) && Self.needsFile($0) }) {
                unfinished = added.id
                editor.selection = .block(added.id)
            }
        }
        // A tick as the gap jumps to a new slot, and a thump on pick-up.
        .sensoryFeedback(.selection, trigger: editor.drag.targetChangeCount)
        .sensoryFeedback(.impact(weight: .medium), trigger: editor.drag.isActive) { _, now in now }
    }

    /// Whether a block still lacks a file it needs: a model or impulse response, by its mapping or, for
    /// an engine block, by its type.
    static func needsFile(_ block: Block) -> Bool {
        let kinds: [AssetKind]
        if block.componentID.hasPrefix(DocumentDecoder.enginePrefix) {
            let type = String(block.componentID.dropFirst(DocumentDecoder.enginePrefix.count))
            kinds = type.contains("+") ? [] : Array(DocumentDecoder.fileParams(type).values)
        } else {
            kinds = BlockMappings.mapping(for: block.componentID)?.requiredAssets ?? []
        }
        return kinds.contains { kind in
            guard case .option(let file)? = block.values[kind.valueKey] else { return true }
            return file.isEmpty
        }
    }

    /// Cancelling the picker adds nothing (D17's default): the block that never got its file goes.
    private func removeIfUnfinished() {
        guard let id = unfinished else { return }
        unfinished = nil
        if let block = editor.rig.allBlocks.first(where: { $0.id == id }), Self.needsFile(block) {
            editor.removeElement(id: id)
        }
    }

    private var canvas: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(editor.rig.activeChains) { chain in
                    ChainRowView(chain: chain, wraps: wrapsChains)
                }

                if editor.rig.activeChains.allSatisfy({ $0.elements.isEmpty }) {
                    hint
                }
            }
            .padding(.vertical, 16)
        }
        // The meters read one shared set of level readings, decayed for display: see
        // LevelMeters. Applied here rather than per tile, so a rig of forty blocks costs the
        // same one poll per 50 ms as a rig of one.
        .meterReadings()
        .scrollDisabled(editor.drag.isActive)
        // Wrapped chains can outgrow the screen vertically, so the canvas
        // auto-scrolls too. Not past its bottom edge, though: below it is the
        // palette tray, and a pointer there has not asked for anything.
        .dragAutoScroll(.vertical, scrollsPastTrailingEdge: false)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hint: some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.draw")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Press and hold a component below, then drag it onto the chain. Tap one to add it to the end.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // Only while there is something to say (D6): the rig being heard is playing a model
        // smaller than the one it names.
        if session?.status?.isPlayingTrimmed == true {
            ToolbarItem(placement: .primaryAction) {
                TrimmedIndicator(rig: editor.rig)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            EngineStatusControl(openSettings: openSettings)
        }
        ToolbarItem(placement: .primaryAction) {
            Toggle(isOn: $wrapsChains) {
                Label {
                    Text("Wrap")
                } icon: {
                    WrapToggleIcon(wraps: wrapsChains)
                }
            }
            .toggleStyle(.button)
            .help(wrapsChains
                  ? "Wrap on: chains continue on the next row"
                  : "Wrap off: chains stay on one row and scroll")
            .accessibilityLabel(Text("Wrap Chains"))
        }
        if !editsPedal {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("Layout", selection: layoutBinding) {
                    ForEach(RigLayout.allCases) { layout in
                        Label(layout.displayName,
                              systemImage: layout == .single ? "rectangle" : "rectangle.split.1x2")
                            .tag(layout)
                    }
                }
            } label: {
                Label("Layout", systemImage: "rectangle.split.1x2")
            }
        }
        }
    }

    private var layoutBinding: Binding<RigLayout> {
        Binding(
            get: { editor.rig.layout },
            set: { editor.setLayout($0) }
        )
    }
}
