import SwiftUI

@main
struct LjossApp: App {
    #if os(macOS)
    /// Only so the local engine's child process is stopped on the way out; see `AppDelegate`.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    @State private var library: RigLibrary
    /// Which rig is on screen. Owned here rather than inside `ContentView` because the
    /// File menu's export needs it too — see `RigSelection`.
    @State private var selection: RigSelection
    /// The File menu's export and how it reports itself, handed to both the window (for the
    /// error) and the commands (for the menu item).
    @State private var exporter: ExportController
    /// Engine state is not rig data: it lives here, beside the library, and never
    /// inside a `Rig`. Writing a generation or a health into the document would
    /// mark every rig modified and thrash the library's autosave.
    @State private var engine: EngineSession
    /// The daemon this app can run itself: a `namchaind` on this Mac, playing a rig through one of
    /// its audio devices. `shared` rather than a new instance, because one daemon per port is the
    /// whole point — see `LocalEngine.shared`.
    @State private var localEngine = LocalEngine.shared
    /// The user's own models and impulse responses, beside the rigs rather than in them:
    /// a rig names a model by the *device's* id, and nothing here is sent anywhere yet.
    @State private var assets: AssetLibrary
    @Environment(\.scenePhase) private var scenePhase

    /// The library, the selection and the exporter are made here rather than with default
    /// values on the properties, because they are one object graph: the exporter is the
    /// selection, and a second `RigSelection` inside the exporter would leave the menu
    /// looking at an empty one while the window showed a rig.
    init() {
        #if os(macOS)
        // The video's scripted run (DemoMode): its own rigs, assets and engine, and the user's
        // left alone. The session is made from the script's settings so the keychain is not read.
        if let demo = DemoMode.current {
            let library = RigLibrary(directory: demo.libraryDirectory)
            let rig = demo.makeRig()
            library.update(rig, touchModified: false)
            let selection = RigSelection(current: rig.id)
            _library = State(initialValue: library)
            _selection = State(initialValue: selection)
            _exporter = State(initialValue: ExportController(selection: selection))
            _engine = State(initialValue: EngineSession(settings: demo.engineSettings))
            _assets = State(initialValue: AssetLibrary(directory: demo.assetsDirectory))
            return
        }
        #endif
        let library = RigLibrary()
        let selection = RigSelection()
        _library = State(initialValue: library)
        _selection = State(initialValue: selection)
        _exporter = State(initialValue: ExportController(selection: selection))
        _engine = State(initialValue: EngineSession())
        _assets = State(initialValue: AssetLibrary())
    }

    /// The pedals ljoss knows and the one it shows (D17, O6). Unused by the scripted run.
    @State private var fleet = PedalFleet()

    /// Whether this run is the video's scripted one, which still owns a rig of its own.
    private var isDemo: Bool {
        #if os(macOS)
        DemoMode.current != nil
        #else
        false
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if isDemo {
                    ContentView(selection: selection)
                        .environment(engine)
                } else {
                    PedalWindow()
                }
            }
            .environment(library)
            .environment(exporter)
            .environment(localEngine)
            .environment(assets)
            .environment(fleet)
            .task {
                #if os(macOS)
                if DemoMode.current != nil {
                    engine.ownsDocument = true
                    await engine.connect()
                    return
                }
                #endif
                // Every known pedal is connected, and the network watched for more. There is no
                // "this computer" pedal any more (D17): the local engine is not started at launch.
                fleet.start()
                // The model folders are scanned for the Models & IRs page, which works with no pedal.
                await assets.scanAtLaunch()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            #if os(macOS)
            // A scripted run is launched in the background: it must not pause its own session.
            if DemoMode.current != nil { return }
            #endif
            if phase != .active {
                // Nothing to poll for while nobody is looking. A pedal that went away meanwhile is
                // noticed on the next call.
                fleet.pause()
            } else {
                fleet.resume()
            }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 820)
        .commands {
            ExportRigCommands(controller: exporter, library: library)
            AboutCommands()
            if !isDemo { PedalCommands(fleet: fleet) }
        }
        #endif
    }
}
