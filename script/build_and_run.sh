#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Load optional local overrides (gitignored), e.g. Apple Development signing identity and Bundle ID.
if [[ -f "$ROOT/.env.local" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT/.env.local"
  set +a
fi

APP="${APP_PATH:-$HOME/Applications/轻羽.app}"
BUNDLE_ID="${BUNDLE_ID:-local.plume.app}"
# Default to ad-hoc signing ("-") so open-source users can build without an Apple Developer certificate.
# Set SIGNING_IDENTITY (and optional SIGNING_TEAM_ID) in .env.local to keep macOS TCC permissions across rebuilds.
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
SIGNING_TEAM_ID="${SIGNING_TEAM_ID:-}"
ARCH="${ARCH:-$(uname -m)}"

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/plume.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
BUILD="$STAGE/轻羽.app"
CONTENTS="$BUILD/Contents"
BIN="$CONTENTS/MacOS/Qingyu"
RES="$CONTENTS/Resources"
mkdir -p "$CONTENTS/MacOS" "$RES/.agents/agents"
swiftc -swift-version 5 -target "${ARCH}-apple-macosx26.0" -O -whole-module-optimization "$ROOT"/*.swift -o "$BIN"
cp "$ROOT/qingyu-bar.md" "$RES/.agents/agents/"
cp "$ROOT/轻羽.icns" "$RES/"
cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleName</key><string>轻羽</string>
  <key>CFBundleDisplayName</key><string>轻羽</string>
  <key>CFBundleExecutable</key><string>Qingyu</string>
  <key>CFBundleIconFile</key><string>轻羽.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>轻羽会将语音指令发送给 Antigravity 的 Hydrogen。</string>
  <key>NSScreenCaptureUsageDescription</key><string>轻羽按你的要求将当前屏幕截图发给 Antigravity 的 Hydrogen，用于回答问题、标注或操作。</string>
  <key>NSAccessibilityUsageDescription</key><string>按你的指令点击、滚动和输入，双按 Esc 随时停止。</string>
</dict>
</plist>
PLIST
codesign --force --sign "$SIGNING_IDENTITY" "$BUILD"
if [[ "$SIGNING_IDENTITY" != "-" && -n "$SIGNING_TEAM_ID" ]]; then
  codesign --verify --strict -R="identifier \"${BUNDLE_ID}\" and anchor apple generic and certificate leaf[subject.OU] = \"${SIGNING_TEAM_ID}\"" "$BUILD"
else
  codesign --verify --strict "$BUILD"
fi

# 编译、签名和验证全部成功后才替换正在使用的版本。
for pid in $(pgrep -x Qingyu || true); do
  if [[ "$(ps -p "$pid" -o comm=)" = "$APP/Contents/MacOS/Qingyu" ]]; then kill -TERM "$pid"; fi
done
mkdir -p "$(dirname "$APP")"
ditto "$BUILD" "$APP"
codesign --verify --strict "$APP"
open -n "$APP"
if [[ "${1:-}" = "--verify" ]]; then
  sleep 1
  pgrep -x Qingyu
fi
