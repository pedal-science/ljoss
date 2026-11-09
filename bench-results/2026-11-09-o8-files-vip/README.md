# O8 on vip: files and migration (2026-11-09)

D17's O8 (pedal.project `docs/pedal-owns-state.md`): ljoss's files reach a pedal, and a pedal's reach
ljoss, compared by content; and ljoss's own old rigs go to a pedal one at a time. Run against vip from
this Mac, ljoss built by `Tools/run` and driven through accessibility, rigpa on this Mac with
`--config .vip/rigpa.json`. Test files were made for it (an existing IR with a byte changed), since the
Mac's library and vip's were already the same but for one IR.

## Compare files

The first launch after this build met vip as a pedal whose files hadn't been compared, and the sheet
came up by itself ([compare.png](compare.png)):

- **Add to vip, 2:** `000 Unsorted/YA AMPG 410 HS 52-CNT.wav`, the one file only the Mac had; and the
  Mac's `ljoss O8 test/Clash.wav`, whose path vip has with other content, so it goes **as
  `Clash (M2).wav`**, named after this computer.
- **Add to ljoss, 2:** vip's `Clash.wav`, coming **as `Clash (vip).wav`**, and `Pedal only.wav`, into
  the folder chosen once (the first library folder, `IRs`), keeping its folder.
- The other 579 files, which both have under the same or other names, are not offered: content decides.

Copy did all four. vip has `Clash.wav` and `Clash (M2).wav`; the Mac has `Clash.wav` and
`Clash (vip).wav`. Nothing was overwritten or deleted, and the sheet said both sides now have the same
files. ljoss rescanned its library afterwards.

## Copy ljoss's rigs

The sheet lists ljoss's old rigs (read, never written) with what each would leave out
([copy-rigs.png](copy-rigs.png)). The three starter rigs leave out 5 to 7 blocks each, since they have
no model chosen and are made of blocks no engine plays. A test rig, "O8 migration test", had a drive,
Black Panel Clean on `000 Unsorted/Deluxe Reverb`, an IR Loader on an IR only the Mac had
(`ljoss O8 test/Migrate only`), and a 24 dB low cut. Copying it:

- left out the drive, and said so;
- found the model on vip by its content;
- uploaded the IR (`PUT … If-None-Match: *`);
- created the rig with `POST /library/rigs {name, document}`, not played. pedald put it after the
  running rig in bank 1. Every node of every block says its template (`amp.cleanblack`, `cab.ir`,
  `eq.lowcut`) and its slot, with Bass 7, the IR's −3 dB and the 24 dB slope carried over.

Picked in ljoss's list, it played. ljoss and rigpa show it the same way: Black Panel Clean (Deluxe
Reverb), IR Loader (Migrate only), Low Cut. [ljoss-migrated.png](ljoss-migrated.png),
[rigpa-migrated.png](rigpa-migrated.png)

## Checks

- `Tests/run-model-tests.sh`: PASS. New groups: FileComparison (content anywhere counts as present; a
  taken path or id keeps both, renamed `(vip)`, `(vip 2)`; unhashed files counted), Migration
  (unplayable blocks, an A/B split, lane pan and a missing file left out and said; a file found by
  content; one to upload; references rewritten; template meta), and Assets (a file read is hashed, an
  unchanged one isn't read again, an entry from before hashes is read once for its hash).
- `xcodebuild … -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`: BUILD SUCCEEDED.

## Left behind, on purpose

The test files stay: `ljoss O8 test/` in the Mac's IR folder and on vip, and the rig "O8 migration
test" on vip and in ljoss's old rigs folder. They are test data.
