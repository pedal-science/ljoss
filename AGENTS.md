# ljoss

A SwiftUI signal-chain designer for guitar, bass and vocal rigs (macOS 27+ and iOS 27+, one
multiplatform target). Since D17 (pedal.project's `docs/pedal-owns-state.md`) it is a **view of
the pedals it finds**: it keeps no rigs of its own, shows the selected pedal's running rig, sends
edits straight to that pedal's `namchaind` and commands to its `pedald`, over WiFi, and is told of
every change and its cause. Its Models & IRs library reaches a pedal through Compare Files…, and
its old rigs through Copy ljoss's Rigs…. Built and checked on the Mac; iOS keeps compiling.

## Build and test

The Xcode project is generated from `project.yml` and not committed.

```sh
xcodegen generate
xcodebuild -project Ljoss.xcodeproj -scheme Ljoss -destination 'platform=macOS' build
./Tests/run-model-tests.sh        # model, geometry, encoder and wire assertions; plain swiftc
Tools/run [--no-launch]           # build this checkout into build/run/, quit any Ljoss, open this build
```

Every build stamps its commit (`-dirty` for uncommitted changes) into the app's Info.plist as
`LjossCommit`; the window shows it under the rig's name and **Ljoss > About Ljoss** shows it too
(`Ljoss/App/BuildInfo.swift`). To hand Rik a build to try, use `Tools/run`: it is the one copy
that is known to be this checkout's code.

Checks that need a real daemon are tools, not tests: `Tools/dump-engine-document.sh`,
`Tools/check-device.sh` and `Tools/check-streaming.sh` (see `docs/ENGINE.md`), and
`Tools/dev-backend` runs namchaind and pedald on this Mac so the app can be pointed at one.
`Tools/export-templates` writes the block templates pedald serves (pedal.project's
`devices/common/rootfs/usr/local/lib/pedald/templates.json`) from `Catalogue/`; run it when a playable
block's name, knobs or mapping changes.

`LJOSS_DEMO=<dir>` (macOS) runs `Ljoss/App/DemoMode.swift`: a scripted, hands-off run that builds the
rig in `<dir>/demo.json`, makes its edits and saves the window after each, touching nothing of the
user's. pedal.science's teaser takes its screenshots this way (`comms/video/README.md`).

## Constraints

- `Model/`, `Catalogue/`, the wire, encoder, decoder and protocol files in `Engine/`, and the
  pure files in `Pedal/` have no SwiftUI (and the engine and pedal files no Network), so they
  compile into the test runner. Keep it so.
- `docs/ARCHITECTURE.md`, `docs/DRAG-ENGINE.md`, `docs/ENGINE.md` and `docs/ASSETS.md`
  record decisions that could have gone the other way. Read the relevant one before
  "simplifying" something.
- The pedal owns rigs, banks, undo and files. Don't give ljoss a copy of a pedal's rigs, a Save
  button, an undo of its own, or a way to delete a file on either side (D17).
- The checkout is `~/code.local/pedal/ljoss`, and the app, the project and the Xcode target are all called Ljoss.

System context (the pedal, how the repos fit together, the plan): `~/code.local/pedal/pedal.project`, starting at its `AGENTS.md` and `docs/working-across-repos.md`.
