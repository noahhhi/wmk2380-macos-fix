#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$HOME/Library/Application Support/WMK2380"
ICC_DIR="$HOME/Library/ColorSync/Profiles/WMK2380"
AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$AGENTS_DIR/com.local.wmk2380-edid.plist"

mkdir -p "$APP_DIR" "$ICC_DIR" "$AGENTS_DIR" "$HOME/Library/Logs"

echo "==> Generating patched 600-nit P3 EDID & calibrated ICC profile..."
python3 "$REPO_DIR/scripts/build_patches.py" "$@"

echo "==> Compiling Apple Silicon native controller (wmk2380-edid-ctl)..."
swiftc -O "$REPO_DIR/src/wmk2380_ctl.swift" -o "$APP_DIR/wmk2380-edid-ctl"
cp -f "$REPO_DIR/src/wmk2380_ctl.swift" "$APP_DIR/wmk2380_ctl.swift"
cp -f "$REPO_DIR/edid/wmk2380_factory_edid.bin" "$APP_DIR/wmk2380_factory_edid.bin"
cp -f "$REPO_DIR/edid/wmk2380_p3_600nits_bt2020.bin" "$APP_DIR/wmk2380_p3_600nits_bt2020.bin"

echo "==> Installing ColorSync ICC profiles..."
cp -f "$REPO_DIR/profiles/WMK2380_LGD_P3_Generic_D65_Gamma2.2.icc" "$ICC_DIR/"
CAL_ICC="$(ls -t "$REPO_DIR"/profiles/WMK2380_LGD_P3_D65_Gamma2.2_RGB*.icc | head -n 1)"
CAL_ICC_NAME="$(basename "$CAL_ICC")"
cp -f "$CAL_ICC" "$ICC_DIR/$CAL_ICC_NAME"

echo "==> Installing LaunchAgent ($PLIST_PATH)..."
cat <<EOF > "$PLIST_PATH"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.local.wmk2380-edid</string>
    <key>ProgramArguments</key>
    <array>
        <string>$APP_DIR/wmk2380-edid-ctl</string>
        <string>watch</string>
        <string>--sdr-icc</string>
        <string>$ICC_DIR/$CAL_ICC_NAME</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>StandardOutPath</key>
    <string>$HOME/Library/Logs/wmk2380-edid-ctl.log</string>
    <key>StandardErrorPath</key>
    <string>$HOME/Library/Logs/wmk2380-edid-ctl.log</string>
</dict>
</plist>
EOF

plutil -lint "$PLIST_PATH"
launchctl bootout "gui/$(id -u)/com.local.wmk2380-edid" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"

sleep 1
"$APP_DIR/wmk2380-edid-ctl" status --sdr-icc "$ICC_DIR/$CAL_ICC_NAME"
echo "==> Done."
