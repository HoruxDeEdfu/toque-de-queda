<p align="center"><img src="docs/icono.png" width="128" alt="Ícono de Toque de queda"></p>

<h1 align="center">Toque de queda 🌙</h1>

<p align="center">
Control parental para macOS que <b>solo se activa de noche</b>.<br>
Fuera del horario el Mac funciona normal; durante el toque de queda, seguir usándolo requiere <b>tu aprobación desde el celular</b>.
</p>

---

## ¿Para qué sirve?

Para cuando un niño usa **tu misma cuenta del Mac** (y sabe la contraseña) y se queda jugando hasta tarde.
No necesitas crear otro usuario: funciona como un **doble factor que solo existe en el horario que tú elijas**.

- 🕙 **Horarios configurables**: por ejemplo, domingo a jueves de 10:00 p. m. a 6:00 a. m.
- 🔒 **Pantalla de bloqueo** que cubre todo (incluidos juegos en pantalla completa), impide cambiar de app y silencia el audio.
- 🙋 **"Pedir permiso"** (una sola vez por noche): te llega una notificación al celular con **Dar 30 min**, **Hasta mañana** o **Rechazar**.
- 📱 **Bloqueo a pedido** desde el celular, a cualquier hora.
- ✉️ **Correo de respaldo** con enlaces para aprobar.
- 🔑 **PIN de adulto** para desbloquear sin celular ni internet.
- ⏰ **Avisos** 15 minutos y 5 minutos antes del bloqueo ("guarda tu partida"), y conteo regresivo en los últimos 30 segundos.
- 🚨 **Alertas** si alguien detiene el control o falla el PIN varias veces.
- 🛟 **Seguro ante fallas**: si la app falla, el Mac queda *desbloqueado*. Nunca te deja por fuera.

## Cómo funciona

```
 Mac (Toque de queda)  ──notificación──▶  ntfy.sh  ──▶  App ntfy en tu celular
        ▲                                                      │
        └──────────── comando (aprobar / bloquear) ◀───────────┘
```

Las notificaciones y comandos viajan por [ntfy](https://ntfy.sh), un servicio gratuito y de código abierto.
Cada instalación genera nombres de tema aleatorios y difíciles de adivinar, que funcionan como contraseña.

## Requisitos

- macOS 13 o superior (probado en macOS 26).
- Herramientas de línea de comandos de Xcode (para compilar): `xcode-select --install`
- La app **ntfy** en tu celular: [Android (Google Play)](https://play.google.com/store/apps/details?id=io.heckel.ntfy) · [iPhone (App Store)](https://apps.apple.com/app/ntfy/id1625396347)

## Instalación

```bash
git clone https://github.com/HoruxDeEdfu/toque-de-queda.git
cd toque-de-queda
./install.sh
```

Esto compila la app, la instala en **Aplicaciones** como *Toque de queda* y la deja corriendo en segundo plano (arranca sola al iniciar sesión).
Al terminar se abre la ventana de configuración.

## Configuración (primera vez)

1. **Horarios**: elige los días (L M X J V S D) y las horas de inicio y fin. Puedes tener varios horarios.
2. **Celular**: instala ntfy y **escanea el código QR** que muestra la ventana. Se abre ntfy con el tema ya escrito: toca *Suscribirse*.
   - Consejo: en ntfy, abre la suscripción → ⋮ → Configuración y ponle un nombre visible como *Toque de queda 🌙*.
3. **Correo de respaldo** (opcional). Usa un correo personal: algunos correos corporativos abren los enlaces automáticamente para analizarlos.
4. **PIN de adulto**: sirve para entrar a la configuración y desbloquear sin celular.
5. Toca **Enviar notificación de prueba** y luego **Guardar**.

Mientras no exista un PIN, la app **nunca bloquea**.

## Uso diario

Abre la configuración desde el ícono 🌙 de la barra superior, desde Launchpad o con Spotlight ("Toque de queda"). Siempre pide el PIN.

Desde el celular, los botones de las notificaciones envían estos comandos:

| Comando | Qué hace |
|---|---|
| `bloquear` | Bloquea ya, hasta que lo apruebes (aunque no sea la hora) |
| `desbloquear` | Desbloquea hasta que termine el toque de queda actual |
| `dar 30` | Da 30 minutos (o los que indiques) y vuelve a bloquear |
| `cancelar` | Quita el permiso vigente |
| `rechazar` | Rechaza la solicitud y lo avisa en pantalla |
| `estado` | Te responde cómo está el Mac |

También puedes guardar en la pantalla de inicio del celular el enlace para **bloquear ahora** que aparece en la configuración.

## Recuperación

Si algo sale mal, revisa [RECUPERACION.md](RECUPERACION.md). En resumen: botón *Desbloquear* en el celular → enlace del correo → PIN en pantalla → SSH → modo de recuperación de macOS.

## Seguridad y límites (léelo)

- Corre **dentro de tu misma cuenta**. Frena muy bien a un niño que solo quiere seguir jugando, pero **no es infalible** frente a alguien con conocimientos técnicos y la contraseña de administrador (por ejemplo, alguien que lo desinstale desde la Terminal durante el día). Si lo detienen cerca del horario de bloqueo o durante él, te llega una alerta.
- **Cambiar la hora del Mac no sirve** para saltarlo: la app usa la hora del servidor de ntfy.
- La configuración se guarda en `~/Library/Application Support/ToqueDeQueda/` con permisos solo para tu usuario. El PIN se guarda como hash, no en texto plano.
- Quien conozca el nombre de tus temas de ntfy podría enviar comandos. No los compartas. Si crees que se filtraron, usa **Generar nuevo** en la configuración.
- Para más privacidad puedes usar un [servidor ntfy propio](https://docs.ntfy.sh/install/) y cambiar `servidor` en `config.json`.
- ntfy.sh limita los correos por día. Para uso familiar alcanza de sobra.

## Desinstalar

```bash
./desinstalar.sh              # quita todo
./desinstalar.sh --conservar  # quita la app pero guarda tu configuración
```

## Licencia

[MIT](LICENSE)
