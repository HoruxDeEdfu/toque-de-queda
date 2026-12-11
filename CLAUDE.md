# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A macOS "curfew" parental control (Spanish UI, Spanish identifiers). It runs inside the user's own account. During configured hours it covers the screen, and only remote approval through [ntfy](https://ntfy.sh), an emailed link, or an adult PIN lifts it. Outside those hours it does nothing. User-facing text and code identifiers are in Spanish; keep it that way.

## Commands

No package manager, tests, or linter. Everything is plain `swiftc` (Command Line Tools are enough, no Xcode project).

```bash
./install.sh            # compile, build "/Applications/Toque de queda.app", (re)load the LaunchAgent. Safe to rerun; keeps config.
./desinstalar.sh        # remove app + agent + config (--conservar keeps config)

# Type-check / compile only, without installing:
swiftc -O ToqueDeQueda.swift -o /tmp/tq

# Check schedule logic against a throwaway config (no UI, no install):
TOQUE_DIR=/tmp/tqtest /tmp/tq --verificar   # reads $TOQUE_DIR/config.json

# Agent control / logs
launchctl kickstart -k gui/$(id -u)/com.toquedequeda.agente
launchctl bootout   gui/$(id -u)/com.toquedequeda.agente
tail -f ~/Library/Application\ Support/ToqueDeQueda/registro.log
```

To test a lock without waiting for the schedule, send `bloquear` to the command topic: `curl -d bloquear https://ntfy.sh/<temaComandos>`. Then unlock with `desbloquear` or the PIN. Locking takes over the whole screen, so don't trigger it on the user's machine without asking.

## Architecture

Everything lives in `ToqueDeQueda.swift`, a single file compiled as the main file (top-level code at the bottom). `icono.swift` only generates the `.iconset` at install time.

**Two process modes, one binary.** The startup code at the bottom of the file branches on argv:
- `--agente`: the long-running watcher, started by the LaunchAgent (`KeepAlive`, so it restarts if killed). It runs as an accessory app (no Dock icon, 🌙 status item).
- No flag (the user opened the `.app` from Launchpad or Spotlight): it makes sure the agent is loaded and running (`launchctl bootstrap`/`kickstart`), posts the `com.toquedequeda.abrirConfiguracion` distributed notification, then exits. It never becomes a second watcher. The agent also opens settings through `applicationShouldHandleReopen`.
- `--verificar`: prints the schedule and state, then exits.

**State and decision loop (`App`).** `tick()` runs every second. Its timer is added to `RunLoop` `.common` mode on purpose, so a modal dialog (the PIN prompt) can't freeze locking. The lock decision is `debeBloquear()`:
`activo && !(aprobadoHasta > ahora) && (esperandoHora || bloqueoManual || agenda.finActual(ahora) != nil)`.
`esperandoHora` is fail-closed on purpose: if `estado.bloqueoEnCurso` was set when the agent died (forced power-off, kill) and the clock isn't trusted yet, it stays locked until the server time arrives or the PIN is used. `bloquear` (`bloquearYa()`) inside a window only clears `aprobadoHasta`, so the schedule lifts it at the window's end; outside a window it sets `bloqueoManual`.
`activo` means a PIN exists. With no PIN the app never locks, so a half-finished setup can't lock anyone out. The app is fail-open by design: if it crashes or stops, the Mac is unlocked.

**Persistence.** Files live in `~/Library/Application Support/ToqueDeQueda/` (overridable with `TOQUE_DIR`), mode 0600:
- `config.json` (`Config`): schedules, ntfy server and topics, email, PIN SHA-256, apps to close, mute.
- `config.json` also holds optional kid-facing texts (`textoBloqueo`, `textoAviso` with `{minutos}`, `textoRechazo`, `textoCuenta` with `{segundos}`); nil means the default. Pre-lock warnings: `avisosAntes` (minutes), `cuentaRegresiva` (seconds, 0 = off), `estiloAviso` (`notificacion`/`pantalla`), `duracionAviso`. When `avisosAntes`/`cuentaRegresiva` are nil they're derived from the legacy `avisosSegundos`.
- `estado.json` (`Estado`): `aprobadoHasta`, `bloqueoManual`, `bloqueoEnCurso`, the last trusted time (`horaConfiable`/`monoConfiable`/`arranqueConfiable`), and the last ntfy message id/time, which keeps commands from being replayed.
- `guardar` writes through `escribirEnDisco` (temp file + `F_FULLFSYNC` + rename), so a forced power-off right after a change doesn't lose it.

