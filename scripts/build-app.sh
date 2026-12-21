#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
swift build -c release
binary_dir="$(swift build -c release --show-bin-path)"
app_path="$project_root/dist/RamCleaner.app"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp "$binary_dir/RamCleaner" "$app_path/Contents/MacOS/RamCleaner"
bash "$project_root/scripts/build-icon.sh"
cp "$project_root/Resources/RamCleaner.icns" "$app_path/Contents/Resources/RamCleaner.icns"
mkdir -p "$app_path/Contents/Resources/Blender"
cp "$project_root/Integrations/Blender/ramcleaner_activity.py" "$project_root/Integrations/Blender/install.py" "$app_path/Contents/Resources/Blender/"
mkdir -p "$app_path/Contents/Resources/Agents"
cp "$project_root/Integrations/Agents/bridge.py" "$project_root/Integrations/Agents/install.py" "$app_path/Contents/Resources/Agents/"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>RamCleaner</string>
    <key>CFBundleIdentifier</key><string>dev.ramcleaner.mac</string>
    <key>CFBundleName</key><string>RamCleaner</string>
    <key>CFBundleDisplayName</key><string>RamCleaner</string>
    <key>CFBundleIconFile</key><string>RamCleaner.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# Sign with a stable identity so Keychain "Always Allow" survives rebuilds.
# Ad-hoc signatures (-) change with every build, which re-triggers the prompt.
sign_identity="${RAMCLEANER_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}"
if [[ -z "$sign_identity" ]]; then
    echo "warning: no Apple Development identity found; using ad-hoc signing (Keychain will re-prompt after each build)" >&2
    sign_identity="-"
fi
codesign --force --sign "$sign_identity" "$app_path"
printf 'Built %s\n' "$app_path"
