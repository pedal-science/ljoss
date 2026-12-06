import SwiftUI

// The pedals, and the rig the selected one is playing (D17, O6).
//
// The sidebar lists the pedals ljoss knows (connected ones, and the rest behind "Show
// disconnected"), new ones announced on the network, and the selected pedal's rigs by bank. The
// detail draws what that pedal is playing, from its own document, with what last changed it. Nothing
// here edits: editing through the pedal is O7.

// MARK: - Words

@MainActor
enum PedalWords {
    static func link(_ pedal: PedalSession) -> String {
        switch pedal.link {
        case .offline: "Not connected"
        case .connecting: "Connecting…"
        case .online:
            if let rig = pedal.running?.rig { "Playing \(rig)" } else { "Connected" }
        case .failed(let why): "\(why) Trying again."
        case .refused(let why): why
        }
    }

    /// "Bank 1 · 2 of 2 · next Bob", from pedald's `running`.
    static func place(_ running: PedalRunning?) -> String? {
        guard let running, let bank = running.bank else { return nil }
        var parts = ["Bank \(bank + 1)"]
        if let position = running.position, let size = running.bankSize { parts.append("\(position + 1) of \(size)") }
        if let next = running.next, next != running.rig { parts.append("next \(next)") }
        return parts.joined(separator: " · ")
    }
}

/// A pedal's state as one dot: green and the engine's health when connected, amber while trying,
/// red when refused, grey when not connected.
struct PedalDot: View {
    var link: PedalSession.Link
    var health: String

    var body: some View {
        switch link {
        case .online: HealthDot(health: health, isBusy: false)
        case .connecting, .failed: dot(.orange)
        case .refused: dot(.red)
        case .offline: dot(.gray)
        }
    }

    private func dot(_ colour: Color) -> some View {
        Circle().fill(colour).frame(width: 10, height: 10)
    }
}

// MARK: - The sidebar

struct PedalSidebar: View {
    @Environment(PedalFleet.self) private var fleet
    @Binding var adding: AddPedalRequest?
    @State private var action: RigAction?

    var body: some View {
        @Bindable var fleet = fleet
        List(selection: $fleet.selectedID) {
            Section {
                ForEach(fleet.listed) { pedal in
                    PedalRow(pedal: pedal).tag(Optional(pedal.id))
                        .contextMenu {
                            Button("Compare Files…") { fleet.request = .compareFiles(pedal.id) }
                                .disabled(!pedal.link.isOnline)
                            Button("Copy ljoss's Rigs to This Pedal…") { fleet.request = .copyRigs(pedal.id) }
                                .disabled(!pedal.link.isOnline)
                        }
                }
                ForEach(fleet.newPedals) { found in
                    Button {
                        adding = AddPedalRequest(host: found.host, name: found.name)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(found.name).font(.system(size: 15, weight: .semibold))
                                Text("New pedal · Add…").font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "plus.circle").foregroundStyle(.tint)
                        }
                    }
                    .buttonStyle(.plain)
                }
                if fleet.sessions.isEmpty && fleet.newPedals.isEmpty {
                    Text("None yet").foregroundStyle(.secondary)
                }
                // Rows, not the section's footer: a macOS sidebar list draws no footer at all, and
                // these two were missing from the window until they moved here.
                Toggle(fleet.hiddenCount > 0 && !fleet.showDisconnected
                       ? "Show disconnected (\(fleet.hiddenCount))" : "Show disconnected",
                       isOn: $fleet.showDisconnected)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .selectionDisabled()
                Button {
                    adding = AddPedalRequest()
                } label: {
                    Label("Add Pedal…", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .selectionDisabled()
            } header: {
                Text("Pedals")
            }

            if let pedal = fleet.selected, pedal.link.isOnline {
                PedalRigsSection(pedal: pedal, action: $action)
            }
        }
        .navigationTitle("Pedals")
        .sheet(item: $action) { action in
            if let pedal = fleet.selected {
                switch action.kind {
                case .rename: RenameRigSheet(pedal: pedal, rig: action.rig, revision: action.revision)
                case .banks, .new: BanksSheet(pedal: pedal)
                }
            }
        }
    }
}

struct PedalRow: View {
    let pedal: PedalSession

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(pedal.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text(PedalWords.link(pedal)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            }
        } icon: {
            PedalDot(link: pedal.link, health: pedal.engine.health)
        }
        .frame(minHeight: Metrics.minTouchTarget)
    }
}

