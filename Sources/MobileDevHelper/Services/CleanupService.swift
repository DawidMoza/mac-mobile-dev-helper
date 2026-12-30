import AppKit
import Foundation

struct CleanupPaths: Sendable {
    let homeDirectory: URL
    let temporaryDirectory: URL
    var codexHomeOverride: URL? = nil
    var claudeHomeOverride: URL? = nil
    var codexSQLiteHomeOverride: URL? = nil

    static let live = CleanupPaths(
        homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
        temporaryDirectory: URL(fileURLWithPath: "/private/tmp", isDirectory: true),
        codexHomeOverride: environmentDirectory("CODEX_HOME"),
        claudeHomeOverride: environmentDirectory("CLAUDE_CONFIG_DIR"),
        codexSQLiteHomeOverride: environmentDirectory("CODEX_SQLITE_HOME")
    )

    private static func environmentDirectory(_ key: String) -> URL? {
        guard let value = ProcessInfo.processInfo.environment[key], value.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: value, isDirectory: true)
    }

    var codexHome: URL { codexHomeOverride ?? homeDirectory.appendingPathComponent(".codex") }
    var claudeHome: URL { claudeHomeOverride ?? homeDirectory.appendingPathComponent(".claude") }
    var codexSQLiteHome: URL { codexSQLiteHomeOverride ?? codexHome }

    var coreDeviceDeltas: URL {
        homeDirectory
            .appendingPathComponent("Library/Containers/com.apple.CoreDevice.CoreDeviceService")
            .appendingPathComponent("Data/Library/Caches/AppInstallationBinaryDeltas", isDirectory: true)
    }

    var cursorGlobalStorage: URL {
        homeDirectory
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage", isDirectory: true)
    }

    var cursorBackup: URL {
        cursorGlobalStorage.appendingPathComponent("state.vscdb.backup")
    }

    var activeCursorDatabase: URL {
        cursorGlobalStorage.appendingPathComponent("state.vscdb")
    }

    var activeCursorDatabaseWAL: URL {
        cursorGlobalStorage.appendingPathComponent("state.vscdb-wal")
    }

    var activeCursorDatabaseSHM: URL {
        cursorGlobalStorage.appendingPathComponent("state.vscdb-shm")
    }

    var compactingCursorDatabase: URL {
        cursorGlobalStorage.appendingPathComponent("state.vscdb.compacting")
    }

    var xcodeDerivedData: URL {
        homeDirectory
            .appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
    }

    var xcodeDocumentationCache: URL {
        homeDirectory
            .appendingPathComponent("Library/Developer/Xcode/DocumentationCache", isDirectory: true)
    }

    var xcodeDocumentationIndex: URL {
        homeDirectory
            .appendingPathComponent("Library/Developer/Xcode/DocumentationIndex", isDirectory: true)
    }
}

