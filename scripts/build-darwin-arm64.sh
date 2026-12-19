#!/usr/bin/env bash
# Build pure-LGPL FFmpeg shared libraries + ffmpeg/ffprobe for macOS arm64.
# Run natively on Apple Silicon macOS with Xcode Command Line Tools, cmake, and pkg-config.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
build_darwin_arm64
