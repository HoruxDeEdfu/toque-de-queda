#!/bin/bash
# Instala (o actualiza) "Toque de queda" como app en /Applications y la deja vigilando en segundo plano.
# Se puede correr varias veces sin problema.
set -euo pipefail
cd "$(dirname "$0")"
APP="/Applications/Toque de queda.app"
BIN="$APP/Contents/MacOS/ToqueDeQueda"
SUP="$HOME/Library/Application Support/ToqueDeQueda"
LABEL="com.toquedequeda.agente"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Compilando…"
swiftc -O ToqueDeQueda.swift -o "$TMP/ToqueDeQueda"
swiftc -O icono.swift -o "$TMP/icono"
"$TMP/icono" "$TMP/AppIcon.iconset"
iconutil -c icns "$TMP/AppIcon.iconset" -o "$TMP/AppIcon.icns"

echo "Armando la app…"
NUEVA="$TMP/Toque de queda.app"
mkdir -p "$NUEVA/Contents/MacOS" "$NUEVA/Contents/Resources"
cp "$TMP/ToqueDeQueda" "$NUEVA/Contents/MacOS/"
cp "$TMP/AppIcon.icns" "$NUEVA/Contents/Resources/"
cat > "$NUEVA/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.toquedequeda.app</string>
  <key>CFBundleName</key><string>Toque de queda</string>
  <key>CFBundleDisplayName</key><string>Toque de queda</string>
  <key>CFBundleExecutable</key><string>ToqueDeQueda</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PL
codesign --force --sign - "$NUEVA" >/dev/null 2>&1 || true

# Detiene la versión anterior, reemplaza la app y vuelve a arrancar.
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
sleep 1
rm -rf "$APP"
mv "$NUEVA" "$APP"
rm -f "$SUP/ToqueDeQueda"   # binario de la versión sin app
mkdir -p "$SUP" "$HOME/Library/LaunchAgents"

cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>AssociatedBundleIdentifiers</key><array><string>com.toquedequeda.app</string></array>
  <key>ProgramArguments</key><array><string>$BIN</string><string>--agente</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$SUP/registro.log</string>
</dict></plist>
PL
launchctl bootstrap "gui/$(id -u)" "$PLIST"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true

echo "Listo. Ábrela desde Launchpad o Spotlight (\"Toque de queda\"), o con el ícono 🌙 de la barra superior."
"$BIN" --verificar
