// Toque de queda para macOS
// Bloquea el Mac en los horarios configurados (o a pedido desde el celular) y solo se
// levanta con aprobación remota (app ntfy en el celular o enlace en el correo) o con
// el PIN de adulto. Si la app falla, el Mac queda DESBLOQUEADO (nunca te deja por fuera).
import AppKit
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation
import SwiftUI
import UserNotifications

// MARK: - Rutas y utilidades

let dirSoporte: URL = {
    if let d = ProcessInfo.processInfo.environment["TOQUE_DIR"] { return URL(fileURLWithPath: d, isDirectory: true) }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ToqueDeQueda", isDirectory: true)
}()
let urlConfig = dirSoporte.appendingPathComponent("config.json")
let urlEstado = dirSoporte.appendingPathComponent("estado.json")
let etiquetaAgente = "com.toquedequeda.agente"
let notifAbrir = Notification.Name("com.toquedequeda.abrirConfiguracion")

func log(_ s: String) { FileHandle.standardError.write(Data("[\(Date())] \(s)\n".utf8)) }

let fechaHTTP: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "GMT")
    f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return f
}()
let formatoHora: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "es_CO")
    f.dateFormat = "h:mm a"
    return f
}()
let formato24: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm"
    return f
}()
func hora(_ d: Date) -> String { formatoHora.string(from: d) }
func hashPIN(_ pin: String) -> String {
    SHA256.hash(data: Data(pin.utf8)).map { String(format: "%02x", $0) }.joined()
}
/// Nombre legible pero imposible de adivinar (~79 bits), p. ej. "toque-de-queda-k7m2-p9xq-4tzb-h3nd".
func temaAleatorio(_ prefijo: String) -> String {
    let letras = Array("abcdefghjkmnpqrstuvwxyz23456789")
    return prefijo + (0..<4).map { _ in String((0..<4).map { _ in letras.randomElement()! }) }
        .joined(separator: "-")
}

// MARK: - Modelos

struct Horario: Codable {
    var dias: [String]   // "lun","mar","mie","jue","vie","sab","dom"
    var desde: String    // "22:00"
    var hasta: String    // "06:00" (si es menor que "desde", termina al día siguiente)
}

struct Config: Codable {
    var servidor = "https://ntfy.sh"
    var temaAlertas = temaAleatorio("toque-de-queda-")
    var temaComandos = temaAleatorio("toque-de-queda-cmd-")
    var correo: String?
    var nombreEquipo = Host.current().localizedName ?? "el Mac"
    var horarios = [
        Horario(dias: ["dom", "lun", "mar", "mie", "jue"], desde: "22:00", hasta: "06:00"),
        Horario(dias: ["vie", "sab"], desde: "23:30", hasta: "07:00"),
    ]
    var pinEmergenciaSHA256 = ""
    var avisosMinutos: [Int]?                  // formato anterior; ya no se usa
    var avisosSegundos: [Int]? = [900, 300, 30]
    var cerrarApps: [String]? = []
    var silenciarAudio: Bool? = true
}

struct Estado: Codable {
    var aprobadoHasta: Date?
    var bloqueoManual = false
    var ultimoId: String?
    var ultimoTiempo: Int?
    /// Ya se usó la única solicitud de permiso de este periodo de bloqueo.
    var solicitudEnviada: Bool?
}