/// The selected pedal's rigs, by bank, the playing one marked. Picking one plays it (D17); its menu
/// copies, renames and deletes it, on the pedal.
struct PedalRigsSection: View {
    let pedal: PedalSession
    @Binding var action: RigAction?

    var body: some View {
        let banked = Set(pedal.banks.banks.flatMap { $0 })
        Section {
            HStack {
                Button {
                    pedal.newRig(named: pedal.freeName("New Rig"))
                } label: { Label("New Rig", systemImage: "plus") }
                Spacer()
                Button("Banks…") { action = RigAction(kind: .banks) }
                    .disabled(pedal.banks.banks.isEmpty)
            }
            .buttonStyle(.borderless)
            .selectionDisabled()
        } header: {
            Text("Rigs on \(pedal.name)")
        }
        ForEach(Array(pedal.banks.banks.enumerated()), id: \.offset) { index, bank in
            Section("Bank \(index + 1)") {
                ForEach(bank, id: \.self) { name in row(name) }
            }
        }
        let loose = pedal.rigs.map(\.name).filter { !banked.contains($0) }
        if !loose.isEmpty {
            Section("Not in a bank") {
                ForEach(loose, id: \.self) { name in row(name) }
            }
        }
    }

    private func row(_ name: String) -> some View {
        let entry = pedal.rigs.first(where: { $0.name == name })
        let revision = entry?.revision
        return Button {
            pedal.play(name)
        } label: {
            HStack {
                Text(name).lineLimit(1)
                Spacer()
                if pedal.selectionPendingName == name {
                    Image(systemName: "hourglass").foregroundStyle(.secondary)
                        .accessibilityLabel(Text("Waiting for pedal"))
                }
                if pedal.running?.rig == name {
                    Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                        .accessibilityLabel(Text("Playing"))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .selectionDisabled()
        .contextMenu {
            Button("Play") { pedal.play(name) }.disabled(!pedal.canSelect)
            Button("Duplicate") { pedal.duplicate(name, as: pedal.freeName("\(name) copy"), revision: revision) }
                .disabled(entry == nil)
            Button("Rename…") { action = RigAction(kind: .rename, rig: name, revision: revision) }
                .disabled(entry == nil)
            Divider()
            Button("Delete", role: .destructive) { pedal.delete(name, revision: revision) }
                .disabled(entry == nil)
        }
        .accessibilityIdentifier("rig.\(name)")
    }
}

// MARK: - The detail

struct PedalDetail: View {
    @Environment(PedalFleet.self) private var fleet
    @Binding var adding: AddPedalRequest?
    var openSettings: () -> Void

    var body: some View {
        if let pedal = fleet.selected {
            if pedal.link.isOnline, let decoded = pedal.decoded {
                PedalRigView(pedal: pedal, decoded: decoded, openSettings: openSettings)
                    // Built again when it becomes editable or stops being: the editor's read-only flag is fixed.
                    .id("\(pedal.id)|\(pedal.canEdit)")
            } else if pedal.link.isOnline {
                ProgressView("Reading what \(pedal.name) is playing…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label(pedal.name, systemImage: "hifispeaker")
                } description: {
                    Text(PedalWords.link(pedal))
                } actions: {
                    Button("Try Again") { pedal.update() }
                    if case .refused = pedal.link {
                        Button("Pedal Settings") { openSettings() }
                    }
                }
            }
        } else {
            ContentUnavailableView {
                Label("No Pedal", systemImage: "hifispeaker")
            } description: {
                Text("ljoss shows and edits the rigs on a pedal, and keeps none of its own. "
                     + "Add a pedal to start; Models & IRs in Settings works without one.")
            } actions: {
                Button("Add Pedal…") { adding = AddPedalRequest() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// What a pedal is playing, from its own document, edited through the pedal (D17, O7): a knob is a
/// tagged patch, a structural change a guarded `rig.apply`, and undo is the pedal's. A document ljoss
/// can't draw is shown read only, with the reason.
struct PedalRigView: View {
    let pedal: PedalSession
    let decoded: DecodedRig
    var openSettings: () -> Void

    @State private var editor: RigEditor

    init(pedal: PedalSession, decoded: DecodedRig, openSettings: @escaping () -> Void) {
        self.pedal = pedal
        self.decoded = decoded
        self.openSettings = openSettings
        _editor = State(initialValue: RigEditor(rig: decoded.rig, library: nil, engine: pedal.engine,
                                                isReadOnly: !pedal.canEdit))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            RigEditorView(editor: editor, editsPedal: true, openSettings: openSettings)
        }
        .onChange(of: decoded.rig) { _, rig in editor.adopt(rig) }
        .onChange(of: pedal.snapshotVersion) { editor.adopt(decoded.rig) }
        .navigationTitle(decoded.rig.name)
        #if os(macOS)
        .navigationSubtitle(BuildInfo.label)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { pedal.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                    .disabled(!pedal.canUndo)
                    .help("Undo the last edit to this rig, whoever made it")
                Button { pedal.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                    .disabled(!pedal.canRedo)
                    .help("Redo")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(pedal.running?.rig ?? decoded.rig.name)
                    .font(.system(size: 22, weight: .bold))
                    .lineLimit(1)
                if pedal.link.isOnline, pedal.engine.connection.isOnline,
                   let effect = pedal.running?.effectHold, effect.held, effect.loadID == pedal.engine.loadID {
                    let title = decoded.titles[effect.element] ?? "Effect"
                    Text("\(title) bypassed while held").foregroundStyle(.secondary)
                }
                if pedal.link.isOnline, let route = pedal.running?.outputBypass, route.engineRunID != nil {
                    let latched = route.latched ?? (route.active == true)
                    Button {
                        pedal.setOutputBypass(!latched, from: route)
                    } label: {
                        Label(latched ? "Clear dry latch" : "Dry bypass",
                              systemImage: latched ? "waveform" : "arrow.turn.up.right")
                    }
                    .controlSize(.small)
                    .disabled(!pedal.canSetOutputBypass(from: route))
                    if pedal.bypassFeedbackStalled {
                        Text("Bypass control paused").font(.caption).foregroundStyle(.secondary)
                    }
                    if route.pending || route.expired == true || route.renderRoute != "rig" {
                        Text(route.renderRoute == "unknown" ? "Output route unavailable"
                             : route.pending ? "Switching output…"
                             : route.expired == true ? "Output change expired"
                             : route.renderRoute == "muted" ? "Output muted"
                             : route.held == true ? "Dry while held" : "Dry")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } else if pedal.link.isOnline, pedal.running?.outputBypass == nil, pedal.running?.bypass == true {
                    Text("Bypassed").font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.orange.opacity(0.2), in: Capsule())
                }
                if let running = pedal.running, let rig = running.rig, !pedal.rigs.contains(where: { $0.name == rig }) {
                    Text("Not in the library").font(.caption).foregroundStyle(.secondary)
                } else if let saved = pedal.saved, saved.rig == pedal.running?.rig,
                          saved.loadID == pedal.engine.loadID, let revision = saved.seq, revision == pedal.seq {
                    Text("Saved on the pedal").font(.caption).foregroundStyle(.tertiary)
                }
                Spacer()
            }
            if let place = PedalWords.place(pedal.running) {
                Text(place).font(.callout).foregroundStyle(.secondary)
            }
            if let change = pedal.lastChange {
                Label(change, systemImage: "arrow.turn.down.right")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("pedal.lastChange")
            }
            if pedal.engine.parameterEditsPaused {
                Label("Edits paused · waiting for pedal state", systemImage: "pause.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if !pedal.selectionFeedbackReady && pedal.link.isOnline {
                Label("Preset selection paused · waiting for pedal state", systemImage: "pause.circle")
                    .font(.callout).foregroundStyle(.orange)
            }
            if pedal.engine.documentEditPending {
                Label("Waiting for graph edit", systemImage: "hourglass")
                    .font(.callout)
            } else if let message = pedal.engine.liveNotice {
                Label(message, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            if pedal.historyStepPending {
                Label("Waiting for pedal history", systemImage: "hourglass").font(.callout)
            }
            if pedal.link.isOnline, let running = pedal.running, let load = running.loadID,
               load == pedal.engine.loadID {
                if running.recovery == "unverified" {
                    Label("Playback history unverified", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .help("The pedal kept the saved preset and undo history separate from the current sound.")
                } else if running.recovery == "stored_preset" {
                    Label("Resumed from saved preset", systemImage: "arrow.counterclockwise")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let notice = pedal.notice {
                HStack(spacing: 8) {
                    Label(notice, systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("OK") { pedal.dismissNotice() }.controlSize(.small)
                }
            }
            if let problem = decoded.problem {
                Label("Shown, not edited: \(problem)", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Rigs and banks

/// What a rig row can ask for.
struct RigAction: Identifiable {
    enum Kind { case rename, banks, new }
    var id = UUID()
    var kind: Kind
    var rig: String = ""
    var revision: String? = nil
}

struct RenameRigSheet: View {
    let pedal: PedalSession
    let rig: String
    let revision: String?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
            }
            .formStyle(.grouped)
            .navigationTitle("Rename \(rig)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename") {
                        let to = name.trimmingCharacters(in: .whitespaces)
                        Task { await pedal.rename(rig, to: to, revision: revision) }
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == rig)
                }
            }
        }
        .frame(minWidth: 360, minHeight: 160)
        .onAppear { name = rig }
    }
}

/// The banks in footswitch order, reordered by dragging (D17: banks are viewed and reordered from
/// both apps). A rig dragged under another bank's heading moves to that bank; Save sends them to the
/// pedal, which refuses a bank of more than 8.
struct BanksSheet: View {
    let pedal: PedalSession
    @Environment(\.dismiss) private var dismiss

    private enum Row: Hashable, Identifiable {
        case bank(Int)
        case rig(String)
        var id: Self { self }
    }

    @State private var rows: [Row] = []
    @State private var bankRevision: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(rows) { row in
                    switch row {
                    case .bank(let index):
                        Text("Bank \(index + 1)").font(.headline).moveDisabled(true)
                    case .rig(let name):
                        Label(name, systemImage: "line.3.horizontal")
                            // Reordering without a drag: for VoiceOver, and the keyboard's rotor.
                            .accessibilityAction(named: Text("Move Up")) { move(row, by: -1) }
                            .accessibilityAction(named: Text("Move Down")) { move(row, by: 1) }
                    }
                }
                .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
            }
            .navigationTitle("Banks")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let banks = Self.banks(from: rows)
                        let revision = bankRevision
                        Task { await pedal.setBanks(banks, from: revision) }
                        dismiss()
                    }
                    .disabled(Self.banks(from: rows) == pedal.banks.banks)
                }
            }
        }
        .frame(minWidth: 360, minHeight: 420)
        .onAppear {
            bankRevision = pedal.banks.revision
            rows = pedal.banks.banks.enumerated().flatMap { index, bank in [Row.bank(index)] + bank.map(Row.rig) }
        }
    }

    /// One place up or down, past a bank's heading into the bank beside it.
    private func move(_ row: Row, by step: Int) {
        guard let index = rows.firstIndex(of: row) else { return }
        let target = index + step
        guard target > 0, target < rows.count else { return }
        rows.swapAt(index, target)
    }

    /// The rigs under each heading, headings with nothing under them left out (the pedal has no empty bank).
    private static func banks(from rows: [Row]) -> [[String]] {
        var banks: [[String]] = []
        for row in rows {
            switch row {
            case .bank: banks.append([])
            case .rig(let name):
                if banks.isEmpty { banks.append([]) }
                banks[banks.count - 1].append(name)
            }
        }
        return banks.filter { !$0.isEmpty }
    }
}

// MARK: - Adding a pedal

struct AddPedalRequest: Identifiable {
    var id = UUID()
    var host = ""
    var name: String?
}

struct AddPedalSheet: View {
    @Environment(PedalFleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    let request: AddPedalRequest

    @State private var host = ""
    @State private var token = ""
    @State private var complaint: String?
    @State private var working = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Host", text: $host, prompt: Text("vip.local"))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        #endif
                    SecureField("Token", text: $token, prompt: Text("The pedal's token"))
                } footer: {
                    Text("A pedal asks for its token once. It is the one in the pedal's namchaind.json, and "
                         + "ljoss keeps it in the keychain for this pedal only.")
                }
                if let complaint {
                    Section {
                        Label(complaint, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(request.name.map { "Add \($0)" } ?? "Add Pedal")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        working = true
                        Task {
                            complaint = await fleet.add(host: host, token: token)
                            working = false
                            if complaint == nil { dismiss() }
                        }
                    }
                    .disabled(working || host.isEmpty || token.count < EngineSettings.minimumTokenLength)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 260)
        .onAppear { host = request.host }
    }
}
