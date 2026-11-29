#!/usr/bin/env bash
# Make the release download: the committed files of HEAD (or <ref>) and a
# VERSION file, as dist/motorstorm-pacific-rift-pc-linux-x86_64.tar.gz. Only
# what git tracks goes in, so nothing of the game can (scripts/check_clean.sh
# guards what git tracks). The download builds the game from the player's own
# copy on its first start (motorstorm-pacific-rift.sh).
#
#   scripts/package.sh [<ref>] [<version>]     default: HEAD, git describe
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SLUG=motorstorm-pacific-rift-pc
REF="${1:-HEAD}"
VERSION="${2:-$(git -C "$ROOT" describe --tags --always "$REF")}"
OUT="$ROOT/dist/$SLUG-linux-x86_64.tar.gz"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$ROOT/dist"
printf '%s\n' "$VERSION" > "$TMP/VERSION"
git -C "$ROOT" archive --format=tar --prefix="$SLUG/" --add-file="$TMP/VERSION" "$REF" | gzip -9 > "$OUT"
(cd "$ROOT/dist" && sha256sum "$(basename "$OUT")" > SHA256SUMS)
echo "$OUT ($VERSION, $(du -h "$OUT" | cut -f1))"
