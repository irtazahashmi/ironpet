#!/bin/bash
# Generates the 60fps 1920x1200 looping macOS desktop hero preview video
# (web/public/videos/intro.mp4) and poster (web/public/videos/intro.jpg)
# using CoreGraphics + AVFoundation (tools/make_hero_preview.swift).
set -euo pipefail
cd "$(dirname "$0")/.."

REPO_ROOT="$(pwd)"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/web/public/videos}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ironpet-hero-preview.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Compiling hero preview renderer..."
swiftc -O "$REPO_ROOT/tools/make_hero_preview.swift" -o "$TMP_DIR/make_hero_preview"

"$TMP_DIR/make_hero_preview" \
  "$REPO_ROOT" \
  "$OUT_DIR/intro.mp4" \
  "$OUT_DIR/intro.jpg"

ls -lh "$OUT_DIR/intro.mp4" "$OUT_DIR/intro.jpg"
