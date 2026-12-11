// Toque de queda para macOS
// Bloquea el Mac en los horarios configurados (o a pedido desde el celular) y solo se
// levanta con aprobación remota (app ntfy en el celular o enlace en el correo) o con
// el PIN de adulto. Si la app falla, el Mac queda DESBLOQUEADO (nunca te deja por fuera).
import AppKit
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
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
    var activo: Bool? = nil   // false = en pausa (se conserva pero no bloquea)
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
    /// Mensajes personalizados para quien usa el Mac (vacío o nil = mensaje por defecto).
    var textoBloqueo: String?
    var textoAviso: String?
    var textoRechazo: String?

    /// Avisos previos: minutos antes del bloqueo, conteo regresivo final (segundos, 0 = sin conteo),
    /// estilo ("notificacion" o "pantalla") y cuántos segundos queda visible el mensaje en pantalla.
    var avisosAntes: [Int]?
    var cuentaRegresiva: Int?
    var estiloAviso: String?
    var duracionAviso: Int?
    var textoCuenta: String?

    /// Si nunca se configuraron, se toman del formato anterior (`avisosSegundos`).
    var minutosAviso: [Int] {
        if let a = avisosAntes { return Array(Set(a.filter { $0 > 0 })).sorted(by: >) }
        return (avisosSegundos ?? [900, 300, 30]).filter { $0 > 60 }.map { ($0 + 59) / 60 }.sorted(by: >)
    }
    var segundosCuenta: Int {
        if let c = cuentaRegresiva { return max(0, c) }
        return (avisosSegundos ?? [900, 300, 30]).filter { $0 <= 60 }.max() ?? 0
    }
    var avisoEnPantalla: Bool { estiloAviso == "pantalla" }
    var segundosAvisoVisible: Int { max(3, duracionAviso ?? 20) }
    func mensajeCuenta(segundos: Int) -> String { Config.cuenta(textoCuenta, segundos: segundos) }

    static let cuentaPorDefecto = "Se bloquea en {segundos} s"
    static func cuenta(_ texto: String?, segundos: Int) -> String {
        (limpio(texto) ?? cuentaPorDefecto).replacingOccurrences(of: "{segundos}", with: "\(segundos)")
    }

    static let bloqueoPorDefecto = "Hora de descansar"
    static let avisoPorDefecto = "El Mac se bloquea en {minutos} minutos."
    static let rechazoPorDefecto = "Tu solicitud fue rechazada. A descansar 😴"

    var tituloBloqueo: String { Config.limpio(textoBloqueo) ?? Config.bloqueoPorDefecto }
    var mensajeRechazo: String { Config.limpio(textoRechazo) ?? Config.rechazoPorDefecto }
    /// Aviso antes del bloqueo. `{minutos}` se cambia por los minutos que faltan.
    func mensajeAviso(minutos: Int) -> String { Config.aviso(textoAviso, minutos: minutos) }
    static func aviso(_ texto: String?, minutos: Int) -> String {
        if let t = limpio(texto) { return t.replacingOccurrences(of: "{minutos}", with: "\(minutos)") }
        let cuando = minutos == 1 ? "en 1 minuto" : "en \(minutos) minutos"
        return "El Mac se bloquea \(cuando)." + (minutos <= 5 ? " Guarda tu partida." : "")
    }
    static func limpio(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}

