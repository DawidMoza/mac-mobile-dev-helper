import Foundation

struct CustomPathList: Sendable {
    struct Entry: Identifiable, Sendable {
        let id: Int
        let text: String
        let url: URL?
        var item: CleanupItem?
        var issue: String?
    }

    let source: String
    var entries: [Entry]

    var items: [CleanupItem] { entries.compactMap(\.item) }

    // Keep nested paths independently selectable, but count a selected subtree only once.
    func roots(selected: Set<String>? = nil) -> [CleanupItem] {
        var roots: [CleanupItem] = []
        for item in items.sorted(by: { $0.path < $1.path }) {
            if let selected, !selected.contains(item.path) { continue }
            if !roots.contains(where: { item.path.hasPrefix($0.path + "/") }) {
                roots.append(item)
            }
        }
        return roots
    }
}

struct CustomCleanupPaths: Sendable {
    let homeDirectory: URL

    var fileURL: URL {
        homeDirectory.appendingPathComponent(
            "Library/Application Support/Mac Mobile Dev Helper/custom-cleanup-paths.txt"
        )
    }

    func read() throws -> String {
        do {
            return try String(contentsOf: fileURL, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return ""
        }
    }

    func save(_ text: String, replacing original: String) throws {
        guard try read() == original else { throw CustomCleanupError.configurationChanged }
        try createDirectory()
        try text.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    func prepareFileForEditing() throws -> URL {
        try createDirectory()
        do {
            try Data().write(to: fileURL, options: .withoutOverwriting)
        } catch CocoaError.fileWriteFileExists {
            // Keep existing text, including any edits from another app.
        }
        return fileURL
    }

    func configuredPaths() throws -> CustomPathList {
        let source = try read()
        var entries: [CustomPathList.Entry] = []
        for (index, line) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, !text.hasPrefix("#") else { continue }
            entries.append(.init(id: index, text: text, url: targetURL(for: text)))
        }
        return CustomPathList(source: source, entries: entries)
    }

    func add(_ paths: [String], to list: CustomPathList) throws {
        var seen = Set(list.entries.compactMap { $0.url?.path })
        let newline = list.source.contains("\r\n") ? "\r\n" : "\n"
        var text = list.source
        for path in paths {
            guard !path.contains(where: \.isNewline), path == path.trimmingCharacters(in: .whitespaces),
                  let url = targetURL(for: path) else { throw CustomCleanupError.invalidPath }
            guard seen.insert(url.path).inserted else { continue }
            if let last = text.last, !last.isNewline { text += newline }
            text += path + newline
        }
        guard text != list.source else { throw CustomCleanupError.duplicatePath }
        try save(text, replacing: list.source)
    }

    func remove(_ entry: CustomPathList.Entry, from list: CustomPathList) throws {
        var text = list.source
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.indices.contains(entry.id),
              lines[entry.id].trimmingCharacters(in: .whitespaces) == entry.text else {
            throw CustomCleanupError.configurationChanged
        }
        let line = lines[entry.id]
        let end = line.endIndex == text.endIndex ? text.endIndex : text.index(after: line.endIndex)
        text.removeSubrange(line.startIndex..<end)
        try save(text, replacing: list.source)
    }

    private func createDirectory() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
    }

    private func targetURL(for text: String) -> URL? {
        guard text.hasPrefix("/") || text.hasPrefix("~/"),
              !text.contains("\0"), !text.split(separator: "/").contains("..") else { return nil }
        let path = text.hasPrefix("~/") ? homeDirectory.path + String(text.dropFirst()) : text
        return URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
    }
}

enum CustomCleanupError: LocalizedError {
    case configurationChanged
    case invalidPath
    case duplicatePath
    case protectedPath
    case unsupportedFileType
    case couldNotOpenFile

    var errorDescription: String? {
        switch self {
        case .configurationChanged:
            "The text file changed. Refresh the list or reload the editor before trying again."
        case .invalidPath:
            "Enter an absolute path or a path starting with ~/ without parent-directory components."
        case .duplicatePath:
            "This path is already in the list."
        case .protectedPath:
            "This path includes a protected location or uses a symbolic link."
        case .unsupportedFileType:
            "Choose a regular file or folder."
        case .couldNotOpenFile:
            "macOS could not open the custom paths text file."
        }
    }
}