**Schedule (`Agenda`).** Day codes are `dom…sab`, normalized without accents. When `hasta <= desde` the window runs overnight: `finActual` checks today's window and yesterday's overnight window. Approving with `desbloquear` sets `aprobadoHasta` to the end of the current window.

**Trusted time (`Reloj`).** The stream's `Date` header and the `open`/`keepalive` events sync the clock, and time then advances with `CLOCK_MONOTONIC`, so changing the Mac's clock doesn't bypass the lock. The last trusted time is saved (at most every 5 min) with the monotonic value and `kern.bootsessionuuid`: an agent restart within the same boot is trusted immediately; after a reboot it's only a floor (saved time + uptime), and otherwise it falls back to the local clock.

**ntfy protocol.** There are two random, hard-to-guess topics. Their secrecy is the only authentication.
- `temaAlertas`: Mac → phone. JSON publish to the server root, with `http` action buttons (max 3) and `icon` (`iconoNtfy`, the public `docs/icono.png` raw GitHub URL — moving or renaming that file breaks it) that POST a command to `temaComandos`. With `email` set, ntfy also emails it, and the message gets `…/publish?message=<cmd>` GET links appended.
- `temaComandos`: phone → Mac, read through one long-lived `Suscripcion` stream (`/json?since=<lastId>`, reconnects with backoff on error or wake). Don't go back to polling: ntfy.sh rate-limits to about 1 request per 5 s per IP, and every 4 s polling ran out the limit and made publishes fail with 429. Commands older than 15 min are ignored. Commands: `bloquear`, `desbloquear`, `dar N`, `cancelar`, `rechazar`, `estado`.
- ntfy.sh allows only 5 emails per day per IP. When a publish with `email` gets 429/400, `enviar` resends it without the email so the push still arrives.
- Acknowledgements use priority 1 (silent). Kid requests and tamper alerts use 4–5.

**Lock UI.** One borderless `VentanaBloqueo` per screen at `CGShieldingWindowLevel`, plus kiosk `presentationOptions`: no app switching, no force quit, no logout, Dock and menu bar hidden. While locked the activation policy switches to `.regular`, and back to `.accessory` afterwards. While locked it also re-mutes audio every 10 ticks. A SIGTERM handler sends a "Control detenido" alert when the stop happens near or during curfew.

**Settings UI.** SwiftUI (`VistaConfig` / `ModeloConfig`) hosted in an `NSWindow` through `NSHostingView`, and PIN-gated after first run. It's a sidebar of `Seccion`s (System Settings style); schedules are `TarjetaHorario` cards (edit inline, duplicate, pause via `Horario.activo == false`, delete). Export writes the saved `config.json` anywhere; import loads a file into the form and only applies it on Guardar (keeps the imported PIN hash unless a new PIN is typed). Validation errors jump to the section at fault. `BarrasFlotantes` forces overlay (auto-hiding) scrollers on every `NSScrollView` in the window, reapplied when the system scroller preference changes. "Probar" for the countdown uses `cuentaDemo`, which `tick()` advances without touching the lock. It shows an `ntfy://ntfy.sh/<temaAlertas>` QR code (CoreImage), which the ntfy Android app opens as a prefilled subscription. "Generar nuevo" rotates both topics and sends a farewell message on the old one.

## Repo conventions

- Published publicly at `HoruxDeEdfu/toque-de-queda` (the user's **personal** GitHub account). The repo pins `credential.https://github.com.username=HoruxDeEdfu`, and commits use the HoruxDeEdfu noreply email. Never push this repo under the work account.
- Never commit a real `config.json`, topic names, PIN hashes, or email addresses.
- Keep `README.md` and `RECUPERACION.md` (recovery steps) in sync when changing commands, paths, the agent label, or install locations.
