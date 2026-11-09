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

    var body: some View {
        @Bindable var fleet = fleet
        List(selection: $fleet.selectedID) {
            Section {
                ForEach(fleet.listed) { pedal in
                    PedalRow(pedal: pedal).tag(Optional(pedal.id))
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
                PedalRigsSection(pedal: pedal)
            }
        }
        .navigationTitle("Pedals")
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

/// The selected pedal's rigs, by bank, the playing one marked. Read only in this milestone: picking a
/// rig plays it once ljoss edits through the pedal (O7).
struct PedalRigsSection: View {
    let pedal: PedalSession

    var body: some View {
        let banked = Set(pedal.banks.banks.flatMap { $0 })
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
        HStack {
            Text(name).lineLimit(1)
            Spacer()
            if pedal.running?.rig == name {
                Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                    .accessibilityLabel(Text("Playing"))
            }
        }
        .selectionDisabled()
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
                    .id(pedal.id)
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

/// What a pedal is playing: its document, drawn by the canvas and never edited here.
struct PedalRigView: View {
    let pedal: PedalSession
    let decoded: DecodedRig
    var openSettings: () -> Void

    @State private var editor: RigEditor
    @AppStorage("wrapsChains") private var wrapsChains = true

    init(pedal: PedalSession, decoded: DecodedRig, openSettings: @escaping () -> Void) {
        self.pedal = pedal
        self.decoded = decoded
        self.openSettings = openSettings
        _editor = State(initialValue: RigEditor(rig: decoded.rig, library: nil, engine: nil, isReadOnly: true))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(editor.rig.activeChains) { chain in
                        ChainRowView(chain: chain, wraps: wrapsChains)
                    }
                }
                .padding(.vertical, 16)
            }
            .meterReadings()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .environment(editor)
        .onChange(of: decoded.rig) { _, rig in editor.rig = rig }
        .navigationTitle(decoded.rig.name)
        #if os(macOS)
        .navigationSubtitle(BuildInfo.label)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                EngineStatusControl(openSettings: openSettings)
            }
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $wrapsChains) {
                    Label { Text("Wrap") } icon: { WrapToggleIcon(wraps: wrapsChains) }
                }
                .toggleStyle(.button)
                .help(wrapsChains ? "Wrap on: chains continue on the next row"
                                  : "Wrap off: chains stay on one row and scroll")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(pedal.running?.rig ?? decoded.rig.name)
                    .font(.system(size: 22, weight: .bold))
                    .lineLimit(1)
                if pedal.running?.bypass == true {
                    Text("Bypassed").font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.orange.opacity(0.2), in: Capsule())
                }
                if let running = pedal.running, let rig = running.rig, !pedal.rigs.contains(where: { $0.name == rig }) {
                    Text("Not in the library").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("Viewing · editing comes next").font(.caption).foregroundStyle(.tertiary)
            }
            if let place = PedalWords.place(pedal.running) {
                Text(place).font(.callout).foregroundStyle(.secondary)
            }
            if let change = pedal.lastChange {
                Label(change, systemImage: "arrow.turn.down.right")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("pedal.lastChange")
            }
            if let problem = decoded.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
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
