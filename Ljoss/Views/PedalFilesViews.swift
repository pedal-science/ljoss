import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

// Files between ljoss and a pedal, and ljoss's old rigs going to one (D17, O8).
//
// "Compare files…" shows what each side has that the other hasn't, by content: two boxes, "add to
// pedal" and "add to ljoss", both ticked, each opening onto a tick per file. Nothing is deleted and no
// deletion is offered. It comes up by itself the first time ljoss meets a pedal, and after that from
// the pedal's menu. "Copy ljoss's rigs to this pedal…" sends the rigs ljoss saved before pedals, one at
// a time, saying what each leaves out.

enum ThisComputer {
    /// What a file from here is named after on a pedal when its name is taken there.
    static var name: String {
        #if os(macOS)
        Host.current().localizedName ?? "this Mac"
        #else
        UIDevice.current.name
        #endif
    }
}

/// Where a pedal's files are fetched to: chosen once, remembered (default: the first library folder).
enum DownloadFolder {
    private static let key = "pedals.downloadFolder"

    static func load(default folders: [URL]) -> URL? {
        if let path = UserDefaults.standard.string(forKey: key) { return URL(filePath: path, directoryHint: .isDirectory) }
        return folders.first
    }

    static func save(_ url: URL) { UserDefaults.standard.set(url.path(percentEncoded: false), forKey: key) }
}

struct CompareFilesSheet: View {
    let pedal: PedalSession
    @Environment(AssetLibrary.self) private var assets
    @Environment(\.dismiss) private var dismiss

