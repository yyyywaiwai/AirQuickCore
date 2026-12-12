#!/bin/bash
# Reconstruct the pinned, reviewed Nearby source without vendoring the full tree.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor/google-nearby"
TARGET="$ROOT/.build/nearby-sdk-product"
STAMP="$ROOT/.build/nearby-sdk-product.manifest"
SOURCE="${AQ_NEARBY_SOURCE:-$ROOT/.build/nearby-p2p-prototype/nearby}"
MODE="${1:---auto}"
case "$MODE" in --auto|--offline|--online) ;; *) echo 'Usage: prepare-nearby-sdk.sh [--auto|--offline|--online]' >&2; exit 2;; esac
[[ $# -le 1 ]] || { echo 'Too many arguments' >&2; exit 2; }
BASE=b49afe28273ecccb7f6810006acca92a7858e142
TOP="$VENDOR/patches/nearby-cumulative.patch"
PROTO="$VENDOR/patches/protobuf-pac.patch"
FILES="$VENDOR/source-files.sha256"
LINKS="$VENDOR/source-symlinks.tsv"
check_hash() { [[ "$(shasum -a 256 "$1" | awk '{print $1}')" == "$2" ]] || { echo "Hash mismatch: $1" >&2; exit 1; }; }
check_hash "$TOP" ca34e73bbe951cd029786e5080df24e38c3979e11441f5e6550e7f6c1d97c10f
check_hash "$PROTO" 1e406c3b754c03f352cd7c14c17754e6814160aa3d28c06867a94ecd471f9b8b
check_hash "$FILES" bbd14bba768552977575f4077563e3471660911d5c774c8796fa2ed08a006a63
check_hash "$LINKS" 3ead27cda666a395fafcd05f7b070ab3347f092a2a74d7a5e0adc14efc3c34be
mkdir -p "$ROOT/.build"
TMP="$(mktemp -d "$ROOT/.build/.nearby-prepare.XXXXXX")"
trap 'rm -rf -- "$TMP"' EXIT
verify_tree() {
  local tree="$1" files="${2:-$FILES}" links="${3:-$LINKS}"
  (cd "$tree" && shasum -a 256 -c "$files" > "$TMP/checked-files.log") || { echo "Nearby source content verification failed: $tree" >&2; return 1; }
  (cd "$tree" && find . -type f ! -name .DS_Store -print0 | LC_ALL=C sort -z | tr '\0' '\n') > "$TMP/files.actual"
  sed 's/^................................................................  //' "$files" | LC_ALL=C sort > "$TMP/files.expected"
  cmp -s "$TMP/files.expected" "$TMP/files.actual" || { echo "Unexpected or missing Nearby source files: $tree" >&2; return 1; }
  (cd "$tree" && find . -type l -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do printf '%s\t%s\n' "$f" "$(readlink "$f")"; done) > "$TMP/links.actual"
  cmp -s "$links" "$TMP/links.actual" || { echo "Nearby source symlink mismatch: $tree" >&2; return 1; }
}
write_stamp() { mkdir -p "$STAMP"; cp "$FILES" "$STAMP/source-files.sha256"; cp "$LINKS" "$STAMP/source-symlinks.tsv"; }
STALE=0
if [[ -e "$TARGET" ]]; then
  [[ -d "$TARGET" && ! -L "$TARGET" ]] || { echo "Unexpected Nearby target: $TARGET" >&2; exit 1; }
  if verify_tree "$TARGET" 2> "$TMP/verify.err"; then
    write_stamp
    printf 'Verified pinned Nearby source: %s\n' "$TARGET"
    exit 0
  fi
  if [[ -f "$STAMP/source-files.sha256" && -f "$STAMP/source-symlinks.tsv" ]] \
      && verify_tree "$TARGET" "$STAMP/source-files.sha256" "$STAMP/source-symlinks.tsv" 2> "$TMP/verify-stamp.err"; then
    STALE=1
    printf 'Pinned Nearby source changed; rebuilding: %s\n' "$TARGET"
  else
    cat "$TMP/verify.err" >&2
    printf 'Remove it to rebuild: %s\n' "$TARGET" >&2
    exit 1
  fi
fi
if [[ "$MODE" == --auto ]]; then
  if git -C "$SOURCE" cat-file -e "$BASE^{commit}" 2>/dev/null; then MODE=--offline; else MODE=--online; fi
fi
if [[ "$MODE" == --online ]]; then
  git clone --filter=blob:none --no-checkout https://github.com/google/nearby.git "$TMP/source"
  git -C "$TMP/source" checkout --detach "$BASE"
  git -C "$TMP/source" submodule update --init --recursive
  SOURCE="$TMP/source"
fi
git -C "$SOURCE" cat-file -e "$BASE^{commit}" || { echo 'Pinned Nearby commit missing; supply an offline source or use --online' >&2; exit 1; }
mkdir "$TMP/tree"
git -C "$SOURCE" archive --format=tar "$BASE" | tar -xf - -C "$TMP/tree"
while IFS=' ' read -r path revision; do
  [[ "$(git -C "$SOURCE/$path" rev-parse --show-toplevel)" == "$(cd "$SOURCE/$path" && pwd -P)" ]] || { echo "Missing Nearby submodule: $path" >&2; exit 1; }
  git -C "$SOURCE/$path" cat-file -e "$revision^{commit}"
  mkdir -p "$TMP/tree/$path"
  git -C "$SOURCE/$path" archive --format=tar "$revision" | tar -xf - -C "$TMP/tree/$path"
done <<'SUBMODULES'
third_party/json/json bc889afb4c5bf1c0d8ee29ef35eaaf4c8bef8a5d
third_party/protobuf 5a5c44c0cfb4926249e2ae6024acdda513cbd3ff
third_party/smhasher/smhasher 61a0530f28277f2e850bfc39600ce61d02b518de
third_party/ukey2/ukey2 34c625a1476cfe04e5372be9af175fec74b6339b
SUBMODULES
# Git roots are local to this temporary tree, not the parent workspace.
git init -q "$TMP/tree"
git -C "$TMP/tree" apply --check "$TOP"
git -C "$TMP/tree" apply "$TOP"
git init -q "$TMP/tree/third_party/protobuf"
git -C "$TMP/tree/third_party/protobuf" apply --check "$PROTO"
git -C "$TMP/tree/third_party/protobuf" apply "$PROTO"
rm -rf -- "$TMP/tree/.git" "$TMP/tree/third_party/protobuf/.git"
verify_tree "$TMP/tree"
if [[ "$STALE" == 1 ]]; then
  mv "$TARGET" "$TMP/old-tree"
else
  [[ ! -e "$TARGET" ]] || { echo 'Nearby target appeared concurrently; refusing to replace it' >&2; exit 1; }
fi
mv "$TMP/tree" "$TARGET"
write_stamp
printf 'Prepared pinned Nearby source: %s\n' "$TARGET"
