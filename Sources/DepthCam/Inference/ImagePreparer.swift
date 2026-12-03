import CoreImage
import CoreML
import CoreVideo
import Foundation

/// Scales and crops camera frames for the models, and converts them to the planar float16 tensors they take.
final class ImagePreparer {
    let context = CIContext(options: [.cacheIntermediates: false])
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private let unitLUT: [Float16] = (0..<256).map { Float16(Float($0) / 255) }

    /// The centred rectangle of a `width` x `height` frame with the aspect ratio `aspect` (width over height).
    static func centerCrop(width: Int, height: Int, aspect: Double) -> CGRect {
        let (w, h) = (Double(width), Double(height))
        if w / h > aspect {
            let cropWidth = h * aspect
            return CGRect(x: (w - cropWidth) / 2, y: 0, width: cropWidth, height: h)
        } else {
            let cropHeight = w / aspect
            return CGRect(x: 0, y: (h - cropHeight) / 2, width: w, height: cropHeight)
        }
    }

    /// Renders `crop` of `image`, resized to fill `buffer` (BGRA), with a Lanczos filter.
    func render(_ image: CIImage, crop: CGRect, into buffer: CVPixelBuffer) {
        let (width, height) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        let scaleY = Double(height) / crop.height
        let scaleX = Double(width) / crop.width
        let cropped = image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        let scaled = cropped.applyingFilter(
            "CILanczosScaleTransform",
            parameters: [kCIInputScaleKey: scaleY, kCIInputAspectRatioKey: scaleX / scaleY])
        context.render(
            scaled, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: sRGB)
    }

    /// Copies `buffer` (BGRA, 8 bits) into `array`, a float16 (1, 3, H, W) tensor of RGB values in [0, 1].
    func fillPlanar(from buffer: CVPixelBuffer, into array: MLMultiArray) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let width = min(CVPixelBufferGetWidth(buffer), array.shape[3].intValue)
        let height = min(CVPixelBufferGetHeight(buffer), array.shape[2].intValue)
        unitLUT.withUnsafeBufferPointer { lut in
            array.withUnsafeMutableBytes { raw, strides in
                let out = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
                let (channel, row, column) = (strides[1], strides[2], strides[3])
                for y in 0..<height {
                    let pixels = (base + y * rowBytes).assumingMemoryBound(to: UInt8.self)
                    let red = out + y * row
                    let green = red + channel
                    let blue = green + channel
                    for x in 0..<width {
                        let p = pixels + 4 * x  // B, G, R, A
                        red[x * column] = lut[Int(p[2])]
                        green[x * column] = lut[Int(p[1])]
                        blue[x * column] = lut[Int(p[0])]
                    }
                }
            }
        }
    }

    /// A CGImage copy of `buffer`.
    func cgImage(of buffer: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: buffer)
        return context.createCGImage(image, from: image.extent)
    }

    /// Whether `buffer` (BGRA) is close to black, as from a covered or starting camera.
    static func isNearlyBlack(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for y in stride(from: 0, to: CVPixelBufferGetHeight(buffer), by: 8) {
            let row = (base + y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: 4 * CVPixelBufferGetWidth(buffer), by: 32)
            where max(row[x], row[x + 1], row[x + 2]) > 8 {
                return false
            }
        }
        return true
    }
}

func makeBGRABuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        kCVPixelBufferMetalCompatibilityKey: true,
        kCVPixelBufferCGImageCompatibilityKey: true,
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
    guard status == kCVReturnSuccess, let result = buffer else {
        throw AppError("Cannot allocate a \(width)x\(height) image buffer (\(status)).")
    }
    return result
}
