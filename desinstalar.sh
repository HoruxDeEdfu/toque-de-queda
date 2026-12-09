#!/bin/bash
# Quita el Toque de queda por completo. Usa --conservar para dejar la configuración guardada.
LABEL="com.toquedequeda.agente"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "/Applications/Toque de queda.app"
if [ "${1:-}" != "--conservar" ]; then rm -rf "$HOME/Library/Application Support/ToqueDeQueda"; fi
echo "Toque de queda desinstalado."
