#!/usr/bin/env swift
// Импорт новых иконок трея (base 24×18, 4:3). Присланы @2x (48×36) и @3x
// (72×54); @1x = база 24×18 — даунсемпл @2x вдвое по линейным. Кладём рядом
// с остальными loose PNG в Resources/tray/ (build-app.sh копирует их в бандл
// как есть, NSImage(named:) резолвит @2x/@3x по суффиксам).
import AppKit

let src = "Resources/tray/src/new_icons"
let dst = "Resources/tray"
let names: [String: String] = [
    "01 · All traffic direct": "tray-off",                 // прямая линия
    "02 · Direct + VPN": "tray-tun-direct",                // ветка ⊖ + линия
    "03 · Direct + VPN broken": "tray-stop-direct",        // ветка ✕ + линия
    "04 · VPN 1 broken + VPN 2": "tray-stop-tun",          // ветка ✕ + линия ⊖
    "05 · VPN 1 + VPN 2 broken": "tray-tun-tun-broken",    // ветка ⊖ + линия разорвана ✕
    "06 · Both VPNs broken": "tray-stop-tun-broken",       // ветка ✕ + линия ✕
    "07 · Both VPNs working": "tray-tun-tun",              // ветка ⊖ + линия ⊖
]

func pngData(_ url: URL) -> Data? { try? Data(contentsOf: url) }

func downsample(_ data: Data, factor: Int) -> Data? {
    guard let rep = NSBitmapImageRep(data: data) else { return nil }
    let w = rep.pixelsWide / factor, h = rep.pixelsHigh / factor
    guard w > 0, h > 0 else { return nil }
    guard let out = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: w, pixelsHigh: h,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
    NSGraphicsContext.current?.imageInterpolation = .high
    let from = NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
    let to = NSRect(x: 0, y: 0, width: w, height: h)
    rep.draw(in: to, from: from, operation: .sourceOver, fraction: 1,
             respectFlipped: true, hints: nil)
    NSGraphicsContext.restoreGraphicsState()
    return out.representation(using: .png, properties: [:])
}

var count = 0
for (srcName, asset) in names {
    for scale in ["@2x", "@3x"] {
        guard let data = pngData(URL(fileURLWithPath: "\(src)/\(srcName)\(scale).png")) else {
            FileHandle.standardError.write("пропущено: \(srcName)\(scale)\n".data(using: .utf8)!)
            continue
        }
        try data.write(to: URL(fileURLWithPath: "\(dst)/\(asset)\(scale).png"))
        count += 1
    }
    if let two = pngData(URL(fileURLWithPath: "\(src)/\(srcName)@2x.png")),
       let one = downsample(two, factor: 2) {
        try one.write(to: URL(fileURLWithPath: "\(dst)/\(asset).png"))   // @1x = база без суффикса
        count += 1
    }
}
print("иконок записано: \(count)")
