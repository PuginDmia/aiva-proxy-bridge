#!/bin/zsh
# Сборка AIVA Proxy Bridge.app из main.swift. Xcode не нужен — только Command Line Tools.
# Использование: ./build.sh   → соберёт и установит в /Applications
set -e
cd "$(dirname "$0")"

APP="AIVA Proxy Bridge.app"
EXEC="AIVAProxyBridge"
VERSION="1.5.0"
ARCH=$(uname -m)
if [ "$ARCH" = "arm64" ]; then TARGET="aarch64-apple-macos12.0"; else TARGET="x86_64-apple-macos12.0"; fi

echo "Компиляция ($ARCH)..."
swiftc -parse-as-library -target "$TARGET" main.swift -o "$EXEC"

echo "Сборка бандла..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$EXEC" "$APP/Contents/MacOS/$EXEC"
cp ProxyBridge.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>AIVA Proxy Bridge</string>
    <key>CFBundleDisplayName</key>
    <string>AIVA Proxy Bridge</string>
    <key>CFBundleIdentifier</key>
    <string>io.aiva24.proxybridge</string>
    <key>CFBundleExecutable</key>
    <string>$EXEC</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>12.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>прокси-мост от Дмитрия · AIVA24 — бесплатно, MIT</string>
</dict>
</plist>
EOF

echo "Установка..."
pkill -f "$APP" 2>/dev/null || true
sleep 1
if [ -d "/Applications/$APP" ]; then rm -rf "/Applications/$APP"; fi
if cp -R "$APP" /Applications/ 2>/dev/null; then
  echo "OK: /Applications/$APP"
else
  mkdir -p ~/Applications
  rm -rf ~/Applications/"$APP"
  cp -R "$APP" ~/Applications/
  echo "OK: ~/Applications/$APP"
fi
echo "Готово. Запуск: open \"/Applications/$APP\""
