# Toque de queda: cómo recuperar el acceso

Si la app falla, el Mac queda **desbloqueado**. Estos pasos son para cuando la pantalla
de bloqueo está puesta y no se quita. Van de lo más fácil a lo más drástico.

1. **Celular (ntfy):** toca *Desbloquear* en cualquier notificación, o abre en el navegador
   `https://ntfy.sh/<temaComandos>/publish?message=desbloquear`.
   El tema de comandos está en `~/Library/Application Support/ToqueDeQueda/config.json`
   (clave `temaComandos`). Guarda este enlace en un lugar seguro, **fuera del Mac**.
2. **Correo:** abre el enlace *Hasta mañana* de la solicitud que llegó al correo de respaldo.
3. **PIN de adulto:** escríbelo en el campo de la pantalla de bloqueo. Funciona sin internet.
   Si el Mac se apagó con el bloqueo puesto y arranca sin internet, la pantalla dice
   *Esperando internet para confirmar la hora*: conecta el Wi-Fi o usa el PIN.
4. **SSH** (por ejemplo por Tailscale desde el celular, con Termux):
   ```bash
   launchctl bootout gui/$(id -u)/com.toquedequeda.agente   # lo apaga hasta el próximo inicio de sesión
   ```
   Para quitarlo del todo, ejecuta `desinstalar.sh` desde la carpeta del repositorio.
5. **Último recurso:** arranca en modo de recuperación (mantén presionado el botón de encendido),
   abre *Utilidades → Terminal* y borra:
   ```
   /Volumes/Macintosh HD - Data/Users/<tu-usuario>/Library/LaunchAgents/com.toquedequeda.agente.plist
   ```
   Al reiniciar, la app ya no arrancará.

## Comandos que entiende desde el celular

`bloquear`, `desbloquear`, `dar 30` (minutos), `cancelar`, `rechazar`, `estado`.
