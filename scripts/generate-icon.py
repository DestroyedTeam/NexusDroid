#!/usr/bin/env python3
"""Generate the macOS Tahoe Liquid Glass icon for Nexus Droid.

Renders a squircle app icon with an emerald-to-cyan oceanic gradient, a
specular Liquid Glass sheen, and a luminous Android-inspired visor with twin
antennae inside a sleek device frame.

Only macOS built-ins are used:
  * `swift` + CoreGraphics for rendering (zero external Python packages)
  * `/usr/bin/iconutil` for the multi-resolution `.icns`

Outputs:
  assets/NexusDroid.icns
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

SWIFT_RENDERER = r"""
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: render <output-dir>\n", stderr)
    exit(2)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

func rgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        components: [r, g, b, alpha]
    )!
}

func continuousSquirclePath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
    // Smooth macOS-style superellipse approximation using continuous curves.
    let path = CGMutablePath()
    let minX = rect.minX, maxX = rect.maxX
    let minY = rect.minY, maxY = rect.maxY
    let c = r * 1.28
    let k = r * 0.52

    path.move(to: CGPoint(x: minX + c, y: minY))
    path.addLine(to: CGPoint(x: maxX - c, y: minY))
    path.addCurve(
        to: CGPoint(x: maxX, y: minY + c),
        control1: CGPoint(x: maxX - k, y: minY),
        control2: CGPoint(x: maxX, y: minY + k)
    )
    path.addLine(to: CGPoint(x: maxX, y: maxY - c))
    path.addCurve(
        to: CGPoint(x: maxX - c, y: maxY),
        control1: CGPoint(x: maxX, y: maxY - k),
        control2: CGPoint(x: maxX - k, y: maxY)
    )
    path.addLine(to: CGPoint(x: minX + c, y: maxY))
    path.addCurve(
        to: CGPoint(x: minX, y: maxY - c),
        control1: CGPoint(x: minX + k, y: maxY),
        control2: CGPoint(x: minX, y: maxY - k)
    )
    path.addLine(to: CGPoint(x: minX, y: minY + c))
    path.addCurve(
        to: CGPoint(x: minX + c, y: minY),
        control1: CGPoint(x: minX, y: minY + k),
        control2: CGPoint(x: minX + k, y: minY)
    )
    path.closeSubpath()
    return path
}

/// Four-point Nexus spark used as the device's luminous core.
func nexusSparkPath(center: CGPoint, radius: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let waist = radius * 0.20
    p.move(to: CGPoint(x: center.x, y: center.y + radius))
    p.addCurve(
        to: CGPoint(x: center.x + radius, y: center.y),
        control1: CGPoint(x: center.x + waist, y: center.y + waist),
        control2: CGPoint(x: center.x + waist, y: center.y + waist)
    )
    p.addCurve(
        to: CGPoint(x: center.x, y: center.y - radius),
        control1: CGPoint(x: center.x + waist, y: center.y - waist),
        control2: CGPoint(x: center.x + waist, y: center.y - waist)
    )
    p.addCurve(
        to: CGPoint(x: center.x - radius, y: center.y),
        control1: CGPoint(x: center.x - waist, y: center.y - waist),
        control2: CGPoint(x: center.x - waist, y: center.y - waist)
    )
    p.addCurve(
        to: CGPoint(x: center.x, y: center.y + radius),
        control1: CGPoint(x: center.x - waist, y: center.y + waist),
        control2: CGPoint(x: center.x - waist, y: center.y + waist)
    )
    p.closeSubpath()
    return p
}

