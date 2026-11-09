# O6 on vip: ljoss finds the pedal, shows its rig, and follows a press (2026-11-09)

D17's O6 (pedal.project `docs/pedal-owns-state.md`): ljoss stops owning rigs and shows what a pedal is
playing. This is the demo the plan asks for, run against vip from this Mac with the build `Tools/run`
makes (`dea2259` plus the O6 working tree, so the window says `-dirty`; the commit follows).

## What was run

1. `Tools/run` built and opened ljoss. Nothing was typed into it.
   - It found vip over Bonjour (`_pedal._tcp`, `dns-sd -B` shows vip announcing it).
   - It moved the old single-device token to vip, because vip answered `GET /pedal` at the old host
     (`vip`). The keychain now holds that token under vip's pedal id (`43fdbd44-…`). The old `token`
     entry and the `engine.host` preference are gone.
   - It recorded vip in `pedals.known` and selected it.
2. The window showed vip's running rig, read from the engine (`rig.get`), with its bank and position
   from pedald's `hello`.
3. One rig-up event went to pedald (`POST /event {"kind": 1}`): the same event a footswitch sends,
   and the same path through the mapping. Within a second the window showed the new rig, the
   speaker mark moved in the bank list, and the play line said **"Rig up → Standard"**: pedald's
   `action` event, worded as rigpa words it.
4. `Tools/check-device.sh vip 47810 <token> watch 5` subscribed as ljoss does and read the rig. A
   second press arrived as `rig.replaced` by `pedald`. Nothing was changed by the tool itself:
   [check-device-watch.txt](check-device-watch.txt).

![ljoss following vip](ljoss-follows-vip.png)

## What it shows, and doesn't yet

- vip's rigs were all made before templates, so no block on them says `meta.template`. They show as
  **engine blocks**, named by their node types ("NAM + Tone Stack", "Cut"), as they do on rigpa.
  Template blocks, with their names and 0–10 knobs, are covered by the decoder's tests: an old ljoss
  rig, encoded and given the meta O7's encoder will write, decodes back to the same rig.
- The rig is **read only** ("Viewing · editing comes next"). Picking a rig, editing, undo, banks and
  files are O7 and O8.
- The tuner button isn't offered in the pedal window. Today it mounts its node by re-sending ljoss's
  own document, which a viewer must not do. It comes back with editing.
- Only vip was on the network, so several pedals at once were not exercised live. The registry's
  matching rules are in the tests.

## Pressing through the window

Driven through accessibility (`osascript`, System Events, `AXPress`), with no Computer Use grant, and
pictured with `screencapture -l <window id>`:

- Settings opened on the Pedal page: vip's name, address and ports, id, engine, token field, audio and
  cost ([pedal-settings.png](pedal-settings.png)).
- **Found and fixed:** the sidebar had no "Show disconnected" switch and no "Add Pedal…" button. A macOS
  sidebar list draws no section footer, and that is where they were. They are rows now, and Add Pedal…
  opens its sheet, prefilled with `vip.local` ([add-pedal.png](add-pedal.png)). Setting the sheet's
  fields through accessibility doesn't reach SwiftUI's bindings, so a wrong token wasn't tried there.
  `PedalFleet.add` is what moved vip's token, so the path itself has run.
- **Found and fixed:** after a warm switch the toolbar said "Crossfading into the new rig" forever. vip
  reports document `generation` 2 against `target_generation` and `audible_generation` 1, with no
  transition and its one chain at 1. ljoss compared the audible generation with `generation`; it now
  compares it with `target_generation`. The engine's document-level `generation` disagreeing with its
  chain's after a warm switch is namchain's, and is not fixed here.

The three presses (two here, one in an earlier attempt) moved vip from "Test", which isn't in its
library, to Bob and then Standard. It is left playing Standard.

## Checks

- `Tests/run-model-tests.sh`: PASS. The new groups are SSEParser, PedalProtocol (vip's own `hello`),
  causes, the catalogue, the registry, engine events, the decoder (an old rig with meta,
  rigpa's raw nodes, `default-rig.json`, graphs it can't show, the transforms) and the change text.
- `xcodebuild -scheme Ljoss -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`:
  BUILD SUCCEEDED.
- macOS build through `Tools/run`: no warnings in the new or changed files.
