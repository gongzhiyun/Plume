import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// CoreGraphics native Set-of-Marks (SoM) Visual-AX Fusion Renderer (zero third-party deps).
/// Overlays color-coded bounding boxes and non-overlapping `#id` badges directly onto high-res screenshots
/// so Vision-Language Models select exact semantic controls by number instead of guessing pixels.
enum SoMRenderer {
    static var enabled: Bool {
        get {
            let pref = UserDefaults.standard
            return pref.object(forKey: "somOverlayEnabled") == nil ? true : pref.bool(forKey: "somOverlayEnabled")
        }
        set { UserDefaults.standard.set(newValue, forKey: "somOverlayEnabled") }
    }

    private struct Palette {
        let stroke: CGColor
        let badgeFill: CGColor
    }

    private static func palette(for kind: String) -> Palette {
        switch kind {
        case "输入框", "搜索框":
            return Palette(
                stroke: CGColor(red: 0.06, green: 0.72, blue: 0.45, alpha: 0.88),
                badgeFill: CGColor(red: 0.04, green: 0.54, blue: 0.34, alpha: 0.94)
            )
        case "开关", "选项":
            return Palette(
                stroke: CGColor(red: 0.95, green: 0.56, blue: 0.08, alpha: 0.90),
                badgeFill: CGColor(red: 0.80, green: 0.42, blue: 0.02, alpha: 0.95)
            )
        case "链接", "标签":
            return Palette(
                stroke: CGColor(red: 0.58, green: 0.28, blue: 0.92, alpha: 0.86),
                badgeFill: CGColor(red: 0.46, green: 0.18, blue: 0.78, alpha: 0.94)
            )
        case "菜单":
            return Palette(
                stroke: CGColor(red: 0.02, green: 0.65, blue: 0.82, alpha: 0.88),
                badgeFill: CGColor(red: 0.01, green: 0.48, blue: 0.64, alpha: 0.94)
            )
        default: // 按钮等
            return Palette(
                stroke: CGColor(red: 0.08, green: 0.48, blue: 0.98, alpha: 0.86),
                badgeFill: CGColor(red: 0.04, green: 0.36, blue: 0.84, alpha: 0.94)
            )
        }
    }

    /// Renders a high-clarity JPEG annotated with numbered SoM badges matching `ui.items` (`#1`..`#N`).
    nonisolated static func renderJPEG(
        from sourceImage: CGImage,
        items: [Desktop.UISnapshot.ControlMeta],
        maxPixels: Int = 1440,
        quality: Double = 0.80
    ) -> Data? {
        guard !items.isEmpty else {
            return ScreenFrame.encodeJPEG(sourceImage, maxPixels: maxPixels, quality: quality)
        }
        let srcW = Double(sourceImage.width)
        let srcH = Double(sourceImage.height)
        guard srcW > 0, srcH > 0 else { return nil }

        let scale = min(1.0, Double(maxPixels) / max(srcW, srcH))
        let outW = max(1, Int((srcW * scale).rounded()))
        let outH = max(1, Int((srcH * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo
        ) else {
            return ScreenFrame.encodeJPEG(sourceImage, maxPixels: maxPixels, quality: quality)
        }

        ctx.interpolationQuality = .high
        let fullRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        ctx.draw(sourceImage, in: fullRect)

        // CoreGraphics coordinate system is bottom-up (y=0 at bottom), whereas normalized 0..1000 is top-down.
        let wF = CGFloat(outW)
        let hF = CGFloat(outH)
        let fontSize: CGFloat = max(10.5, min(13.0, wF / 120.0))
        let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
        let whiteColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let haloColor = CGColor(red: 1, green: 1, blue: 1, alpha: 0.72)

        var placedBadges: [CGRect] = []
        placedBadges.reserveCapacity(items.count)

        // Cap visual markers to 75 highest-priority items so dense UIs stay legible.
        for item in items.prefix(75) {
            let nr = item.normRect
            guard nr.width > 0.5, nr.height > 0.5 else { continue }
            let bx = CGFloat(nr.minX / 1000.0) * wF
            let bw = max(10, CGFloat(nr.width / 1000.0) * wF)
            let bh = max(10, CGFloat(nr.height / 1000.0) * hF)
            let topY = CGFloat(nr.minY / 1000.0) * hF
            let by = hF - topY - bh
            let box = CGRect(x: bx, y: by, width: bw, height: bh)
            guard box.intersects(fullRect) else { continue }

            let pal = palette(for: item.kind)
            // Subtle outer white halo + colored hairline box so marks read clearly on both Dark & Light modes.
            let boxPath = CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.saveGState()
            ctx.setStrokeColor(haloColor)
            ctx.setLineWidth(2.4)
            ctx.addPath(boxPath)
            ctx.strokePath()
            ctx.setStrokeColor(pal.stroke)
            ctx.setLineWidth(1.3)
            ctx.addPath(boxPath)
            ctx.strokePath()
            ctx.restoreGState()

            // Compact numbered badge placed at corner with collision avoidance.
            let labelStr = "\(item.id)"
            let attrStr = NSAttributedString(string: labelStr, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: whiteColor
            ])
            let line = CTLineCreateWithAttributedString(attrStr)
            let textBounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let padX: CGFloat = 4.0
            let padY: CGFloat = 2.0
            let badgeW = max(15, ceil(textBounds.width) + padX * 2)
            let badgeH = max(14, ceil(fontSize) + padY * 2)

            let candidates: [CGRect] = [
                CGRect(x: box.minX - 2, y: box.maxY - badgeH * 0.65, width: badgeW, height: badgeH),
                CGRect(x: box.maxX - badgeW + 2, y: box.maxY - badgeH * 0.65, width: badgeW, height: badgeH),
                CGRect(x: box.minX - 2, y: box.minY - badgeH * 0.35, width: badgeW, height: badgeH),
                CGRect(x: box.maxX - badgeW + 2, y: box.minY - badgeH * 0.35, width: badgeW, height: badgeH),
                CGRect(x: box.midX - badgeW / 2, y: box.maxY + 1, width: badgeW, height: badgeH)
            ]

            var chosen = candidates[0]
            for cand in candidates {
                let clamped = CGRect(
                    x: max(1, min(wF - badgeW - 1, cand.minX)),
                    y: max(1, min(hF - badgeH - 1, cand.minY)),
                    width: badgeW, height: badgeH
                )
                if !placedBadges.contains(where: { $0.intersects(clamped) }) {
                    chosen = clamped
                    break
                }
            }
            chosen = CGRect(
                x: max(1, min(wF - badgeW - 1, chosen.minX)),
                y: max(1, min(hF - badgeH - 1, chosen.minY)),
                width: badgeW, height: badgeH
            )
            placedBadges.append(chosen)

            let pillPath = CGPath(roundedRect: chosen, cornerWidth: 4, cornerHeight: 4, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(pal.badgeFill)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.setStrokeColor(whiteColor)
            ctx.setLineWidth(0.9)
            ctx.addPath(pillPath)
            ctx.strokePath()
            ctx.textMatrix = .identity
            let tx = chosen.minX + (chosen.width - textBounds.width) / 2 - textBounds.minX
            let ty = chosen.minY + (chosen.height - textBounds.height) / 2 - textBounds.minY
            ctx.textPosition = CGPoint(x: tx, y: ty)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        guard let annotated = ctx.makeImage() else {
            return ScreenFrame.encodeJPEG(sourceImage, maxPixels: maxPixels, quality: quality)
        }
        return ScreenFrame.encodeJPEG(annotated, maxPixels: maxPixels, quality: quality)
    }
}
