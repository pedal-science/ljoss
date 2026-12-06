import SwiftUI

/// The window, from O6 on: pedals and what the selected one plays, or settings in the same shape.
///
/// ljoss no longer owns rigs (D17). The sidebar that held the rig library holds the pedals, and the
/// editor's pane shows what the selected pedal is playing. Settings stays a mode of the window, as it
/// was in `ContentView` (which the video's scripted run still uses, with its own rig).
struct PedalWindow: View {
    @Environment(PedalFleet.self) private var fleet
    @Environment(AssetLibrary.self) private var assets

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showingSettings = false
    @State private var settingsArea: SettingsArea? = SettingsArea.allCases.first
    @State private var visibilityBeforeSettings: NavigationSplitViewVisibility?
    @State private var adding: AddPedalRequest?
    @State private var tuning: PedalSession?

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var useSplitView: Bool { sizeClass != .compact }
    #else
    private var useSplitView: Bool { true }
    #endif

    var body: some View {
        Group {
            if showingSettings { settingsShell } else { pedalShell }
        }
        // Every view below reads the selected pedal's engine, or one that is never connected.
        .environment(fleet.engine)
        .sheet(item: $adding) { request in
            AddPedalSheet(request: request)
        }
        .sheet(item: $tuning) { pedal in
            VStack {
                TunerPanel().environment(pedal.engine)
                Button("Done") { tuning = nil }
                    .keyboardShortcut(.cancelAction)
                    .padding(.bottom)
            }
            .frame(minWidth: 320, minHeight: 335)
            .onChange(of: pedal.engine.status?.tuner?.on) { wasOn, on in
                if wasOn == true, on == false, tuning?.id == pedal.id {
                    pedal.engine.dismissClosedPedalTuner()
                    tuning = nil
                }
            }
            .onDisappear { pedal.engine.setTunerVisible(false) }
        }
        // The palette's NAM blocks are built from the local library's gear (`NamGear`), so the
        // fleet hears about a scan, and hears again whenever the library changes.
        .task { fleet.setAssetEntries(assets.entries) }
        .onChange(of: assets.entries) { _, entries in fleet.setAssetEntries(entries) }
        .sheet(item: Binding(get: { fleet.request }, set: { fleet.request = $0 })) { request in
            if let pedal = fleet.sessions[request.pedal] {
                switch request {
                case .compareFiles: CompareFilesSheet(pedal: pedal)
                case .copyRigs: CopyRigsSheet(pedal: pedal)
                }
            }
        }
    }

    // MARK: - Pedals

    private var pedalShell: some View {
        Group {
            if useSplitView {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    PedalSidebar(adding: $adding)
                        .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 380)
                } detail: {
                    NavigationStack {
                        PedalDetail(adding: $adding) { openSettings(.hardware) }
                            .settingsToolbarItem(isOpen: false) { openSettings() }
                            .toolbar { tunerButton }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack {
                    PedalSidebar(adding: $adding)
                        .settingsToolbarItem(isOpen: false) { openSettings() }
                        .navigationDestination(item: selectedBinding) { _ in
                            PedalDetail(adding: $adding) { openSettings(.hardware) }
                                .toolbar { tunerButton }
                        }
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var tunerButton: some ToolbarContent {
        if let pedal = fleet.selected, pedal.engine.pedalOwnsTuner {
            ToolbarItem {
                Button {
                    pedal.engine.setTunerVisible(true)
                    tuning = pedal
                } label: {
                    Label(pedal.engine.status?.tuner?.on == true ? "Tuner on" : "Tuner", systemImage: "waveform")
                }
                .disabled(!pedal.engine.connection.isOnline
                          || (!pedal.engine.documentEditReady && pedal.engine.status?.tuner?.on != true))
            }
        }
    }

    private var selectedBinding: Binding<String?> {
        Binding(get: { fleet.selectedID }, set: { fleet.selectedID = $0 })
    }

    // MARK: - Settings

    private var settingsShell: some View {
        Group {
            if useSplitView {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    SettingsAreasList(selection: $settingsArea)
                        .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 380)
                } detail: {
                    NavigationStack {
                        SettingsDetailView(area: settingsArea ?? .hardware)
                            .settingsToolbarItem(isOpen: true) { closeSettings() }
                    }
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack {
                    SettingsAreasList(selection: $settingsArea, pushes: true)
                        .settingsToolbarItem(isOpen: true) { closeSettings() }
                        .navigationDestination(for: SettingsArea.self) { area in
                            SettingsDetailView(area: area)
                        }
                }
            }
        }
    }

    private func openSettings() { openSettings(settingsArea ?? SettingsArea.allCases.first ?? .hardware) }

    private func openSettings(_ area: SettingsArea) {
        settingsArea = area
        if visibilityBeforeSettings == nil { visibilityBeforeSettings = columnVisibility }
        columnVisibility = .all
        showingSettings = true
    }

    private func closeSettings() {
        showingSettings = false
        if let previous = visibilityBeforeSettings { columnVisibility = previous }
        visibilityBeforeSettings = nil
    }
}
