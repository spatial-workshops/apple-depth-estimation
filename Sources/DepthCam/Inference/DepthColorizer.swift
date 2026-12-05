import CoreGraphics
import Foundation

/// The Turbo colormap, from the polynomial approximation by Ruofei Du of Anton Mikhailov's design
/// (https://gist.github.com/mikhailov-work/0d177465a8151eb6ede1768d51d476c7, Apache-2.0).
enum Turbo {
    static func rgb(_ x: Double) -> (r: Double, g: Double, b: Double) {
        let x = min(max(x, 0), 1)
        let v4 = (1.0, x, x * x, x * x * x)
        let v2 = (v4.2 * v4.2, v4.3 * v4.2)
        func dot4(_ a: (Double, Double, Double, Double)) -> Double { v4.0 * a.0 + v4.1 * a.1 + v4.2 * a.2 + v4.3 * a.3 }
        func dot2(_ a: (Double, Double)) -> Double { v2.0 * a.0 + v2.1 * a.1 }
        let r = dot4((0.13572138, 4.61539260, -42.66032258, 132.13108234)) + dot2((-152.94239396, 59.28637943))
        let g = dot4((0.09140261, 2.19418839, 4.84296658, -14.18503333)) + dot2((4.27729857, 2.82956604))
        let b = dot4((0.10667330, 12.64194608, -60.58204836, 110.36276771)) + dot2((-89.90310912, 27.34824973))
        return (min(max(r, 0), 1), min(max(g, 0), 1), min(max(b, 0), 1))
    }

    /// 256 RGBA entries.
    static let table: [UInt32] = (0..<256).map { i in
        let c = rgb(Double(i) / 255)
        let (r, g, b) = (UInt32(c.r * 255), UInt32(c.g * 255), UInt32(c.b * 255))
        // Memory order R, G, B, A on little-endian.
        return r | (g << 8) | (b << 16) | (255 << 24)
    }
}

/// Turns a depth map into a colour image: near is red, far is blue, on a log scale between `range`.
final class DepthColorizer {
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// The colormap position of `meters` in `range`: 1 at the near end, 0 at the far end.
    static func position(of meters: Double, in range: ClosedRange<Double>) -> Double {
        guard meters.isFinite, meters > 0 else { return 0 }
        let near = max(range.lowerBound, 1e-3)
        let far = max(range.upperBound, near * 1.001)
        return 1 - min(max(log(meters / near) / log(far / near), 0), 1)
    }

    func image(of depth: DepthMap, range: ClosedRange<Double>) -> CGImage? {
        guard depth.scale > 0 else { return nil }
        let count = depth.width * depth.height
        let near = max(range.lowerBound, 1e-3)
        let far = max(range.upperBound, near * 1.001)
        // t = 1 - log(scale / (inverse * near)) / log(far / near) = a + b * log(inverse)
        let logSpan = Float(log(far / near))
        let a = Float(1 - log(depth.scale / near) / Double(logSpan))
        let b = 1 / logSpan
        var pixels = [UInt32](repeating: Turbo.table[0], count: count)
        Turbo.table.withUnsafeBufferPointer { lut in
            depth.inverse.withUnsafeBufferPointer { inverse in
                pixels.withUnsafeMutableBufferPointer { out in
                    for i in 0..<count {
                        let v = inverse[i]
                        guard v > 0, v.isFinite else { continue }
                        let t = min(max(a + b * logf(v), 0), 1)
                        out[i] = lut[Int(t * 255)]
                    }
                }
            }
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: depth.width, height: depth.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: depth.width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