struct Estado: Codable {
    var aprobadoHasta: Date?
    var bloqueoManual = false
    var ultimoId: String?
    var ultimoTiempo: Int?
    /// Ya se usó la única solicitud de permiso de este periodo de bloqueo.
    var solicitudEnviada: Bool?
    /// La pantalla de bloqueo estaba puesta. Si el Mac se apaga así, al volver sigue bloqueado
    /// hasta poder confirmar la hora con el servidor (o hasta que un adulto lo apruebe).
    var bloqueoEnCurso: Bool?
    /// Última hora confiable (del servidor), el reloj monotónico en ese momento y el arranque del Mac.
    var horaConfiable: Date?
    var monoConfiable: UInt64?
    var arranqueConfiable: String?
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
@discardableResult
func guardar<T: Encodable>(_ v: T, _ url: URL) -> Bool {
    try? FileManager.default.createDirectory(at: dirSoporte, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let d = try? enc.encode(v) else { return false }
    if escribirEnDisco(d, url) { return true }
    log("No se pudo guardar \(url.lastPathComponent) de forma segura; se usa escritura normal")
    guard (try? d.write(to: url, options: .atomic)) != nil else { return false }
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    return true
}

/// Escribe y obliga al disco a guardarlo de verdad (F_FULLFSYNC) antes de reemplazar el archivo.
/// Sin esto, un apagado a la fuerza segundos después de un "bloquear" podía perder el cambio.
func escribirEnDisco(_ d: Data, _ url: URL) -> Bool {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp").path
    let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else { return false }
    let escrito = d.withUnsafeBytes { buf -> Bool in
        var hecho = 0
        while hecho < buf.count {
            let n = write(fd, buf.baseAddress! + hecho, buf.count - hecho)
            if n <= 0 { return false }
            hecho += n
        }
        return true
    }
    let sincronizado = escrito && (fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0)
    close(fd)
    guard sincronizado, rename(tmp, url.path) == 0 else { unlink(tmp); return false }
    let dir = open(url.deletingLastPathComponent().path, O_RDONLY)
    if dir >= 0 { _ = fsync(dir); close(dir) }
    return true
}

/// Identificador del arranque actual del Mac: cambia con cada reinicio.
func idArranque() -> String {
    var tam = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &tam, nil, 0) == 0, tam > 0 else { return "" }
    var buf = [CChar](repeating: 0, count: tam)
    guard sysctlbyname("kern.bootsessionuuid", &buf, &tam, nil, 0) == 0 else { return "" }
    return String(cString: buf)
}

// MARK: - Reloj que no se deja engañar cambiando la hora del Mac
// Toma la hora del servidor de ntfy y avanza con un reloj monotónico.

// La última hora confiable se guarda en estado.json: si el agente se reinicia sin que el Mac se haya
// reiniciado, sigue siendo exacta. Tras reiniciar el Mac solo sirve como piso (la hora no puede ser anterior).
final class Reloj {
    private var fechaServidor: Date?
    private var monoEnSync: UInt64 = 0
    private var piso: Date?        // hora confiable previa + tiempo desde el arranque del Mac
    private var monoEnPiso: UInt64 = 0
    func mono() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }
    /// La hora viene del servidor (o de una sincronización previa en este mismo arranque).
    var sincronizado: Bool { fechaServidor != nil }
    func sincronizar(_ d: Date) { fechaServidor = d; monoEnSync = mono() }
    func restaurar(hora: Date, mono m: UInt64, arranque: String) {
        if !arranque.isEmpty && arranque == idArranque() && m <= mono() {
            fechaServidor = hora; monoEnSync = m
        } else {
            // Se reinició el Mac: pasó al menos el tiempo que lleva encendido desde entonces.
            piso = hora.addingTimeInterval(Double(mono()) / 1e9); monoEnPiso = mono()
        }
    }
    var ahora: Date {
        if let f = fechaServidor { return f.addingTimeInterval(Double(mono() &- monoEnSync) / 1e9) }
        let local = Date()
        if let p = piso?.addingTimeInterval(Double(mono() &- monoEnPiso) / 1e9), p > local { return p }
        return local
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
        for h in horarios where h.activo != false {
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
            for h in horarios where h.activo != false && incluye(h, dia) && minutosDe(h.desde) != minutosDe(h.hasta) {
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
    var id = UUID()
    var dias: Set<String>
    var desde: Date
    var hasta: Date
    var activo = true

    init(_ h: Horario) {
        dias = Set(h.dias.map(normalizarDia))
        desde = HorarioEdit.fecha(h.desde)
        hasta = HorarioEdit.fecha(h.hasta)
        activo = h.activo ?? true
    }
    init() {
        dias = Set(diasUI.map(\.0))
        desde = HorarioEdit.fecha("22:00")
        hasta = HorarioEdit.fecha("06:00")
    }
    static func fecha(_ s: String) -> Date {
        let m = minutosDe(s)
        return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date())!
    }
    var horario: Horario {
        Horario(dias: diasUI.map(\.0).filter { dias.contains($0) },
                desde: formato24.string(from: desde), hasta: formato24.string(from: hasta),
                activo: activo ? nil : false)
    }
    var cruza: Bool { minutosDe(horario.hasta) <= minutosDe(horario.desde) }
    var rangoTexto: String { "\(hora(desde)) – \(hora(hasta))" }
    var duracionTexto: String {
        var m = minutosDe(horario.hasta) - minutosDe(horario.desde)
        if m <= 0 { m += 24 * 60 }
        return m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min"
    }
    /// "Todos los días", "Lunes a viernes", "Fines de semana" o la lista de días.
    var diasTexto: String {
        let semana: Set = ["lun", "mar", "mie", "jue", "vie"], finde: Set = ["sab", "dom"]
        if dias.count == 7 { return "Todos los días" }
        if dias == semana { return "Lunes a viernes" }
        if dias == finde { return "Fines de semana" }
        if dias == ["dom", "lun", "mar", "mie", "jue"] { return "Domingo a jueves" }
        if dias.isEmpty { return "Sin días" }
        let cortos = ["lun": "lun", "mar": "mar", "mie": "mié", "jue": "jue", "vie": "vie", "sab": "sáb", "dom": "dom"]
        return diasUI.map(\.0).filter { dias.contains($0) }.compactMap { cortos[$0] }.joined(separator: ", ")
    }
    var resumen: String {
        let nombres = ["lun": "lunes", "mar": "martes", "mie": "miércoles", "jue": "jueves",
                       "vie": "viernes", "sab": "sábado", "dom": "domingo"]
        let lista = diasUI.map(\.0).filter { dias.contains($0) }.compactMap { nombres[$0] }
        if lista.isEmpty { return "Elige al menos un día." }
        return "Noches de \(lista.joined(separator: ", ")): bloqueado de \(hora(desde)) a \(hora(hasta))"
            + (cruza ? " del día siguiente." : ".") + (activo ? "" : " (en pausa)")
    }
}

enum Seccion: String, CaseIterable, Identifiable {
    case general, horarios, celular, correo, alBloquear, avisos, mensajes, pin, copia
    var id: String { rawValue }
    var titulo: String {
        switch self {
        case .general: return "General"
        case .horarios: return "Horarios"
        case .celular: return "Celular"
        case .correo: return "Correo de respaldo"
        case .alBloquear: return "Al bloquear"
        case .avisos: return "Avisos previos"
        case .mensajes: return "Pantalla de bloqueo"
        case .pin: return "PIN de adulto"
        case .copia: return "Copia de seguridad"
        }
    }
    var icono: String {
        switch self {
        case .general: return "gearshape.fill"
        case .horarios: return "moon.stars.fill"
        case .celular: return "iphone"
        case .correo: return "envelope.fill"
        case .alBloquear: return "lock.fill"
        case .avisos: return "bell.badge.fill"
        case .mensajes: return "text.bubble.fill"
        case .pin: return "key.fill"
        case .copia: return "externaldrive.fill"
        }
    }
    var color: Color {
        switch self {
        case .general: return .gray
        case .horarios: return .indigo
        case .celular: return .green
        case .correo: return .blue
        case .alBloquear: return .orange
        case .avisos: return .red
        case .mensajes: return .purple
        case .pin: return Color(red: 0.85, green: 0.62, blue: 0.1)
        case .copia: return .teal
        }
    }
    var descripcion: String {
        switch self {
        case .general: return "Estado del control y nombre de este Mac."
        case .horarios: return "Cuándo se bloquea el Mac. Fuera de estos horarios funciona normal."
        case .celular: return "Los avisos y las solicitudes llegan a la app ntfy del celular."
        case .correo: return "Una copia de las solicitudes por correo, con enlaces para aprobar."
        case .alBloquear: return "Qué pasa en el Mac cuando empieza el bloqueo."
        case .avisos: return "Cuándo y cómo se avisa que el Mac se va a bloquear."
        case .mensajes: return "Lo que ve quien usa el Mac mientras está bloqueado."
        case .pin: return "Con el PIN entras aquí y desbloqueas el Mac sin celular ni internet."
        case .copia: return "Guarda la configuración en un archivo o recupérala al reinstalar."
        }
    }
}

final class ModeloConfig: ObservableObject {
    @Published var seccion: Seccion? = .general
    @Published var horarios: [HorarioEdit] = []
    @Published var editandoHorario: UUID?
    @Published var correo = ""
    @Published var nombreEquipo = ""
    @Published var cerrarApps = ""
    @Published var silenciar = true
    @Published var textoBloqueo = ""
    @Published var textoAviso = ""
    @Published var textoRechazo = ""
    @Published var minutosAviso: [Int] = []
    @Published var nuevoMinuto = 10
    @Published var enPantalla = false
    @Published var duracionAviso = 20
    @Published var cuentaActiva = true
    @Published var segundosCuenta = 30
    @Published var textoCuenta = ""
    @Published var pinNuevo = "" { didSet { error = nil } }
    @Published var pinConfirmar = "" { didSet { error = nil } }
    @Published var mostrarPIN = false
    @Published var error: String?
    @Published var aviso: String?
    @Published var temaAlertas = ""
    @Published var temaComandos = ""
    /// Configuración leída de un archivo, pendiente de Guardar.
    @Published var importado: Config?
    var servidor = "https://ntfy.sh"
    let primeraVez: Bool
    let estadoActual: String
    var temaCambiado = false
    var enlaceBloquear: String { "\(servidor)/\(temaComandos)/publish?message=bloquear" }
    var pinListo: Bool { !primeraVez || !pinNuevo.isEmpty || !(importado?.pinEmergenciaSHA256.isEmpty ?? true) }

    init(_ c: Config, primeraVez: Bool, estadoActual: String) {
        self.primeraVez = primeraVez
        self.estadoActual = estadoActual
        aplicar(c)
    }

    func aplicar(_ c: Config) {
        horarios = c.horarios.map(HorarioEdit.init)
        correo = c.correo ?? ""
        nombreEquipo = c.nombreEquipo
        cerrarApps = (c.cerrarApps ?? []).joined(separator: ", ")
        silenciar = c.silenciarAudio ?? true
        textoBloqueo = c.textoBloqueo ?? ""
        textoAviso = c.textoAviso ?? ""
        textoRechazo = c.textoRechazo ?? ""
        minutosAviso = c.minutosAviso
        enPantalla = c.avisoEnPantalla
        duracionAviso = c.segundosAvisoVisible
        cuentaActiva = c.segundosCuenta > 0
        segundosCuenta = c.segundosCuenta > 0 ? c.segundosCuenta : 30
        textoCuenta = c.textoCuenta ?? ""
        temaAlertas = c.temaAlertas
        temaComandos = c.temaComandos
        servidor = c.servidor
    }

    func importar(_ c: Config) {
        aplicar(c)
        importado = c
        temaCambiado = false
        editandoHorario = nil
        pinNuevo = ""; pinConfirmar = ""
        error = nil
        aviso = "Configuración importada. Revísala y toca Guardar para aplicarla."
    }

    func generarTemaNuevo() {
        temaAlertas = temaAleatorio("toque-de-queda-")
        temaComandos = temaAleatorio("toque-de-queda-cmd-")
        temaCambiado = true
        aviso = "Tema nuevo generado. Escanea el QR otra vez y toca Guardar."
    }

    func agregarAviso() {
        guard !minutosAviso.contains(nuevoMinuto) else { return }
        minutosAviso = (minutosAviso + [nuevoMinuto]).sorted(by: >)
    }

    func agregarHorario() {
        let h = HorarioEdit()
        horarios.append(h)
        editandoHorario = h.id
    }
    func duplicarHorario(_ id: UUID) {
        guard let i = horarios.firstIndex(where: { $0.id == id }) else { return }
        var copia = horarios[i]
        copia.id = UUID()
        horarios.insert(copia, at: i + 1)
        editandoHorario = copia.id
    }
    func borrarHorario(_ id: UUID) {
        horarios.removeAll { $0.id == id }
        if editandoHorario == id { editandoHorario = nil }
    }

    func binding(_ id: UUID) -> Binding<HorarioEdit> {
        Binding(
            get: { self.horarios.first { $0.id == id } ?? HorarioEdit() },
            set: { nuevo in
                if let i = self.horarios.firstIndex(where: { $0.id == id }) { self.horarios[i] = nuevo }
            })
    }
}

/// Ícono de color con bordes redondeados, como en Ajustes del Sistema.
struct IconoSeccion: View {
    var simbolo: String
    var color: Color
    var tam: CGFloat = 22

    var body: some View {
        Image(systemName: simbolo)
            .font(.system(size: tam * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: tam, height: tam)
            .background(RoundedRectangle(cornerRadius: tam * 0.26, style: .continuous).fill(color.gradient))
    }
}

/// Fila de días (L M X J V S D) en modo lectura.
struct FilaDias: View {
    var dias: Set<String>
    var color: Color = .indigo

    var body: some View {
        HStack(spacing: 3) {
            ForEach(diasUI, id: \.0) { dia in
                let on = dias.contains(dia.0)
                Text(dia.1)
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 19, height: 18)
                    .foregroundStyle(on ? Color.white : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(on ? color.opacity(0.9) : Color.primary.opacity(0.07)))
            }
        }
    }
}

/// Horario guardado: tarjeta compacta que se despliega para editar.
struct TarjetaHorario: View {
    @Binding var h: HorarioEdit
    var editando: Bool
    var editar: () -> Void
    var listo: () -> Void
    var duplicar: () -> Void
    var borrar: () -> Void
    @State private var confirmarBorrar = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                IconoSeccion(simbolo: h.activo ? "moon.fill" : "pause.fill",
                             color: h.activo ? .indigo : .gray, tam: 34)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(h.rangoTexto).font(.system(size: 14, weight: .semibold)).monospacedDigit()
                        if h.cruza { Text("día siguiente").font(.caption2).foregroundStyle(.secondary) }
                        if !h.activo {
                            Text("En pausa").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.15)))
                        }
                    }
                    HStack(spacing: 8) {
                        FilaDias(dias: h.dias, color: h.activo ? .indigo : .gray)
                        Text("\(h.diasTexto) · \(h.duracionTexto)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Toggle("Activo", isOn: $h.activo)
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .help(h.activo ? "Activo. Apágalo para pausar este horario sin borrarlo." : "En pausa: no bloquea.")
                if editando {
                    Button("Listo", action: listo).keyboardShortcut(.return, modifiers: [])
                } else {
                    Button("Editar", action: editar)
                }
                Menu {
                    Button { editar() } label: { Label("Editar", systemImage: "pencil") }
                    Button { duplicar() } label: { Label("Duplicar", systemImage: "plus.square.on.square") }
                    Button { h.activo.toggle() } label: {
                        Label(h.activo ? "Pausar" : "Activar", systemImage: h.activo ? "pause" : "play")
                    }
                    Divider()
                    Button(role: .destructive) { confirmarBorrar = true } label: { Label("Eliminar", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 15))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Más opciones")
            }
            .padding(12)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { if !editando { editar() } }

            if editando {
                Divider().padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 4) {
                        ForEach(diasUI, id: \.0) { dia in
                            Toggle(dia.1, isOn: Binding(
                                get: { h.dias.contains(dia.0) },
                                set: { on in if on { h.dias.insert(dia.0) } else { h.dias.remove(dia.0) } }))
                                .toggleStyle(.button)
                        }
                        Spacer()
                        Menu("Rápido") {
                            Button("Todos los días") { h.dias = Set(diasUI.map(\.0)) }
                            Button("Domingo a jueves") { h.dias = ["dom", "lun", "mar", "mie", "jue"] }
                            Button("Lunes a viernes") { h.dias = ["lun", "mar", "mie", "jue", "vie"] }
                            Button("Fines de semana") { h.dias = ["sab", "dom"] }
                        }
                        .fixedSize()
                    }
                    HStack(spacing: 20) {
                        DatePicker("Desde", selection: $h.desde, displayedComponents: .hourAndMinute)
                        DatePicker("Hasta", selection: $h.hasta, displayedComponents: .hourAndMinute)
                        Spacer()
                    }
                    Text(h.resumen).font(.caption)
                        .foregroundStyle(h.dias.isEmpty ? Color.red : Color.secondary)
                }
                .padding(12)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(editando ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: editando ? 1.5 : 1))
        .animation(.easeInOut(duration: 0.15), value: editando)
        .confirmationDialog("¿Eliminar este horario?", isPresented: $confirmarBorrar) {
            Button("Eliminar", role: .destructive, action: borrar)
        } message: {
            Text("\(h.diasTexto), \(h.rangoTexto). Si solo quieres desactivarlo un tiempo, usa Pausar.")
        }
    }
}

