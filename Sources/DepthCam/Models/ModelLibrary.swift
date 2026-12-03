import AppKit
import Foundation
import Observation

enum ModelKind: String, Sendable {
    case depth = "Depth"
    case fieldOfView = "Field of view"

    static func of(name: String) -> ModelKind {
        name.lowercased().contains("fov") ? .fieldOfView : .depth
    }
}

/// A Core ML package in a Hugging Face repository: a `.mlpackage` (or `.mlmodelc`) folder, or a zip of one.
struct RemotePackage: Identifiable, Hashable, Sendable {
    struct File: Hashable, Sendable {
        let path: String
        let size: Int64
    }

    /// The package's path in the repository, e.g. `depthpro2-s_w4.mlpackage`.
    let path: String
    let files: [File]
    let isArchive: Bool

    var id: String { path }
    var name: String { String(path.split(separator: "/").last ?? Substring(path)) }
    /// The installed package's folder name.
    var installedName: String { isArchive ? String(name.dropLast(4)) : name }
    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    var kind: ModelKind { ModelKind.of(name: name) }
}

/// A package on disk, under the app's models folder.
struct InstalledModel: Identifiable, Hashable, Sendable {
    let url: URL
    /// "owner/repo @ revision", or "Imported".
    let source: String
    let bytes: Int64

    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var kind: ModelKind { ModelKind.of(name: name) }
    var title: String { url.deletingPathExtension().lastPathComponent }
}

struct DownloadProgress: Sendable {
    var bytes: Int64 = 0
    var total: Int64
    var fraction: Double { total > 0 ? min(Double(bytes) / Double(total), 1) : 0 }
}

/// Lists the Core ML packages of a Hugging Face repository, downloads them, and manages the installed ones in
/// ~/Library/Application Support/DepthCam/Models/<owner>__<repo>/<revision>/<package>.
@MainActor
@Observable
final class ModelLibrary {
    static let defaultRepository = "apple/DepthPro2-coreml"
    static let importedFolder = "Imported"

    var repository: String {
        didSet { UserDefaults.standard.set(repository, forKey: "models.repository") }
    }
    var revision: String {
        didSet { UserDefaults.standard.set(revision, forKey: "models.revision") }
    }
    private(set) var revisions: [String] = ["main"]
    private(set) var remote: [RemotePackage] = []
    private(set) var installed: [InstalledModel] = []
    private(set) var remoteError: String?
    private(set) var isRefreshing = false
    private(set) var downloads: [String: DownloadProgress] = [:]
    private(set) var downloadErrors: [String: String] = [:]

    /// Called after a model is installed or removed.
    @ObservationIgnored var onInstalledChanged: (() -> Void)?
    @ObservationIgnored private var downloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let downloader = FileDownloader(headers: ModelLibrary.authorizationHeaders())

