#!/bin/bash
set -eu
dir=$(mktemp -d /private/tmp/LTSFixture.XXXXXX)
mount="/Volumes/${dir##*/}"
hdiutil create -quiet -size 64m -fs APFS -volname "${dir##*/}" "$dir/disposable.dmg"
hdiutil attach -quiet -nobrowse "$dir/disposable.dmg"
trap 'hdiutil detach "$mount" && unlink "$dir/disposable.dmg" && rmdir "$dir"' EXIT
SYNC_FIXTURE_VOLUME="$mount" swift test
