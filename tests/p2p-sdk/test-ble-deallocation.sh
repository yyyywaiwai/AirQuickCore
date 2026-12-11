#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
sdk="${1:-.build/nearby-sdk-product}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.m" <<'EOF'
#import "internal/platform/implementation/apple/Mediums/BLE/GNCLeaks.h"
#import "internal/platform/implementation/apple/Log/GNCLogger.h"

static NSUInteger warnings;

void GNCLog(const char *fileName, int lineNumber, GNCLogSeverity severity, NSString *format, ...) {
  if (severity == GNCLogSeverityWarning) {
    warnings++;
  }
}

int main(void) {
  @autoreleasepool {
    // A CoreBluetooth teardown can hold the old socket/stream beyond the deadline.
    __attribute__((objc_precise_lifetime)) NSObject *retained = [NSObject new];
    GNCVerifyDealloc(retained, 0.01);
    @autoreleasepool {
      NSObject *released = [NSObject new];
      GNCVerifyDealloc(released, 0.01);
    }

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.2];
    [[NSRunLoop mainRunLoop] runUntilDate:deadline];
    NSCAssert(retained != nil && warnings == 1, @"Only the retained object should warn");
  }
  return 0;
}
EOF
xcrun --sdk macosx clang -fobjc-arc -DDEBUG=1 -framework Foundation -I "$sdk" \
  "$sdk/internal/platform/implementation/apple/Mediums/BLE/GNCLeaks.m" "$tmp/main.m" -o "$tmp/test"
ulimit -c 0
"$tmp/test"
echo 'BLE deallocation check warns without aborting: PASS'
