import AppKit
import SwiftUI

struct CustomPathRows: View {
    @ObservedObject var model: CleanupViewModel
    let editList: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Removing a path only updates this list. Cleaning a folder deletes its contents.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Edit Custom Paths…", action: editList)
                Button(action: choosePaths) {
                    Label("Add Path…", systemImage: "plus")
                }
                .disabled(model.snapshot.customPaths == nil)
            }
            if let list = model.snapshot.customPaths {
                if list.entries.isEmpty {
                    Text("No custom paths yet. Add a file or folder to get started.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    VStack(spacing: 0) {
                        ForEach(list.entries) { entry in
                            if entry.id != list.entries.first?.id { Divider() }
                            row(entry)
                        }
                    }
                    .overlay { RoundedRectangle(cornerRadius: 10).stroke(.quaternary) }
                }
            } else if let error = model.snapshot.categories.first(where: { $0.id == .customPaths })?.scanErrors.first {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .disabled(model.isWorking)
    }

    private func row(_ entry: CustomPathList.Entry) -> some View {
        HStack(spacing: 12) {
            Toggle("", isOn: entry.item.map { model.customSelection($0.path) } ?? .constant(false))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel("Select \(entry.text)")
                .disabled(entry.item == nil)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let issue = entry.issue {
                    Text(issue).font(.caption).foregroundStyle(.orange)
                } else if entry.item == nil {
                    Text("Not found").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 10)
            if let item = entry.item {
                Text(CleanupViewModel.format(item.allocatedSize))
                    .font(.callout.monospacedDigit())
                    .fixedSize()
            }
            Button("Remove") {
                Task { await model.removeCustomPath(entry) }
            }
            .accessibilityLabel("Remove \(entry.text) from list")
            .help("Remove from the list without deleting the file or folder")
        }
        .padding(12)
    }

    private func choosePaths() {
        let panel = NSOpenPanel()
        panel.title = "Add Custom Paths"
        panel.prompt = "Add"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        Task { await model.addCustomPaths(paths) }
    }
}

struct CustomCleanupPathsView: View {
    let model: CleanupViewModel
    let onSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var original: String?
    @State private var text = ""
    @State private var errorMessage: String?
    @State private var isBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Custom Cleanup Paths")
                .font(.title2.bold())
            Text("Enter one file or folder per line. Use an absolute path or start with ~/. Lines beginning with # are comments.")
                .foregroundStyle(.secondary)

            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("Custom cleanup paths")
                .border(.quaternary)
                .disabled(original == nil || isBusy)
                .frame(minHeight: 180)

            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Open Text File") {
                    Task { await perform { try await model.openCustomPathsFile() } }
                }
                .disabled(isBusy || (original != nil && text != original))

                Button("Reload Text File") {
                    Task { await load() }
                }
                .disabled(isBusy)

                Spacer()

                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button("Save") {
                    guard let original else { return }
                    Task {
                        await perform {
                            try await model.saveCustomPaths(text, replacing: original)
                            onSave()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy || original == nil || text == original)
            }
        }
        .padding(24)
        .frame(width: 620)
        .task { await load() }
    }

    private func load() async {
        await perform {
            let saved = try await model.readCustomPaths()
            original = saved
            text = saved
        }
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        errorMessage = nil
        do {
            try await operation()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
