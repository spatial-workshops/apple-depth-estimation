import CoreML
import CryptoKit
import Foundation

/// Where Core ML may run the depth model.
enum ComputeChoice: String, CaseIterable, Identifiable, Sendable {
    case gpu = "GPU"
    case neuralEngine = "Neural Engine"
    case all = "All"

    var id: String { rawValue }

    var units: MLComputeUnits {
        switch self {
        case .gpu: .cpuAndGPU
        case .neuralEngine: .cpuAndNeuralEngine
        case .all: .all
        }
    }
}

/// One input size of a multi-resolution package: the function `res_<W>x<H>`.
struct ModelFunction: Identifiable, Hashable, Sendable {
    let name: String
    let width: Int
    let height: Int

    var id: String { name }
    var title: String { "\(width) × \(height)" }

    init?(name: String) {
        guard name.hasPrefix("res_") else { return nil }
        let size = name.dropFirst(4).split(separator: "x").compactMap { Int($0) }
        guard size.count == 2 else { return nil }
        self.name = name
        (width, height) = (size[0], size[1])
    }
}

/// Compiles packages once, caching the compiled model in ~/Library/Caches/DepthCam/Compiled, and loads them.
enum ModelLoader {
    static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DepthCam/Compiled", isDirectory: true)
    }

    private static func cacheFolder(for package: URL) -> URL {
        let digest = SHA256.hash(data: Data(package.standardizedFileURL.path.utf8))
        let key = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return cacheRoot.appendingPathComponent(key, isDirectory: true)
    }

    /// A stamp that changes when the package changes.
    private static func stamp(of package: URL) -> String {
        let manifest = package.appendingPathComponent("Manifest.json")
        let attributes = (try? FileManager.default.attributesOfItem(atPath: manifest.path))
            ?? (try? FileManager.default.attributesOfItem(atPath: package.path)) ?? [:]
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return "\(date)-\(size)"
    }

    /// The compiled form of `package` (a .mlpackage, or a .mlmodelc which is returned as is).
    static func compiled(_ package: URL) async throws -> URL {
        if package.pathExtension == "mlmodelc" { return package }
        let fm = FileManager.default
        let folder = cacheFolder(for: package)
        let compiledURL = folder.appendingPathComponent("model.mlmodelc", isDirectory: true)
        let stampURL = folder.appendingPathComponent("stamp.txt")
        let currentStamp = stamp(of: package)
        if fm.fileExists(atPath: compiledURL.path),
           (try? String(contentsOf: stampURL, encoding: .utf8)) == currentStamp {
            return compiledURL
        }
        try? fm.removeItem(at: folder)
        let temporary = try await MLModel.compileModel(at: package)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.moveItem(at: temporary, to: compiledURL)
        try currentStamp.write(to: stampURL, atomically: true, encoding: .utf8)
        return compiledURL
    }

    /// Removes the cached compiled copy of `package`.
    static func removeCompiled(for package: URL) {
        try? FileManager.default.removeItem(at: cacheFolder(for: package))
    }

    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheRoot)
    }

    /// The size functions (`res_<W>x<H>`) of a compiled model, smallest first; empty for a single-size package.
    static func functions(ofCompiled url: URL) async -> [ModelFunction] {
        guard let asset = try? MLModelAsset(url: url), let names = try? await asset.functionNames else { return [] }
        return names.compactMap(ModelFunction.init(name:))
            .sorted { ($0.width * $0.height, $0.width) < ($1.width * $1.height, $1.width) }
    }

    static func load(compiled url: URL, function: String?, units: MLComputeUnits) async throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        configuration.functionName = function
        return try await MLModel.load(contentsOf: url, configuration: configuration)
    }
}
