#!/bin/bash
set -eu
dir=$(mktemp -d /private/tmp/LTSFixture.XXXXXX)
name="${dir##*/}"
trap 'for n in 1 2; do hdiutil detach -quiet "/Volumes/$name.$n" || true; unlink "$dir/$n.dmg" || true; done; rmdir "$dir"' EXIT
for n in 1 2; do
  hdiutil create -quiet -size 64m -fs APFS -volname "$name.$n" "$dir/$n.dmg"
  hdiutil attach -quiet -nobrowse "$dir/$n.dmg"
done
SYNC_FIXTURE_VOLUME="/Volumes/$name.1" SYNC_FIXTURE_VOLUMES="/Volumes/$name.1:/Volumes/$name.2" swift test "$@"