actor CleanupService {
    private static let temporaryExtensions: Set<String> = [
        "apk", "ipa", "pck", "xcframework", "xcodeproj"
    ]

    private static let temporaryDirectoryPrefixes = [
        "godot-", "ios-", "xcode-", "qaas-", "screw-"
    ]

    private let paths: CleanupPaths
    private let isCursorRunning: @Sendable () -> Bool
    private let sqliteExecutable: URL
    private let diskUsageReader: @Sendable (URL) -> DiskUsage?
    private let isAgentRunning: @Sendable (CleanupAgent) -> Bool
    private let customPaths: CustomCleanupPaths

    init(
        paths: CleanupPaths = .live,
        isCursorRunning: @escaping @Sendable () -> Bool = CleanupService.detectCursorRunning,
        sqliteExecutable: URL = URL(fileURLWithPath: "/usr/bin/sqlite3"),
        diskUsageReader: @escaping @Sendable (URL) -> DiskUsage? = CleanupService.readDiskUsage,
        isAgentRunning: @escaping @Sendable (CleanupAgent) -> Bool = CleanupService.detectAgentRunning
    ) {
        self.paths = paths
        self.isCursorRunning = isCursorRunning
        self.sqliteExecutable = sqliteExecutable
        self.diskUsageReader = diskUsageReader
        self.isAgentRunning = isAgentRunning
        self.customPaths = CustomCleanupPaths(homeDirectory: paths.homeDirectory)
    }

    func scan() -> CleanupSnapshot {
        let coreDevice = scanChildren(
            at: paths.coreDeviceDeltas,
            categoryID: .coreDeviceDeltas,
            matches: { _ in true }
        )
        let xcodeCaches = scanXcodeCompilationCachesAndIndexes()
        let temporaryFiles = scanChildren(
            at: paths.temporaryDirectory,
            categoryID: .mobileBuildTemporaryFiles,
            matches: isRecognizedTemporaryItem
        )
        let cursorBackup = scanSingleFile(
            at: paths.cursorBackup,
            categoryID: .cursorBackup
        )

        let agentCategories = [CleanupCategoryID.codexCaches, .codexHistory, .claudeCodeCaches, .claudeCodeHistory]
            .map(scanAgentFiles)
        let databases = scanCodexDatabases()
        return CleanupSnapshot(
            categories: [coreDevice, xcodeCaches, temporaryFiles, cursorBackup] + agentCategories + [scanCustomPaths()],
            cursorDatabase: scanCursorDatabase(),
            diskUsage: diskUsageReader(paths.homeDirectory),
            codexDatabases: databases.items,
            runningAgents: Set(CleanupAgent.allCases.filter(isAgentRunning)),
            agentDatabaseScanErrors: databases.errors
        )
    }

    func readCustomPaths() throws -> String {
        try customPaths.read()
    }

    func saveCustomPaths(_ text: String, replacing original: String) throws {
        try customPaths.save(text, replacing: original)
    }

    func addCustomPaths(_ paths: [String], to list: CustomPathList) throws {
        try customPaths.add(paths, to: list)
    }

    func removeCustomPath(_ entry: CustomPathList.Entry, from list: CustomPathList) throws {
        try customPaths.remove(entry, from: list)
    }

    func prepareCustomPathsFileForEditing() throws -> URL {
        try customPaths.prepareFileForEditing()
    }

    func compactCursorDatabase() throws -> CursorCompactResult {
        guard !isCursorRunning() else {
            throw CursorCompactError.cursorIsRunning
        }
        guard FileManager.default.fileExists(atPath: paths.activeCursorDatabase.path) else {
            throw CursorCompactError.databaseMissing
        }
        guard FileManager.default.isExecutableFile(atPath: sqliteExecutable.path) else {
            throw CursorCompactError.sqliteMissing
        }

        let sizeBefore = existingAllocatedSize(at: paths.activeCursorDatabase) ?? 0
        if let available = volumeAvailableCapacity(at: paths.activeCursorDatabase),
           available < CursorDatabaseStatus.minimumFreeSpaceToCompact {
            throw CursorCompactError.notEnoughDiskSpace(
                needed: CursorDatabaseStatus.minimumFreeSpaceToCompact,
                available: available
            )
        }

        let compactingURL = paths.compactingCursorDatabase
        try? FileManager.default.removeItem(at: compactingURL)
        do {
            try rebuildCompactedDatabase(to: compactingURL)
            try replaceActiveDatabase(with: compactingURL)
        } catch {
            try? FileManager.default.removeItem(at: compactingURL)
            throw error
        }

        let sizeAfter = existingAllocatedSize(at: paths.activeCursorDatabase) ?? 0
        return CursorCompactResult(sizeBefore: sizeBefore, sizeAfter: sizeAfter)
    }

    func clean(items: [CleanupItem]) -> CleanupResult {
        let fileManager = FileManager.default
        var removedCount = 0
        var reclaimedSize: Int64 = 0
        var failures: [CleanupFailure] = []
        let runningAgents = Set(Set(items.compactMap { $0.categoryID.agent }).filter(isAgentRunning))
        let configuredPaths = items.contains { $0.categoryID == .customPaths }
            ? Set((try? customPaths.configuredPaths().entries.compactMap { $0.url?.path }) ?? [])
            : []

        for item in items {
            if let agent = item.categoryID.agent, runningAgents.contains(agent) {
                failures.append(CleanupFailure(path: item.path, message: AgentCleanupError.appIsRunning(agent).localizedDescription))
                continue
            }
            guard isAllowedForDeletion(item, configuredPaths: configuredPaths) else {
                failures.append(
                    CleanupFailure(path: item.path, message: "The path is outside the cleanup allowlist.")
                )
                continue
            }

            guard fileManager.fileExists(atPath: item.path) else {
                continue
            }

            do {
                let url = URL(fileURLWithPath: item.path)
                let size = item.categoryID == .customPaths ? try customTargetSize(at: url) : item.allocatedSize
                try fileManager.removeItem(at: url)
                removedCount += 1
                reclaimedSize += size
            } catch {
                failures.append(CleanupFailure(path: item.path, message: error.localizedDescription))
            }
        }

        return CleanupResult(
            removedCount: removedCount,
            reclaimedSize: reclaimedSize,
            failures: failures
        )
    }

    static func detectCursorRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { application in
            if application.bundleIdentifier == "com.todesktop.230313mzl4w4u92" {
                return true
            }
            let name = (application.localizedName ?? "").lowercased()
            return name == "cursor" || name.hasPrefix("cursor helper")
        }
    }

    static func readDiskUsage(at url: URL) -> DiskUsage? {
        // URL volume resource values can stay cached across scans. Query the filesystem
        // directly so refreshes after deletion or database replacement read current space.
        guard let attributes = try? FileManager.default.attributesOfFileSystem(
            forPath: url.path
        ),
        let total = (attributes[.systemSize] as? NSNumber)?.int64Value, total > 0,
        let available = (attributes[.systemFreeSize] as? NSNumber)?.int64Value else {
            return nil
        }

        return DiskUsage(
            totalCapacity: total,
            availableCapacity: min(total, max(0, available))
        )
    }

    private func scanCursorDatabase() -> CursorDatabaseStatus? {
        guard let allocatedSize = existingAllocatedSize(at: paths.activeCursorDatabase) else {
            return nil
        }
        return CursorDatabaseStatus(
            path: paths.activeCursorDatabase.path,
            allocatedSize: allocatedSize,
            walSize: existingAllocatedSize(at: paths.activeCursorDatabaseWAL) ?? 0,
            isCursorRunning: isCursorRunning(),
            availableDiskSpace: volumeAvailableCapacity(at: paths.activeCursorDatabase)
        )
    }

    private func volumeAvailableCapacity(at url: URL) -> Int64? {
        diskUsageReader(url)?.availableCapacity
    }

    private func rebuildCompactedDatabase(to destination: URL) throws {
        let tables = try sqliteMasterObjects(from: paths.activeCursorDatabase, type: "table")
        let indexes = try sqliteMasterObjects(from: paths.activeCursorDatabase, type: "index")
        let views = try sqliteMasterObjects(from: paths.activeCursorDatabase, type: "view")
        let triggers = try sqliteMasterObjects(from: paths.activeCursorDatabase, type: "trigger")

        var statements = [
            "PRAGMA journal_mode=OFF;",
            "PRAGMA synchronous=OFF;",
            "ATTACH DATABASE \(quoteSQLString(paths.activeCursorDatabase.path)) AS src;"
        ]

        for table in tables {
            statements.append(statement(from: table.sql))
            let quoted = quoteSQLIdentifier(table.name)
            if table.name == "cursorDiskKV" {
                statements.append(
                    """
                    INSERT INTO \(quoted) SELECT * FROM src.\(quoted)
                    WHERE key NOT LIKE 'agentKv:%'
                      AND key NOT LIKE 'bubbleId:%'
                      AND key NOT LIKE 'checkpointId:%'
                      AND key NOT LIKE 'composerData:%';
                    """
                )
            } else {
                statements.append("INSERT INTO \(quoted) SELECT * FROM src.\(quoted);")
            }
        }

        for object in indexes + views + triggers {
            statements.append(statement(from: object.sql))
        }

        statements.append("DETACH DATABASE src;")

        _ = try runSQLite(on: destination, statements.joined(separator: "\n"), captureOutput: false)
        let integrity = try runSQLite(on: destination, "PRAGMA integrity_check;", captureOutput: true)
            .standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard integrity == "ok" else {
            throw CursorCompactError.commandFailed(
                integrity.isEmpty ? "The compacted database failed its integrity check." : integrity
            )
        }
    }

    private func replaceActiveDatabase(with compacted: URL) throws {
        let fileManager = FileManager.default
        for sidecar in [paths.activeCursorDatabaseWAL, paths.activeCursorDatabaseSHM] {
            if fileManager.fileExists(atPath: sidecar.path) {
                try fileManager.removeItem(at: sidecar)
            }
        }
        _ = try fileManager.replaceItemAt(paths.activeCursorDatabase, withItemAt: compacted)
    }

    private func sqliteMasterObjects(
        from database: URL,
        type: String
    ) throws -> [(name: String, sql: String)] {
        let output = try runSQLite(
            on: database,
            """
            SELECT name, sql FROM sqlite_master
            WHERE type='\(type.replacingOccurrences(of: "'", with: "''"))'
              AND name NOT LIKE 'sqlite_%'
              AND sql IS NOT NULL
            ORDER BY name;
            """,
            captureOutput: true,
            recordSeparator: "\u{1e}",
            columnSeparator: "\u{1f}"
        )
        return output.standardOutput
            .split(separator: "\u{1e}", omittingEmptySubsequences: true)
            .compactMap { record in
                let columns = record.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false)
                guard columns.count == 2 else {
                    return nil
                }
                let name = String(columns[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let sql = String(columns[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !sql.isEmpty else {
                    return nil
                }
                return (name, sql)
            }
    }

    private func statement(from sql: String) -> String {
        sql.hasSuffix(";") ? sql : sql + ";"
    }

    private func quoteSQLIdentifier(_ name: String) -> String {
        "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private func quoteSQLString(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private func runSQLite(
        on database: URL,
        _ sql: String,
        captureOutput: Bool,
        recordSeparator: String? = nil,
        columnSeparator: String? = nil
    ) throws -> (standardOutput: String, error: String) {
        let process = Process()
        process.executableURL = sqliteExecutable
        var arguments = ["-batch", "-bail", "-init", "/dev/null", "-noheader"]
        if let recordSeparator {
            arguments += ["-newline", recordSeparator]
        }
        if let columnSeparator {
            arguments += ["-separator", columnSeparator]
        }
        arguments.append(database.path)
        process.arguments = arguments
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        stdin.fileHandleForWriting.write(Data(sql.utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()

        let standardOutput = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let error = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if process.terminationStatus != 0 {
            throw CursorCompactError.commandFailed(error)
        }
        if !error.isEmpty {
            throw CursorCompactError.commandFailed(error)
        }
        return (captureOutput ? standardOutput : "", error)
    }

    private func scanChildren(
        at root: URL,
        categoryID: CleanupCategoryID,
        matches: (URL) -> Bool
    ) -> CleanupCategory {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: root.path) else {
            return CleanupCategory(id: categoryID, items: [], scanErrors: [])
        }

        do {
            let children = try fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: []
            )
            var items: [CleanupItem] = []
            var errors: [String] = []

            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                do {
                    let values = try child.resourceValues(forKeys: [.isSymbolicLinkKey])
                    guard values.isSymbolicLink != true, matches(child) else {
                        continue
                    }
                    items.append(
                        CleanupItem(
                            categoryID: categoryID,
                            path: child.path,
                            allocatedSize: try allocatedSize(of: child)
                        )
                    )
                } catch {
                    errors.append("\(child.path): \(error.localizedDescription)")
                }
            }

            return CleanupCategory(id: categoryID, items: items, scanErrors: errors)
        } catch {
            return CleanupCategory(
                id: categoryID,
                items: [],
                scanErrors: ["\(root.path): \(error.localizedDescription)"]
            )
        }
    }

    private func scanSingleFile(
        at url: URL,
        categoryID: CleanupCategoryID
    ) -> CleanupCategory {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return CleanupCategory(id: categoryID, items: [], scanErrors: [])
        }

        do {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                return CleanupCategory(id: categoryID, items: [], scanErrors: [])
            }
            let item = CleanupItem(
                categoryID: categoryID,
                path: url.path,
                allocatedSize: try allocatedSize(of: url)
            )
            return CleanupCategory(id: categoryID, items: [item], scanErrors: [])
        } catch {
            return CleanupCategory(
                id: categoryID,
                items: [],
                scanErrors: ["\(url.path): \(error.localizedDescription)"]
            )
        }
    }

    private func existingAllocatedSize(at url: URL) -> Int64? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try? allocatedSize(of: url)
    }

    private func allocatedSize(of root: URL, protectingCredentials: Bool = false) throws -> Int64 {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileAllocatedSizeKey,
            .totalFileAllocatedSizeKey
        ]
        let rootValues = try root.resourceValues(forKeys: keys)
        guard rootValues.isSymbolicLink != true else {
            return 0
        }

        if rootValues.isDirectory != true {
            return Int64(rootValues.totalFileAllocatedSize ?? rootValues.fileAllocatedSize ?? 0)
        }

        var traversalError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, error in
                if protectingCredentials { traversalError = error }
                return !protectingCredentials
            }
        ) else {
            if protectingCredentials {
                throw traversalError ?? CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: root.path])
            }
            return 0
        }

        var size: Int64 = 0
        for case let url as URL in enumerator {
            if protectingCredentials, url.lastPathComponent.lowercased() == ".dev" {
                throw CustomCleanupError.protectedPath
            }
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            size += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        if let traversalError { throw traversalError }
        return size
    }

    private func isRecognizedTemporaryItem(_ url: URL) -> Bool {
        let fileExtension = url.pathExtension.lowercased()
        if Self.temporaryExtensions.contains(fileExtension) {
            return true
        }

        guard
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
            values.isDirectory == true
        else {
            return false
        }
        let name = url.lastPathComponent.lowercased()
        return Self.temporaryDirectoryPrefixes.contains { name.hasPrefix($0) }
    }

    private func scanXcodeCompilationCachesAndIndexes() -> CleanupCategory {
        let derivedData = scanChildren(
            at: paths.xcodeDerivedData,
            categoryID: .xcodeDerivedData,
            matches: { _ in true }
        )
        let documentationCache = scanExistingDirectory(
            at: paths.xcodeDocumentationCache,
            categoryID: .xcodeDerivedData
        )
        let documentationIndex = scanExistingDirectory(
            at: paths.xcodeDocumentationIndex,
            categoryID: .xcodeDerivedData
        )

        return CleanupCategory(
            id: .xcodeDerivedData,
            items: (derivedData.items + documentationCache + documentationIndex)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            scanErrors: derivedData.scanErrors
        )
    }

    private func scanExistingDirectory(
        at url: URL,
        categoryID: CleanupCategoryID
    ) -> [CleanupItem] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return []
        }

        do {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else {
                return []
            }
            return [
                CleanupItem(
                    categoryID: categoryID,
                    path: url.path,
                    allocatedSize: try allocatedSize(of: url)
                )
            ]
        } catch {
            return []
        }
    }

    private func isAllowedForDeletion(_ item: CleanupItem, configuredPaths: Set<String>) -> Bool {
        let url = URL(fileURLWithPath: item.path).standardizedFileURL
        switch item.categoryID {
        case .coreDeviceDeltas:
            return url.deletingLastPathComponent().standardizedFileURL == paths.coreDeviceDeltas.standardizedFileURL
        case .xcodeDerivedData:
            let parent = url.deletingLastPathComponent().standardizedFileURL
            return parent == paths.xcodeDerivedData.standardizedFileURL
                || url == paths.xcodeDocumentationCache.standardizedFileURL
                || url == paths.xcodeDocumentationIndex.standardizedFileURL
        case .mobileBuildTemporaryFiles:
            return url.deletingLastPathComponent().standardizedFileURL == paths.temporaryDirectory.standardizedFileURL
                && isRecognizedTemporaryItem(url)
        case .cursorBackup:
            return url == paths.cursorBackup.standardizedFileURL
        case .codexCaches, .codexHistory, .claudeCodeCaches, .claudeCodeHistory:
            return isAllowedAgentFile(url, categoryID: item.categoryID)
        case .customPaths:
            return item.path == url.path && configuredPaths.contains(item.path)
        }
    }

    func scanCustomPaths() -> CleanupCategory {
        do {
            var list = try customPaths.configuredPaths()
            var seen: Set<String> = []
            var errors: [String] = []
            for index in list.entries.indices {
                let entry = list.entries[index]
                guard let url = entry.url else {
                    let error = "Line \(entry.id + 1): \(CustomCleanupError.invalidPath.localizedDescription)"
                    list.entries[index].issue = error
                    errors.append(error)
                    continue
                }
                guard seen.insert(url.path).inserted else {
                    list.entries[index].issue = CustomCleanupError.duplicatePath.localizedDescription
                    continue
                }
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                do {
                    let size = try customTargetSize(at: url)
                    list.entries[index].item = CleanupItem(categoryID: .customPaths, path: url.path, allocatedSize: size)
                } catch {
                    list.entries[index].issue = error.localizedDescription
                    errors.append("\(url.path): \(error.localizedDescription)")
                }
            }
            return CleanupCategory(id: .customPaths, items: list.roots(), scanErrors: errors, customPaths: list)
        } catch {
            return CleanupCategory(id: .customPaths, items: [], scanErrors: [error.localizedDescription])
        }
    }

    private func customTargetSize(at url: URL) throws -> Int64 {
        let path = url.path.lowercased()
        let home = paths.homeDirectory.standardizedFileURL.path.lowercased()
        let storage = customPaths.fileURL.deletingLastPathComponent().standardizedFileURL.path.lowercased()
        guard path != "/", path != home, !home.hasPrefix(path + "/"),
              path != storage, !storage.hasPrefix(path + "/"), !path.hasPrefix(storage + "/"),
              path != "/system", !path.hasPrefix("/system/"),
              !url.pathComponents.contains(where: { $0.lowercased() == ".dev" }),
              hasNoSymlinkComponents(url) else {
            throw CustomCleanupError.protectedPath
        }

        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .volumeURLKey])
        if values.volume?.standardizedFileURL.path.lowercased() == path {
            throw CustomCleanupError.protectedPath
        }
        guard values.isDirectory == true || values.isRegularFile == true else {
            throw CustomCleanupError.unsupportedFileType
        }
        return try allocatedSize(of: url, protectingCredentials: true)
    }
}