    let root: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("DepthCam/Models", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: root.appendingPathComponent(Self.importedFolder), withIntermediateDirectories: true)
        repository = UserDefaults.standard.string(forKey: "models.repository") ?? Self.defaultRepository
        revision = UserDefaults.standard.string(forKey: "models.revision") ?? "main"
    }

    var depthModels: [InstalledModel] { installed.filter { $0.kind == .depth } }
    var fieldOfViewModels: [InstalledModel] { installed.filter { $0.kind == .fieldOfView } }

    // MARK: Hugging Face

    /// A token from $HF_TOKEN or the file `hf auth login` writes, for private or gated repositories.
    nonisolated static func authorizationHeaders() -> [String: String] {
        let environment = ProcessInfo.processInfo.environment
        var token = environment["HF_TOKEN"] ?? environment["HUGGING_FACE_HUB_TOKEN"]
        if token == nil {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let path = environment["HF_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("token") }
                ?? home.appendingPathComponent(".cache/huggingface/token")
            token = try? String(contentsOf: path, encoding: .utf8)
        }
        guard let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(trimmed)"]
    }

    private static func encodePath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? String($0) }
            .joined(separator: "/")
    }

    private static func encodeRevision(_ revision: String) -> String {
        revision.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/")))
            ?? revision
    }

    private func fileURL(_ path: String) -> URL? {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(Self.encodeRevision(revision))/\(Self.encodePath(path))")
    }

    private struct TreeEntry: Decodable {
        struct LFS: Decodable { let size: Int64? }
        let type: String
        let path: String
        let size: Int64?
        let lfs: LFS?
    }

    private struct Refs: Decodable {
        struct Ref: Decodable { let name: String }
        let branches: [Ref]?
        let tags: [Ref]?
    }

    private static func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (field, value) in authorizationHeaders() { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AppError("No HTTP response from \(url.host ?? "server").") }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw AppError("HTTP \(http.statusCode) from \(url.path): \(body)")
        }
        return (data, http)
    }

    /// The next page of a paginated Hugging Face listing, from the Link header.
    private static func nextPage(_ response: HTTPURLResponse) -> URL? {
        guard let link = response.value(forHTTPHeaderField: "Link") else { return nil }
        for part in link.split(separator: ",") where part.contains("rel=\"next\"") {
            if let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">"), start < end {
                return URL(string: String(part[part.index(after: start)..<end]))
            }
        }
        return nil
    }

    /// Lists the repository's branches and tags, and the packages at the current revision.
    func refreshRemote() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        remoteError = nil
        defer { isRefreshing = false }
        let repo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if let refsURL = URL(string: "https://huggingface.co/api/models/\(repo)/refs"),
               let (data, _) = try? await Self.fetch(refsURL),
               let refs = try? JSONDecoder().decode(Refs.self, from: data) {
                let names = (refs.branches ?? []).map(\.name) + (refs.tags ?? []).map(\.name)
                revisions = names.isEmpty ? ["main"] : names
                if !revisions.contains(revision) { revisions.append(revision) }
            }

            guard var next = URL(string:
                "https://huggingface.co/api/models/\(repo)/tree/\(Self.encodeRevision(revision))?recursive=true")
            else { throw AppError("“\(repo)” is not a valid repository name.") }
            var entries: [TreeEntry] = []
            for _ in 0..<100 {
                let (data, response) = try await Self.fetch(next)
                entries += try JSONDecoder().decode([TreeEntry].self, from: data)
                guard let page = Self.nextPage(response) else { break }
                next = page
            }
            remote = Self.packages(from: entries)
            if remote.isEmpty {
                remoteError = "No .mlpackage, .mlmodelc or zipped package found in \(repo) at \(revision)."
            }
        } catch {
            remote = []
            remoteError = "Cannot list \(repo): \(error.localizedDescription)"
        }
    }

    /// Depth models first, then field-of-view models.
    nonisolated private static func rank(_ kind: ModelKind) -> Int { kind == .fieldOfView ? 1 : 0 }

    private static func packages(from entries: [TreeEntry]) -> [RemotePackage] {
        var folders: [String: [RemotePackage.File]] = [:]
        var archives: [RemotePackage] = []
        for entry in entries where entry.type == "file" {
            let file = RemotePackage.File(path: entry.path, size: entry.lfs?.size ?? entry.size ?? 0)
            let components = entry.path.split(separator: "/").map(String.init)
            if let index = components.firstIndex(where: { $0.hasSuffix(".mlpackage") || $0.hasSuffix(".mlmodelc") }),
               index < components.count - 1 {
                folders[components[...index].joined(separator: "/"), default: []].append(file)
            } else if entry.path.hasSuffix(".mlpackage.zip") || entry.path.hasSuffix(".mlmodelc.zip") {
                archives.append(RemotePackage(path: entry.path, files: [file], isArchive: true))
            }
        }
        let packages = folders.map { RemotePackage(path: $0.key, files: $0.value, isArchive: false) } + archives
        return packages.sorted { (rank($0.kind), $0.totalBytes) < (rank($1.kind), $1.totalBytes) }
    }

    // MARK: Installed models

    private var repositoryFolder: URL {
        root.appendingPathComponent(repository.replacingOccurrences(of: "/", with: "__"), isDirectory: true)
            .appendingPathComponent(revision.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
    }

    func installURL(for package: RemotePackage) -> URL {
        repositoryFolder.appendingPathComponent(package.installedName, isDirectory: true)
    }

    func isInstalled(_ package: RemotePackage) -> Bool {
        FileManager.default.fileExists(atPath: installURL(for: package).path)
    }

    /// Finds every package under the models folder.
    func scanInstalled() {
        let fm = FileManager.default
        var found: [InstalledModel] = []
        guard let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { installed = []; return }
        for case let url as URL in enumerator {
            let ext = url.pathExtension
            guard ext == "mlpackage" || ext == "mlmodelc" else { continue }
            enumerator.skipDescendants()
            let relative = url.path.dropFirst(root.path.count).split(separator: "/").map(String.init)
            let source: String
            if relative.count >= 3 {
                source = "\(relative[0].replacingOccurrences(of: "__", with: "/")) @ \(relative[1])"
            } else if relative.first == Self.importedFolder {
                source = "Imported"
            } else {
                source = "Local"
            }
            found.append(InstalledModel(url: url, source: source, bytes: Self.size(of: url)))
        }
        installed = found.sorted { (Self.rank($0.kind), $0.bytes, $0.name) < (Self.rank($1.kind), $1.bytes, $1.name) }
    }

    nonisolated private static func size(of folder: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    func delete(_ model: InstalledModel) {
        ModelLoader.removeCompiled(for: model.url)
        try? FileManager.default.removeItem(at: model.url)
        scanInstalled()
        onInstalledChanged?()
    }

    func reveal(_ model: InstalledModel) {
        NSWorkspace.shared.activateFileViewerSelecting([model.url])
    }

    func openModelsFolder() {
        NSWorkspace.shared.open(root)
    }

    /// Copies packages the user picks into the Imported folder.
    func importWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Core ML packages"
        panel.message = "Choose Depth Pro 2 .mlpackage or .mlmodelc packages (from `python -m demo.export`)."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let folder = root.appendingPathComponent(Self.importedFolder, isDirectory: true)
        var errors: [String] = []
        for url in panel.urls {
            guard ["mlpackage", "mlmodelc"].contains(url.pathExtension) else {
                errors.append("\(url.lastPathComponent) is not a .mlpackage or .mlmodelc")
                continue
            }
            let destination = folder.appendingPathComponent(url.lastPathComponent)
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    ModelLoader.removeCompiled(for: destination)
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: url, to: destination)
            } catch {
                errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !errors.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Some packages were not imported"
            alert.informativeText = errors.joined(separator: "\n")
            alert.runModal()
        }
        scanInstalled()
        onInstalledChanged?()
    }

    // MARK: Downloads

    func download(_ package: RemotePackage) {
        guard downloadTasks[package.id] == nil else { return }
        let destination = installURL(for: package)
        let fileURLs = package.files.map { ($0, fileURL($0.path)) }
        let staging = root.appendingPathComponent(".staging/\(UUID().uuidString)", isDirectory: true)
        let prefixToDrop = package.path.split(separator: "/").dropLast().joined(separator: "/")
        downloads[package.id] = DownloadProgress(total: package.totalBytes)
        downloadErrors[package.id] = nil
        let downloader = downloader

        downloadTasks[package.id] = Task { [weak self] in
            do {
                var completed: Int64 = 0
                for (file, url) in fileURLs {
                    guard let url else { throw AppError("Cannot build a URL for \(file.path).") }
                    var relative = file.path
                    if !prefixToDrop.isEmpty { relative = String(relative.dropFirst(prefixToDrop.count + 1)) }
                    let target = staging.appendingPathComponent(relative)
                    let base = completed
                    let id = package.id
                    try await downloader.download(url, to: target) { [weak self] written in
                        Task { @MainActor [weak self] in self?.downloads[id]?.bytes = base + written }
                    }
                    completed += file.size
                    self?.downloads[package.id]?.bytes = completed
                }

                var source = staging.appendingPathComponent(package.name)
                if package.isArchive {
                    let unzipped = staging.appendingPathComponent("unzipped", isDirectory: true)
                    try await Self.unzip(source, to: unzipped)
                    guard let found = Self.findPackage(in: unzipped) else {
                        throw AppError("\(package.name) has no .mlpackage or .mlmodelc inside.")
                    }
                    source = found
                }
                let fm = FileManager.default
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destination.path) {
                    ModelLoader.removeCompiled(for: destination)
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: source, to: destination)
                try? fm.removeItem(at: staging)
                self?.finishDownload(package.id, error: nil)
            } catch {
                try? FileManager.default.removeItem(at: staging)
                let message = (error as? URLError)?.code == .cancelled || error is CancellationError
                    ? nil : error.localizedDescription
                self?.finishDownload(package.id, error: message)
            }
        }
    }

    func cancelDownload(_ package: RemotePackage) {
        downloadTasks[package.id]?.cancel()
    }

    private func finishDownload(_ id: String, error: String?) {
        downloadTasks[id] = nil
        downloads[id] = nil
        downloadErrors[id] = error
        scanInstalled()
        onInstalledChanged?()
    }

    nonisolated private static func findPackage(in folder: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in enumerator where ["mlpackage", "mlmodelc"].contains(url.pathExtension) {
            return url
        }
        return nil
    }

    nonisolated private static func unzip(_ archive: URL, to folder: URL) async throws {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-x", "-k", archive.path, folder.path]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw AppError("Unzipping \(archive.lastPathComponent) failed (\(process.terminationStatus)).")
            }
        }.value
    }
}
