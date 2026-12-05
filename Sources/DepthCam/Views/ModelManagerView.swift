import SwiftUI

struct ModelManagerView: View {
    @Environment(AppModel.self) private var model
    @Environment(ModelLibrary.self) private var library

    var body: some View {
        @Bindable var library = library
        Form {
            Section {
                LabeledContent("Repository") {
                    HStack {
                        TextField("owner/name", text: $library.repository)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { Task { await library.refreshRemote() } }
                        Button("Default") { library.repository = ModelLibrary.defaultRepository }
                            .disabled(library.repository == ModelLibrary.defaultRepository)
                    }
                }
                Picker("Revision", selection: $library.revision) {
                    ForEach(library.revisions, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: library.revision) { Task { await library.refreshRemote() } }
                HStack {
                    Button {
                        Task { await library.refreshRemote() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(library.isRefreshing)
                    if library.isRefreshing { ProgressView().controlSize(.small) }
                    Spacer()
                    Link("Open on Hugging Face", destination: URL(string: "https://huggingface.co/\(library.repository)")
                         ?? URL(string: "https://huggingface.co/apple/DepthPro2-coreml")!)
                }
                if let error = library.remoteError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Hugging Face")
            } footer: {
                Text("Depth Pro 2 weights are licensed for research use only (see LICENSE_MODEL in Apple's repository). Smaller models (S, B) run in real time; L and H+ need much more memory.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Available") {
                if library.remote.isEmpty && !library.isRefreshing {
                    Text("Nothing listed.").foregroundStyle(.secondary)
                }
                ForEach(library.remote) { package in
                    RemotePackageRow(package: package)
                }
            }

            Section {
                if library.installed.isEmpty {
                    Text("No models installed yet.").foregroundStyle(.secondary)
                }
                ForEach(library.installed) { installed in
                    InstalledModelRow(installed: installed)
                }
            } header: {
                Text("Installed")
            } footer: {
                HStack {
                    Button("Import Package…") { library.importWithPanel() }
                    Button("Open Models Folder") { library.openModelsFolder() }
                    Button("Rescan") { library.scanInstalled() }
                    Spacer()
                    Button("Clear Compiled Cache") { ModelLoader.clearCache() }
                        .help("Removes compiled copies in ~/Library/Caches/DepthCam; they are rebuilt on the next load")
                }
            }
        }
        .formStyle(.grouped)
        .task {
            library.scanInstalled()
            if library.remote.isEmpty { await library.refreshRemote() }
        }
    }
}

struct RemotePackageRow: View {
    @Environment(ModelLibrary.self) private var library
    let package: RemotePackage

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(package.installedName).font(.body.monospaced())
                HStack(spacing: 6) {
                    KindBadge(kind: package.kind)
                    Text(ByteCountFormatter.string(fromByteCount: package.totalBytes, countStyle: .file))
                    if package.isArchive { Text("zip") }
                }
                .font(.caption).foregroundStyle(.secondary)
                if let error = library.downloadErrors[package.id] {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            Spacer()
            if let progress = library.downloads[package.id] {
                ProgressView(value: progress.fraction)
                    .frame(width: 140)
                Text("\(Int(progress.fraction * 100))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                Button("Cancel") { library.cancelDownload(package) }
            } else if library.isInstalled(package) {
                Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Update") { library.download(package) }
                    .help("Download again")
            } else {
                Button("Download") { library.download(package) }
            }
        }
    }
}

struct InstalledModelRow: View {
    @Environment(AppModel.self) private var model
    @Environment(ModelLibrary.self) private var library
    let installed: InstalledModel
    @State private var confirmDelete = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(installed.name).font(.body.monospaced())
                HStack(spacing: 6) {
                    KindBadge(kind: installed.kind)
                    Text(installed.source)
                    Text(ByteCountFormatter.string(fromByteCount: installed.bytes, countStyle: .file))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if installed.kind == .depth {
                if model.selectedModelID == installed.id {
                    Label("In use", systemImage: "checkmark").foregroundStyle(.secondary)
                } else {
                    Button("Use") { model.selectModel(installed.id) }
                }
            } else {
                Text("Used automatically").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                library.reveal(installed)
            } label: {
                Image(systemName: "folder")
            }
            .help("Show in Finder")
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Image(systemName: "trash")
            }
            .help("Delete")
            .confirmationDialog("Delete \(installed.name)?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { library.delete(installed) }
            }
        }
    }
}

struct KindBadge: View {
    let kind: ModelKind

    var body: some View {
        Text(kind.rawValue)
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(kind == .depth ? Color.blue.opacity(0.2) : Color.orange.opacity(0.2), in: Capsule())
    }
}
