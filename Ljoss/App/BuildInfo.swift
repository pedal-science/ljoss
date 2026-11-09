import SwiftUI

/// Which commit this copy of the app was built from, so whoever is running it can tell.
///
/// The build writes it into the app's Info.plist as `LjossCommit` (the "Stamp the commit" phase in
/// `project.yml`), after the plist is generated and before the app is signed, on every build:
/// `Tools/run`'s and Xcode's alike. `-dirty` means the checkout had uncommitted changes, so the
/// commit alone doesn't say what was built.
enum BuildInfo {
    static let commit: String = {
        let stamped = Bundle.main.object(forInfoDictionaryKey: "LjossCommit") as? String
        return stamped.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
    }()

    /// What the window shows under the rig's name.
    static var label: String { "ljoss \(commit)" }
}

#if os(macOS)

/// **Ljoss > About Ljoss**, with the commit where the standard panel puts the build number.
struct AboutCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Ljoss") {
                NSApplication.shared.orderFrontStandardAboutPanel(options: [
                    .version: BuildInfo.commit,
                ])
            }
        }
    }
}

#endif

#if os(macOS)

/// **Edit > Undo / Redo**, ⌘Z and ⇧⌘Z: the pedal's own history, which steps back through the latest
/// edits to the running rig whoever made them (D17, O7). Disabled with nothing to undo or no pedal.
struct PedalCommands: Commands {
    let fleet: PedalFleet

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { Task { await fleet.selected?.undo() } }
                .keyboardShortcut("z")
                .disabled(!(fleet.selected?.canUndo ?? false))
            Button("Redo") { Task { await fleet.selected?.redo() } }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!(fleet.selected?.canRedo ?? false))
        }
    }
}

#endif
