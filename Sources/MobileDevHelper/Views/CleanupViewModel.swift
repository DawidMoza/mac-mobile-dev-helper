import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class CleanupViewModel: ObservableObject {
    struct Message: Identifiable {
        let title: String
        let body: String

        var id: String { title + body }
    }

    @Published private(set) var snapshot = CleanupSnapshot.empty {
        didSet {
            selectedCategoryIDs.formIntersection(snapshot.categories.filter { !$0.items.isEmpty }.map(\.id))
            if oldValue.customPaths?.items.map(\.path) != snapshot.customPaths?.items.map(\.path) {
                selectedCustomPaths.removeAll()
            }
        }
    }
    @Published private(set) var selectedCategoryIDs = Set(
        CleanupCategoryID.allCases.filter(\.isSelectedByDefault)
    )
    @Published private(set) var selectedCustomPaths = Set<String>()
    @Published private(set) var isWorking = false
    @Published private(set) var workingStatus = "Scanning or cleaning…"
    @Published private(set) var isXcodeRunning = false
    @Published var message: Message?

    private let service: CleanupService

    init(service: CleanupService = CleanupService()) {
        self.service = service
    }

    var selectedItems: [CleanupItem] {
        var seen: Set<String> = []
        var items = snapshot.categories.filter { selectedCategoryIDs.contains($0.id) }.flatMap(\.items)
        if !selectedCustomPaths.isEmpty {
            items += snapshot.customPaths?.roots(selected: selectedCustomPaths) ?? []
        }
        return items.filter { seen.insert($0.path).inserted }
    }

    var selectedSize: Int64 {
        selectedItems.reduce(0) { $0 + $1.allocatedSize }
    }

    var canClean: Bool {
        !selectedItems.isEmpty && !isWorking && !selectedItems.contains {
            guard let agent = $0.categoryID.agent else { return false }
            return snapshot.runningAgents.contains(agent)
        }
    }

    var canCompactCursorDatabase: Bool {
        guard let database = snapshot.cursorDatabase else {
            return false
        }
        return !isWorking && !database.isCursorRunning && database.hasEnoughDiskSpaceToCompact
    }

    func refresh() async {
        guard !isWorking else { return }
        isWorking = true
        workingStatus = "Scanning…"
        snapshot = await service.scan()
        isXcodeRunning = !NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dt.Xcode")
            .isEmpty
        isWorking = false
    }

    func readCustomPaths() async throws -> String {
        try await service.readCustomPaths()
    }

    func saveCustomPaths(_ text: String, replacing original: String) async throws {
        try await service.saveCustomPaths(text, replacing: original)
        selectedCustomPaths.removeAll()
        await refreshCustomPaths()
    }

    private func refreshCustomPaths() async {
        let updated = await service.scanCustomPaths()
        if let index = snapshot.categories.firstIndex(where: { $0.id == .customPaths }) {
            snapshot.categories[index] = updated
        }
    }

    func addCustomPaths(_ paths: [String]) async {
        await updateCustomPaths { list in
            try await service.addCustomPaths(paths, to: list)
        }
    }

    func removeCustomPath(_ entry: CustomPathList.Entry) async {
        await updateCustomPaths { list in
            try await service.removeCustomPath(entry, from: list)
        }
    }

    private func updateCustomPaths(_ change: (CustomPathList) async throws -> Void) async {
        guard !isWorking, let list = snapshot.customPaths else { return }
        isWorking = true
        workingStatus = "Updating custom paths…"
        defer { isWorking = false }
        do {
            try await change(list)
            await refreshCustomPaths()
        } catch {
            message = Message(title: "Could not update custom paths", body: error.localizedDescription)
        }
    }

    func openCustomPathsFile() async throws {
        let url = try await service.prepareCustomPathsFileForEditing()
        guard NSWorkspace.shared.open(url) else { throw CustomCleanupError.couldNotOpenFile }
    }

    func setSelected(_ isSelected: Bool, categoryID: CleanupCategoryID) {
        if categoryID == .customPaths {
            selectedCustomPaths = isSelected ? Set(snapshot.customPaths?.items.map(\.path) ?? []) : []
            return
        }
        if isSelected {
            selectedCategoryIDs.insert(categoryID)
        } else {
            selectedCategoryIDs.remove(categoryID)
        }
    }

    func categorySelection(_ id: CleanupCategoryID) -> Binding<Bool> {
        Binding(get: { self.selectedCategoryIDs.contains(id) },
                set: { self.setSelected($0, categoryID: id) })
    }

    func customSelection(_ path: String) -> Binding<Bool> {
        Binding(get: { self.selectedCustomPaths.contains(path) }, set: { selected in
            // A selected folder always includes its children. Unchecking a child
            // must also uncheck any parent that would otherwise delete it.
            if selected {
                let paths = self.snapshot.customPaths?.items.map(\.path) ?? []
                self.selectedCustomPaths.formUnion(paths.filter { $0 == path || $0.hasPrefix(path + "/") })
            } else {
                self.selectedCustomPaths = self.selectedCustomPaths.filter {
                    $0 != path && !$0.hasPrefix(path + "/") && !path.hasPrefix($0 + "/")
                }
            }
        })
    }

    func groupSelections(_ group: CleanupGroupID) -> [Binding<Bool>] {
        if group == .custom {
            return snapshot.customPaths?.items.map { customSelection($0.path) } ?? []
        }
        return snapshot.categories
            .filter { $0.id.group == group && !$0.items.isEmpty }
            .map { categorySelection($0.id) }
    }

    func cleanSelected() async {
        guard canClean else { return }
        let items = selectedItems
        guard !items.isEmpty else {
            return
        }

        isWorking = true
        workingStatus = "Cleaning selected files…"
        let result = await service.clean(items: items)
        snapshot = await service.scan()
        isWorking = false

        var details = "Removed \(result.removedCount) item(s) and reclaimed approximately \(Self.format(result.reclaimedSize))."
        if !result.failures.isEmpty {
            let failures = result.failures
                .map { "\($0.path): \($0.message)" }
                .joined(separator: "\n")
            details += "\n\n\(result.failures.count) item(s) could not be removed:\n\(failures)"
        }
        message = Message(
            title: result.failures.isEmpty ? "Cleanup complete" : "Cleanup finished with errors",
            body: details
        )
    }

    func compactCursorDatabase() async {
        guard canCompactCursorDatabase else { return }
        isWorking = true
        workingStatus = "Compacting the Cursor database… this can take a long time"
        do {
            let result = try await service.compactCursorDatabase()
            snapshot = await service.scan()
            isWorking = false
            message = Message(
                title: "Cursor database compacted",
                body: "Reclaimed approximately \(Self.format(result.reclaimedSize)). Size went from \(Self.format(result.sizeBefore)) to \(Self.format(result.sizeAfter)). In-app chats may need to be reopened from transcripts."
            )
        } catch {
            snapshot = await service.scan()
            isWorking = false
            message = Message(
                title: "Could not compact Cursor database",
                body: error.localizedDescription
            )
        }
    }

    static func format(_ byteCount: Int64) -> String {
        guard byteCount > 0 else {
            return "0 B"
        }
        return ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }

    var codexDatabaseSize: Int64 {
        snapshot.codexDatabases.reduce(0) { $0 + $1.allocatedSize }
    }

    var codexDatabaseWALSize: Int64 {
        snapshot.codexDatabases.reduce(0) { $0 + $1.walSize }
    }

    var codexCompactionRequiredFreeSpace: Int64 {
        // Databases share a directory and are compacted one at a time.
        snapshot.codexDatabases.map(\.requiredFreeSpace).max() ?? 0
    }

    var canCompactCodexDatabases: Bool {
        !isWorking && !snapshot.runningAgents.contains(.codex)
            && !snapshot.codexDatabases.isEmpty
            && snapshot.codexDatabases.allSatisfy(\.hasEnoughDiskSpace)
    }

    func compactCodexDatabases() async {
        guard canCompactCodexDatabases else { return }
        let databases = snapshot.codexDatabases
        isWorking = true
        var compactedCount = 0
        var reclaimedSize: Int64 = 0
        var failures: [String] = []
        for (index, database) in databases.enumerated() {
            workingStatus = "Compacting Codex database \(index + 1) of \(databases.count)… this can take a long time"
            do {
                let result = try await service.compactCodexDatabase(at: database.path)
                compactedCount += 1
                reclaimedSize += result.reclaimedSize
            } catch {
                failures.append("\(database.path): \(error.localizedDescription)")
            }
        }
        snapshot = await service.scan()
        isWorking = false
        var details = "Compacted \(compactedCount) of \(databases.count) databases and reclaimed approximately \(Self.format(reclaimedSize)). Database records were preserved."
        if !failures.isEmpty {
            details += "\n\n\(failures.count) database(s) could not be compacted:\n" + failures.joined(separator: "\n")
        }
        message = Message(
            title: failures.isEmpty ? "Codex databases compacted" : "Codex compaction finished with errors",
            body: details
        )
    }
}
