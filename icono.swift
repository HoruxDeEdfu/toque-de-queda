// Genera el ícono de la app (luna sobre un cielo nocturno) como carpeta .iconset.
// Uso: icono <carpeta-destino.iconset>
import AppKit

let destino = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try? FileManager.default.createDirectory(at: destino, withIntermediateDirectories: true)

func dibujar(_ lado: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: lado, pixelsHigh: lado, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(lado)
    // Cuadro redondeado estilo macOS (margen ~10 %).
    let m = s * 0.1
    let caja = NSRect(x: m, y: m, width: s - 2 * m, height: s - 2 * m)
    let forma = NSBezierPath(roundedRect: caja, xRadius: caja.width * 0.225, yRadius: caja.width * 0.225)
    NSGradient(colors: [NSColor(srgbRed: 0.27, green: 0.22, blue: 0.62, alpha: 1),
                        NSColor(srgbRed: 0.05, green: 0.06, blue: 0.16, alpha: 1)])!
        .draw(in: forma, angle: -90)
    // Estrellas.
    NSColor(white: 1, alpha: 0.85).setFill()
    for (x, y, r) in [(0.30, 0.72, 0.012), (0.68, 0.78, 0.009), (0.76, 0.40, 0.011),
                      (0.25, 0.35, 0.008), (0.55, 0.25, 0.007)] {
        NSBezierPath(ovalIn: NSRect(x: s * x, y: s * y, width: s * r * 2, height: s * r * 2)).fill()
    }
    // Luna creciente.
    let luna = NSBezierPath(ovalIn: NSRect(x: s * 0.30, y: s * 0.30, width: s * 0.40, height: s * 0.40))
    let corte = NSBezierPath(ovalIn: NSRect(x: s * 0.40, y: s * 0.38, width: s * 0.36, height: s * 0.36))
    NSGraphicsContext.current?.saveGraphicsState()
    let recorte = NSBezierPath(rect: NSRect(x: 0, y: 0, width: s, height: s))
    recorte.append(corte.reversed)
    recorte.addClip()
    NSColor(srgbRed: 1, green: 0.86, blue: 0.45, alpha: 1).setFill()
    luna.fill()
    NSGraphicsContext.current?.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! dibujar(base).write(to: destino.appendingPathComponent("icon_\(base)x\(base).png"))
    try! dibujar(base * 2).write(to: destino.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
