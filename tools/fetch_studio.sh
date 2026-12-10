#!/bin/bash
# fetch_studio.sh resolve [channel] [version]   -> prints version-xxxxxxxx
# fetch_studio.sh download <version> <out.zip> [channel]
set -euo pipefail
CS=https://clientsettingscdn.roblox.com/v2/client-version/MacStudio
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
is_live() { [ -z "$1" ] || [ "$(lower "$1")" = live ]; }

case "${1:-}" in
resolve)
  channel=${2:-}; version=${3:-}
  if [ -n "$version" ]; then echo "$version"; exit 0; fi
  url=$CS; is_live "$channel" || url="$CS/channel/$channel"
  curl -fsSL --retry 3 "$url" | python3 -c 'import json,sys; print(json.load(sys.stdin)["clientVersionUpload"])'
  ;;
download)
  version=$2; out=$3; channel=${4:-}
  base=https://setup.rbxcdn.com; is_live "$channel" || base="$base/channel/$(lower "$channel")"
  for u in "$base/mac/arm64/$version-RobloxStudioApp.zip" "$base/mac/$version-RobloxStudioApp.zip"; do
    echo "trying $u" >&2
    if curl -fL --retry 3 -o "$out.part" "$u"; then
      mv "$out.part" "$out"; unzip -tq "$out" >/dev/null; echo "ok $out" >&2; exit 0
    fi
  done
  echo "no Mac Studio build found for $version" >&2; exit 1
  ;;
*) echo "usage: $0 resolve|download ..." >&2; exit 2 ;;
esac