func cargar<T: Decodable>(_ t: T.Type, _ url: URL) -> T? {
    guard let d = try? Data(contentsOf: url) else { return nil }
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    do { return try dec.decode(t, from: d) } catch {
        log("Error leyendo \(url.lastPathComponent): \(error)")
        return nil
    }
}
func guardar<T: Encodable>(_ v: T, _ url: URL) {
    try? FileManager.default.createDirectory(at: dirSoporte, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let d = try? enc.encode(v) {
        try? d.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Reloj que no se deja engañar cambiando la hora del Mac
// Toma la hora del servidor de ntfy y avanza con un reloj monotónico.

final class Reloj {
    private var fechaServidor: Date?
    private var monoEnSync: UInt64 = 0
    private func mono() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }
    func sincronizar(_ d: Date) { fechaServidor = d; monoEnSync = mono() }
    var ahora: Date {
        guard let f = fechaServidor else { return Date() }
        return f.addingTimeInterval(Double(mono() &- monoEnSync) / 1e9)
    }
}

// MARK: - Agenda

let codigosDia = ["dom", "lun", "mar", "mie", "jue", "vie", "sab"]  // orden de Calendar.weekday
func normalizarDia(_ s: String) -> String {
    String(s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased().prefix(3))
}
func minutosDe(_ s: String) -> Int {
    let p = s.split(separator: ":").compactMap { Int($0) }
    return (p.first ?? 0) * 60 + (p.count > 1 ? p[1] : 0)
}

struct Agenda {
    let horarios: [Horario]
    let cal = Calendar.current

    private func incluye(_ h: Horario, _ dia: Date) -> Bool {
        h.dias.map(normalizarDia).contains(codigosDia[cal.component(.weekday, from: dia) - 1])
    }
    private func en(_ dia: Date, _ minutos: Int) -> Date {
        cal.date(byAdding: .minute, value: minutos, to: cal.startOfDay(for: dia))!
    }

    /// Si `ahora` cae dentro de un toque de queda, devuelve cuándo termina.
    func finActual(_ ahora: Date) -> Date? {
        let hoy = cal.startOfDay(for: ahora)
        let ayer = cal.date(byAdding: .day, value: -1, to: hoy)!
        let manana = cal.date(byAdding: .day, value: 1, to: hoy)!
        let m = cal.component(.hour, from: ahora) * 60 + cal.component(.minute, from: ahora)
        var fin: Date?
        for h in horarios {
            let s = minutosDe(h.desde), e = minutosDe(h.hasta)
            var c: Date?
            if s < e {
                if incluye(h, hoy) && m >= s && m < e { c = en(hoy, e) }
            } else if s > e {
                if incluye(h, hoy) && m >= s { c = en(manana, e) }
                else if incluye(h, ayer) && m < e { c = en(hoy, e) }
            }
            if let c = c, fin == nil || c > fin! { fin = c }
        }
        return fin
    }

    func proximoInicio(_ ahora: Date) -> Date? {
        let hoy = cal.startOfDay(for: ahora)
        var mejor: Date?
        for off in 0...7 {
            let dia = cal.date(byAdding: .day, value: off, to: hoy)!
            for h in horarios where incluye(h, dia) && minutosDe(h.desde) != minutosDe(h.hasta) {
                let ini = en(dia, minutosDe(h.desde))
                if ini > ahora, mejor == nil || ini < mejor! { mejor = ini }
            }
        }
        return mejor
    }
}

// MARK: - Ventana de configuración (SwiftUI)

func imagenQR(_ texto: String) -> NSImage? {
    let filtro = CIFilter.qrCodeGenerator()
    filtro.message = Data(texto.utf8)
    filtro.correctionLevel = "M"
    guard let salida = filtro.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
    let rep = NSCIImageRep(ciImage: salida)
    let img = NSImage(size: rep.size)
    img.addRepresentation(rep)
    return img
}

let diasUI: [(String, String)] = [("lun", "L"), ("mar", "M"), ("mie", "X"), ("jue", "J"),
                                   ("vie", "V"), ("sab", "S"), ("dom", "D")]

struct HorarioEdit: Identifiable {
    let id = UUID()
    var dias: Set<String>
    var desde: Date
    var hasta: Date

    init(_ h: Horario) {
        dias = Set(h.dias.map(normalizarDia))
        desde = HorarioEdit.fecha(h.desde)
        hasta = HorarioEdit.fecha(h.hasta)
    }
    init() {
        dias = []
        desde = HorarioEdit.fecha("22:00")
        hasta = HorarioEdit.fecha("06:00")
    }
    static func fecha(_ s: String) -> Date {
        let m = minutosDe(s)
        return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date())!
    }
    var horario: Horario {
        Horario(dias: diasUI.map(\.0).filter { dias.contains($0) },
                desde: formato24.string(from: desde), hasta: formato24.string(from: hasta))
    }
    var resumen: String {
        let nombres = ["lun": "lunes", "mar": "martes", "mie": "miércoles", "jue": "jueves",
                       "vie": "viernes", "sab": "sábado", "dom": "domingo"]
        let lista = diasUI.map(\.0).filter { dias.contains($0) }.compactMap { nombres[$0] }
        if lista.isEmpty { return "Elige al menos un día." }
        let cruza = minutosDe(horario.hasta) <= minutosDe(horario.desde)
        return "Noches de \(lista.joined(separator: ", ")): bloqueado de \(hora(desde)) a \(hora(hasta))"
            + (cruza ? " del día siguiente." : ".")
    }
}

final class ModeloConfig: ObservableObject {
    @Published var horarios: [HorarioEdit]
    @Published var correo: String
    @Published var nombreEquipo: String
    @Published var cerrarApps: String
    @Published var silenciar: Bool
    @Published var pinNuevo = "" { didSet { error = nil } }
    @Published var pinConfirmar = "" { didSet { error = nil } }
    @Published var mostrarPIN = false
    @Published var error: String?
    @Published var aviso: String?
    let primeraVez: Bool
    @Published var temaAlertas: String
    @Published var temaComandos: String
    let servidor: String
    var enlaceBloquear: String { "\(servidor)/\(temaComandos)/publish?message=bloquear" }
    var temaCambiado = false

    func generarTemaNuevo() {
        temaAlertas = temaAleatorio("toque-de-queda-")
        temaComandos = temaAleatorio("toque-de-queda-cmd-")
        temaCambiado = true
        aviso = "Tema nuevo generado. Escanea el QR otra vez y toca Guardar."
    }

    init(_ c: Config, primeraVez: Bool) {
        horarios = c.horarios.map(HorarioEdit.init)
        correo = c.correo ?? ""
        nombreEquipo = c.nombreEquipo
        cerrarApps = (c.cerrarApps ?? []).joined(separator: ", ")
        silenciar = c.silenciarAudio ?? true
        self.primeraVez = primeraVez
        temaAlertas = c.temaAlertas
        temaComandos = c.temaComandos
        servidor = c.servidor
    }

    func binding(_ id: UUID) -> Binding<HorarioEdit> {
        Binding(
            get: { self.horarios.first { $0.id == id } ?? HorarioEdit() },
            set: { nuevo in
                if let i = self.horarios.firstIndex(where: { $0.id == id }) { self.horarios[i] = nuevo }
            })
    }
}

struct FilaHorario: View {
    @Binding var h: HorarioEdit
    var borrar: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(diasUI, id: \.0) { dia in
                    Toggle(dia.1, isOn: Binding(
                        get: { h.dias.contains(dia.0) },
                        set: { on in if on { h.dias.insert(dia.0) } else { h.dias.remove(dia.0) } }))
                        .toggleStyle(.button)
                }
                Spacer()
                Button(role: .destructive, action: borrar) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Quitar este horario")
            }
            HStack {
                DatePicker("Desde", selection: $h.desde, displayedComponents: .hourAndMinute)
                DatePicker("Hasta", selection: $h.hasta, displayedComponents: .hourAndMinute)
            }
            Text(h.resumen).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct VistaConfig: View {
    @ObservedObject var m: ModeloConfig
    var guardar: () -> Void
    var cancelar: () -> Void
    var probar: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if m.primeraVez {
                    Section {
                        Text("Bienvenido. Configura cuándo se bloquea este Mac y cómo te llegan las solicitudes. "
                             + "Fuera de estos horarios el Mac funciona normal.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section("Horarios de bloqueo") {
                    ForEach(m.horarios) { h in
                        FilaHorario(h: m.binding(h.id)) { m.horarios.removeAll { $0.id == h.id } }
                    }
                    Button { m.horarios.append(HorarioEdit()) } label: {
                        Label("Agregar horario", systemImage: "plus")
                    }
                }
                Section("Celular Android (app ntfy)") {
                    HStack(alignment: .top, spacing: 16) {
                        if let qr = imagenQR("ntfy://ntfy.sh/\(m.temaAlertas)") {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 170, height: 170)
                                .padding(8)
                                .background(Color.white)
                                .cornerRadius(8)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("1. Instala **ntfy** desde Google Play.")
                            Text("2. Escanea este código con la cámara del celular y toca el enlace.")
                            Text("3. Se abre ntfy con el tema ya escrito: toca **Suscribirse**.")
                            Text("4. Si la cámara no abre ntfy: en ntfy toca **+** y pega el tema de abajo.")
                                .foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Text(m.temaAlertas).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button("Copiar") { copiar(m.temaAlertas) }
                        Button("Generar nuevo") { m.generarTemaNuevo() }
                            .help("Crea otro nombre de tema. Tendrás que volver a suscribirte en el celular.")
                    }
                    Text("Consejo: en ntfy abre el tema → ⋮ → Configuración y ponle un nombre visible como "
                         + "\"Toque de queda 🌙\". El nombre real del tema debe ser difícil de adivinar.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text("Enlace para bloquear el Mac desde el celular (guárdalo en la pantalla de inicio):")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Text(m.enlaceBloquear).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Copiar") { copiar(m.enlaceBloquear) }
                    }
                    Button("Enviar notificación de prueba", action: probar)
                }
                Section("Correo de respaldo") {
                    TextField("Correo", text: $m.correo, prompt: Text("tu-correo@gmail.com"))
                    Text("Las solicitudes también llegan al correo con enlaces para aprobar. Usa un correo "
                         + "personal: algunos correos de empresa abren los enlaces solos para revisarlos.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Section("Al bloquear") {
                    Toggle("Silenciar el audio", isOn: $m.silenciar)
                    TextField("Apps a cerrar", text: $m.cerrarApps, prompt: Text("Ej.: Steam, Minecraft, Roblox"))
                    TextField("Nombre de este Mac en los avisos", text: $m.nombreEquipo)
                }
                Section(m.primeraVez ? "Crea tu PIN de adulto" : "Cambiar PIN (déjalo vacío para no cambiarlo)") {
                    if m.mostrarPIN {
                        TextField("PIN nuevo (mínimo 4 dígitos)", text: $m.pinNuevo)
                        TextField("Repite el PIN", text: $m.pinConfirmar)
                    } else {
                        SecureField("PIN nuevo (mínimo 4 dígitos)", text: $m.pinNuevo)
                        SecureField("Repite el PIN", text: $m.pinConfirmar)
                    }
                    Toggle(isOn: $m.mostrarPIN) {
                        Label("Mostrar PIN", systemImage: m.mostrarPIN ? "eye" : "eye.slash")
                    }
                    Text("Con el PIN entras a esta configuración y desbloqueas el Mac sin celular ni internet.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)

            HStack {
                if let e = m.error { Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                else if let a = m.aviso { Text(a).foregroundStyle(.secondary) }
                Spacer()
                if !m.primeraVez { Button("Cancelar", action: cancelar).keyboardShortcut(.cancelAction) }
                Button("Guardar", action: guardar).keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 580, height: 720)
    }

    func copiar(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        m.aviso = "Copiado."
    }
}

// MARK: - Ventana de bloqueo (AppKit)

final class VentanaBloqueo: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

func etiqueta(_ t: String, tam: CGFloat, peso: NSFont.Weight = .regular, color: NSColor = .white) -> NSTextField {
    let l = NSTextField(labelWithString: t)
    l.font = .systemFont(ofSize: tam, weight: peso)
    l.textColor = color
    l.alignment = .center
    return l
}

// MARK: - Suscripción a ntfy (flujo JSON de larga duración)

final class Suscripcion: NSObject, URLSessionDataDelegate {
    private var sesion: URLSession!
    private var tarea: URLSessionDataTask?
    private var bufer = Data()
    private var espera: TimeInterval = 2
    private var generacion = 0
    let construirURL: () -> URL?
    let alConectar: (HTTPURLResponse) -> Void
    let alRecibir: ([String: Any]) -> Void

    init(construirURL: @escaping () -> URL?, alConectar: @escaping (HTTPURLResponse) -> Void,
         alRecibir: @escaping ([String: Any]) -> Void) {
        self.construirURL = construirURL
        self.alConectar = alConectar
        self.alRecibir = alRecibir
        super.init()
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 150        // ntfy manda "keepalive" cada ~45 s; si no llega nada, reconecta
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        sesion = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
    }

    func conectar() {
        tarea?.cancel()
        bufer = Data()
        generacion += 1
        guard let url = construirURL() else { return }
        tarea = sesion.dataTask(with: url)
        tarea?.resume()
    }

    func reconectar() {
        espera = 2
        conectar()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let h = response as? HTTPURLResponse {
            alConectar(h)
            if h.statusCode == 200 { espera = 2 } else { log("suscripción: HTTP \(h.statusCode)") }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask === tarea else { return }
        bufer.append(data)
        while let i = bufer.firstIndex(of: 0x0A) {
            let linea = bufer.subdata(in: bufer.startIndex..<i)
            bufer.removeSubrange(bufer.startIndex...i)
            if let obj = try? JSONSerialization.jsonObject(with: linea) as? [String: Any] { alRecibir(obj) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === tarea else { return }
        log("suscripción cerrada (\(error?.localizedDescription ?? "fin")); reintento en \(Int(espera)) s")
        let g = generacion
        DispatchQueue.main.asyncAfter(deadline: .now() + espera) { [weak self] in
            guard let self = self, self.generacion == g else { return }
            self.conectar()
        }
        espera = min(espera * 2, 60)
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    var config: Config
    var estado: Estado
    var agenda: Agenda { Agenda(horarios: config.horarios) }
    let reloj = Reloj()
    let inicio = Int(Date().timeIntervalSince1970)
    let primeraVez: Bool

    var bloqueado = false
    var ventanas: [NSWindow] = []
    var etiquetasEstado: [NSTextField] = []
    var etiquetasHora: [NSTextField] = []
    var mensajeEstado = ""
    var avisosMostrados = Set<String>()
    var panelAviso: NSPanel?
    var etiquetaAviso: NSTextField?
    var cuentaHasta: Date?
    weak var botonPermiso: NSButton?
    var fallosPin = 0
    var pinBloqueadoHasta: Date?
    var estabaSilenciado: Bool?
    var ticks = 0
    var fuenteSenal: DispatchSourceSignal?
    var itemBarra: NSStatusItem?
    var itemEstado: NSMenuItem?
    var ventanaConfig: NSWindow?
    var modeloConfig: ModeloConfig?

    init(config: Config?) {
        primeraVez = config == nil
        self.config = config ?? Config()
        estado = cargar(Estado.self, urlEstado) ?? Estado()
    }

    /// Sin PIN creado no se bloquea nunca: así una instalación a medias no te deja por fuera.
    var activo: Bool { !config.pinEmergenciaSHA256.isEmpty }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configurarSenales()
        crearMenuBarra()
        let centro = UNUserNotificationCenter.current()
        centro.delegate = self
        centro.requestAuthorization(options: [.alert, .sound]) { ok, err in
            log("Permiso de notificaciones: \(ok ? "sí" : "no")\(err.map { " (\($0.localizedDescription))" } ?? "")")
        }
        // En modo .common los temporizadores siguen corriendo aunque haya un diálogo abierto
        // (así nadie evita el bloqueo dejando abierta la ventana del PIN).
        let t1 = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t1, forMode: .common)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(abrirDesdeApp),
            name: notifAbrir, object: nil, suspensionBehavior: .deliverImmediately)
        NotificationCenter.default.addObserver(self, selector: #selector(pantallasCambiaron),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(desperto),
            name: NSWorkspace.didWakeNotification, object: nil)
        if primeraVez {
            mostrarConfiguracion()
        } else if debeBloquear() {
            notificar(titulo: "Control reiniciado",
                      mensaje: "El control de \(config.nombreEquipo) se volvió a iniciar durante un bloqueo.",
                      prioridad: 4, etiquetas: ["warning"])
        }
        suscripcion.conectar()
        tick()
        log("Iniciado")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        bloqueado ? .terminateCancel : .terminateNow
    }

    /// Al abrir la app desde Launchpad, Spotlight o el Dock mientras ya está corriendo.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        abrirConfiguracion()
        return false
    }

    @objc func abrirDesdeApp() { DispatchQueue.main.async { self.abrirConfiguracion() } }

    // MARK: Lógica principal

    func debeBloquear() -> Bool {
        guard activo else { return false }
        let ahora = reloj.ahora
        if let a = estado.aprobadoHasta, a > ahora { return false }
        return estado.bloqueoManual || agenda.finActual(ahora) != nil
    }

    func tick() {
        ticks += 1
        let debe = debeBloquear()
        if debe && !bloqueado { activarBloqueo() } else if !debe && bloqueado { quitarBloqueo() }
        if bloqueado {
            mantenerAlFrente()
            actualizarTextos()
            if ticks % 10 == 0, config.silenciarAudio ?? true { osascript("set volume with output muted") }
        } else if activo {
            revisarAvisos()
        }
        if estado.solicitudEnviada == true, !estado.bloqueoManual, agenda.finActual(reloj.ahora) == nil {
            estado.solicitudEnviada = nil  // terminó el periodo: la próxima vez puede volver a pedir
            guardarEstado()
        }
    }

    func guardarEstado() { guardar(estado, urlEstado) }

    // MARK: Menú de la barra superior

    func crearMenuBarra() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "🌙"
        item.button?.toolTip = "Toque de queda"
        let menu = NSMenu()
        menu.delegate = self
        let est = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        est.isEnabled = false
        menu.addItem(est)
        menu.addItem(.separator())
        let conf = NSMenuItem(title: "Configuración…", action: #selector(abrirConfiguracion), keyEquivalent: "")
        conf.target = self
        menu.addItem(conf)
        let bloq = NSMenuItem(title: "Bloquear ahora", action: #selector(bloquearAhora), keyEquivalent: "")
        bloq.target = self
        menu.addItem(bloq)
        item.menu = menu
        itemBarra = item
        itemEstado = est
    }

    func menuWillOpen(_ menu: NSMenu) {
        itemEstado?.title = activo ? descripcionEstado() : "Sin configurar"
    }

    @objc func bloquearAhora() {
        guard activo else { mostrarConfiguracion(); return }
        estado.bloqueoManual = true
        estado.aprobadoHasta = nil
        guardarEstado()
        tick()
    }

    var pidiendoPIN = false

    @objc func abrirConfiguracion() {
        if bloqueado || pidiendoPIN { return }
        if let w = ventanaConfig { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        if activo {
            pidiendoPIN = true
            let ok = pedirPIN("Configuración del toque de queda")
            pidiendoPIN = false
            if !ok || bloqueado { return }
        }
        mostrarConfiguracion()
    }

    func pedirPIN(_ titulo: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        if let h = pinBloqueadoHasta, h > reloj.ahora {
            let a = NSAlert()
            a.messageText = "Demasiados intentos"
            a.informativeText = "Espera unos minutos antes de volver a intentarlo."
            a.runModal()
            return false
        }
        let a = NSAlert()
        a.messageText = titulo
        a.informativeText = "Escribe el PIN de adulto."
        a.addButton(withTitle: "Continuar")
        a.addButton(withTitle: "Cancelar")
        let campo = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        a.accessoryView = campo
        a.window.initialFirstResponder = campo
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        if verificarPIN(campo.stringValue) { return true }
        let e = NSAlert()
        e.messageText = "PIN incorrecto"
        e.runModal()
        return false
    }

    func verificarPIN(_ pin: String) -> Bool {
        if !pin.isEmpty && hashPIN(pin) == config.pinEmergenciaSHA256.lowercased() {
            fallosPin = 0
            return true
        }
        fallosPin += 1
        if fallosPin >= 5 {
            fallosPin = 0
            pinBloqueadoHasta = reloj.ahora.addingTimeInterval(600)
            notificar(titulo: "Intentos de PIN en \(config.nombreEquipo)",
                      mensaje: "5 intentos fallidos del PIN de adulto. Se bloquearon los intentos por 10 minutos.",
                      prioridad: 4, etiquetas: ["warning"])
        }
        return false
    }

    // MARK: Configuración

    func mostrarConfiguracion() {
        if let w = ventanaConfig { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let modelo = ModeloConfig(config, primeraVez: !activo)
        let vista = VistaConfig(m: modelo,
                                guardar: { [weak self] in self?.guardarConfiguracion() },
                                cancelar: { [weak self] in self?.ventanaConfig?.close() },
                                probar: { [weak self] in self?.enviarPrueba() })
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 720),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Toque de queda"
        w.contentView = NSHostingView(rootView: vista)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        modeloConfig = modelo
        ventanaConfig = w
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ n: Notification) {
        guard (n.object as? NSWindow) === ventanaConfig else { return }
        ventanaConfig = nil
        modeloConfig = nil
        if !bloqueado { NSApp.setActivationPolicy(.accessory) }
    }

    func guardarConfiguracion() {
        guard let m = modeloConfig else { return }
        ventanaConfig?.makeFirstResponder(nil)  // confirma lo que se esté escribiendo
        m.error = nil
        let horarios = m.horarios.map(\.horario)
        if horarios.contains(where: { $0.dias.isEmpty }) { m.error = "Cada horario necesita al menos un día."; return }
        if horarios.contains(where: { $0.desde == $0.hasta }) { m.error = "En un horario, la hora de inicio y fin son iguales."; return }
        let correo = m.correo.trimmingCharacters(in: .whitespaces)
        if !correo.isEmpty && !(correo.contains("@") && correo.contains(".")) { m.error = "El correo no parece válido."; return }
        let cambiaPIN = !m.pinNuevo.isEmpty || m.primeraVez
        if cambiaPIN {
            if m.pinNuevo.count < 4 { m.error = "El PIN debe tener al menos 4 caracteres."; return }
            if m.pinNuevo != m.pinConfirmar { m.error = "Los PIN no coinciden."; return }
        }

        let eraPrimeraVez = !activo
        if m.temaCambiado && !eraPrimeraVez {
            notificar(titulo: "Este tema ya no se usa",
                      mensaje: "El toque de queda de \(config.nombreEquipo) ahora usa otro tema. Escanea el QR nuevo y "
                          + "elimina esta suscripción.", prioridad: 3, etiquetas: ["wave"])
        }
        let temaAnterior = config.temaComandos
        config.temaAlertas = m.temaAlertas
        config.temaComandos = m.temaComandos
        if config.temaComandos != temaAnterior {
            estado.ultimoId = nil
            estado.ultimoTiempo = nil
            guardarEstado()
        }
        config.horarios = horarios
        config.correo = correo.isEmpty ? nil : correo
        let nombre = m.nombreEquipo.trimmingCharacters(in: .whitespaces)
        if !nombre.isEmpty { config.nombreEquipo = nombre }
        config.cerrarApps = m.cerrarApps.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        config.silenciarAudio = m.silenciar
        if cambiaPIN { config.pinEmergenciaSHA256 = hashPIN(m.pinNuevo) }
        guardar(config, urlConfig)
        if config.temaComandos != temaAnterior { suscripcion.reconectar() }
        ventanaConfig?.close()

        let resumen = m.horarios.map(\.resumen).joined(separator: "\n")
        if eraPrimeraVez {
            notificar(titulo: "Toque de queda listo en \(config.nombreEquipo)",
                      mensaje: "\(resumen)\n\nUsa los botones para probar.", prioridad: 3, etiquetas: ["crescent_moon"],
                      acciones: [accion("Bloquear ahora", "bloquear"), accion("Estado", "estado")], correo: true)
        } else {
            notificar(titulo: "Se cambió la configuración de \(config.nombreEquipo)",
                      mensaje: resumen + (cambiaPIN ? "\nTambién se cambió el PIN." : ""),
                      prioridad: 3, etiquetas: ["gear"])
        }
        tick()
    }

    func enviarPrueba() {
        notificar(titulo: "Prueba desde \(config.nombreEquipo)",
                  mensaje: "Si ves esto, las notificaciones funcionan. Toca un botón para probar los comandos.",
                  prioridad: 3, etiquetas: ["tada"],
                  acciones: [accion("Estado", "estado")])
        notificacionMac("🌙 Toque de queda", "Así se verán los avisos de 15 y 5 minutos antes del bloqueo.")
        modeloConfig?.aviso = "Prueba enviada. Revisa el celular y la esquina superior derecha del Mac."
    }

    // MARK: Bloqueo

    func activarBloqueo() {
        bloqueado = true
        mensajeEstado = ""
        ocultarAviso()
        if NSApp.modalWindow != nil { NSApp.abortModal() }
        ventanaConfig?.close()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        crearVentanas()
        aplicarModoKiosco()
        cerrarAppsConfiguradas()
        if config.silenciarAudio ?? true {
            estabaSilenciado = osascript("output muted of (get volume settings)") == "true"
            osascript("set volume with output muted")
        }
        log("Bloqueo activado")
    }

    func quitarBloqueo() {
        bloqueado = false
        NSApp.presentationOptions = []
        ventanas.forEach { $0.orderOut(nil) }
        ventanas = []; etiquetasEstado = []; etiquetasHora = []
        if ventanaConfig == nil { NSApp.setActivationPolicy(.accessory) }
        if estabaSilenciado == false { osascript("set volume without output muted") }
        estabaSilenciado = nil
        log("Bloqueo retirado")
    }

    func aplicarModoKiosco() {
        let opciones: NSApplication.PresentationOptions = [
            .hideDock, .hideMenuBar, .disableProcessSwitching, .disableForceQuit,
            .disableSessionTermination, .disableHideApplication, .disableAppleMenu,
        ]
        if NSApp.presentationOptions != opciones { NSApp.presentationOptions = opciones }
    }

    func mantenerAlFrente() {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        aplicarModoKiosco()
        ventanas.forEach { $0.orderFrontRegardless() }
        if NSApp.keyWindow == nil { ventanas.first?.makeKey() }
    }

    func cerrarAppsConfiguradas() {
        let nombres = Set((config.cerrarApps ?? []).map { $0.lowercased() })
        guard !nombres.isEmpty else { return }
        for app in NSWorkspace.shared.runningApplications {
            if let n = app.localizedName?.lowercased(), nombres.contains(n) { app.terminate() }
        }
    }

    @discardableResult
    func osascript(_ s: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", s]
        let tubo = Pipe()
        p.standardOutput = tubo
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        p.waitUntilExit()
        let d = tubo.fileHandleForReading.readDataToEndOfFile()
        return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    @objc func pantallasCambiaron() { if bloqueado { crearVentanas() } }
    @objc func desperto() { suscripcion.reconectar(); tick() }

    func crearVentanas() {
        ventanas.forEach { $0.orderOut(nil) }
        ventanas = []; etiquetasEstado = []; etiquetasHora = []
        for (i, pantalla) in NSScreen.screens.enumerated() {
            let w = VentanaBloqueo(contentRect: pantalla.frame, styleMask: [.borderless],
                                   backing: .buffered, defer: false)
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.backgroundColor = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.12, alpha: 1)
            w.isOpaque = true
            w.hasShadow = false
            w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: .darkAqua)
            w.contentView = contenido(principal: i == 0)
            w.setFrame(pantalla.frame, display: true)
            w.orderFrontRegardless()
            ventanas.append(w)
        }
        ventanas.first?.makeKeyAndOrderFront(nil)
        ventanas.first?.makeFirstResponder(nil)
        actualizarTextos()
    }

    func contenido(principal: Bool) -> NSView {
        let v = NSView()
        let pila = NSStackView()
        pila.orientation = .vertical
        pila.alignment = .centerX
        pila.spacing = 16
        pila.translatesAutoresizingMaskIntoConstraints = false

        let horaL = etiqueta("", tam: 20, color: NSColor(white: 1, alpha: 0.6))
        let estadoL = etiqueta("", tam: 17, color: NSColor(srgbRed: 1, green: 0.84, blue: 0.5, alpha: 1))
        estadoL.maximumNumberOfLines = 3
        estadoL.lineBreakMode = .byWordWrapping
        estadoL.preferredMaxLayoutWidth = 620
        etiquetasHora.append(horaL)
        etiquetasEstado.append(estadoL)

        pila.addArrangedSubview(etiqueta("🌙", tam: 96))
        pila.addArrangedSubview(etiqueta("Hora de descansar", tam: 44, peso: .bold))
        pila.addArrangedSubview(horaL)
        pila.setCustomSpacing(36, after: horaL)

        if principal {
            let boton = NSButton(title: "Pedir permiso para seguir", target: self, action: #selector(pedirPermiso))
            boton.bezelStyle = .rounded
            boton.controlSize = .large
            botonPermiso = boton
            pila.addArrangedSubview(boton)
            pila.addArrangedSubview(estadoL)
            pila.setCustomSpacing(70, after: estadoL)
            let nota = etiqueta("Desbloqueo de emergencia (adultos)", tam: 12, color: NSColor(white: 1, alpha: 0.3))
            let campo = NSSecureTextField()
            campo.placeholderString = "PIN"
            campo.alignment = .center
            campo.target = self
            campo.action = #selector(probarPin(_:))
            campo.widthAnchor.constraint(equalToConstant: 150).isActive = true
            pila.addArrangedSubview(nota)
            pila.addArrangedSubview(campo)
        } else {
            pila.addArrangedSubview(estadoL)
        }

        v.addSubview(pila)
        NSLayoutConstraint.activate([
            pila.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            pila.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            pila.widthAnchor.constraint(lessThanOrEqualTo: v.widthAnchor, constant: -80),
        ])
        return v
    }

    func actualizarTextos() {
        let ahora = reloj.ahora
        var t = "Son las \(hora(ahora))"
        if estado.bloqueoManual { t += " · Bloqueado por un adulto" }
        else if let fin = agenda.finActual(ahora) { t += " · Se desbloquea a las \(hora(fin))" }
        etiquetasHora.forEach { $0.stringValue = t }
        etiquetasEstado.forEach { $0.stringValue = mensajeEstado }
        botonPermiso?.isEnabled = estado.solicitudEnviada != true
    }

    // MARK: Acciones en la pantalla de bloqueo

    /// Solo se permite UNA solicitud por periodo de bloqueo (se libera cuando termina el toque de queda).
    /// Si no se pudo entregar (sin internet), se devuelve para que se pueda intentar otra vez.
    @objc func pedirPermiso() {
        guard estado.solicitudEnviada != true else {
            mensajeEstado = "Ya usaste tu solicitud de esta noche."
            actualizarTextos()
            return
        }
        let ahora = reloj.ahora
        estado.solicitudEnviada = true
        guardarEstado()
        mensajeEstado = "Enviando solicitud…"
        actualizarTextos()
        notificar(titulo: "Piden más tiempo en \(config.nombreEquipo)",
                  mensaje: "Alguien quiere seguir usando el Mac (\(hora(ahora))). Es su única solicitud de esta noche.",
                  prioridad: 5, etiquetas: ["raising_hand"],
                  acciones: [accion("Dar 30 min", "dar 30"), accion("Hasta mañana", "desbloquear"),
                             accion("Rechazar", "rechazar")],
                  correo: true) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if ok {
                    if self.mensajeEstado == "Enviando solicitud…" {
                        self.mensajeEstado = "Solicitud enviada. La respuesta aparecerá aquí."
                    }
                } else {
                    self.estado.solicitudEnviada = nil
                    self.guardarEstado()
                    self.mensajeEstado = "No se pudo enviar (¿sin internet?). Intenta de nuevo."
                }
                self.actualizarTextos()
            }
        }
    }

    @objc func probarPin(_ campo: NSSecureTextField) {
        let pin = campo.stringValue
        campo.stringValue = ""
        guard !pin.isEmpty else { return }
        let ahora = reloj.ahora
        if let h = pinBloqueadoHasta, h > ahora {
            mensajeEstado = "Demasiados intentos. Espera unos minutos."
        } else if verificarPIN(pin) {
            estado.bloqueoManual = false
            estado.aprobadoHasta = agenda.finActual(ahora)
            guardarEstado()
            notificar(titulo: "Desbloqueo con PIN",
                      mensaje: "\(config.nombreEquipo) se desbloqueó con el PIN de adulto.",
                      prioridad: 4, etiquetas: ["key"])
            tick()
            return
        } else {
            mensajeEstado = pinBloqueadoHasta.map { $0 > ahora } == true
                ? "Demasiados intentos. Espera 10 minutos." : "PIN incorrecto."
        }
        actualizarTextos()
    }

    // MARK: Avisos previos

    func proximoBloqueo(_ ahora: Date) -> Date? {
        var proximo = agenda.proximoInicio(ahora)
        if let a = estado.aprobadoHasta, a > ahora,
           estado.bloqueoManual || agenda.finActual(a) != nil,
           proximo == nil || a < proximo! {
            proximo = a
        }
        return proximo
    }

    /// Avisos antes del bloqueo (segundos antes). Los de 60 s o menos muestran conteo regresivo.
    func revisarAvisos() {
        let ahora = reloj.ahora
        let proximo = proximoBloqueo(ahora)
        // Conteo en curso: se actualiza cada segundo, o se quita si el bloqueo se aplazó (p. ej. le diste permiso).
        if let fin = cuentaHasta {
            if fin != proximo { ocultarAviso() } else { actualizarCuenta(ahora) }
        }
        guard let p = proximo else { return }
        let faltan = p.timeIntervalSince(ahora)
        for seg in config.avisosSegundos ?? [900, 300, 30] {
            let clave = "\(Int(p.timeIntervalSince1970))-\(seg)"
            let enVentana = seg <= 60 ? (faltan <= Double(seg) && faltan > 0)
                                      : (faltan <= Double(seg) && faltan > Double(seg) - 90)
            if enVentana, !avisosMostrados.contains(clave) {
                avisosMostrados.insert(clave)
                if seg <= 60 { mostrarCuenta(hasta: p) } else { mostrarAviso(minutos: (seg + 59) / 60) }
            }
        }
    }

    /// Muestra las notificaciones aunque la app esté "activa".
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// Aviso de 15 y 5 minutos: notificación normal de macOS. Si las notificaciones están desactivadas
    /// para la app (o alguien las apagó), usa el aviso flotante propio para que no se pierda.
    func mostrarAviso(minutos: Int) {
        let centro = UNUserNotificationCenter.current()
        centro.getNotificationSettings { ajustes in
            DispatchQueue.main.async {
                let permitido = ajustes.authorizationStatus == .authorized || ajustes.authorizationStatus == .provisional
                guard permitido, ajustes.alertSetting == .enabled else {
                    self.mostrarPanelAviso(minutos: minutos)
                    return
                }
                self.notificacionMac("🌙 Toque de queda",
                                     "El Mac se bloquea en \(minutos) minutos" + (minutos <= 5 ? ". Guarda tu partida." : "."))
            }
        }
    }

    /// El vigilante (lanzado por launchd) no puede mostrar notificaciones del sistema: macOS las descarta.
    /// Abre otra instancia de la app por LaunchServices en modo "mensajero" para que la publique.
    func notificacionMac(_ titulo: String, _ texto: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", "-g", Bundle.main.bundlePath, "--args", "--notificar", titulo, texto]
        do { try p.run() } catch { log("notificacionMac: \(error.localizedDescription)") }
    }

    func mostrarPanelAviso(minutos: Int) {
        let texto = minutos == 1 ? "en 1 minuto" : "en \(minutos) minutos"
        let extra = minutos <= 5 ? " Guarda tu partida." : ""
        crearPanel(texto: "🌙  El Mac se bloquea \(texto).\(extra)", ancho: 560, alto: 64, tam: 17)
        cuentaHasta = nil
        let panel = panelAviso
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self, weak panel] in
            if self?.panelAviso === panel, self?.cuentaHasta == nil { self?.ocultarAviso() }
        }
    }

    func mostrarCuenta(hasta fin: Date) {
        crearPanel(texto: "", ancho: 460, alto: 96, tam: 30)
        cuentaHasta = fin
        actualizarCuenta(reloj.ahora)
    }

    func actualizarCuenta(_ ahora: Date) {
        guard let fin = cuentaHasta else { return }
        let seg = max(0, Int(fin.timeIntervalSince(ahora).rounded(.up)))
        etiquetaAviso?.stringValue = "🌙  Se bloquea en \(seg) s"
    }

    func ocultarAviso() {
        panelAviso?.orderOut(nil)
        panelAviso = nil
        etiquetaAviso = nil
        cuentaHasta = nil
    }

    func crearPanel(texto: String, ancho: CGFloat, alto: CGFloat, tam: CGFloat) {
        ocultarAviso()
        guard let pantalla = NSScreen.main else { return }
        let marco = NSRect(x: pantalla.frame.midX - ancho / 2, y: pantalla.visibleFrame.maxY - alto - 16,
                           width: ancho, height: alto)
        let p = NSPanel(contentRect: marco, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.ignoresMouseEvents = true
        let fondo = NSView()
        fondo.wantsLayer = true
        fondo.layer?.backgroundColor = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.22, alpha: 0.96).cgColor
        fondo.layer?.cornerRadius = 16
        let l = etiqueta(texto, tam: tam, peso: .semibold)
        l.font = .monospacedDigitSystemFont(ofSize: tam, weight: .semibold)  // los números no "bailan"
        l.translatesAutoresizingMaskIntoConstraints = false
        fondo.addSubview(l)
        NSLayoutConstraint.activate([
            l.centerXAnchor.constraint(equalTo: fondo.centerXAnchor),
            l.centerYAnchor.constraint(equalTo: fondo.centerYAnchor),
        ])
        p.contentView = fondo
        p.orderFrontRegardless()
        panelAviso = p
        etiquetaAviso = l
    }

    // MARK: ntfy (notificaciones y comandos)

    func accion(_ titulo: String, _ cuerpo: String) -> [String: Any] {
        ["action": "http", "label": titulo, "url": "\(config.servidor)/\(config.temaComandos)",
         "method": "POST", "body": cuerpo, "clear": true]
    }

    func notificar(titulo: String, mensaje: String, prioridad: Int = 3, etiquetas: [String] = [],
                   acciones: [[String: Any]] = [], correo: Bool = false, esperar: Bool = false,
                   alTerminar: ((Bool) -> Void)? = nil) {
        var cuerpo: [String: Any] = ["topic": config.temaAlertas, "title": titulo,
                                     "message": mensaje, "priority": prioridad]
        if !etiquetas.isEmpty { cuerpo["tags"] = etiquetas }
        if !acciones.isEmpty { cuerpo["actions"] = acciones }
        if correo, let c = config.correo, !c.isEmpty {
            cuerpo["email"] = c
            let enlaces = acciones.compactMap { a -> String? in
                guard let b = a["body"] as? String, let t = a["label"] as? String,
                      let enc = b.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
                return "\(t): \(config.servidor)/\(config.temaComandos)/publish?message=\(enc)"
            }
            if !enlaces.isEmpty { cuerpo["message"] = mensaje + "\n\n" + enlaces.joined(separator: "\n") }
        }
        let sem = esperar ? DispatchSemaphore(value: 0) : nil
        enviar(cuerpo, reintentos: 2) { ok in alTerminar?(ok); sem?.signal() }
        _ = sem?.wait(timeout: .now() + 4)
    }

    /// Publica en ntfy. Si ntfy rechaza el correo (ntfy.sh permite pocos al día), reenvía sin correo
    /// para que al menos llegue al celular; si es un límite de velocidad, reintenta en unos segundos.
    func enviar(_ cuerpo: [String: Any], reintentos: Int, listo: @escaping (Bool) -> Void) {
        guard let url = URL(string: config.servidor) else { listo(false); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: cuerpo)
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let codigo = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let err = err {
                log("notificar: \(err.localizedDescription)")
            } else if codigo >= 300 {
                let detalle = data.flatMap { String(data: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                log("notificar: HTTP \(codigo) \(detalle)")
                if reintentos > 0 {
                    var otro = cuerpo
                    var demora: TimeInterval = 6
                    if otro["email"] != nil && (codigo == 429 || codigo == 400) {
                        otro["email"] = nil
                        demora = 0
                        log("notificar: reenviando sin correo")
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + demora) {
                        self.enviar(otro, reintentos: reintentos - 1, listo: listo)
                    }
                    return
                }
            }
            listo(err == nil && (200..<300).contains(codigo))
        }.resume()
    }

    // MARK: Comandos desde el celular (una sola conexión abierta con ntfy, sin sondeo)

    lazy var suscripcion = Suscripcion(
        construirURL: { [unowned self] in
            URL(string: "\(self.config.servidor)/\(self.config.temaComandos)/json?since=\(self.estado.ultimoId ?? String(self.inicio))")
        },
        alConectar: { [unowned self] h in
            if let ds = h.value(forHTTPHeaderField: "Date"), let d = fechaHTTP.date(from: ds) { self.reloj.sincronizar(d) }
        },
        alRecibir: { [unowned self] obj in self.procesarEvento(obj) })

    func procesarEvento(_ obj: [String: Any]) {
        let evento = obj["event"] as? String
        guard let t = obj["time"] as? Int else { return }
        if evento == "open" || evento == "keepalive" {
            reloj.sincronizar(Date(timeIntervalSince1970: TimeInterval(t)))  // hora del servidor
            return
        }
        guard evento == "message", let id = obj["id"] as? String else { return }
        if id == estado.ultimoId || t < (estado.ultimoTiempo ?? 0) { return }
        estado.ultimoId = id
        estado.ultimoTiempo = t
        let limite = Int(reloj.ahora.timeIntervalSince1970) - 900  // ignora comandos de hace más de 15 min
        if t >= limite && activo { ejecutar((obj["message"] as? String) ?? "") }
        guardarEstado()
        tick()
    }

    func descripcionEstado() -> String {
        let ahora = reloj.ahora
        var s = bloqueado ? "Bloqueado" : "Desbloqueado"
        if estado.bloqueoManual { s += " (bloqueo manual)" }
        if let a = estado.aprobadoHasta, a > ahora { s += ". Permiso hasta las \(hora(a))" }
        if let fin = agenda.finActual(ahora) { s += ". Toque de queda hasta las \(hora(fin))" }
        else if let p = agenda.proximoInicio(ahora) { s += ". Próximo bloqueo: \(hora(p))" }
        return s + "."
    }

    func ejecutar(_ bruto: String) {
        let partes = bruto.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ").map(String.init)
        guard let cmd = partes.first else { return }
        let ahora = reloj.ahora
        log("Comando: \(bruto)")
        switch cmd {
        case "bloquear":
            estado.bloqueoManual = true
            estado.aprobadoHasta = nil
            mensajeEstado = ""
            notificar(titulo: "Bloqueado", mensaje: "\(config.nombreEquipo) queda bloqueado hasta que lo apruebes.",
                      prioridad: 1, etiquetas: ["lock"], acciones: [accion("Desbloquear", "desbloquear")])
        case "dar":
            let min = max(1, partes.count > 1 ? Int(partes[1]) ?? 30 : 30)
            let hasta = ahora.addingTimeInterval(Double(min * 60))
            estado.aprobadoHasta = hasta
            mensajeEstado = ""
            notificar(titulo: "\(min) minutos concedidos",
                      mensaje: "\(config.nombreEquipo) se vuelve a bloquear a las \(hora(hasta)).",
                      prioridad: 1, etiquetas: ["white_check_mark"], acciones: [accion("Bloquear ya", "cancelar")])
        case "desbloquear":
            estado.bloqueoManual = false
            estado.aprobadoHasta = agenda.finActual(ahora)
            mensajeEstado = ""
            let hasta = estado.aprobadoHasta.map { " hasta las \(hora($0))" } ?? ""
            notificar(titulo: "Desbloqueado", mensaje: "\(config.nombreEquipo) queda libre\(hasta).",
                      prioridad: 1, etiquetas: ["unlock"], acciones: [accion("Bloquear ahora", "bloquear")])
        case "rechazar":
            mensajeEstado = "Tu solicitud fue rechazada. A descansar 😴"
        case "cancelar":
            estado.aprobadoHasta = nil
            notificar(titulo: "Permiso cancelado", mensaje: descripcionEstado(), prioridad: 1)
        case "estado":
            notificar(titulo: "Estado de \(config.nombreEquipo)", mensaje: descripcionEstado(), prioridad: 3,
                      etiquetas: ["information_source"],
                      acciones: [accion("Bloquear ahora", "bloquear"), accion("Desbloquear", "desbloquear")])
        default:
            log("Comando desconocido: \(bruto)")
        }
    }

    // MARK: Señales (avisa si alguien detiene el control)

    func configurarSenales() {
        signal(SIGTERM, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        s.setEventHandler { [weak self] in
            guard let self = self, self.activo else { exit(0) }
            let ahora = self.reloj.ahora
            let cerca = self.agenda.proximoInicio(ahora).map { $0.timeIntervalSince(ahora) < 7200 } ?? false
            if self.bloqueado || cerca || self.estado.bloqueoManual || self.agenda.finActual(ahora) != nil {
                self.notificar(titulo: "Control detenido",
                               mensaje: "El control de \(self.config.nombreEquipo) se detuvo (apagado, cierre de sesión o alguien lo desactivó).",
                               prioridad: 4, etiquetas: ["warning"], esperar: true)
            }
            exit(0)
        }
        s.resume()
        fuenteSenal = s
    }
}

// MARK: - Arranque

let configGuardada = cargar(Config.self, urlConfig)

if CommandLine.arguments.contains("--verificar") {
    guard let config = configGuardada else { print("Sin configurar todavía."); exit(0) }
    let agenda = Agenda(horarios: config.horarios)
    let estado = cargar(Estado.self, urlEstado) ?? Estado()
    let ahora = Date()
    print("Equipo: \(config.nombreEquipo)")
    print("Ahora: \(hora(ahora))")
    if let fin = agenda.finActual(ahora) { print("En toque de queda hasta las \(hora(fin))") }
    else { print("Fuera del toque de queda") }
    if let p = agenda.proximoInicio(ahora) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_CO")
        f.dateFormat = "EEEE d 'a las' h:mm a"
        print("Próximo bloqueo: \(f.string(from: p))")
    }
    print("PIN creado: \(config.pinEmergenciaSHA256.isEmpty ? "no" : "sí")")
    print("Bloqueo manual: \(estado.bloqueoManual ? "sí" : "no")")
    if let a = estado.aprobadoHasta, a > ahora { print("Permiso vigente hasta las \(hora(a))") }
    exit(0)
}

// Abierta a mano (Launchpad, Spotlight, Finder): no es el proceso que vigila.
// Se asegura de que el vigilante esté corriendo, le pide abrir la configuración y se cierra.
if !CommandLine.arguments.contains("--agente") {
    // Abierta por LaunchServices (como app normal): aquí macOS sí muestra la pregunta de permiso
    // de notificaciones. El permiso queda guardado para la app y lo usa también el vigilante.
    let semNotif = DispatchSemaphore(value: 0)
    UNUserNotificationCenter.current().getNotificationSettings { ajustes in
        guard ajustes.authorizationStatus == .notDetermined else { semNotif.signal(); return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, err in
            log("Permiso de notificaciones (app): \(ok ? "sí" : "no")\(err.map { " (\($0.localizedDescription))" } ?? "")")
            semNotif.signal()
        }
    }
    _ = semNotif.wait(timeout: .now() + 60)

    // Modo "mensajero": el vigilante (lanzado por launchd) no puede mostrar notificaciones del sistema,
    // así que abre la app con `open -g … --args --notificar <título> <texto>` y esta instancia la publica.
    if let i = CommandLine.arguments.firstIndex(of: "--notificar"), CommandLine.arguments.count > i + 2 {
        let contenido = UNMutableNotificationContent()
        contenido.title = CommandLine.arguments[i + 1]
        contenido.body = CommandLine.arguments[i + 2]
        contenido.sound = .default
        let semEnvio = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: contenido, trigger: nil)) { err in
            if let err = err, let h = FileHandle(forWritingAtPath: dirSoporte.appendingPathComponent("registro.log").path) {
                h.seekToEndOfFile()
                h.write(Data("[\(Date())] notificación del sistema: \(err.localizedDescription)\n".utf8))
                h.closeFile()
            }
            semEnvio.signal()
        }
        _ = semEnvio.wait(timeout: .now() + 5)
        Thread.sleep(forTimeInterval: 1)
        exit(0)
    }
    let objetivo = "gui/\(getuid())/\(etiquetaAgente)"
    func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
    let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(etiquetaAgente).plist").path
    if launchctl(["print", objetivo]) != 0, FileManager.default.fileExists(atPath: plist) {
        _ = launchctl(["bootstrap", "gui/\(getuid())", plist])  // estaba detenido: lo vuelve a cargar
    }
    _ = launchctl(["kickstart", objetivo])  // no hace nada si ya está corriendo
    Thread.sleep(forTimeInterval: 1.5)
    DistributedNotificationCenter.default().postNotificationName(notifAbrir, object: nil, userInfo: nil,
                                                                 deliverImmediately: true)
    exit(0)
}

let app = NSApplication.shared
let delegado = App(config: configGuardada)
app.delegate = delegado
app.run()
