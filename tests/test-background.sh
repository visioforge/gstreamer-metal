#!/bin/bash
# Test suite for the last picture repeated in the background
# Usage: ./test-background.sh

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/../build"

export GST_PLUGIN_PATH="${BUILD_DIR}"

echo "=== Background ==="
if [ -d "/Library/Frameworks/GStreamer.framework" ]; then
    export PKG_CONFIG_PATH="/Library/Frameworks/GStreamer.framework/Libraries/pkgconfig:${PKG_CONFIG_PATH:-}"
fi
BIN="${BUILD_DIR}/test-background"
cc -fobjc-arc "${SCRIPT_DIR}/test-background.m" -o "${BIN}" \
    $(pkg-config --cflags --libs gstreamer-check-1.0 gstreamer-video-1.0 gstreamer-1.0) \
    -framework Foundation -framework CoreGraphics -framework ImageIO -framework Metal && \
    GST_REGISTRY_FORK=no "${BIN}"
RESULT=$?

echo ""
if [ ${RESULT} -ne 0 ]; then
    echo "=== Results: background FAILED ==="
    exit 1
fi
echo "=== Results: background passed ==="