private extension CleanupService {
    struct AgentFileRule {
        let root: URL
        var recursive = true
        var accepts: (URL) -> Bool = { _ in true }
    }

    func agentFileRules(for category: CleanupCategoryID) -> [AgentFileRule] {
        switch category {
        case .codexCaches:
            return ["log", "logs", "cache", "shell_snapshots"].map {
                AgentFileRule(root: paths.codexHome.appendingPathComponent($0))
            } + [AgentFileRule(root: paths.codexHome, recursive: false, accepts: { $0.lastPathComponent == "models_cache.json" })]
        case .codexHistory:
            return ["sessions", "archived_sessions"].map {
                AgentFileRule(root: paths.codexHome.appendingPathComponent($0), accepts: {
                    $0.lastPathComponent.hasPrefix("rollout-") && $0.pathExtension == "jsonl"
                })
            } + [AgentFileRule(root: paths.codexHome, recursive: false, accepts: { $0.lastPathComponent == "history.jsonl" })]
        case .claudeCodeCaches:
            return ["debug", "cache"].map {
                AgentFileRule(root: paths.claudeHome.appendingPathComponent($0))
            }
        case .claudeCodeHistory:
            let projects = paths.claudeHome.appendingPathComponent("projects")
            return [AgentFileRule(root: projects, accepts: { url in
                let components = Array(url.standardizedFileURL.pathComponents.dropFirst(projects.standardizedFileURL.pathComponents.count))
                guard url.pathExtension == "jsonl" else { return false }
                // Only transcript layouts; never descend into project memory for deletion.
                if components.count == 2 || (components.count == 3 && components[1] == "sessions") {
                    return UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
                }
                return components.count == 4
                    && UUID(uuidString: components[1]) != nil
                    && components[2] == "subagents"
                    && url.lastPathComponent.hasPrefix("agent-")
            }), AgentFileRule(root: paths.claudeHome, recursive: false, accepts: { $0.lastPathComponent == "history.jsonl" })]
        default:
            return []
        }
    }

