import SwiftUI

// The pedal on screen: which one it is, how ljoss reaches it, and what its engine says (D17, O6).
//
// ljoss used to know one device, typed in here as a host, a port and a token, and could run
// `namchaind` on this Mac as one. Pedals are found and added from the list now ("Add Pedal…"), each
// with its own token, and there is no "this computer" pedal: the run-locally controls are gone from
// here (the `LocalEngine` code stays, unused, for later). What is left is the selected pedal: its
// name and address, its connection, its token, forgetting it, and what its engine reports.

struct HardwareSettingsView: View {
    @Environment(EngineSession.self) private var session
    @Environment(PedalFleet.self) private var fleet: PedalFleet?

    @State private var token = ""
    @State private var tokenComplaint: String?
    @State private var savingToken = false
    @State private var confirmingForget = false

    var body: some View {
        Form {
            if let pedal = fleet?.selected {
                pedalSection(pedal)
                tokenSection(pedal)
            } else {
                Section {
                    Text("No pedal is selected. Add one, or pick one, in the list.")
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Pedal")
                }
            }

            if let failure = session.lastFailure { refusal(failure) }
            if !session.issues.isEmpty { issues }
            if let status = session.status { device(status) }
            if let cost = session.status?.cost { costSection(cost) }
        }
        .formStyle(.grouped)
    }

    // MARK: - The pedal

    private func pedalSection(_ pedal: PedalSession) -> some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                PedalDot(link: pedal.link, health: session.health)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pedal.name).font(.headline)
                    Text(PedalWords.link(pedal)).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            LabeledContent("Address", value: "\(pedal.record.host), ports \(pedal.record.httpPort) and \(pedal.record.enginePort)")
            LabeledContent("Engine", value: engineLine)
            LabeledContent("Id") {
                Text(pedal.id).font(.caption.monospaced()).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Button("Compare Files…") { fleet?.request = .compareFiles(pedal.id) }
                    .disabled(!pedal.link.isOnline)
                Button("Copy ljoss's Rigs…") { fleet?.request = .copyRigs(pedal.id) }
                    .disabled(!pedal.link.isOnline)
                Spacer()
            }
            .frame(minHeight: Metrics.minTouchTarget)
            HStack(spacing: 10) {
                Button("Reconnect") { pedal.update() }
                Spacer()
                Button("Forget This Pedal…", role: .destructive) { confirmingForget = true }
            }
            .frame(minHeight: Metrics.minTouchTarget)
            .confirmationDialog("Forget \(pedal.name)?", isPresented: $confirmingForget) {
                Button("Forget", role: .destructive) { fleet?.forget(pedal.id) }
            } message: {
                Text("ljoss lets go of it and its token. Nothing on the pedal changes, and it can be added again.")
            }
        } header: {
            Text("Pedal")
        }
    }

    private var engineLine: String {
        switch session.connection {
        case .offline: "Not connected"
        case .connecting: "Connecting…"
        case .failed(let why): session.isRetrying ? "\(why) Trying again." : why
        case .online:
            if let status = session.status, let generation = status.generation {
                "Generation \(generation)\(status.isAdopted ? "" : ", crossfading in")"
            } else {
                "Connected"
            }
        }
    }

    private func tokenSection(_ pedal: PedalSession) -> some View {
        Section {
            SecureField("Token", text: $token, prompt: Text("Paste a new token"))
                .labelsHidden()
                .frame(minHeight: Metrics.minTouchTarget)
            HStack {
                Button("Use This Token") {
                    savingToken = true
                    Task {
                        tokenComplaint = await fleet?.replaceToken(token, for: pedal.id)
                        if tokenComplaint == nil { token = "" }
                        savingToken = false
                    }
                }
                .disabled(token.count < EngineSettings.minimumTokenLength || savingToken)
                if savingToken { ProgressView().controlSize(.small) }
                Spacer()
            }
            if let tokenComplaint {
                Label(tokenComplaint, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Token")
        } footer: {
            Text("The token is kept in the keychain for this pedal only. It is the one in the pedal's "
                 + "namchaind.json; the connection is not encrypted, so off a network you trust, tunnel it.")
        }
    }

    // MARK: - What the engine says

    /// What this app already knows the device cannot play, before anything is sent.
    private var refusals: some View {
        Section {
            ForEach(session.refusals, id: \.text) { refusal in
                Text(refusal.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Label("Not Sent", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        } footer: {
            Text("The rest of the rig is held back until these are resolved: a document is applied whole or not at all.")
        }
    }

    /// The device's own words, shown verbatim.
    private func refusal(_ failure: EngineFailure) -> some View {
        Section {
            Text(failure.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Label(EngineWords.title(for: failure.code), systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
        }
    }

    private var issues: some View {
        Section {
            ForEach(session.issues) { issue in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: EngineWords.symbol(for: issue.severity))
                        .foregroundStyle(EngineWords.colour(for: issue.severity))
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(EngineWords.title(for: issue.code)).font(.callout)
                        if let message = issue.message {
                            Text(message).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                    if let count = issue.count, count > 1 {
                        Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                }
                .frame(minHeight: Metrics.minTouchTarget)
            }
        } header: {
            Text("Device")
        }
    }

    /// Everything here is startup configuration on the device, in its `namchaind.json`. It
    /// is shown because it explains what a rig can ask for, and it is read-only because
    /// changing it means restarting the daemon.
    private func device(_ status: EngineStatus) -> some View {
        Section {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                row("State", status.state ?? "—")
                if let rate = status.sampleRate, let period = status.periodSize {
                    row("Clock", "\(rate) Hz · \(period) frames")
                }
                row("Channels", "\(status.captureChannels ?? 1) in, \(status.playbackChannels ?? 1) out")
                if let xruns = status.xruns { row("Xruns", "\(xruns)") }
            }
            .font(.callout)
        } header: {
            Text("Audio")
        }
    }

    /// What the rig being played costs on this device (D2, D3, D6): the numbers behind the
    /// indicator the toolbar shows while the player is playing. The rows are the *device's*
    /// measurements (D9), so this also says when it has none — an unmeasured device charges
    /// every unit its unknown cost rather than waving a rig through (D8).
    @ViewBuilder
    private func costSection(_ cost: EngineCost) -> some View {
        Section {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                row("Cost", "\(RigCostReport.fraction(cost.cost)) of a core")
                if cost.trimmed == true {
                    row("As written", RigCostReport.fraction(cost.fullCost))
                }
                row("Headroom", RigCostReport.fraction(cost.headroom))
                row("Verdict", EngineWords.verdict(for: cost))
                if cost.tableOk == false {
                    row("Table", "none at \(cost.table ?? "—")")
                } else if let rows = cost.tableRows, let table = cost.table {
                    row("Table", "\(rows) rows, \(table)")
                }
            }
            .font(.callout)
        } header: {
            Text("Cost")
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
    }
}
