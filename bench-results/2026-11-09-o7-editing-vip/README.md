# O7 on vip: ljoss edits through the pedal (2026-11-09)

D17's O7 (pedal.project `docs/pedal-owns-state.md`): ljoss edits what the pedal is playing, from the
pedal's own document. The palette is the pedal's blocks, edits go to the engine tagged and guarded,
and rig management, banks and undo go to pedald. Everything here ran against vip from this Mac, with
ljoss built by `Tools/run` and driven through accessibility (an `AXPress`/`AXValue` tool), and rigpa
(on this Mac, `--config .vip/rigpa.json`) reading the same pedal.

## The demo

1. **A rig built in ljoss.** "New Rig" made a rig on the pedal, placed after the running one in its
   bank, and played it. Tapping **Black Panel Clean** in the palette added it and opened its
   inspector, because an amp needs a model. The inspector offered the pedal's own models, and the
   template's three knobs only (bass, mid, treble; no dead gain or presence). Choosing a model sent
   the block: on the pedal, both of its nodes say `meta.template: amp.cleanblack` and their slot, and
   the rig's own `in`/`out` ids were kept. Bass to 7 went as one ramp. An **IR Loader** went in the
   same way. pedald saved each change ("Saved on the pedal") and recorded each as one undo step by
   `ljoss`. [ljoss-built.png](ljoss-built.png)
2. **rigpa shows the same names and knobs.** Its chain editor shows Black Panel Clean (Deluxe
   Reverb) and IR Loader (YA AMPG 410 HS Mix 01), and the amp's page shows Bass at 7, Mid and Treble at 5.
   [rigpa-chain.png](rigpa-chain.png), [rigpa-amp.png](rigpa-amp.png)
3. **Undo on rigpa reverts ljoss's edit.** rigpa's Undo (`--input U`, added for this) took the pedal's
   history from 3 undo steps to 2 with 1 to redo, and ljoss followed at once: the IR Loader gone, one
   block left. ljoss's own Redo and Undo then put it back and took it out again, each one step.
   [ljoss-after-rigpa-undo.png](ljoss-after-rigpa-undo.png)
4. **Reordering a bank changes the footswitch order.** In ljoss's Banks sheet New Rig moved to the
   top of bank 1 (by its Move Up action; a drag does the same) and Save sent it (`PUT /bank`). Two
   rig-up presses then went New Rig → Bob → Standard. [banks.png](banks.png)
5. **Picking a rig plays it.** Picking New Rig in the list moved the pedal to it (`PUT /running`).

## The edit paths, checked against the engine

`Tools/check-streaming.sh` gained a phase that edits the running document as ljoss now does
([check-streaming.txt](check-streaming.txt)):

- the pedal's document decodes and encodes back to itself, so an untouched rig sends nothing;
- a knob turn arrives as ramps tagged with its gesture (`gesture:…`), which pedald groups into one
  undo step;
- switching a block off goes as a `bypass` patch op, not a whole document;
- a structural edit made against a document someone else has changed meanwhile is refused as
  `conflict` (`if_seq`), and ljoss reads the pedal's version again and says so.

The tool had not compiled for a while (`EngineSession` had grown); its source list is fixed.

**Not O7, seen on the way:** the check's older drag phase sometimes reports one crossfade during a
drag of ramps (4 runs of 7), with no `rig.patched` or `rig.replaced` from anyone, and with pedald and
rigpa both stopped. The engine's `last_transitions` names a `crossfade` on the chain. That is the
engine's, and is not fixed here; the run recorded above had none.

## What's hidden or left

- Lane pan, split modes other than Y, the input's knobs and the output's except Level, and a chain's
  Source are not offered while editing a pedal: the engine can't do the first three, and the pedal's
  document has no place for the last.
- The palette is the pedal's 27 templates plus the engine's own palette types (as engine blocks with
  their schema's parameters). ljoss's ~75 other blocks are not offered.
- The tuner is still not offered in the pedal window.
- Edit > Undo and Redo (⌘Z, ⇧⌘Z) are the pedal's; text fields lose their own undo while a pedal is
  being edited.

## Checks

- `Tests/run-model-tests.sh`: PASS, with new groups: templates (the palette, every transform both ways
  at its grid points and inside the engine's range), the encoder (templates as the source, meta
  written, ids kept, a decoded rig encoding back to the same document, a knob being one ramp), rigpa's
  nodes encoding back with their meta and ids, a bypass as a bypass op.
- `xcodebuild … -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`: BUILD SUCCEEDED.