    // Check every component, including ancestors of a configured home. Comparing
    // only the final path would allow a symlinked directory to escape the allowlist.
    func hasNoSymlinkComponents(_ url: URL) -> Bool {
        var current = url.standardizedFileURL
        while current.path != "/" {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: current.path),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                // macOS uses system aliases for /var and /tmp; these are not user redirects.
                if current.path != "/var" && current.path != "/tmp" { return false }
            }
            current.deleteLastPathComponent()
        }
        return true
    }

    func isAllowedAgentFile(_ url: URL, categoryID: CleanupCategoryID) -> Bool {
        guard hasNoSymlinkComponents(url),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else { return false }
        return agentFileRules(for: categoryID).contains { rule in
            let root = rule.root.standardizedFileURL
            let inside = rule.recursive
                ? url.path.hasPrefix(root.path + "/")
                : url.deletingLastPathComponent() == root
            return inside && rule.accepts(url)
        }
    }

    func scanAgentFiles(_ category: CleanupCategoryID) -> CleanupCategory {
        var items: [CleanupItem] = []
        var errors: [String] = []
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        for rule in agentFileRules(for: category) {
            guard hasNoSymlinkComponents(rule.root), FileManager.default.fileExists(atPath: rule.root.path) else { continue }
            guard let enumerator = FileManager.default.enumerator(
                at: rule.root,
                includingPropertiesForKeys: keys,
                options: rule.recursive ? [] : [.skipsSubdirectoryDescendants],
                errorHandler: { url, error in
                    errors.append("\(url.path): \(error.localizedDescription)")
                    return true
                }
            ) else { continue }
            for case let url as URL in enumerator {
                do {
                    let values = try url.resourceValues(forKeys: Set(keys))
                    if values.isSymbolicLink == true {
                        enumerator.skipDescendants()
                        continue
                    }
                    guard values.isRegularFile == true, rule.accepts(url) else { continue }
                    items.append(CleanupItem(categoryID: category, path: url.path, allocatedSize: try allocatedSize(of: url)))
                } catch {
                    errors.append("\(url.path): \(error.localizedDescription)")
                }
            }
        }
        return CleanupCategory(id: category, items: items.sorted { $0.path < $1.path }, scanErrors: errors)
    }

    func isAllowedCodexDatabase(_ url: URL) -> Bool {
        guard url.deletingLastPathComponent().standardizedFileURL == paths.codexSQLiteHome.standardizedFileURL,
              hasNoSymlinkComponents(url), url.pathExtension == "sqlite",
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true else { return false }
        let name = url.deletingPathExtension().lastPathComponent
        return ["state", "logs", "thread_history", "goals", "memories", "queue"].contains { prefix in
            guard name.hasPrefix(prefix + "_") else { return false }
            let version = name.dropFirst(prefix.count + 1)
            return !version.isEmpty && version.allSatisfy { $0.isASCII && $0.isNumber }
        } && ["-wal", "-shm", "-journal"].allSatisfy {
            hasNoSymlinkComponents(URL(fileURLWithPath: url.path + $0))
        }
    }

    func codexDatabaseStatus(at url: URL) throws -> CodexDatabaseStatus {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let wal = URL(fileURLWithPath: url.path + "-wal")
        let walAttributes = try? FileManager.default.attributesOfItem(atPath: wal.path)
        let walLogicalSize = (walAttributes?[.size] as? NSNumber)?.int64Value ?? 0
        return CodexDatabaseStatus(
            path: url.path,
            allocatedSize: try allocatedSize(of: url),
            walSize: existingAllocatedSize(at: wal) ?? 0,
            availableDiskSpace: volumeAvailableCapacity(at: url),
            requiredFreeSpace: max(64 * 1_024 * 1_024, 2 * (size + walLogicalSize))
        )
    }

    func scanCodexDatabases() -> (items: [CodexDatabaseStatus], errors: [String]) {
        let root = paths.codexSQLiteHome
        guard hasNoSymlinkComponents(root), FileManager.default.fileExists(atPath: root.path) else { return ([], []) }
        var items: [CodexDatabaseStatus] = []
        var errors: [String] = []
        do {
            for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .sorted(by: { $0.path < $1.path }) where isAllowedCodexDatabase(url) {
                do {
                    items.append(try codexDatabaseStatus(at: url))
                } catch {
                    errors.append("\(url.path): \(error.localizedDescription)")
                }
            }
        } catch {
            errors.append("\(root.path): \(error.localizedDescription)")
        }
        return (items, errors)
    }
}