struct VistaConfig: View {
    @ObservedObject var m: ModeloConfig
    var guardar: () -> Void
    var cancelar: () -> Void
    var probar: () -> Void
    var probarAviso: () -> Void
    var probarCuenta: () -> Void
    var exportar: () -> Void
    var importar: () -> Void

    var seccion: Seccion { m.seccion ?? .general }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                List(Seccion.allCases, selection: $m.seccion) { s in
                    HStack(spacing: 8) {
                        IconoSeccion(simbolo: s.icono, color: s.color)
                        Text(s.titulo)
                        Spacer()
                        if s == .pin && !m.pinListo {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(s)
                }
                .listStyle(.sidebar)
                .frame(width: 220)

                Divider()

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        IconoSeccion(simbolo: seccion.icono, color: seccion.color, tam: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(seccion.titulo).font(.title2.weight(.semibold))
                            Text(seccion.descripcion).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 6)

                    detalle
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor))
            }

            Divider()
            HStack(spacing: 8) {
                if let e = m.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let a = m.aviso {
                    Text(a).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if !m.primeraVez { Button("Cancelar", action: cancelar).keyboardShortcut(.cancelAction) }
                Button("Guardar", action: guardar).keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 880, height: 640)
        .background(BarrasFlotantes(clave: seccion.rawValue + "\(m.editandoHorario?.uuidString ?? "")"))
    }

    @ViewBuilder var detalle: some View {
        switch seccion {
        case .horarios: horarios
        default:
            Form { contenido }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .id(seccion)
        }
    }

    @ViewBuilder var contenido: some View {
        switch seccion {
        case .general: general
        case .horarios: EmptyView()
        case .celular: celular
        case .correo: correo
        case .alBloquear: alBloquear
        case .avisos: avisos
        case .mensajes: mensajes
        case .pin: pin
        case .copia: copia
        }
    }

    // MARK: Secciones

    @ViewBuilder var general: some View {
        if m.primeraVez {
            Section("Primeros pasos") {
                Text("Bienvenido. Configura estas tres cosas y toca Guardar. Fuera de los horarios el Mac funciona normal.")
                    .fixedSize(horizontal: false, vertical: true)
                paso(1, "Elige los horarios de bloqueo", hecho: !m.horarios.isEmpty, ir: .horarios)
                paso(2, "Conecta tu celular con el código QR", hecho: false, ir: .celular)
                paso(3, "Crea tu PIN de adulto", hecho: m.pinListo, ir: .pin)
                Text("¿Ya lo tenías instalado? Recupera todo desde **Copia de seguridad → Importar**.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Section("Ahora") {
                Label(m.estadoActual, systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        Section("Horarios activos") {
            let activos = m.horarios.filter(\.activo)
            if activos.isEmpty {
                Text("No hay horarios activos: el Mac no se bloquea solo.").foregroundStyle(.secondary)
            }
            ForEach(activos) { h in
                HStack {
                    FilaDias(dias: h.dias)
                    Text(h.rangoTexto).monospacedDigit()
                    Spacer()
                    Text(h.diasTexto).foregroundStyle(.secondary)
                }
            }
            Button("Editar horarios…") { m.seccion = .horarios }
        }
        Section {
            TextField("Nombre de este Mac", text: $m.nombreEquipo)
        } footer: {
            Text("Aparece en las notificaciones que te llegan al celular.").font(.caption).foregroundStyle(.secondary)
        }
    }

    func paso(_ n: Int, _ texto: String, hecho: Bool, ir: Seccion) -> some View {
        HStack {
            Image(systemName: hecho ? "checkmark.circle.fill" : "\(n).circle")
                .foregroundStyle(hecho ? Color.green : Color.secondary).font(.title3)
            Text(texto)
            Spacer()
            Button("Ir") { m.seccion = ir }
        }
    }

    var horarios: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if m.horarios.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "moon.zzz").font(.system(size: 34)).foregroundStyle(.secondary)
                        Text("Sin horarios").font(.headline)
                        Text("El Mac solo se bloqueará si lo pides desde el celular.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 30)
                }
                ForEach(m.horarios) { h in
                    TarjetaHorario(h: m.binding(h.id), editando: m.editandoHorario == h.id,
                                   editar: { m.editandoHorario = h.id },
                                   listo: { m.editandoHorario = nil },
                                   duplicar: { m.duplicarHorario(h.id) },
                                   borrar: { m.borrarHorario(h.id) })
                }
                Button { m.agregarHorario() } label: {
                    Label("Agregar horario", systemImage: "plus")
                }
                .padding(.top, 4)
                Text("Si un horario termina a una hora menor que la de inicio, sigue hasta el día siguiente. "
                     + "Doble clic en una tarjeta para editarla.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
    }

    @ViewBuilder var celular: some View {
        Section("Conectar la app ntfy (Android)") {
            HStack(alignment: .top, spacing: 18) {
                if let qr = imagenQR("ntfy://ntfy.sh/\(m.temaAlertas)") {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 150, height: 150)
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
            .padding(.vertical, 4)
            Button("Enviar notificación de prueba", action: probar)
        }
        Section {
            HStack {
                Text(m.temaAlertas).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Spacer()
                Button("Copiar") { copiar(m.temaAlertas) }
                Button("Generar nuevo") { m.generarTemaNuevo() }
                    .help("Crea otro nombre de tema. Tendrás que volver a suscribirte en el celular.")
            }
        } header: {
            Text("Tema")
        } footer: {
            Text("En ntfy abre el tema → ⋮ → Configuración y ponle un nombre visible como \"Toque de queda 🌙\". "
                 + "El nombre real debe ser difícil de adivinar: quien lo conozca puede enviar comandos.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Section {
            HStack {
                Text(m.enlaceBloquear).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Copiar") { copiar(m.enlaceBloquear) }
            }
        } header: {
            Text("Atajo para bloquear")
        } footer: {
            Text("Guárdalo en la pantalla de inicio del celular para bloquear el Mac con un toque.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var correo: some View {
        Section {
            TextField("Correo", text: $m.correo, prompt: Text("tu-correo@gmail.com"))
        } footer: {
            Text("Las solicitudes también llegan al correo con enlaces para aprobar. Usa un correo personal: "
                 + "algunos correos de empresa abren los enlaces solos para revisarlos. Déjalo vacío para no usarlo.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder var alBloquear: some View {
        Section {
            Toggle("Silenciar el audio", isOn: $m.silenciar)
            TextField("Apps a cerrar", text: $m.cerrarApps, prompt: Text("Ej.: Steam, Minecraft, Roblox"))
        } footer: {
            Text("Escribe los nombres de las apps separados por comas, tal como aparecen en el Dock.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var mensajes: some View {
        Section {
            TextField("Título", text: $m.textoBloqueo, prompt: Text(Config.bloqueoPorDefecto))
            TextField("Si rechazas la solicitud", text: $m.textoRechazo, prompt: Text(Config.rechazoPorDefecto))
            VistaPreviaBloqueo(titulo: Config.limpio(m.textoBloqueo) ?? Config.bloqueoPorDefecto,
                               rechazo: Config.limpio(m.textoRechazo) ?? Config.rechazoPorDefecto)
                .padding(.vertical, 4)
        } header: {
            Text("Textos")
        } footer: {
            Text("Vista previa: cambia mientras escribes. Déjalos vacíos para usar el mensaje por defecto.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var avisos: some View {
        Section {
            if m.minutosAviso.isEmpty {
                Text("Sin avisos: el Mac se bloquea sin avisar antes.").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    ForEach(m.minutosAviso, id: \.self) { min in
                        HStack(spacing: 4) {
                            Text("\(min) min antes").monospacedDigit()
                            Button { m.minutosAviso.removeAll { $0 == min } } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain).help("Quitar este aviso")
                        }
                        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 4)
                        .background(Capsule().fill(Color.red.opacity(0.15)))
                    }
                }
            }
            HStack {
                Stepper(value: $m.nuevoMinuto, in: 1...120) {
                    Text("Agregar aviso \(m.nuevoMinuto) min antes").monospacedDigit()
                }
                Spacer()
                Button("Agregar") { m.agregarAviso() }.disabled(m.minutosAviso.contains(m.nuevoMinuto))
            }
        } header: {
            Text("Cuándo avisar")
        }

        Section {
            Picker("Mostrar como", selection: $m.enPantalla) {
                Text("Mensaje en pantalla").tag(true)
                Text("Notificación de macOS").tag(false)
            }
            .pickerStyle(.segmented)
            if m.enPantalla {
                Stepper(value: $m.duracionAviso, in: 5...60, step: 5) {
                    Text("Visible durante \(m.duracionAviso) segundos").monospacedDigit()
                }
            }
            TextField("Texto", text: $m.textoAviso, prompt: Text(Config.avisoPorDefecto))
            VStack(spacing: 10) {
                if m.enPantalla {
                    VistaPreviaBanner(texto: "🌙  " + Config.aviso(m.textoAviso, minutos: m.minutosAviso.first ?? 15))
                } else {
                    VistaPreviaNotificacion(titulo: "Toque de queda",
                                            texto: Config.aviso(m.textoAviso, minutos: m.minutosAviso.first ?? 15))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
            HStack {
                Text("Vista previa del aviso de \(m.minutosAviso.first ?? 15) minutos.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Probar", action: probarAviso)
                    .help(m.enPantalla ? "Muestra el mensaje ahora en la parte de arriba de la pantalla"
                                       : "Envía ahora la notificación al Mac")
            }
        } header: {
            Text("Cómo se ve")
        } footer: {
            Text(m.enPantalla
                 ? "El mensaje en pantalla siempre aparece, encima de todo, aunque el Mac esté en No molestar. {minutos} se cambia por los minutos que faltan."
                 : "Las notificaciones pueden quedar ocultas si el Mac está en No molestar o si se desactivan en Ajustes. Si están desactivadas, se usa el mensaje en pantalla. {minutos} se cambia por los minutos que faltan.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }

        Section {
            Toggle("Mostrar conteo regresivo antes de bloquear", isOn: $m.cuentaActiva)
            if m.cuentaActiva {
                Stepper(value: $m.segundosCuenta, in: 5...60, step: 5) {
                    Text("Empieza \(m.segundosCuenta) segundos antes").monospacedDigit()
                }
                TextField("Texto", text: $m.textoCuenta, prompt: Text(Config.cuentaPorDefecto))
                VistaPreviaBanner(texto: "🌙  " + Config.cuenta(m.textoCuenta, segundos: m.segundosCuenta), grande: true)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                HStack {
                    Text("Se muestra en pantalla y cuenta segundo a segundo.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Probar", action: probarCuenta).help("Muestra el conteo ahora (no bloquea el Mac)")
                }
            }
        } header: {
            Text("Conteo regresivo")
        } footer: {
            Text("{segundos} se cambia por los segundos que faltan.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var pin: some View {
        Section {
            if m.mostrarPIN {
                TextField("PIN nuevo", text: $m.pinNuevo, prompt: Text("Mínimo 4 dígitos"))
                TextField("Repite el PIN", text: $m.pinConfirmar)
            } else {
                SecureField("PIN nuevo", text: $m.pinNuevo, prompt: Text("Mínimo 4 dígitos"))
                SecureField("Repite el PIN", text: $m.pinConfirmar)
            }
            Toggle(isOn: $m.mostrarPIN) {
                Label("Mostrar PIN", systemImage: m.mostrarPIN ? "eye" : "eye.slash")
            }
        } header: {
            Text(m.primeraVez && m.importado == nil ? "Crea tu PIN" : "Cambiar PIN")
        } footer: {
            Text(m.importado != nil && m.pinNuevo.isEmpty
                 ? "Se usará el PIN de la configuración importada. Escribe uno nuevo solo si quieres cambiarlo."
                 : m.primeraVez ? "Guárdalo bien: sin él no puedes entrar a esta configuración."
                                : "Déjalo vacío para no cambiarlo.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder var copia: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Exportar configuración")
                    Text("Guarda horarios, temas, correo, mensajes y PIN en un archivo .json. Se exporta lo último guardado.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Exportar…", action: exportar).disabled(m.primeraVez)
            }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Importar configuración")
                    Text("Carga un archivo exportado. Revisa los cambios y toca Guardar para aplicarlos.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Importar…", action: importar)
            }
        }
        Section {
            Label {
                Text("Guarda el archivo fuera del alcance del niño (por ejemplo, en tu celular o una USB). Con los temas "
                     + "que contiene se puede desbloquear el Mac, y un PIN corto se puede adivinar desde el archivo.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange)
            }
            .font(.callout)
        }
    }

    func copiar(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        m.aviso = "Copiado."
    }
}

/// Igual al mensaje flotante que aparece arriba de la pantalla (`crearPanel`).
struct VistaPreviaBanner: View {
    var texto: String
    var grande = false

    var body: some View {
        Text(texto)
            .font(.system(size: grande ? 24 : 15, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .frame(minWidth: grande ? 320 : 380, minHeight: grande ? 72 : 50)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.1, green: 0.1, blue: 0.22).opacity(0.96)))
            .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
    }
}

/// Aproximación de una notificación de macOS.
struct VistaPreviaNotificacion: View {
    var titulo: String
    var texto: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(titulo).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("ahora").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text(texto).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
    }
}

/// Barras de desplazamiento delgadas que solo aparecen al desplazarse (estilo superpuesto),
/// aunque macOS esté configurado para mostrarlas siempre (p. ej. con un mouse conectado).
struct BarrasFlotantes: NSViewRepresentable {
    var clave: String
    func makeNSView(context: Context) -> AjusteBarras { AjusteBarras() }
    func updateNSView(_ v: AjusteBarras, context: Context) { v.aplicarPronto() }
}

final class AjusteBarras: NSView {
    private var observador: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if observador == nil {
            observador = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.aplicarPronto() }
        }
        aplicarPronto()
    }
    deinit { if let o = observador { NotificationCenter.default.removeObserver(o) } }

    /// SwiftUI crea las vistas con algo de retraso: se aplica varias veces.
    func aplicarPronto() {
        for d in [0.0, 0.15, 0.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.aplicar() }
        }
    }
    private func aplicar() {
        guard let raiz = window?.contentView else { return }
        func recorrer(_ v: NSView) {
            if let s = v as? NSScrollView, s.scrollerStyle != .overlay || !s.autohidesScrollers {
                s.scrollerStyle = .overlay
                s.autohidesScrollers = true
            }
            v.subviews.forEach(recorrer)
        }
        recorrer(raiz)
    }
}

/// Miniatura de la pantalla de bloqueo para ver los mensajes antes de guardarlos.
struct VistaPreviaBloqueo: View {
    var titulo: String
    var rechazo: String

    var body: some View {
        VStack(spacing: 8) {
            Text("🌙").font(.system(size: 34))
            Text(titulo).font(.system(size: 20, weight: .bold)).multilineTextAlignment(.center)
            Text("Son las 11:00 p. m. · Se desbloquea a las 5:00 a. m.")
                .font(.system(size: 10)).foregroundColor(.white.opacity(0.6))
            Text("Pedir permiso para seguir")
                .font(.system(size: 11))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Color.white.opacity(0.15)).cornerRadius(5)
                .padding(.top, 6)
            Text(rechazo).font(.system(size: 11))
                .foregroundColor(Color(red: 1, green: 0.84, blue: 0.5)).multilineTextAlignment(.center)
            Text("(este mensaje aparece si rechazas la solicitud)")
                .font(.system(size: 9)).foregroundColor(.white.opacity(0.35))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 24).padding(.vertical, 18)
        .frame(maxWidth: .infinity)
        .background(Color(red: 0.05, green: 0.06, blue: 0.12))
        .cornerRadius(10)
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
    var cuentaDemo = false
    var textoCuentaActual: String?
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
        super.init()
        if let h = estado.horaConfiable, let m = estado.monoConfiable {
            reloj.restaurar(hora: h, mono: m, arranque: estado.arranqueConfiable ?? "")
        }
        esperandoHora = estado.bloqueoEnCurso == true && !reloj.sincronizado
        if esperandoHora { log("Venía bloqueado: sigue bloqueado hasta confirmar la hora con el servidor") }
    }

    /// El Mac se apagó (o se cerró el agente) con el bloqueo puesto y todavía no hay hora confiable.
    var esperandoHora = false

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
        if esperandoHora && !reloj.sincronizado { return true }
        return estado.bloqueoManual || agenda.finActual(ahora) != nil
    }

    /// Hora del servidor: corrige el reloj y la guarda (como mucho cada 5 min) para sobrevivir a un reinicio.
    func sincronizarReloj(_ d: Date) {
        reloj.sincronizar(d)
        esperandoHora = false
        let arranque = idArranque()
        if let h = estado.horaConfiable, estado.arranqueConfiable == arranque, abs(d.timeIntervalSince(h)) < 300 { return }
        estado.horaConfiable = d
        estado.monoConfiable = reloj.mono()
        estado.arranqueConfiable = arranque
        guardarEstado()
    }

    /// Bloquear desde el celular o el menú. Dentro del toque de queda solo quita el permiso: el horario
    /// mantiene el bloqueo y se quita solo al terminar. Fuera del horario queda bloqueado hasta aprobarlo.
    func bloquearYa() {
        estado.aprobadoHasta = nil
        estado.bloqueoManual = agenda.finActual(reloj.ahora) == nil
    }

    func tick() {
        ticks += 1
        actualizarDemo()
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
        bloquearYa()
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
        let modelo = ModeloConfig(config, primeraVez: !activo, estadoActual: activo ? descripcionEstado() : "Sin configurar")
        let vista = VistaConfig(m: modelo,
                                guardar: { [weak self] in self?.guardarConfiguracion() },
                                cancelar: { [weak self] in self?.ventanaConfig?.close() },
                                probar: { [weak self] in self?.enviarPrueba() },
                                probarAviso: { [weak self, weak modelo] in
                                    guard let self = self, let modelo = modelo else { return }
                                    let texto = Config.aviso(modelo.textoAviso, minutos: modelo.minutosAviso.first ?? 15)
                                    if modelo.enPantalla {
                                        self.mostrarPanelAviso(texto, segundos: modelo.duracionAviso)
                                        modelo.aviso = "Mira la parte de arriba de la pantalla."
                                    } else {
                                        self.notificacionMac("Toque de queda", texto)
                                        modelo.aviso = "Notificación enviada. Aparece arriba a la derecha (o en el Centro de notificaciones)."
                                    }
                                },
                                probarCuenta: { [weak self, weak modelo] in
                                    guard let self = self, let modelo = modelo else { return }
                                    self.mostrarCuenta(hasta: self.reloj.ahora.addingTimeInterval(Double(modelo.segundosCuenta)),
                                                       texto: modelo.textoCuenta, demo: true)
                                    modelo.aviso = "Conteo de prueba en la parte de arriba de la pantalla. No bloquea el Mac."
                                },
                                exportar: { [weak self] in self?.exportarConfiguracion() },
                                importar: { [weak self] in self?.importarConfiguracion() })
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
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
        func falla(_ texto: String, _ seccion: Seccion, horario: UUID? = nil) {
            m.error = texto
            m.seccion = seccion
            if let h = horario { m.editandoHorario = h }
        }
        let horarios = m.horarios.map(\.horario)
        if let h = m.horarios.first(where: { $0.dias.isEmpty }) {
            return falla("Cada horario necesita al menos un día.", .horarios, horario: h.id)
        }
        if let h = m.horarios.first(where: { $0.horario.desde == $0.horario.hasta }) {
            return falla("En un horario, la hora de inicio y fin son iguales.", .horarios, horario: h.id)
        }
        let correo = m.correo.trimmingCharacters(in: .whitespaces)
        if !correo.isEmpty && !(correo.contains("@") && correo.contains(".")) {
            return falla("El correo no parece válido.", .correo)
        }
        let pinImportado = m.pinNuevo.isEmpty ? m.importado?.pinEmergenciaSHA256 ?? "" : ""
        let cambiaPIN = !m.pinNuevo.isEmpty || (m.primeraVez && pinImportado.isEmpty)
        if cambiaPIN {
            if m.pinNuevo.count < 4 { return falla("El PIN debe tener al menos 4 caracteres.", .pin) }
            if m.pinNuevo != m.pinConfirmar { return falla("Los PIN no coinciden.", .pin) }
        }

        let eraPrimeraVez = !activo
        if m.temaCambiado && !eraPrimeraVez {
            notificar(titulo: "Este tema ya no se usa",
                      mensaje: "El toque de queda de \(config.nombreEquipo) ahora usa otro tema. Escanea el QR nuevo y "
                          + "elimina esta suscripción.", prioridad: 3, etiquetas: ["wave"])
        }
        let temaAnterior = config.temaComandos, servidorAnterior = config.servidor
        config.servidor = m.servidor
        config.avisosAntes = m.minutosAviso.sorted(by: >)
        config.cuentaRegresiva = m.cuentaActiva ? m.segundosCuenta : 0
        config.estiloAviso = m.enPantalla ? "pantalla" : "notificacion"
        config.duracionAviso = m.duracionAviso
        config.textoCuenta = Config.limpio(m.textoCuenta)
        config.avisosSegundos = nil  // formato anterior, reemplazado por los campos de arriba
        config.temaAlertas = m.temaAlertas
        config.temaComandos = m.temaComandos
        if config.temaComandos != temaAnterior || config.servidor != servidorAnterior {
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
        config.textoBloqueo = Config.limpio(m.textoBloqueo)
        config.textoAviso = Config.limpio(m.textoAviso)
        config.textoRechazo = Config.limpio(m.textoRechazo)
        if cambiaPIN { config.pinEmergenciaSHA256 = hashPIN(m.pinNuevo) }
        else if !pinImportado.isEmpty { config.pinEmergenciaSHA256 = pinImportado }
        guard guardar(config, urlConfig) else { return falla("No se pudo guardar la configuración en el disco.", .general) }
        if config.temaComandos != temaAnterior || config.servidor != servidorAnterior { suscripcion.reconectar() }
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

    // MARK: Copia de seguridad

    func exportarConfiguracion() {
        guard activo else { return }
        let panel = NSSavePanel()
        panel.title = "Exportar configuración"
        panel.nameFieldStringValue = "toque-de-queda-\(config.nombreEquipo).json"
            .replacingOccurrences(of: "/", with: "-")
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if guardar(config, url) {
            modeloConfig?.aviso = "Configuración exportada a \(url.lastPathComponent)."
            log("Configuración exportada")
        } else {
            modeloConfig?.error = "No se pudo exportar a esa ubicación."
        }
    }

    func importarConfiguracion() {
        let panel = NSOpenPanel()
        panel.title = "Importar configuración"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let m = modeloConfig else { return }
        guard let c = cargar(Config.self, url), !c.temaAlertas.isEmpty, !c.temaComandos.isEmpty,
              URL(string: c.servidor) != nil else {
            m.error = "Ese archivo no es una configuración válida del Toque de queda."
            return
        }
        m.importar(c)
        if c.pinEmergenciaSHA256.isEmpty { m.aviso = "Importada, pero sin PIN: crea uno en PIN de adulto y toca Guardar." }
        log("Configuración importada (pendiente de guardar)")
    }

    func enviarPrueba() {
        notificar(titulo: "Prueba desde \(config.nombreEquipo)",
                  mensaje: "Si ves esto, las notificaciones funcionan. Toca un botón para probar los comandos.",
                  prioridad: 3, etiquetas: ["tada"],
                  acciones: [accion("Estado", "estado")])
        notificacionMac("Toque de queda", config.mensajeAviso(minutos: 15))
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
        estado.bloqueoEnCurso = true
        guardarEstado()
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
        estado.bloqueoEnCurso = nil
        guardarEstado()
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
        let titulo = etiqueta(config.tituloBloqueo, tam: 44, peso: .bold)
        titulo.maximumNumberOfLines = 2
        titulo.lineBreakMode = .byWordWrapping
        titulo.preferredMaxLayoutWidth = 900
        pila.addArrangedSubview(titulo)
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
        else if esperandoHora && !reloj.sincronizado { t += " · Esperando internet para confirmar la hora" }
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
            esperandoHora = false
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

    /// Avisos antes del bloqueo (minutos antes) y conteo regresivo final, según la configuración.
    func revisarAvisos() {
        let ahora = reloj.ahora
        let proximo = proximoBloqueo(ahora)
        // Conteo en curso: se actualiza cada segundo, o se quita si el bloqueo se aplazó (p. ej. le diste permiso).
        if let fin = cuentaHasta, !cuentaDemo {
            if fin != proximo { ocultarAviso() } else { actualizarCuenta(ahora) }
        }
        guard let p = proximo else { return }
        let faltan = p.timeIntervalSince(ahora)
        let base = Int(p.timeIntervalSince1970)
        for min in config.minutosAviso {
            let seg = Double(min * 60), clave = "\(base)-m\(min)"
            if faltan <= seg && faltan > seg - 90, !avisosMostrados.contains(clave) {
                avisosMostrados.insert(clave)
                mostrarAviso(minutos: min)
            }
        }
        let cuenta = config.segundosCuenta, clave = "\(base)-c"
        if cuenta > 0, faltan <= Double(cuenta), faltan > 0, !avisosMostrados.contains(clave) {
            avisosMostrados.insert(clave)
            mostrarCuenta(hasta: p, texto: config.textoCuenta, demo: false)
        }
    }

    /// Conteo de prueba (botón Probar): avanza solo y se quita al llegar a cero, sin bloquear.
    func actualizarDemo() {
        guard cuentaDemo, let fin = cuentaHasta else { return }
        let ahora = reloj.ahora
        actualizarCuenta(ahora)
        if fin.timeIntervalSince(ahora) <= -1 { cuentaDemo = false; ocultarAviso() }
    }

    /// Muestra las notificaciones aunque la app esté "activa".
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// Aviso de 15 y 5 minutos: notificación normal de macOS. Si las notificaciones están desactivadas
    /// para la app (o alguien las apagó), usa el aviso flotante propio para que no se pierda.
    func mostrarAviso(minutos: Int) {
        let texto = config.mensajeAviso(minutos: minutos)
        if config.avisoEnPantalla { mostrarPanelAviso(texto, segundos: config.segundosAvisoVisible); return }
        let centro = UNUserNotificationCenter.current()
        centro.getNotificationSettings { ajustes in
            DispatchQueue.main.async {
                let permitido = ajustes.authorizationStatus == .authorized || ajustes.authorizationStatus == .provisional
                guard permitido, ajustes.alertSetting == .enabled else {
                    self.mostrarPanelAviso(texto, segundos: self.config.segundosAvisoVisible)
                    return
                }
                self.notificacionMac("Toque de queda", texto)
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

    func mostrarPanelAviso(_ mensaje: String, segundos: Int) {
        let texto = "🌙  " + mensaje
        crearPanel(texto: texto, ancho: CGFloat(min(1000, max(560, texto.count * 10 + 80))), alto: 64, tam: 17)
        cuentaHasta = nil
        cuentaDemo = false
        let panel = panelAviso
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(max(3, segundos))) { [weak self, weak panel] in
            if self?.panelAviso === panel, self?.cuentaHasta == nil { self?.ocultarAviso() }
        }
    }

    func mostrarCuenta(hasta fin: Date, texto: String?, demo: Bool) {
        let muestra = "🌙  " + Config.cuenta(texto, segundos: 60)
        crearPanel(texto: "", ancho: CGFloat(min(1000, max(460, muestra.count * 18 + 80))), alto: 96, tam: 30)
        cuentaHasta = fin
        textoCuentaActual = texto
        cuentaDemo = demo
        actualizarCuenta(reloj.ahora)
    }

    func actualizarCuenta(_ ahora: Date) {
        guard let fin = cuentaHasta else { return }
        let seg = max(0, Int(fin.timeIntervalSince(ahora).rounded(.up)))
        etiquetaAviso?.stringValue = "🌙  " + Config.cuenta(textoCuentaActual, segundos: seg)
    }

    func ocultarAviso() {
        cuentaDemo = false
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

    /// Ícono de la app en las notificaciones de ntfy (Android lo muestra junto al mensaje).
    /// Es la imagen pública del repositorio; ntfy solo acepta una URL, no el archivo.
    let iconoNtfy = "https://raw.githubusercontent.com/HoruxDeEdfu/toque-de-queda/main/docs/icono.png"

    func accion(_ titulo: String, _ cuerpo: String) -> [String: Any] {
        ["action": "http", "label": titulo, "url": "\(config.servidor)/\(config.temaComandos)",
         "method": "POST", "body": cuerpo, "clear": true]
    }

    func notificar(titulo: String, mensaje: String, prioridad: Int = 3, etiquetas: [String] = [],
                   acciones: [[String: Any]] = [], correo: Bool = false, esperar: Bool = false,
                   alTerminar: ((Bool) -> Void)? = nil) {
        var cuerpo: [String: Any] = ["topic": config.temaAlertas, "title": titulo,
                                     "message": mensaje, "priority": prioridad, "icon": iconoNtfy]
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
            if let ds = h.value(forHTTPHeaderField: "Date"), let d = fechaHTTP.date(from: ds) { self.sincronizarReloj(d) }
        },
        alRecibir: { [unowned self] obj in self.procesarEvento(obj) })

    func procesarEvento(_ obj: [String: Any]) {
        let evento = obj["event"] as? String
        guard let t = obj["time"] as? Int else { return }
        if evento == "open" || evento == "keepalive" {
            sincronizarReloj(Date(timeIntervalSince1970: TimeInterval(t)))  // hora del servidor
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
            bloquearYa()
            mensajeEstado = ""
            let hasta = agenda.finActual(ahora).map { "hasta las \(hora($0)), cuando termina el toque de queda" }
                ?? "hasta que lo apruebes"
            notificar(titulo: "Bloqueado", mensaje: "\(config.nombreEquipo) queda bloqueado \(hasta).",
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
            mensajeEstado = config.mensajeRechazo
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
        // Si la configuración (misma app) está al frente, macOS pregunta antes de mostrar el aviso.
        final class DelegadoMensajero: NSObject, UNUserNotificationCenterDelegate {
            func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                        withCompletionHandler h: @escaping (UNNotificationPresentationOptions) -> Void) {
                h([.banner, .list, .sound])
            }
        }
        let delegadoMensajero = DelegadoMensajero()
        UNUserNotificationCenter.current().delegate = delegadoMensajero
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
