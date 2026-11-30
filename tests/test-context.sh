#!/bin/bash
# Test suite for the Metal device shared through GstContext
# Usage: ./test-context.sh

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/../build"

export GST_PLUGIN_PATH="${BUILD_DIR}"

echo "=== Device context ==="
if [ -d "/Library/Frameworks/GStreamer.framework" ]; then
    export PKG_CONFIG_PATH="/Library/Frameworks/GStreamer.framework/Libraries/pkgconfig:${PKG_CONFIG_PATH:-}"
fi
BIN="${BUILD_DIR}/test-device-context"
cc "${SCRIPT_DIR}/test-device-context.c" -o "${BIN}" \
    $(pkg-config --cflags --libs gstreamer-1.0) && \
    GST_REGISTRY_FORK=no "${BIN}"
RESULT=$?

echo ""
if [ ${RESULT} -ne 0 ]; then
    echo "=== Results: device context FAILED ==="
    exit 1
fi
echo "=== Results: device context passed ==="
