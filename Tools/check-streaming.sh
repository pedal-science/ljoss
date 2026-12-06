#!/usr/bin/env bash
# Turn knobs on a real namchaind through the app's own EngineSession, and say whether the
# engine ramped them or rebuilt. See Tools/CheckStreaming.swift.
#
# usage: check-streaming.sh [HOST [PORT [TOKEN-FILE]]]
#
# TOKEN-FILE may be a pipe, so a token never touches the disk:
#   check-streaming.sh vip 47810 <(ssh vip sudo -n cat /etc/namchain/token)
#
# Any daemon will do. On a Mac, namchain's tools/macos/run-namchaind.sh is one (it needs
# listen.sh running, and you will hear the test); a daemon on `--backend null` is a paced
# clock with nothing to listen to.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${TMPDIR:-/tmp}/rigdesigner-check-streaming"

host="${1:-127.0.0.1}"
port="${2:-47810}"
token_file="${3:-/tmp/nc/token}"

# -r, not -s: a pipe such as <(ssh host cat token) has no size.
[[ -r "$token_file" ]] || { echo "no token at $token_file" >&2; exit 2; }

sources=(
  "$root"/Ljoss/Model/*.swift
  "$root"/Ljoss/Store/RigFactory.swift
  "$root"/Ljoss/Catalogue/Catalogue.swift
  "$root"/Ljoss/Catalogue/CatalogueData.swift
  "$root"/Ljoss/Engine/EngineDocument.swift
  "$root"/Ljoss/Engine/BlockMapping.swift
  "$root"/Ljoss/Engine/DocumentEncoder.swift
  "$root"/Ljoss/Engine/EngineProtocol.swift
  "$root"/Ljoss/Engine/EngineFraming.swift
  "$root"/Ljoss/Engine/EngineEdits.swift
  "$root"/Ljoss/Engine/LiveParameterEdits.swift
  "$root"/Ljoss/Engine/EngineClient.swift
  "$root"/Ljoss/Engine/EngineSettings.swift
  "$root"/Ljoss/Engine/LocalEnginePlan.swift
  "$root"/Ljoss/Store/AppDirectories.swift
  "$root"/Ljoss/Assets/AssetEntry.swift
  "$root"/Ljoss/Assets/NAMSniff.swift
  "$root"/Ljoss/Engine/EngineLevels.swift
  "$root"/Ljoss/Engine/TunerModel.swift
  "$root"/Ljoss/Engine/TunerReading.swift
  "$root"/Ljoss/Engine/EngineCost.swift
  "$root"/Ljoss/Engine/EngineSession.swift
  "$root"/Ljoss/Engine/EngineEvents.swift
  "$root"/Ljoss/Engine/DocumentDecoder.swift
  "$root"/Ljoss/Catalogue/Templates.swift
  "$root"/Ljoss/Catalogue/NamGear.swift
  "$root"/Ljoss/Pedal/SSEParser.swift
  "$root"/Ljoss/Pedal/PedalProtocol.swift
  "$root"/Ljoss/Pedal/PedalClient.swift
  "$root"/Ljoss/Pedal/KnownPedals.swift
  "$root"/Ljoss/Pedal/PedalSession.swift
  "$root"/Ljoss/Pedal/FileComparison.swift
  "$root"/Ljoss/Pedal/RigMigration.swift
  "$root"/Tools/TestRigs.swift
  "$root"/Tools/CheckStreaming.swift
)

needs_build=1
if [[ -x "$out" ]]; then
  needs_build=0
  for source in "${sources[@]}"; do
    [[ "$source" -nt "$out" ]] && { needs_build=1; break; }
  done
fi
(( needs_build )) && swiftc -swift-version 6 -O -o "$out" "${sources[@]}"

# The token file's path, not its contents: an argument is visible to every process in `ps`.
"$out" "$host" "$port" "$token_file" "${@:4}"
