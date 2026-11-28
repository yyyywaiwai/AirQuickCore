#!/bin/bash
# Resolve the pinned SwiftPM graph and verify every checkout before compiling.
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: resolve-packages.sh SOURCE_PACKAGES_DIR' >&2; exit 2; }
dir="$1"
mkdir -p "$dir"
dir="$(cd "$dir" && pwd -P)"
cd "$(dirname "$0")/.."
./scripts/prepare-nearby-sdk.sh --auto
xcodegen generate
LOCK=vendor/google-nearby/Package.resolved
[[ "$(shasum -a 256 "$LOCK" | awk '{print $1}')" == e62aab630a47d398c1b64b95f846da76d70f52329e4d3475f3dbf02c460e99c9 ]] || { echo 'Consumer Package.resolved hash mismatch' >&2; exit 1; }
RESOLVED=AirQuickCore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
mkdir -p "$(dirname "$RESOLVED")"
cp "$LOCK" "$RESOLVED"
# Resolve exactly the checked-in consumer lock, then verify every checkout before compilation.
xcodebuild -resolvePackageDependencies -project AirQuickCore.xcodeproj -scheme AirQuickCore \
  -clonedSourcePackagesDirPath "$dir" -disableAutomaticPackageResolution
cmp "$LOCK" "$RESOLVED" || { echo 'SwiftPM changed the pinned consumer lock' >&2; exit 1; }
./scripts/verify-swiftpm-lock.sh "$dir"