func renderIcon(pixelSize: Int) -> CGImage {
    let s = CGFloat(pixelSize)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))

    // macOS HIG icon canvas margin (~9.7% inset per side).
    let inset = s * 0.097
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = cardRect.width * 0.225
    let squircle = continuousSquirclePath(in: cardRect, cornerRadius: radius)

    // 1. Soft ambient elevation shadow.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.018),
        blur: s * 0.055,
        color: rgb(0x021A1A, alpha: 0.30)
    )
    ctx.addPath(squircle)
    ctx.setFillColor(rgb(0x0F766E))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip to squircle and paint the emerald-to-cyan oceanic glass.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let baseColors = [
        rgb(0x0B4F4A),   // deep emerald base
        rgb(0x0F766E),   // #0F766E
        rgb(0x0D9488),   // #0D9488 primary
        rgb(0x14B8A6),   // #14B8A6 hover
        rgb(0x06B6D4)    // #06B6D4 Nexus cyan
    ] as CFArray
    let baseLocations: [CGFloat] = [0.0, 0.28, 0.58, 0.82, 1.0]
    let baseGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: baseColors,
        locations: baseLocations
    )!
    ctx.drawLinearGradient(
        baseGradient,
        start: CGPoint(x: cardRect.minX + cardRect.width * 0.08, y: cardRect.minY),
        end: CGPoint(x: cardRect.maxX, y: cardRect.maxY * 0.96),
        options: []
    )

    // 3. Top-left specular Liquid Glass sheen.
    let sheenColors = [
        rgb(0xFFFFFF, alpha: 0.42),
        rgb(0xD9FFF8, alpha: 0.14),
        rgb(0xFFFFFF, alpha: 0.0)
    ] as CFArray
    let sheenLocations: [CGFloat] = [0.0, 0.46, 1.0]
    let sheenGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: sheenColors,
        locations: sheenLocations
    )!
    ctx.drawRadialGradient(
        sheenGradient,
        startCenter: CGPoint(x: cardRect.minX + cardRect.width * 0.26, y: cardRect.maxY - cardRect.height * 0.12),
        startRadius: 0,
        endCenter: CGPoint(x: cardRect.minX + cardRect.width * 0.32, y: cardRect.maxY - cardRect.height * 0.18),
        endRadius: cardRect.width * 0.82,
        options: [.drawsAfterEndLocation]
    )

    // 4. Lower cyan reflection.
    let lowerGlowColors = [
        rgb(0x67E8F9, alpha: 0.26),
        rgb(0x22D3EE, alpha: 0.10),
        rgb(0x22D3EE, alpha: 0.0)
    ] as CFArray
    let lowerGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: lowerGlowColors,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawRadialGradient(
        lowerGlow,
        startCenter: CGPoint(x: cardRect.maxX - cardRect.width * 0.18, y: cardRect.minY + cardRect.height * 0.10),
        startRadius: 0,
        endCenter: CGPoint(x: cardRect.midX, y: cardRect.minY + cardRect.height * 0.22),
        endRadius: cardRect.width * 0.72,
        options: [.drawsAfterEndLocation]
    )

    // 5. Bottom depth vignette.
    let depthColors = [
        rgb(0x032B29, alpha: 0.0),
        rgb(0x032B29, alpha: 0.30)
    ] as CFArray
    let depthGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: depthColors,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        depthGradient,
        start: CGPoint(x: cardRect.midX, y: cardRect.midY),
        end: CGPoint(x: cardRect.midX, y: cardRect.minY),
        options: []
    )

    // 6. Sleek device frame.
    let frameW = cardRect.width * 0.47
    let frameH = cardRect.height * 0.635
    let frameRect = CGRect(
        x: cardRect.midX - frameW / 2.0,
        y: cardRect.midY - frameH / 2.0 + cardRect.height * 0.005,
        width: frameW,
        height: frameH
    )
    let framePath = CGPath(
        roundedRect: frameRect,
        cornerWidth: cardRect.width * 0.085,
        cornerHeight: cardRect.width * 0.085,
        transform: nil
    )

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.010),
        blur: s * 0.022,
        color: rgb(0x021A1A, alpha: 0.34)
    )
    ctx.addPath(framePath)
    ctx.setFillColor(rgb(0xFFFFFF, alpha: 0.085))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(framePath)
    ctx.setStrokeColor(rgb(0xFFFFFF, alpha: 0.46))
    ctx.setLineWidth(max(1.0, s * 0.009))
    ctx.strokePath()

    let innerFrame = frameRect.insetBy(dx: s * 0.008, dy: s * 0.008)
    let innerFramePath = CGPath(
        roundedRect: innerFrame,
        cornerWidth: cardRect.width * 0.076,
        cornerHeight: cardRect.width * 0.076,
        transform: nil
    )
    ctx.addPath(innerFramePath)
    ctx.setStrokeColor(rgb(0xFFFFFF, alpha: 0.14))
    ctx.setLineWidth(max(0.75, s * 0.004))
    ctx.strokePath()

    // 7. Front camera dot + bottom home indicator.
    let cameraR = max(0.9, s * 0.012)
    ctx.setFillColor(rgb(0xEFFFFB, alpha: 0.52))
    ctx.fillEllipse(in: CGRect(
        x: frameRect.midX - cameraR,
        y: frameRect.maxY - s * 0.036 - cameraR,
        width: cameraR * 2,
        height: cameraR * 2
    ))

    let indicatorW = frameW * 0.26
    let indicatorH = max(0.9, s * 0.010)
    let indicatorRect = CGRect(
        x: frameRect.midX - indicatorW / 2.0,
        y: frameRect.minY + s * 0.028,
        width: indicatorW,
        height: indicatorH
    )
    let indicatorPath = CGPath(
        roundedRect: indicatorRect,
        cornerWidth: indicatorH / 2.0,
        cornerHeight: indicatorH / 2.0,
        transform: nil
    )
    ctx.addPath(indicatorPath)
    ctx.setFillColor(rgb(0xFFFFFF, alpha: 0.46))
    ctx.fillPath()

    // 8. Twin Android-inspired antennae (drawn before the visor).
    let visorW = frameW * 0.64
    let visorH = cardRect.height * 0.112
    let visorRect = CGRect(
        x: frameRect.midX - visorW / 2.0,
        y: frameRect.minY + frameH * 0.625,
        width: visorW,
        height: visorH
    )
    let antennaBaseY = visorRect.maxY - visorH * 0.18
    let antennaTipY = frameRect.maxY - s * 0.058
    let antennaSpread = visorW * 0.42

    ctx.saveGState()
    ctx.setStrokeColor(rgb(0xF0FFFC, alpha: 0.94))
    ctx.setLineWidth(max(1.1, s * 0.019))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    for direction in [-1.0, 1.0] {
        let startX = frameRect.midX + CGFloat(direction) * visorW * 0.17
        let tipX = frameRect.midX + CGFloat(direction) * antennaSpread
        ctx.move(to: CGPoint(x: startX, y: antennaBaseY))
        ctx.addCurve(
            to: CGPoint(x: tipX, y: antennaTipY),
            control1: CGPoint(x: startX + CGFloat(direction) * s * 0.012, y: antennaBaseY + s * 0.062),
            control2: CGPoint(x: tipX - CGFloat(direction) * s * 0.024, y: antennaTipY - s * 0.026)
        )
        ctx.strokePath()

        // Luminous antenna tips.
        let tipR = max(0.8, s * 0.011)
        ctx.setFillColor(rgb(0xFFFFFF, alpha: 0.96))
        ctx.fillEllipse(in: CGRect(
            x: tipX - tipR,
            y: antennaTipY - tipR,
            width: tipR * 2,
            height: tipR * 2
        ))
    }
    ctx.restoreGState()

    // 9. Android-inspired rounded visor.
    let visorPath = CGPath(
        roundedRect: visorRect,
        cornerWidth: visorH / 2.0,
        cornerHeight: visorH / 2.0,
        transform: nil
    )

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.007),
        blur: s * 0.030,
        color: rgb(0x7DFFF0, alpha: 0.55)
    )
    ctx.addPath(visorPath)
    let visorColors = [
        rgb(0xFFFFFF, alpha: 0.99),
        rgb(0xE6FFF9, alpha: 0.95)
    ] as CFArray
    let visorGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: visorColors,
        locations: [0.0, 1.0]
    )!
    ctx.saveGState()
    ctx.addPath(visorPath)
    ctx.clip()
    ctx.drawLinearGradient(
        visorGradient,
        start: CGPoint(x: visorRect.midX, y: visorRect.maxY),
        end: CGPoint(x: visorRect.midX, y: visorRect.minY),
        options: []
    )
    ctx.restoreGState()
    ctx.restoreGState()

    // 10. Two calm "droid eyes" inside the visor.
    let eyeSpacing = visorW * 0.205
    let eyeR = visorH * 0.215
    for direction in [-1.0, 1.0] {
        let eyeCenter = CGPoint(
            x: visorRect.midX + CGFloat(direction) * eyeSpacing,
            y: visorRect.midY
        )
        ctx.setFillColor(rgb(0x083F3C, alpha: 0.96))
        ctx.fillEllipse(in: CGRect(
            x: eyeCenter.x - eyeR,
            y: eyeCenter.y - eyeR,
            width: eyeR * 2,
            height: eyeR * 2
        ))
        // Tiny specular catchlight keeps the silhouette friendly and glassy.
        let glintR = max(0.5, eyeR * 0.28)
        ctx.setFillColor(rgb(0xFFFFFF, alpha: 0.82))
        ctx.fillEllipse(in: CGRect(
            x: eyeCenter.x - glintR - eyeR * 0.22,
            y: eyeCenter.y + eyeR * 0.22 - glintR,
            width: glintR * 2,
            height: glintR * 2
        ))
    }

    // 11. Nexus spark node below the visor.
    let sparkCenter = CGPoint(
        x: frameRect.midX,
        y: visorRect.minY - frameH * 0.165
    )
    let sparkRadius = frameW * 0.092
    let sparkPath = nexusSparkPath(center: sparkCenter, radius: sparkRadius)

    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: s * 0.030,
        color: rgb(0xA5FFF4, alpha: 0.65)
    )
    ctx.addPath(sparkPath)
    ctx.setFillColor(rgb(0xFFFFFF, alpha: 0.95))
    ctx.fillPath()
    ctx.restoreGState()

    // Faint orbit ring around the spark.
    let orbitR = sparkRadius * 1.62
    ctx.addEllipse(in: CGRect(
        x: sparkCenter.x - orbitR,
        y: sparkCenter.y - orbitR,
        width: orbitR * 2,
        height: orbitR * 2
    ))
    ctx.setStrokeColor(rgb(0xFFFFFF, alpha: 0.22))
    ctx.setLineWidth(max(0.75, s * 0.0045))
    ctx.strokePath()

    let orbitDotR = max(0.6, s * 0.0075)
    ctx.setFillColor(rgb(0xCCFFF9, alpha: 0.90))
    ctx.fillEllipse(in: CGRect(
        x: sparkCenter.x + orbitR * 0.72 - orbitDotR,
        y: sparkCenter.y - orbitR * 0.72 - orbitDotR,
        width: orbitDotR * 2,
        height: orbitDotR * 2
    ))

    ctx.restoreGState() // end squircle clip

    // 12. Outer specular glass rim.
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.setStrokeColor(rgb(0xFFFFFF, alpha: 0.46))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.strokePath()

    let innerRim = cardRect.insetBy(dx: s * 0.006, dy: s * 0.006)
    let innerRimPath = continuousSquirclePath(in: innerRim, cornerRadius: radius * 0.985)
    ctx.addPath(innerRimPath)
    ctx.setStrokeColor(rgb(0xFFFFFF, alpha: 0.18))
    ctx.setLineWidth(max(0.75, s * 0.0035))
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

func savePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: image.width, height: image.height)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(
            domain: "NexusDroidIconGen",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"]
        )
    }
    try data.write(to: url, options: .atomic)
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, size) in specs {
    let image = renderIcon(pixelSize: size)
    try savePNG(image, to: outputDir.appendingPathComponent(filename))
}
"""


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    assets_dir = repo_root / "assets"
    assets_dir.mkdir(parents=True, exist_ok=True)
    icns_path = assets_dir / "NexusDroid.icns"

    iconutil_bin = shutil.which("iconutil") or "/usr/bin/iconutil"
    if not Path(iconutil_bin).exists():
        print("Error: iconutil not found (macOS required).", file=sys.stderr)
        return 1

    swift_bin = shutil.which("swift") or "/usr/bin/swift"
    if not Path(swift_bin).exists():
        print("Error: swift not found for CoreGraphics icon rendering.", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="nexus-droid-icon-") as tmp_dir:
        tmp_path = Path(tmp_dir)
        iconset_dir = tmp_path / "NexusDroid.iconset"
        iconset_dir.mkdir(parents=True, exist_ok=True)

        script_path = tmp_path / "render_icon.swift"
        script_path.write_text(SWIFT_RENDERER, encoding="utf-8")

        subprocess.run([swift_bin, str(script_path), str(iconset_dir)], check=True)

        tmp_icns = tmp_path / "NexusDroid.icns"
        subprocess.run(
            [iconutil_bin, "-c", "icns", str(iconset_dir), "-o", str(tmp_icns)],
            check=True,
        )

        # Atomic replace so a failed run never leaves a truncated icon.
        staging_icns = assets_dir / f".NexusDroid.icns.tmp.{os.getpid()}"
        shutil.copy2(tmp_icns, staging_icns)
        os.replace(staging_icns, icns_path)

    if icns_path.stat().st_size <= 0:
        print(f"Error: generated {icns_path.name} is empty.", file=sys.stderr)
        return 1

    print(f"Generated {icns_path} ({icns_path.stat().st_size:,} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
