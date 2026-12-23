@preconcurrency import CoreGraphics
import Foundation

extension WorkflowLine {
    /// Vision may miss a small white filename on a wide blue row. Locate
    /// the selection by color, then re-read the controls and row at native
    /// resolution. Never replace conflicting text with the requested name.
    static func panelLines(_ image: CGImage, window: RectDTO, initial: [Self]) async throws -> [Self] {
        let sx = CGFloat(image.width) / window.width
        let sy = CGFloat(image.height) / window.height
        func read(_ region: CGRect) async throws -> [Self] {
            let pixels = region.applying(.init(scaleX: sx, y: sy)).integral
            guard let patch = image.cropping(to: pixels) else { throw WorkflowError.evidence }
            let bounds = RectDTO(x: 0, y: 0, width: pixels.width / sx, height: pixels.height / sy)
            let local = try await scan(patch, window: bounds)
            return local.map {
                Self(text: $0.text, rect: $0.rect.offsetBy(dx: pixels.minX / sx, dy: pixels.minY / sy),
                     confidence: $0.confidence, selected: $0.selected, corroborated: $0.corroborated)
            }
        }
        var result = initial
        func merge(_ item: Self) {
            let matches = result.indices.filter {
                result[$0].text == item.text && result[$0].rect.intersects(item.rect)
            }
            if matches.isEmpty { result.append(item) }
            else if matches.count == 1, let i = matches.first, item.confidence >= result[i].confidence {
                result[i] = item
            }
        }
        let buttons = CGRect(x: window.width - 320, y: window.height - 85, width: 320, height: 85)
        let controls = try await read(buttons).filter { ["Open", "Cancel", "打开", "取消"].contains($0.text) }
        guard controls.contains(where: { ["Open", "打开"].contains($0.text) }),
              controls.contains(where: { ["Cancel", "取消"].contains($0.text) }) else { return initial }
        for button in controls { merge(button) }

        // In this panel only one isolated blue band can prove selection.
        // Do not count a sidebar highlight or a second selection as evidence.
        for i in result.indices { result[i].selected = false }
        guard let band = blueBand(image, window: window) else { return result }
        var column = band
        column.size.width = min(600, band.width)
        for var item in try await read(column) where item.text.contains(".") && item.rect.maxX < column.maxX - 6 {
            let r = item.rect
            let box = CGRect(x: r.minX / window.width, y: 1 - r.maxY / window.height,
                             width: r.width / window.width, height: r.height / window.height)
            guard highlighted(image, box: box), !initial.contains(where: {
                $0.text != item.text && $0.rect.intersection(r).width > r.width * 0.5
            }) else { continue }
            item.selected = true
            merge(item)
        }
        return result
    }

    private static func blueBand(_ image: CGImage, window: RectDTO) -> CGRect? {
        // Count blue samples per scanline in a small, in-memory RGB grid.
        let w = 256, h = Int(window.height)
        guard h > 120, h <= 8192,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let bytes = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = bytes.assumingMemoryBound(to: UInt8.self)
        var left = w, right = 0, top = h, bottom = 0
        for y in 30..<(h - 60) {
            var start = w, end = 0, count = 0
            for x in 0..<w {
                let p = (y * w + x) * 4
                let b = Int(pixels[p + 2])
                if b - Int(pixels[p]) >= 70 && b - Int(pixels[p + 1]) >= 30 {
                    start = min(start, x)
                    end = x
                    count += 1
                }
            }
            guard count >= 18, end > w / 5 else { continue }
            left = min(left, start)
            right = max(right, end)
            top = min(top, y)
            bottom = y
        }
        guard (12...34).contains(bottom - top + 1) else { return nil }
        let step = window.width / CGFloat(w)
        let x = max(0, CGFloat(left) * step - 4)
        return CGRect(x: x, y: CGFloat(top - 8), width: min(window.width, CGFloat(right + 1) * step + 4) - x,
                      height: CGFloat(bottom - top + 17))
    }
}