extension CleanupService {
    static func detectAgentRunning(_ agent: CleanupAgent) -> Bool {
        let executableName = agent == .codex ? "codex" : "claude"
        if NSWorkspace.shared.runningApplications.contains(where: {
            let name = ($0.localizedName ?? "").lowercased()
            return name == executableName || name.hasPrefix(executableName + " helper")
        }) { return true }
        // NSWorkspace does not include CLI sessions or editor extension processes.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "args="]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return true }
            return (String(data: data, encoding: .utf8) ?? "").split(whereSeparator: \.isNewline).contains {
                isAgentProcess(String($0), agent: agent)
            }
        } catch {
            return true
        }
    }

    static func isAgentProcess(_ command: String, agent: CleanupAgent) -> Bool {
        let executableName = agent == .codex ? "codex" : "claude"
        let tokens = command.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let executable = tokens.first else { return false }
        let name = URL(fileURLWithPath: executable).lastPathComponent
        if name == executableName || name.hasPrefix(executableName + "-")
            || executable.contains("/\(executableName).app/") { return true }
        if name == "node" || name == "bun" {
            guard let script = tokens.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return false }
            let scriptName = URL(fileURLWithPath: script).lastPathComponent
            return scriptName == executableName || scriptName == executableName + ".js"
                || (agent == .claudeCode && script.contains("/@anthropic-ai/claude-code/"))
                || (agent == .codex && script.contains("/@openai/codex/"))
        }
        return false
    }

    func compactCodexDatabase(at path: String) throws -> CursorCompactResult {
        guard !isAgentRunning(.codex) else { throw AgentCleanupError.appIsRunning(.codex) }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard isAllowedCodexDatabase(url) else { throw AgentCleanupError.invalidDatabase }
        let before = try codexDatabaseStatus(at: url)
        guard before.hasEnoughDiskSpace else { throw AgentCleanupError.insufficientSpace }
        // SQLite manages locking, journaling and WAL recovery. Never remove its
        // sidecars or replace a database behind another connection's back.
        let check = try runSQLite(on: url, "PRAGMA integrity_check;", captureOutput: true).standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard check == "ok" else { throw CursorCompactError.commandFailed(check) }
        _ = try runSQLite(on: url, "VACUUM;\nPRAGMA wal_checkpoint(TRUNCATE);", captureOutput: false)
        let integrity = try runSQLite(on: url, "PRAGMA integrity_check;", captureOutput: true).standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard integrity == "ok" else { throw CursorCompactError.commandFailed(integrity) }
        let after = try codexDatabaseStatus(at: url)
        return CursorCompactResult(
            sizeBefore: before.allocatedSize + before.walSize,
            sizeAfter: after.allocatedSize + after.walSize
        )
    }
}
