#!/bin/bash
# Build the Release AirQuickCore.framework consumed by the tweak package.
set -euo pipefail
cd "$(dirname "$0")/.."
export AQ_CORE_DERIVED_DATA="${AQ_CORE_DERIVED_DATA:-$PWD/.build/core-p2p}"
export AQ_SOURCE_PACKAGES_DIR="${AQ_SOURCE_PACKAGES_DIR:-$AQ_CORE_DERIVED_DATA/SourcePackages}"
mkdir -p "$AQ_CORE_DERIVED_DATA" "$AQ_SOURCE_PACKAGES_DIR"
export AQ_CORE_DERIVED_DATA="$(cd "$AQ_CORE_DERIVED_DATA" && pwd -P)"
export AQ_SOURCE_PACKAGES_DIR="$(cd "$AQ_SOURCE_PACKAGES_DIR" && pwd -P)"
./scripts/resolve-packages.sh "$AQ_SOURCE_PACKAGES_DIR"
# These command-line flags apply to all C/C++/ObjC++ targets and the Swift Clang importer.
xcodebuild -project AirQuickCore.xcodeproj -scheme AirQuickCore -configuration Release \
  -sdk iphoneos -destination "generic/platform=iOS" -derivedDataPath "$AQ_CORE_DERIVED_DATA" -clonedSourcePackagesDirPath "$AQ_SOURCE_PACKAGES_DIR" \
  -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 'ARCHS=arm64 arm64e' ONLY_ACTIVE_ARCH=NO \
  'OTHER_CFLAGS=$(inherited) -DAQ_INGRESS_GATE_EXPERIMENT=1 -DAQ_P2P_GRAPH_READY=1' \
  'OTHER_CPLUSPLUSFLAGS=$(inherited) -DAQ_INGRESS_GATE_EXPERIMENT=1 -DAQ_P2P_GRAPH_READY=1' \
  'OTHER_SWIFT_FLAGS=$(inherited) -Xcc -DAQ_INGRESS_GATE_EXPERIMENT=1 -Xcc -DAQ_P2P_GRAPH_READY=1' clean build 2>&1 | tee "$AQ_CORE_DERIVED_DATA/airquick-xcodebuild.log"
./scripts/audit-p2p-build-flags.py "$AQ_CORE_DERIVED_DATA" "$AQ_CORE_DERIVED_DATA/airquick-xcodebuild.log"
# Detect source-tree changes during compilation before packaging.
./scripts/prepare-nearby-sdk.sh --offline
LOCK=vendor/google-nearby/Package.resolved
RESOLVED=AirQuickCore.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
cmp "$LOCK" "$RESOLVED" || { echo 'SwiftPM changed the pinned consumer lock during build' >&2; exit 1; }
./scripts/verify-swiftpm-lock.sh "$AQ_SOURCE_PACKAGES_DIR"
