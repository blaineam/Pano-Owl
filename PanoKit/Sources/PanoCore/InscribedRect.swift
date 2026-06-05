import Foundation

/// Largest axis-aligned rectangle of valid pixels inside an arbitrary mask — used
/// to auto-crop a stitched panorama to the biggest solid rectangle of real image
/// data, trimming the transparent/empty borders a warp leaves behind.
public enum InscribedRect {

    /// Largest all-`true` rectangle in a row-major boolean mask (`true` = valid
    /// pixel). Returns its top-left origin + size, or nil if nothing is valid.
    /// O(width × height) via the maximal-rectangle-in-histogram method.
    public static func largest(mask: [Bool], width: Int, height: Int)
        -> (x: Int, y: Int, width: Int, height: Int)? {
        guard width > 0, height > 0, mask.count == width * height else { return nil }

        var heights = [Int](repeating: 0, count: width)
        var best = (area: 0, x: 0, y: 0, w: 0, h: 0)

        for row in 0..<height {
            let base = row * width
            for x in 0..<width { heights[x] = mask[base + x] ? heights[x] + 1 : 0 }

            // Largest rectangle in this histogram; its bottom edge is `row`.
            var stack: [Int] = []   // indices of increasing bar heights
            var i = 0
            while i <= width {
                let cur = i < width ? heights[i] : 0
                if stack.isEmpty || cur >= heights[stack[stack.count - 1]] {
                    stack.append(i); i += 1
                } else {
                    let top = stack.removeLast()
                    let h = heights[top]
                    let left = stack.isEmpty ? 0 : stack[stack.count - 1] + 1
                    let w = i - left
                    let area = h * w
                    if area > best.area {
                        best = (area, left, row - h + 1, w, h)
                    }
                }
            }
        }
        return best.area > 0 ? (best.x, best.y, best.w, best.h) : nil
    }
}
