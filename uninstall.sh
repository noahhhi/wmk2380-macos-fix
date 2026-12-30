#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$HOME/Library/Application Support/WMK2380"
PLIST_PATH="$HOME/Library/LaunchAgents/com.local.wmk2380-edid.plist"

echo "==> Stopping LaunchAgent..."
launchctl bootout "gui/$(id -u)/com.local.wmk2380-edid" 2>/dev/null || true
rm -f "$PLIST_PATH"

if [ -x "$APP_DIR/wmk2380-edid-ctl" ]; then
    echo "==> Restoring factory EDID..."
    "$APP_DIR/wmk2380-edid-ctl" restore || true
fi

echo "==> Uninstalled LaunchAgent and restored factory EDID."
