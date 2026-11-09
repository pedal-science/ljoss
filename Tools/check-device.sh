#!/usr/bin/env bash
# Talk to a real namchaind with this app's own client. See Tools/CheckDevice.swift.
#
# usage: check-device.sh [HOST [PORT [TOKEN-FILE [RIG [tuner]]]]]
#        check-device.sh HOST PORT TOKEN-FILE watch [SECONDS]
#
# `watch` changes nothing: it subscribes as ljoss does (D17, O6), reads and decodes what the pedal is
# playing, and prints the events that arrive. Use it on a pedal someone is playing.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${TMPDIR:-/tmp}/rigdesigner-check-device"

host="${1:-127.0.0.1}"
port="${2:-47810}"
token_file="${3:-/tmp/nc/token}"
rig="${4:-gain0}"

[[ -s "$token_file" ]] || { echo "no token at $token_file" >&2; exit 2; }

sources=(
  "$root"/Ljoss/Model/*.swift
  "$root"/Ljoss/Store/RigFactory.swift
  "$root"/Ljoss/Catalogue/Catalogue.swift
  "$root"/Ljoss/Catalogue/CatalogueData.swift
  "$root"/Ljoss/Catalogue/Templates.swift
  "$root"/Ljoss/Engine/EngineDocument.swift
  "$root"/Ljoss/Engine/BlockMapping.swift
  "$root"/Ljoss/Engine/DocumentEncoder.swift
  "$root"/Ljoss/Engine/EngineProtocol.swift
  "$root"/Ljoss/Engine/TunerReading.swift
  "$root"/Ljoss/Engine/EngineFraming.swift
  "$root"/Ljoss/Engine/EngineClient.swift
  "$root"/Ljoss/Engine/EngineEvents.swift
  "$root"/Ljoss/Engine/DocumentDecoder.swift
  "$root"/Ljoss/Pedal/SSEParser.swift
  "$root"/Ljoss/Pedal/PedalProtocol.swift
  "$root"/Ljoss/Pedal/PedalClient.swift
  "$root"/Tools/TestRigs.swift
  "$root"/Tools/CheckDevice.swift
)

needs_build=1
if [[ -x "$out" ]]; then
  needs_build=0
  for source in "${sources[@]}"; do
    [[ "$source" -nt "$out" ]] && { needs_build=1; break; }
  done
fi
(( needs_build )) && swiftc -swift-version 6 -O -o "$out" "${sources[@]}"

# Anything after the rig is passed on: `tuner` mounts the tuner's node the way the panel does.
shift $(( $# < 4 ? $# : 4 ))
"$out" "$host" "$port" "$(cat "$token_file")" "$rig" "$@"