    @State private var comparison = FileComparison()
    @State private var sendOn: Set<String> = []
    @State private var fetchOn: Set<String> = []
    @State private var folder: URL?
    @State private var choosingFolder = false
    @State private var working = false
    @State private var progress = ""
    @State private var problems: [String] = []
    @State private var done = false
    /// The per-file lists, open to begin with when they are short enough to read at a glance.
    @State private var expanded: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                if comparison.isEmpty && !working {
                    Section {
                        Label(done ? "Copied. ljoss and \(pedal.name) have the same files."
                                   : "ljoss and \(pedal.name) have the same files.",
                              systemImage: "checkmark.circle")
                    }
                }
                if !comparison.toPedal.isEmpty {
                    side("Add to \(pedal.name)", comparison.toPedal, selected: $sendOn, key: "send",
                         footer: "From ljoss's library. A name \(pedal.name) already has is kept, and this one renamed after \(ThisComputer.name).")
                }
                if !comparison.toLjoss.isEmpty {
                    side("Add to ljoss", comparison.toLjoss, selected: $fetchOn, key: "fetch",
                         footer: "Into the folder below, keeping their folders. A name ljoss already has is kept, and this one renamed after \(pedal.name).")
                    Section {
                        LabeledContent("Copy into") {
                            HStack {
                                Text(folder?.lastPathComponent ?? "No folder").foregroundStyle(.secondary)
                                Button("Choose…") { choosingFolder = true }
                            }
                        }
                    }
                }
                if comparison.unhashed > 0 {
                    Section {
                        Text("\(comparison.unhashed) file(s) aren't hashed yet, so they can't be compared. Compare again in a minute.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if working || !problems.isEmpty {
                    Section {
                        if working { ProgressView(progress) }
                        ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Compare Files with \(pedal.name)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(done ? "Done" : "Not Now") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Copy") { Task { await copy() } }
                        .disabled(working || (sendOn.isEmpty && (fetchOn.isEmpty || folder == nil)))
                }
            }
        }
        .frame(minWidth: 520, minHeight: 460)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                folder = url
                DownloadFolder.save(url)
            }
        }
        .task { await compare(selectAll: true) }
        // The first meeting can come before this launch's scan has hashed the library: compare again
        // once it has, unless something is being copied or was.
        .onChange(of: assets.entries) {
            guard !working, !done else { return }
            Task { await compare(selectAll: true) }
        }
    }

    private func side(_ title: String, _ files: [FileTransfer], selected: Binding<Set<String>>, key: String,
                      footer: String) -> some View {
        Section {
            Toggle(isOn: Binding(
                get: { !selected.wrappedValue.isEmpty },
                set: { selected.wrappedValue = $0 ? Set(files.map(\.id)) : [] }
            )) {
                Text("\(title) · \(selected.wrappedValue.count) of \(files.count)").font(.headline)
            }
            DisclosureGroup("Files", isExpanded: Binding(
                get: { expanded.contains(key) },
                set: { if $0 { expanded.insert(key) } else { expanded.remove(key) } }
            )) {
                ForEach(files) { transfer in
                    Toggle(isOn: Binding(
                        get: { selected.wrappedValue.contains(transfer.id) },
                        set: { on in if on { selected.wrappedValue.insert(transfer.id) } else { selected.wrappedValue.remove(transfer.id) } }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(transfer.file.relative).lineLimit(1).truncationMode(.middle)
                            if transfer.isRenamed {
                                Text("as \(transfer.destination)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } footer: {
            Text(footer)
        }
    }

    private func local() -> [ComparedFile] {
        assets.entries.map { ComparedFile(kind: $0.kind, relative: $0.relative, sha256: $0.sha256, size: $0.size) }
    }

    private func compare(selectAll: Bool) async {
        if folder == nil { folder = DownloadFolder.load(default: assets.folders) }
        await pedal.reloadFiles()
        comparison = FileComparison.compare(local: local(), pedal: pedal.files, pedalName: pedal.name,
                                            computerName: ThisComputer.name)
        if selectAll {
            sendOn = Set(comparison.toPedal.map(\.id))
            fetchOn = Set(comparison.toLjoss.map(\.id))
            expanded = []
            if comparison.toPedal.count <= 8 { expanded.insert("send") }
            if comparison.toLjoss.count <= 8 { expanded.insert("fetch") }
        }
    }

    private func copy() async {
        working = true
        problems = []
        let sends = comparison.toPedal.filter { sendOn.contains($0.id) }
        let fetches = comparison.toLjoss.filter { fetchOn.contains($0.id) }
        for (index, transfer) in sends.enumerated() {
            progress = "Sending \(index + 1) of \(sends.count): \(transfer.file.relative)"
            guard let entry = assets.entries.first(where: { $0.kind == transfer.file.kind && $0.relative == transfer.file.relative }),
                  let url = assets.fileURL(for: entry) else { continue }
            do {
                _ = try await pedal.upload(transfer.file.kind, from: url, to: transfer.destination, computerName: ThisComputer.name)
            } catch {
                problems.append("\(transfer.file.relative): \((error as? PedalError)?.message ?? error.localizedDescription)")
            }
        }
        if let folder {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            for (index, transfer) in fetches.enumerated() {
                progress = "Fetching \(index + 1) of \(fetches.count): \(transfer.file.relative)"
                do {
                    try await pedal.download(transfer.file.kind, transfer.file.relative, into: folder, as: transfer.destination)
                } catch {
                    problems.append("\(transfer.file.relative): \((error as? PedalError)?.message ?? error.localizedDescription)")
                }
            }
        }
        if !fetches.isEmpty {
            // A folder that isn't one of the library's own is added, so what was fetched is in ljoss's library.
            if let folder, !assets.folders.contains(where: { $0.standardizedFileURL == folder.standardizedFileURL }) {
                _ = assets.addFolder(folder)
            }
            assets.rescan()
            await assets.scanAtLaunch()
        }
        working = false
        done = true
        await compare(selectAll: false)
        sendOn = []
        fetchOn = []
    }
}

// MARK: - ljoss's old rigs

struct CopyRigsSheet: View {
    let pedal: PedalSession
    @Environment(RigLibrary.self) private var library
    @Environment(AssetLibrary.self) private var assets
    @Environment(\.dismiss) private var dismiss

    @State private var results: [UUID: PedalSession.Migration] = [:]
    @State private var working: UUID?

    var body: some View {
        NavigationStack {
            Form {
                if library.rigs.isEmpty {
                    Section { Text("ljoss has no rigs of its own to copy.").foregroundStyle(.secondary) }
                }
                ForEach(library.rigs) { rig in
                    Section {
                        let plan = RigMigration.plan(rig, local: assets.entries, pedal: [.model: pedal.models, .ir: pedal.irs])
                        HStack {
                            Text(rig.name).font(.headline)
                            Spacer()
                            if working == rig.id {
                                ProgressView().controlSize(.small)
                            } else if let result = results[rig.id], result.error == nil {
                                Label("Copied as \(result.name)", systemImage: "checkmark.circle").foregroundStyle(.green)
                            } else {
                                Button("Copy") { Task { await copy(rig) } }
                                    .disabled(working != nil)
                            }
                        }
                        if let result = results[rig.id], let error = result.error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        if !plan.leftOut.isEmpty {
                            DisclosureGroup("Left out: \(plan.leftOut.count)") {
                                ForEach(plan.leftOut, id: \.self) { Text($0).font(.callout) }
                            }
                        }
                        if !plan.uploads.isEmpty {
                            Text("Sends \(plan.uploads.count) file(s) \(pedal.name) hasn't got.").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Copy ljoss's Rigs to \(pedal.name)")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(minWidth: 520, minHeight: 420)
        .task { await pedal.reloadFiles() }
    }

    private func copy(_ rig: Rig) async {
        working = rig.id
        results[rig.id] = await pedal.migrate(rig, local: assets.entries, fileURL: { assets.fileURL(for: $0) },
                                              computerName: ThisComputer.name)
        working = nil
    }
}
